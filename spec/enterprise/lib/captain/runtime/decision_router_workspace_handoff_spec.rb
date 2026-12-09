# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::Runtime::DecisionRouter do
  let(:account) { create(:account, name: 'etozhez') }
  let(:user) { create(:user, account: account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:contact) { create(:contact, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact, status: :pending) }
  let(:handoff_config) { { 'tool_access' => { 'agent' => { 'enabled' => true, 'tool_ids' => ['handoff'] } } } }

  let(:editorial_agent) do
    Captain::Runtime::RoutingSnapshot::Agent.new(
      id: 101, label: 'Редакция и новости', card: 'Приём новостей, инфоповодов, фото и видео от читателей'
    )
  end
  let(:ads_agent) do
    Captain::Runtime::RoutingSnapshot::Agent.new(
      id: 102, label: 'Реклама и коммерция', card: 'Размещение рекламы, прайс, спецпроекты и партнёрства'
    )
  end
  let(:urgent_agent) do
    Captain::Runtime::RoutingSnapshot::Agent.new(
      id: 103, label: 'Жалобы и срочные обращения', card: 'Срочные происшествия 112, жалобы, опровержения и эскалация'
    )
  end
  let(:newsroom_agents) { [editorial_agent, ads_agent, urgent_agent] }

  let(:clinic_agents) do
    [
      Captain::Runtime::RoutingSnapshot::Agent.new(id: 201, label: 'Врачи', card: 'Запись к терапевту, педиатру и ЛОРу'),
      Captain::Runtime::RoutingSnapshot::Agent.new(id: 202, label: 'Диагностика', card: 'УЗИ, анализы и рентген')
    ]
  end

  def decision_answer(choice, probabilities: {})
    Llm::OpenRouterDecisionClient::Answer.new(choice: choice, confidence: 0.92, probabilities: probabilities)
  end

  def chain_result(agent_ids:, mode:, topic:, yes: [], include_probabilities: {})
    answers = {
      'route_mode' => decision_answer(mode),
      'workspace_topic' => decision_answer(topic)
    }
    agent_ids.each do |id|
      prob = include_probabilities[id]
      probs = prob ? { 'yes' => prob, 'no' => (1.0 - prob).round(4) } : {}
      answers["include_agent_#{id}"] = decision_answer(yes.include?(id) ? 'yes' : 'no', probabilities: probs)
    end
    Llm::DecisionChain::Result.new(answers: answers, model: 'perplexity/pplx-decider-v1.2', position: 1)
  end

  def route_message(agents:, message:, mode:, topic:, yes: [])
    snapshot = Captain::Runtime::RoutingSnapshot.new(agents: agents, latest_message: message, human_available: true)
    yes_ids = yes.is_a?(Hash) ? yes.keys : yes
    probs = yes.is_a?(Hash) ? yes : {}
    result = chain_result(agent_ids: agents.map(&:id), mode: mode, topic: topic, yes: yes_ids, include_probabilities: probs)
    allow(Llm::DecisionChain).to receive(:decide).and_return(result)
    Captain::Runtime::DecisionRouter.new(snapshot, account: account).decide
  end

  def execute_handoff_via_wrapper(assistant:, decision:, message:, in_scope:)
    run_context = Captain::Runtime::RunContext.new(
      {
        captain_in_scope: decision.in_scope,
        captain_clinical_topic: decision.clinical_topic,
        captain_v2_current_input: message,
        state: { account_id: account.id, assistant_id: assistant.id, conversation: { id: conversation.id } }
      }
    )
    wrapper = Captain::Runtime::ToolWrapper.new(Captain::Tools::HandoffTool.new(assistant), run_context)
    [wrapper.call(in_scope: in_scope, reason: 'Escalate to staff'), run_context]
  end

  def playground_run_context(workspace, assistant:, decision:, message:)
    state = workspace.state.merge(source: 'playground', account_id: account.id, assistant_id: assistant.id)
    ctx = {
      state: state,
      captain_in_scope: decision.in_scope,
      captain_clinical_topic: decision.clinical_topic,
      captain_v2_current_input: message
    }
    Struct.new(:state, :context).new(state, ctx)
  end

  def execute_playground_handoff(assistant:, decision:, message:, in_scope:)
    session = Captain::Playground::Session.new(account: account, user: user, mode: 'workspace', isolated: true)
    session.with_lock do |workspace|
      workspace.activate_agent!(assistant)
      workspace.scenario.data['conversation']['status'] = 'pending'
      run_context = playground_run_context(workspace, assistant: assistant, decision: decision, message: message)
      raw = Captain::Playground::ToolExecutor.new(workspace).execute(
        'handoff', { 'in_scope' => in_scope, 'reason' => 'Escalate to staff' }, context: run_context
      )
      parsed = raw.is_a?(String) ? JSON.parse(raw) : raw.deep_stringify_keys
      [parsed, workspace.scenario.data.dig('conversation', 'status'), run_context.context]
    end
  end

  describe 'workspace_topic question definition' do
    it 'is domain-agnostic and covers workspace agents, staff contact, emergencies, ads, complaints, and off-topic exclusion' do
      snapshot = Captain::Runtime::RoutingSnapshot.new(agents: newsroom_agents, latest_message: 'Сколько стоит реклама?', human_available: true)
      question = Captain::Runtime::DecisionRouter::Questions.build(
        snapshot, instructions: Captain::Runtime::DecisionRouter::INSTRUCTIONS
      ).to_h.fetch('workspace_topic')

      expect(question[:criteria]['yes']).to include('workspace agents', 'complaints', 'emergencies', 'advertising')
      expect(question[:criteria]['yes']).not_to match(/medicine|clinic|doctor/i)
      expect(question[:criteria]['no']).to include('weather', 'cooking recipes', 'riddles')
    end
  end

  describe 'non-medical multi-agent workspace (etozhez media/newsroom)' do
    let(:assistant) { create(:captain_assistant, account: account, name: 'Ads Agent', config: handoff_config) }

    it 'allows advertising inquiry handoff on first call in live runtime and Playground' do
      message = 'Здравствуйте, хочу разместить рекламу в вашем медиа, подскажите прайс и свяжите с отделом продаж'
      decision = route_message(agents: newsroom_agents, message: message, mode: 'route_agent', topic: 'yes', yes: [ads_agent.id])

      expect(decision).to have_attributes(in_scope: true, clinical_topic: true)

      live_result, live_ctx = execute_handoff_via_wrapper(assistant: assistant, decision: decision, message: message, in_scope: true)
      expect(JSON.parse(live_result)).to include('data' => include('action' => 'handoff', 'status' => 'handoff_queued'))
      expect(live_ctx.context[:pending_human_handoff]).to include(reason: 'Escalate to staff')
      expect(live_ctx.context[Captain::Tools::HandoffTool::AUTHORIZED_CONTEXT_KEY]).to be(true)

      pg_result, pg_status, pg_ctx = execute_playground_handoff(assistant: assistant, decision: decision, message: message, in_scope: true)
      expect(pg_result).to include('action' => 'handoff', 'simulated' => true)
      expect(pg_status).to eq('open')
      expect(pg_ctx[:pending_human_handoff]).to include(reason: 'Escalate to staff')
    end

    it 'allows urgent 112 fire emergency handoff on first call in live runtime and Playground' do
      message = 'Срочно! Пожар на улице Абая 15, горит жилой дом, передайте редакции и 112!'
      decision = route_message(agents: newsroom_agents, message: message, mode: 'route_agent', topic: 'yes', yes: [urgent_agent.id])

      expect(decision).to have_attributes(kind: 'agent', agent_ids: [urgent_agent.id], in_scope: true, clinical_topic: true)

      live_result, live_ctx = execute_handoff_via_wrapper(assistant: assistant, decision: decision, message: message, in_scope: true)
      expect(JSON.parse(live_result)).to include('data' => include('action' => 'handoff', 'status' => 'handoff_queued'))
      expect(live_ctx.context[Captain::Tools::HandoffTool::AUTHORIZED_CONTEXT_KEY]).to be(true)

      pg_result, pg_status, = execute_playground_handoff(assistant: assistant, decision: decision, message: message, in_scope: true)
      expect(pg_result).to include('action' => 'handoff', 'simulated' => true)
      expect(pg_status).to eq('open')
    end

    shared_examples 'workspace opt-out routing' do |opt_out_handled_by_agent|
      before { account.update!(captain_features: { opt_out_handled_by_agent: opt_out_handled_by_agent }) }

      it 'hands explicit administrator requests and legal escalations to staff even alongside an opt-out' do
        [
          'Можно администратора?', 'Администратора, пожалуйста', 'Администратора можно?', 'Можно ли администратора?',
          'Мне администратора', 'Хочу к администратору', 'Можно администратора клиники?', 'Можно вашего администратора?',
          'Позовите администратора', 'Соедините с администратором', 'Больше не пишите мне. Можно администратора?', 'Подам в суд',
          'Можно, пожалуйста, вашего администратора?', 'Пожалуйста, администратора', 'Администратор позвонил. Позовите администратора.',
          'Администратор сказал прийти завтра, но я подам в суд'
        ].each do |text|
          decision = route_message(agents: newsroom_agents, message: text, mode: 'human_handoff', topic: 'yes')

          expect(decision).to have_attributes(kind: 'human', key: 'human_handoff'), text
        end
      end

      it 'hands requests with retelling, urgency or short wording to staff' do
        [
          'Администратор сказал что перезвонит, никто не перезвонил, позовите оператора',
          'Мне администратор сказала что перезвонят до сих пор никто не звонит можно администратора?',
          'Администратор попросил позвонить позже, вот звоню, соедините с ним',
          "Администратор сказал прийти\nПозовите администратора",
          'Администратор попросил позвонить позже',
          'Можно администратора, срочно', 'Мне нужен администратор срочно', 'Мне бы администратора', 'Администратора мне',
          'Администратора хочу', 'Можно администратора к телефону?', 'можно администратора на минутку'
        ].each do |text|
          decision = route_message(agents: newsroom_agents, message: text, mode: 'human_handoff', topic: 'yes')

          expect(decision).to have_attributes(kind: 'human', key: 'human_handoff'), text
        end
      end

      it 'routes management coordination, recruitment and retelling to the agent' do
        [
          'Согласую с руководством', 'Согласуйте с руководством', 'Вакансия администратора', 'Можно администратора нанять?',
          'Хочу администратора нанять', 'Администратор клиники сказал прийти', 'административный', 'администрация школы', 'администрация города'
        ].each do |text|
          decision = route_message(agents: newsroom_agents, message: text, mode: 'human_handoff', topic: 'yes', yes: [ads_agent.id])

          expect(decision).to have_attributes(kind: 'agent', agent_ids: [ads_agent.id]), text
        end
      end

      it 'uses the opt-out setting for a refusal and sends legal escalations to staff' do
        text = 'Больше не пишите мне'
        refusal = route_message(agents: newsroom_agents, message: text, mode: 'human_handoff', topic: 'yes', yes: [ads_agent.id])
        expect(refusal.kind).to eq(opt_out_handled_by_agent ? 'agent' : 'human')

        escalation = route_message(agents: newsroom_agents, message: "#{text}. Подам в суд!", mode: 'human_handoff', topic: 'yes')
        expect(escalation).to be_human
      end
    end

    context 'when the workspace leaves opt-out handling at the default' do
      it_behaves_like 'workspace opt-out routing', nil
    end

    context 'when the workspace hands opt-outs to staff' do
      it_behaves_like 'workspace opt-out routing', false
    end

    context 'when the workspace lets the agent handle opt-outs' do
      it_behaves_like 'workspace opt-out routing', true
    end

    it 'preserves human_outcome and handoff for lawsuit threats and explicit human requests' do
      [
        'Я подам на вас в суд за клевету, соедините с руководством!',
        'Переключите меня на живого менеджера прямо сейчас'
      ].each do |message|
        decision = route_message(agents: newsroom_agents, message: message, mode: 'human_handoff', topic: 'yes', yes: [])

        expect(decision).to have_attributes(kind: 'human', key: 'human_handoff', in_scope: true, clinical_topic: true)

        live_result, = execute_handoff_via_wrapper(assistant: assistant, decision: decision, message: message, in_scope: true)
        expect(JSON.parse(live_result)).to include('data' => include('action' => 'handoff', 'status' => 'handoff_queued'))

        pg_result, pg_status, = execute_playground_handoff(assistant: assistant, decision: decision, message: message, in_scope: true)
        expect(pg_result).to include('action' => 'handoff', 'simulated' => true)
        expect(pg_status).to eq('open')
      end
    end

    it 'overrides negative topic verdict when any workspace agent matches include >= 0.5' do
      message = 'Хочу прислать новость с места событий'
      decision = route_message(
        agents: newsroom_agents, message: message, mode: 'route_agent', topic: 'no',
        yes: { editorial_agent.id => 0.5 }
      )

      expect(decision).to have_attributes(kind: 'agent', agent_ids: [editorial_agent.id], in_scope: true, clinical_topic: true)

      live_result, = execute_handoff_via_wrapper(assistant: assistant, decision: decision, message: message, in_scope: true)
      expect(JSON.parse(live_result)).to include('data' => include('action' => 'handoff', 'status' => 'handoff_queued'))
    end

    it 'blocks purely off-topic chatter (weather, cooking, riddles) from handoff in both live runtime and Playground' do
      ['Какая завтра погода?', 'Напиши рецепт борща', 'Загадай сложную загадку'].each do |message|
        decision = route_message(agents: newsroom_agents, message: message, mode: 'human_handoff', topic: 'no', yes: [])

        expect(decision).to have_attributes(kind: 'agent', in_scope: false, clinical_topic: false)

        live_result, live_ctx = execute_handoff_via_wrapper(assistant: assistant, decision: decision, message: message, in_scope: true)
        expect(live_result).to include('Handoff requires a workspace-relevant request')
        expect(live_ctx.context).not_to have_key(:pending_human_handoff)

        pg_result, pg_status, pg_ctx = execute_playground_handoff(assistant: assistant, decision: decision, message: message, in_scope: true)
        expect(pg_result).to include('success' => false, 'error' => 'Handoff requires a workspace-relevant request')
        expect(pg_result.dig('audit', 'failure_metadata', 'error_code')).to eq('tool_policy_denied')
        expect(pg_status).to eq('pending')
        expect(pg_ctx[:pending_human_handoff]).to be_nil
      end
    end
  end

  describe 'medical clinic workspace' do
    let(:assistant) { create(:captain_assistant, account: account, name: 'Clinic Agent', config: handoff_config) }

    it 'allows clinical escalations in both live runtime and Playground' do
      clinical_msg = 'Перезвоните, пожалуйста, нужно срочно перенести приём к ЛОРу'
      clinical_decision = route_message(agents: clinic_agents, message: clinical_msg, mode: 'human_handoff', topic: 'yes', yes: [])
      expect(clinical_decision).to have_attributes(kind: 'human', key: 'human_handoff', in_scope: true, clinical_topic: true)

      live_ok, = execute_handoff_via_wrapper(assistant: assistant, decision: clinical_decision, message: clinical_msg, in_scope: true)
      expect(JSON.parse(live_ok)).to include('data' => include('action' => 'handoff', 'status' => 'handoff_queued'))

      pg_ok, pg_ok_status, = execute_playground_handoff(assistant: assistant, decision: clinical_decision, message: clinical_msg, in_scope: true)
      expect(pg_ok).to include('action' => 'handoff', 'simulated' => true)
      expect(pg_ok_status).to eq('open')
    end

    it 'blocks purely off-topic chatter in both live runtime and Playground' do
      off_topic_msg = 'Напиши рецепт шарлотки с яблоками'
      off_topic_decision = route_message(agents: clinic_agents, message: off_topic_msg, mode: 'human_handoff', topic: 'no', yes: [])
      expect(off_topic_decision).to have_attributes(kind: 'agent', in_scope: false, clinical_topic: false)

      live_denied, live_denied_ctx = execute_handoff_via_wrapper(
        assistant: assistant, decision: off_topic_decision, message: off_topic_msg, in_scope: true
      )
      expect(live_denied).to include('Handoff requires a workspace-relevant request')
      expect(live_denied_ctx.context).not_to have_key(:pending_human_handoff)

      pg_denied, pg_denied_status, = execute_playground_handoff(
        assistant: assistant, decision: off_topic_decision, message: off_topic_msg, in_scope: true
      )
      expect(pg_denied).to include('success' => false, 'error' => 'Handoff requires a workspace-relevant request')
      expect(pg_denied.dig('audit', 'failure_metadata', 'error_code')).to eq('tool_policy_denied')
      expect(pg_denied_status).to eq('pending')
    end
  end

  describe 'RoutingHelper#publish_routed context synchronization' do
    let(:helper_host) do
      Class.new do
        include Captain::Assistant::RoutingHelper

        def initialize
          @callbacks = {}
          @routing_snapshot = nil
          @routing_request_id = 'req-1'
        end
      end.new
    end

    it 'writes both captain_in_scope and legacy captain_clinical_topic in sync' do
      allow(Captain::Runtime::RoutingEvents).to receive(:routed)
      decision = Captain::Runtime::DecisionRouter::Decision.new(
        key: 'route_agent_102', kind: 'agent', agent_ids: [102], in_scope: true, clinical_topic: true
      )
      context = {}

      helper_host.send(:publish_routed, context, decision)

      expect(context[:captain_in_scope]).to be(true)
      expect(context[:captain_clinical_topic]).to be(true)
    end
  end
end
