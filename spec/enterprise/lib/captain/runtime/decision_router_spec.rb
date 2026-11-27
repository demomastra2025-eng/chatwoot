# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::Runtime::DecisionRouter do
  let(:account) { create(:account) }
  let(:agents) do
    [
      Captain::Runtime::RoutingSnapshot::Agent.new(id: 84, label: 'Сезім — Богенбай Батыра', card: 'Запись к ЛОР-врачам'),
      Captain::Runtime::RoutingSnapshot::Agent.new(id: 119, label: 'Кабинет ЛОР-процедур', card: 'ЛОР-процедуры'),
      Captain::Runtime::RoutingSnapshot::Agent.new(id: 120, label: 'Отдел хирургии', card: 'ЛОР-операции')
    ]
  end
  let(:trail) { [] }
  let(:current) { nil }
  let(:snapshot) do
    Captain::Runtime::RoutingSnapshot.new(agents: agents, latest_message: 'Сәлеметсіз бе, ертеңге ЛОР дәрігеріне жазылуға бола ма?',
                                          current_agent_id: current, trail: trail, human_available: true)
  end
  let(:router) { described_class.new(snapshot, account: account, observability: { routing_request_id: 'r-1' }) }
  let(:calls) { [] }

  # What a decision model answered: route_mode and the agents that are yes, each with one confidence, and the probabilities the
  # model gave per question ({ name => { key => probability } }; none by default).
  def chain_answer(mode, yes: [], confidence: 0.93, probabilities: {}, model: 'perplexity/pplx-decider-v1.2')
    choices = { 'route_mode' => mode }.merge([84, 119, 120].to_h { |id| ["include_agent_#{id}", yes.include?(id) ? 'yes' : 'no'] })
    answers = choices.to_h do |name, choice|
      [name, Llm::OpenRouterDecisionClient::Answer.new(choice: choice, confidence: confidence, probabilities: probabilities.fetch(name, {}))]
    end
    Llm::DecisionChain::Result.new(choice: 'summary', confidence: confidence, probabilities: {}, answers: answers, model: model,
                                   served_model: model, position: 1)
  end

  # The probabilities of the include questions: { agent id => probability of yes }.
  def includes(probabilities)
    probabilities.to_h { |id, yes| ["include_agent_#{id}", { 'yes' => yes, 'no' => (1 - yes).round(4) }] }
  end

  def answer_chain(*results)
    allow(Llm::DecisionChain).to receive(:decide) do |**kwargs|
      calls << kwargs
      results.shift || raise('no more answers')
    end
  end

  it 'uses the answers of the decision model as the decision' do
    answer_chain(chain_answer('route_agent', yes: [84]))

    expect(router.decide).to have_attributes(key: 'route_agent_84', kind: 'agent', agent_ids: [84], decided_by: 'perplexity/pplx-decider-v1.2',
                                             confidence: 0.93, criteria_count: 5, candidate_count: 3, first_message: true, mode: 'turn',
                                             answers: 'route_mode=route_agent include_agent_84=yes include_agent_119=no include_agent_120=no')
  end

  it 'asks the routing chain the questions of the turn in one call, with the state of the turn' do
    answer_chain(chain_answer('route_agent', yes: [84]))

    router.decide

    question = calls.sole
    expect(question).to include(feature: :agent_routing, total_timeout: described_class::Settings::CHAIN_BUDGET_SECONDS, models: nil)
    expect(question[:question][:questions].keys).to eq(%w[route_mode workspace_topic include_agent_84 include_agent_119 include_agent_120])
    expect(question[:question][:questions]['route_mode'][:instructions]).to eq(described_class::INSTRUCTIONS)
    expect(question[:question][:state]).to include(current_agent_id: nil, latest_message: snapshot.latest_message,
                                                   agents: agents.map { |agent| { id: agent.id, label: agent.label, handles: agent.card } })
    expect(question[:observability]).to include(routing_request_id: 'r-1', operation: 'captain.agent_routing')
  end

  # The owner's decision of 26.10: the decision models' most probable answer decides; no threshold, no second opinion.
  describe 'the most probable answer decides, with no threshold and no escalation' do
    it 'uses an answer of any confidence as it is, with one call of the chain' do
      answer_chain(chain_answer('route_agent', yes: [119], confidence: 0.31))

      expect(router.decide).to have_attributes(key: 'route_agent_119', confidence: 0.31)
      expect(Llm::DecisionChain).to have_received(:decide).once
    end

    it 'takes the route_mode key with the highest probability' do
      mode = { 'route_mode' => { 'route_agent' => 0.42, 'council' => 0.46, 'human_handoff' => 0.12 } }
      answer_chain(chain_answer('route_agent', yes: [84], probabilities: mode.merge(includes(84 => 0.81, 119 => 0.62, 120 => 0.05))))

      expect(router.decide).to have_attributes(key: 'council_84_119', kind: 'council', agent_ids: [84, 119], confidence: 0.46)
    end

    it 'prioritizes an explicit request for available staff regardless of route_mode probability' do
      unsure = { 'route_mode' => { 'human_handoff' => 0.45, 'route_agent' => 0.55 } }.merge(includes(84 => 0.7))
      low = { 'route_mode' => { 'human_handoff' => 0.4, 'route_agent' => 0.35, 'council' => 0.25 } }
      answer_chain(chain_answer('human_handoff', probabilities: unsure), chain_answer('human_handoff', confidence: 0.4, probabilities: low))
      asking = Captain::Runtime::RoutingSnapshot.new(agents: agents, latest_message: 'Соедините с оператором', human_available: true)
      staff_router = described_class.new(asking, account: account)

      expect(staff_router.decide).to have_attributes(key: 'human_handoff', kind: 'human')
      expect(staff_router.decide).to have_attributes(key: 'human_handoff', kind: 'human', agent_ids: [], confidence: 0.4)
    end

    it 'lets a dedicated patient-care agent receive complaints while keeping human_handoff when no complaint agent exists' do
      care_agents = agents + [
        Captain::Runtime::RoutingSnapshot::Agent.new(id: 114, label: 'Служба заботы о пациентах', card: 'Жалобы, претензии и возвраты')
      ]
      care_choices = {
        'route_mode' => Llm::OpenRouterDecisionClient::Answer.new(
          choice: 'route_agent', confidence: 0.9945, probabilities: { 'route_agent' => 0.9945, 'human_handoff' => 0.0055 }
        ),
        'include_agent_84' => Llm::OpenRouterDecisionClient::Answer.new(choice: 'no', confidence: 0.99,
                                                                        probabilities: { 'yes' => 0.01, 'no' => 0.99 }),
        'include_agent_119' => Llm::OpenRouterDecisionClient::Answer.new(choice: 'no', confidence: 0.99,
                                                                         probabilities: { 'yes' => 0.01, 'no' => 0.99 }),
        'include_agent_120' => Llm::OpenRouterDecisionClient::Answer.new(choice: 'no', confidence: 0.99,
                                                                         probabilities: { 'yes' => 0.01, 'no' => 0.99 }),
        'include_agent_114' => Llm::OpenRouterDecisionClient::Answer.new(choice: 'yes', confidence: 0.9945,
                                                                         probabilities: { 'yes' => 0.9945, 'no' => 0.0055 })
      }
      care_result = Llm::DecisionChain::Result.new(
        choice: 'summary', confidence: 0.9945, probabilities: {}, answers: care_choices,
        model: 'perplexity/pplx-decider-v1.2', served_model: 'perplexity/pplx-decider-v1.2', position: 1
      )
      no_care_result = chain_answer('human_handoff', confidence: 0.91, probabilities: includes(84 => 0.25, 119 => 0.1, 120 => 0.05))
      answer_chain(care_result, no_care_result)

      with_care = Captain::Runtime::RoutingSnapshot.new(
        agents: care_agents, latest_message: 'Хочу оставить жалобу на врача и вернуть деньги за приём', human_available: true
      )
      without_care = Captain::Runtime::RoutingSnapshot.new(
        agents: agents, latest_message: 'Хочу оставить жалобу на врача и вернуть деньги за приём', human_available: true
      )

      expect(described_class.new(with_care, account: account).decide).to have_attributes(
        key: 'route_agent_114', kind: 'agent', agent_ids: [114], confidence: 0.9945
      )
      expect(described_class.new(without_care, account: account).decide).to have_attributes(
        key: 'human_handoff', kind: 'human', agent_ids: []
      )
    end

    it 'falls back to human_handoff when booking or negated-complaint RU/KK/EN agents score yes=0.5 or yes=0.99 across all modes' do
      negated_cards = [
        'Запись к врачу', 'Запись к врачу. Не работает с жалобами и возвратами', 'Жазылу. шағымдармен жұмыс істемейді',
        'Жалобами не занимается', 'Запись к врачу. Не занимается жалобами',
        'Only handles appointments, no complaints/refunds', 'Appointments. Does not handle complaints',
        'Appointments. Complaints are not handled here'
      ]
      probabilities = [0.5, 0.99]
      modes = %w[route_agent stay_current council no_reply_needed]
      negated_cards.each do |card|
        adversarial = [
          Captain::Runtime::RoutingSnapshot::Agent.new(id: 84, label: 'Booking', card: card),
          Captain::Runtime::RoutingSnapshot::Agent.new(id: 119, label: 'Reception', card: 'Запись к врачу')
        ]
        probabilities.each do |prob|
          modes.each do |mode|
            answer_chain(chain_answer(mode, yes: [84, 119], probabilities: includes(84 => prob, 119 => prob)))
            turn = Captain::Runtime::RoutingSnapshot.new(agents: adversarial, current_agent_id: 84,
                                                         latest_message: 'I need a refund for my visit', human_available: true)
            expect(described_class.new(turn, account: account).decide)
              .to have_attributes(key: 'human_handoff', kind: 'human', agent_ids: []), "#{card} | #{mode} | #{prob}"
          end
        end
      end
    end

    it 'excludes non-complaint agents from a mixed complaint council while allowing a council of two complaint specialists' do
      mixed_agents = [
        Captain::Runtime::RoutingSnapshot::Agent.new(id: 10, label: 'Booking', card: 'Запись к врачу'),
        Captain::Runtime::RoutingSnapshot::Agent.new(id: 20, label: 'Отдел жалоб', card: 'Отдел жалоб')
      ]
      two_specialists = mixed_agents + [
        Captain::Runtime::RoutingSnapshot::Agent.new(id: 30, label: 'Контроль качества', card: 'Контроль качества')
      ]
      build_council = lambda do |ids|
        answers = ids.to_h do |id|
          ["include_agent_#{id}", Llm::OpenRouterDecisionClient::Answer.new(choice: 'yes', confidence: 0.99, probabilities: { 'yes' => 0.99 })]
        end
        answers['route_mode'] = Llm::OpenRouterDecisionClient::Answer.new(choice: 'council', confidence: 0.99, probabilities: { 'council' => 0.99 })
        Llm::DecisionChain::Result.new(choice: 'summary', confidence: 0.99, probabilities: {}, answers: answers,
                                       model: 'perplexity/pplx-decider-v1.2', served_model: 'perplexity/pplx-decider-v1.2', position: 1)
      end
      answer_chain(build_council.call([10, 20]), build_council.call([10, 20, 30]))

      mixed_turn = Captain::Runtime::RoutingSnapshot.new(agents: mixed_agents, current_agent_id: 10,
                                                         latest_message: 'I need a refund for my visit', human_available: true)
      specialist_turn = Captain::Runtime::RoutingSnapshot.new(agents: two_specialists, current_agent_id: 10,
                                                              latest_message: 'I need a refund for my visit', human_available: true)

      expect(described_class.new(mixed_turn, account: account).decide).to have_attributes(key: 'route_agent_20', kind: 'agent', agent_ids: [20])
      expect(described_class.new(specialist_turn, account: account).decide)
        .to have_attributes(key: 'council_20_30', kind: 'council', agent_ids: [20, 30])
    end

    it 'forces human_handoff on combined complaint + stop/legal demands even when a complaint agent scores 0.99' do
      care_agents = agents + [
        Captain::Runtime::RoutingSnapshot::Agent.new(id: 205, label: 'Quality Control', card: 'Complaints, refunds and escalations')
      ]
      high_care = lambda do
        answers = [84, 119, 120].to_h do |id|
          ["include_agent_#{id}", Llm::OpenRouterDecisionClient::Answer.new(choice: 'no', confidence: 0.99, probabilities: { 'yes' => 0.01 })]
        end
        answers['route_mode'] = Llm::OpenRouterDecisionClient::Answer.new(choice: 'route_agent', confidence: 0.99,
                                                                          probabilities: { 'route_agent' => 0.99 })
        answers['include_agent_205'] = Llm::OpenRouterDecisionClient::Answer.new(choice: 'yes', confidence: 0.99,
                                                                                 probabilities: { 'yes' => 0.99 })
        Llm::DecisionChain::Result.new(choice: 'summary', confidence: 0.99, probabilities: {}, answers: answers,
                                       model: 'perplexity/pplx-decider-v1.2', served_model: 'perplexity/pplx-decider-v1.2', position: 1)
      end
      messages = ['I need a refund, stop messaging me', 'I need a refund, I will sue', 'Шағым, маған жазбаңыз', 'Қайтарым керек, сотқа беремін']
      answer_chain(*Array.new(messages.size) { high_care.call })

      messages.each do |text|
        turn = Captain::Runtime::RoutingSnapshot.new(agents: care_agents, latest_message: text, human_available: true)
        expect(described_class.new(turn, account: account).decide).to have_attributes(key: 'human_handoff', kind: 'human', agent_ids: []), text
      end
    end

    # Suggestion eval 26.10 (c78-1250261): the first message of a dialog, a question about free times for a child, got human_handoff
    # (0.71) from the decision model, and the dialog never reached an agent.
    it 'routes a human_handoff of the model for a question about free times to the most probable agent, which can still hand over' do
      mode = { 'route_mode' => { 'human_handoff' => 0.71, 'route_agent' => 0.25, 'council' => 0.04 } }
      answer_chain(chain_answer('human_handoff', probabilities: mode.merge(includes(84 => 0.64, 119 => 0.2, 120 => 0.1))))
      question = Captain::Runtime::RoutingSnapshot.new(
        agents: agents, latest_message: 'Есть окно сегодня или завтра для ребёнка к ЛОРу?', human_available: true
      )

      decision = described_class.new(question, account: account).decide

      expect(decision).to have_attributes(key: 'route_agent_84', kind: 'agent', agent_ids: [84], confidence: 0.71, first_message: true)
    end

    # Suggestion eval 27.10 (c78-1250261): the same message went to staff again, because a human_handoff is asked with every include
    # answer no and all three include probabilities were below 0.5. A plain question about a booking never goes to staff.
    it 'routes a human_handoff of the model for a plain question to the most probable agent, also when every include probability is low' do
      mode = { 'route_mode' => { 'human_handoff' => 0.64, 'route_agent' => 0.3, 'council' => 0.06 } }
      answer_chain(chain_answer('human_handoff', probabilities: mode.merge(includes(84 => 0.31, 119 => 0.12, 120 => 0.05))))
      question = Captain::Runtime::RoutingSnapshot.new(
        agents: agents, latest_message: 'Есть ли сегодня или завтра приём ЛОРа для ребёнка?', human_available: true
      )

      decision = described_class.new(question, account: account).decide

      expect(decision).to have_attributes(key: 'route_agent_84', kind: 'agent', agent_ids: [84], confidence: 0.64, first_message: true)
    end

    it 'routes to the agent with the highest include probability, even when every include answer is no' do
      answer_chain(chain_answer('route_agent', probabilities: includes(84 => 0.32, 119 => 0.41, 120 => 0.08)))

      expect(router.decide).to have_attributes(key: 'route_agent_119', agent_ids: [119])
    end

    it 'holds a council of the agents whose include probability is 0.5 or more, else routes to the most probable one' do
      answer_chain(chain_answer('council', yes: [84, 119, 120], probabilities: includes(84 => 0.9, 119 => 0.5, 120 => 0.49)),
                   chain_answer('council', yes: [120], probabilities: includes(84 => 0.2, 119 => 0.45, 120 => 0.7)))

      expect(router.decide).to have_attributes(key: 'council_84_119', kind: 'council', agent_ids: [84, 119])
      expect(router.decide).to have_attributes(key: 'route_agent_120', kind: 'agent', agent_ids: [120])
    end

    it 'reads no threshold or escalation setting of the platform' do
      create(:installation_config, name: 'CAPTAIN_AGENT_ROUTING_MIN_CONFIDENCE', value: '0.99')
      create(:installation_config, name: 'CAPTAIN_AGENT_ROUTING_ESCALATION_MODEL', value: 'openai/gpt-6-luna')
      answer_chain(chain_answer('route_agent', yes: [84], confidence: 0.6))

      expect(router.decide).to have_attributes(key: 'route_agent_84', decided_by: 'perplexity/pplx-decider-v1.2')
    end
  end

  context 'with a current agent' do
    let(:current) { 119 }

    it 'never routes to the current agent: route_agent takes the most probable other agent' do
      answer_chain(chain_answer('route_agent', yes: [119], probabilities: includes(84 => 0.3, 119 => 0.95, 120 => 0.35)))

      expect(router.decide).to have_attributes(key: 'route_agent_120', agent_ids: [120])
    end

    it 'keeps the current agent on stay_current whatever the include answers say' do
      answer_chain(chain_answer('stay_current', yes: [84], probabilities: includes(84 => 0.8, 119 => 0.1)))

      expect(router.decide).to have_attributes(key: 'stay_current', kind: 'stay', agent_ids: [119])
    end

    it 'takes a council of one agent that is the current one for a stay' do
      answer_chain(chain_answer('council', yes: [119], probabilities: includes(84 => 0.2, 119 => 0.9, 120 => 0.1)))

      expect(router.decide).to have_attributes(key: 'stay_current', kind: 'stay', agent_ids: [119])
    end

    context 'when the previous turn routed from 84 to it' do
      let(:trail) { [{ 'kind' => 'agent', 'from' => 84, 'to' => [119] }] }

      it 'uses a route straight back to 84 as it is (no bounce guard)' do
        answer_chain(chain_answer('route_agent', yes: [84], confidence: 0.99))

        expect(router.decide).to have_attributes(key: 'route_agent_84', agent_ids: [84])
      end
    end
  end

  it 'raises UnavailableError with the models it tried when every decision model fails' do
    allow(Llm::DecisionChain).to receive(:decide).and_raise(
      Llm::DecisionChain::ExhaustedError.new(feature: :agent_routing, attempts: [{ model: 'perplexity/pplx-decider-v1.2', error_class: 'Timeout' },
                                                                                 { model: 'inception/mercury-decide', error_class: 'Error' }])
    )

    expect { router.decide }.to raise_error(described_class::UnavailableError) do |error|
      expect(error.reason).to eq('decision_chain_unavailable')
      expect(error.models_tried).to eq(%w[perplexity/pplx-decider-v1.2 inception/mercury-decide])
    end
  end

  it 'uses the answer of the next model of the chain when the head failed (the chain falls back inside Llm::DecisionChain)' do
    answer_chain(chain_answer('route_agent', yes: [120], model: 'inception/mercury-decide').tap { |result| result.position = 2 })

    expect(router.decide).to have_attributes(key: 'route_agent_120', decided_by: 'inception/mercury-decide', chain_position: 2)
  end

  describe 'a message that needs no answer' do
    let(:snapshot) do
      Captain::Runtime::RoutingSnapshot.new(agents: agents, latest_message: 'хорошо спасибо', current_agent_id: current, human_available: true,
                                            recent_messages: [{ role: 'clinic', text: 'УЗИ — 8 000 ₸, приём — 10 000 ₸.' }])
    end

    it 'keeps a safe closing courtesy ownerless when no_reply_needed wins, without choosing an agent or council' do
      answer_chain(chain_answer('no_reply_needed', confidence: 0.6))

      expect(router.decide).to have_attributes(key: 'no_reply_needed', kind: 'no_reply', agent_ids: [], agent_id: nil,
                                               confidence: 0.6)
      expect(calls.sole[:question][:questions]['route_mode'][:criteria]).to have_key('no_reply_needed')
    end

    # Review of df3aaff78: «Спасибо! А УЗИ почек сколько стоит?» answered no_reply_needed with include yes left no draft.
    it 'routes a no_reply_needed whose include answer is yes for an agent to that agent, never silencing the turn' do
      answer_chain(chain_answer('no_reply_needed', yes: [84, 119], probabilities: includes(84 => 0.7, 119 => 0.9)))

      expect(router.decide).to have_attributes(key: 'route_agent_119', kind: 'agent', agent_ids: [119])
    end

    context 'with a current agent' do
      let(:current) { 119 }

      it 'names the current agent, which a live turn lets write a courtesy reply' do
        answer_chain(chain_answer('no_reply_needed', yes: [119]))

        expect(router.decide).to have_attributes(kind: 'no_reply', agent_ids: [119], agent_id: 119, no_reply?: true)
      end

      it 'keeps an ok that answers an offered time with the current agent' do
        offered = Captain::Runtime::RoutingSnapshot.new(
          agents: agents, latest_message: 'Ок', current_agent_id: 119, human_available: true,
          recent_messages: [{ role: 'clinic', agent_id: 119, text: 'Свободно завтра в 16:30. Записать вас на 16:30?' }]
        )
        answer_chain(chain_answer('no_reply_needed'))

        expect(described_class.new(offered, account: account).decide).to have_attributes(key: 'stay_current', agent_ids: [119])
      end
    end
  end

  it 'asks the models the evaluation harness names instead of the platform chain' do
    answer_chain(chain_answer('council', yes: [119]))

    decision = described_class.new(snapshot, account: account, chain_models: ['typesafe/jev-1.14']).decide

    expect(decision).to have_attributes(key: 'route_agent_119', kind: 'agent')
    expect(calls.sole[:models]).to eq(['typesafe/jev-1.14'])
  end

  describe 'a reply suggestion' do
    let(:sticky) { 119 }
    let(:message) { 'Да, на 16:30' }
    let(:history) { [{ role: 'clinic', text: 'Свободно 16:30 и 17:00. Какое время удобно?' }] }
    let(:snapshot) do
      Captain::Runtime::RoutingSnapshot.new(agents: agents, latest_message: message, current_agent_id: sticky, human_available: true,
                                            recent_messages: history, suggestion: true)
    end

    it 'keeps a short reply with the sticky agent, also at a low confidence and when it names no agent' do
      answer_chain(chain_answer('stay_current', yes: [119]), chain_answer('stay_current', confidence: 0.4))

      expect(router.decide).to have_attributes(key: 'stay_current', agent_ids: [119])
      expect(router.decide).to have_attributes(key: 'stay_current', agent_ids: [119], confidence: 0.4)
    end

    context 'without a sticky agent' do
      let(:sticky) { nil }

      it 'gives route_agent naming no agent to the most probable agent' do
        answer_chain(chain_answer('route_agent', probabilities: includes(84 => 0.2, 119 => 0.45, 120 => 0.1)))

        expect(router.decide).to have_attributes(key: 'route_agent_119', agent_ids: [119])
      end
    end
  end

  # Router benchmark 26.10 (AS06, IS06, SS05): v2 cards have no catch-all agent of general questions, so the old rule (a plain thanks
  # goes to that agent) sent a plain thanks to a council.
  it 'tells the decision models that a message that needs no answer is no_reply_needed, never a council' do
    instructions = described_class::INSTRUCTIONS.squish

    expect(instructions).to include('3. A message that needs no answer is no_reply_needed, whoever the current agent is',
                                    'no_reply_needed is never a council and never a route to an agent.',
                                    'stay_current and no_reply_needed - yes for the current agent at most;',
                                    'human_handoff - every include_agent answer is no.')
    expect(instructions).not_to include('route_agent to the agent whose description lists general clinic questions, as in rule 6')
    expect(described_class::Questions::INCLUDE_INSTRUCTIONS).to include(
      'a message that needs no answer (a plain thanks, ok or emoji that asks for nothing and accepts nothing that waits) is no for ' \
      'every agent.'
    )
  end

  # Suggestion eval 27.10 (c76-1205215, c78-1186457): «Ок Рахмет / Принял / Буду» after an agreed time was answered with a new booking.
  it 'tells the decision models that a confirmation of an agreed visit is no_reply_needed, with no exception for a clinic voice note' do
    instructions = described_class::INSTRUCTIONS.squish

    expect(instructions).to include(
      'So does a confirmation that the patient will come or that a time suits ("спасибо, буду", "хорошо, придём", "рахмет, келемін") ' \
      'sent after the clinic stated that a visit or a time is agreed, booked, confirmed or reminded; the platform takes it only when the ' \
      'patient has an upcoming visit. A greeting',
      'a short reply to it - "ок", "хорошо", "да", "давайте", "жарайды", "иә", a thumbs-up - accepts the offer'
    )
    expect(instructions).not_to match(/voice note/i)
  end

  # Router benchmark A23: «Перестаньте мне писать» was no_reply_needed; a demand to stop writing is a refusal to go on with the assistant.
  it 'tells the decision models that a demand to stop writing is human_handoff, never no_reply_needed' do
    expect(described_class::INSTRUCTIONS.squish).to include(
      'refuses to continue with the assistant (for example asks it to stop writing): that is human_handoff, never no_reply_needed.'
    )
  end

  # Review of df3aaff78: an ok to an offered time is an acceptance, and a greeting opens the dialog; neither needs no answer.
  it 'tells the decision models that an ok to an offered time or booking accepts it and that a greeting is answered' do
    instructions = described_class::INSTRUCTIONS.squish

    expect(instructions).to include('"Записать вас на завтра в 14:00?"', '"жарайды"', 'a thumbs-up - accepts the offer',
                                    'never no_reply_needed', 'A greeting ("Здравствуйте", "Сәлеметсіз бе") opens or resumes the dialog')
    expect(instructions).not_to include('greets')
  end

  describe 'workspace scope verdicts on human_handoff' do
    let(:snapshot) do
      Captain::Runtime::RoutingSnapshot.new(agents: agents, latest_message: 'Оператор, помогите выбрать видеокарту', human_available: true)
    end
    let(:topic_verdict) { 'no' }
    let(:included) { [] }
    let(:result) do
      response = chain_answer('human_handoff', yes: included)
      response.answers['workspace_topic'] = Llm::OpenRouterDecisionClient::Answer.new(choice: topic_verdict) if topic_verdict
      response
    end

    before { answer_chain(result) }

    context 'when no workspace agent matches (pure off-topic)' do
      let(:included) { [] }

      it 'blocks human in singles questions and returns nobody' do
        questions = described_class::Questions.build(snapshot, instructions: described_class::INSTRUCTIONS, mode: :singles)

        expect(questions.resolve(result.answers)).to have_attributes(
          kind: 'none', key: 'nobody', in_scope: false, clinical_topic: false
        )
      end

      it 'blocks human when redeciding an off-topic council part' do
        expect(router.redecide(fragment: snapshot.latest_message, without: [119])).to have_attributes(
          kind: 'none', key: 'nobody', in_scope: false, clinical_topic: false, mode: 'part'
        )
      end

      it 'keeps routing a full off-topic turn to the most likely agent with in_scope false' do
        expect(router.decide).to have_attributes(kind: 'agent', key: 'route_agent_84', in_scope: false, clinical_topic: false)
      end
    end

    context 'when a workspace agent matches include >= 0.5' do
      let(:included) { [84] }

      it 'treats the turn as in_scope instead of forcing off-topic' do
        expect(router.decide).to have_attributes(kind: 'human', key: 'human_handoff', in_scope: true, clinical_topic: true)
      end
    end

    ['yes', nil].each do |verdict|
      context "with #{verdict || 'omitted legacy'} workspace scope verdict" do
        let(:topic_verdict) { verdict }

        it 'preserves human when redeciding' do
          expected = verdict == 'yes' ? true : nil
          expect(router.redecide(fragment: 'Оператор, помогите перенести приём', without: [119])).to have_attributes(
            kind: 'human', key: 'human_handoff', in_scope: expected, clinical_topic: expected
          )
        end
      end
    end

    context 'without agents' do
      let(:agents) { [] }

      topic_verdicts = ['yes', nil]
      [:full, :singles].each do |mode|
        it "returns nobody for a negative scope verdict in #{mode} mode" do
          questions = described_class::Questions.build(snapshot, instructions: described_class::INSTRUCTIONS, mode: mode)

          expect(questions.resolve(result.answers)).to have_attributes(
            kind: 'none', key: 'nobody', agent_ids: [], in_scope: false, clinical_topic: false
          )
        end

        topic_verdicts.each do |verdict|
          it "preserves human for a #{verdict || 'legacy'} scope verdict in #{mode} mode" do
            answers = result.answers.except('workspace_topic')
            answers['workspace_topic'] = Llm::OpenRouterDecisionClient::Answer.new(choice: verdict) if verdict
            questions = described_class::Questions.build(snapshot, instructions: described_class::INSTRUCTIONS, mode: mode)

            expect(questions.resolve(answers)).to have_attributes(kind: 'human', key: 'human_handoff')
          end
        end
      end
    end
  end

  describe '#redecide for a council part that was not its owner\'s' do
    it 'decides among the other agents, staff or nobody, never a council' do
      allow(Llm::DecisionChain).to receive(:decide) do |**kwargs|
        calls << kwargs
        answers = { 'route_mode' => 'route_agent', 'include_agent_84' => 'no', 'include_agent_120' => 'yes' }.transform_values do |choice|
          Llm::OpenRouterDecisionClient::Answer.new(choice: choice, confidence: 0.9)
        end
        Llm::DecisionChain::Result.new(answers: answers, model: 'perplexity/pplx-decider-v1.2', position: 1)
      end

      decision = router.redecide(fragment: 'сколько стоит септопластика', without: [119])

      expect(decision).to have_attributes(key: 'route_agent_120', agent_ids: [120], mode: 'part')
      questions = calls.sole[:question][:questions]
      expect(questions.keys).to eq(%w[route_mode workspace_topic include_agent_84 include_agent_120])
      expect(questions['route_mode'][:criteria].keys).to eq(%w[route_agent human_handoff nobody])
      expect(calls.sole[:question][:state][:latest_message]).to eq('сколько стоит септопластика')
    end

    it 'has nobody to choose when no agent is left' do
      expect(Llm::DecisionChain).not_to receive(:decide)

      expect(router.redecide(fragment: 'x', without: [84, 119, 120])).to be_nil
    end
  end

  it 'never writes patient text into its event payload' do
    answer_chain(chain_answer('route_agent', yes: [84]))

    payload = router.decide.to_event_payload
    expect(payload.to_json).not_to include('ЛОР дәрігеріне')
    expect(payload).to include(decision_key: 'route_agent_84', kind: 'agent', target_ids: [84], decided_by: 'perplexity/pplx-decider-v1.2',
                               first_answers: start_with('route_mode=route_agent'))
    expect(payload.keys).not_to include(:escalated, :escalation_trigger, :escalation_fallback, :default_to, :guard)
  end
end
