require 'rails_helper'

RSpec.describe Captain::ShadowTraining::RunJob do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 100 }) }
  let(:user) { create(:user, account: account) }
  let(:contact) { create(:contact, account: account, name: 'Айгерим', last_name: 'Ахметова', phone_number: '+77015556677') }
  let(:inbox) { create(:inbox, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }
  let!(:assistant) { create(:captain_assistant, account: account, description: 'Отвечай по проверенным данным. CANONICAL_RULE') }
  let!(:service) { create(:scheduling_service, account: account, name: 'Консультация', base_price: 15_000) }
  let(:moment) { Time.current.change(usec: 0) }
  let!(:inbound) do
    create(:message, conversation: conversation, sender: contact, content: 'Сколько стоит консультация?', created_at: moment)
  end
  let(:reply) do
    create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                     content: 'Консультация стоит 15000. HUMAN_TARGET_ONLY', created_at: moment + 1.second)
  end
  # Persisted legacy runs still use the local pipeline; newly captured pairs have a native semantic source.
  let(:capture) { Captain::ShadowTraining::CaptureService.call(reply).tap { |run| run&.update!(comparison: {}) } }
  let(:verdict) do
    {
      'verdict' => 'discrepancy', 'explanation' => 'Различается цена, источник — каталог.',
      'discrepancies' => [{ 'description' => 'AI указал 20000 вместо 15000.', 'source_refs' => ["service:#{service.id}"] }],
      'faq_candidates' => [{ 'question' => 'Сколько стоит консультация?', 'answer' => 'Консультация стоит 15000.',
                             'source_refs' => ["service:#{service.id}"] }]
    }
  end

  around do |example|
    with_modified_env(CAPTAIN_SHADOW_JUDGE_ORIGIN: 'http://127.0.0.1:18080', CAPTAIN_SHADOW_JUDGE_REGION: nil) { example.run }
  end

  before do
    stub_request(:get, 'http://127.0.0.1:18080/health').to_return(status: 200, body: '{"status":"ok"}')
    allow(Llm::SafetyPolicy).to receive(:check!)
    allow(Llm::Runtime).to receive(:chat).and_return(Struct.new(:content).new({ 'response' => 'Консультация стоит 20000.' }))
  end

  def stub_judge(value = verdict)
    stub_request(:post, 'http://127.0.0.1:18080/completion')
      .to_return(status: 200, body: JSON.generate(content: JSON.generate(value)))
  end

  def sdk_context(max_retries:)
    RubyLLM.context do |config|
      config.openrouter_api_key = 'synthetic-key'
      config.openrouter_api_base = 'https://openrouter.example/api/v1'
      config.max_retries = max_retries
      config.retry_interval = 0
      config.retry_interval_randomness = 0
    end
  end

  def enable_explicit_consent
    Captain::AccountSettings.new(account).update!('safety' => { 'require_explicit_ai_consent' => true })
    contact.update!(custom_attributes: { 'ai_consent_status' => 'granted' })
  end

  def revoke_consent
    Contact.find(contact.id).update!(custom_attributes: { 'ai_consent_status' => 'declined' })
  end

  # Full integration invariant: source, generation, comparison and output isolation are verified together.
  # rubocop:disable RSpec/MultipleExpectations
  it 'runs the synthetic pair through the gateway and native local judge into two pending candidates without live effects' do
    run = capture
    judge = stub_judge
    messages_before = conversation.messages.count
    expect(Captain::AssistantResponse).not_to receive(:create!)
    expect(Captain::ReplySuggestion::RequestStore).not_to receive(:create!)
    expect(Captain::ReplySuggestion::ActionApprovalService).not_to receive(:new)
    request_options = hash_including(feature: :assistant, assistant: assistant, account: account,
                                     tools: [], server_tools: [], tool_choice: 'none')
    expect(Llm::Runtime).to receive(:chat).once.with(request_options) do |**request|
      expect(request.fetch(:messages).to_json).to include('CANONICAL_RULE', '15000')
      expect(request.fetch(:messages).to_json).not_to include('HUMAN_TARGET_ONLY')
      Struct.new(:content).new({ 'response' => 'Консультация стоит 20000.' })
    end

    described_class.perform_now(run.id)
    described_class.perform_now(run.id)

    expect(run.reload.status).to eq('completed')
    expect(run.candidates.pluck(:kind, :status)).to contain_exactly(%w[faq pending], %w[regression pending])
    expect(run.candidates.all? { |candidate| candidate.proposal['operator_is_ground_truth'] == false }).to be true
    expect(run.snapshot['limitations']).to include('after_reply_facts', 'no_live_actions', 'time_variance')
    expect(conversation.messages.count).to eq(messages_before)
    expect(judge).to have_been_requested.once
  end

  # rubocop:enable RSpec/MultipleExpectations

  it 'captures a human message from the Captain listener without launching generation inline' do
    expect(Llm::Runtime).not_to receive(:chat)
    allow(Captain::ReplySuggestion::StickyAgent::ManualReply).to receive(:mark!)
    allow(Captain::ReplySuggestion::DismissalTracker).to receive(:message_created)
    event = Events::Base.new(:message_created, Time.current, message: reply)
    expect { CaptainListener.instance.message_created(event) }.to change(Captain::ShadowTraining::Run, :count).by(1)
  end

  it 'does not let a prior automated user message consume the human pair' do
    create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                     content_attributes: { automation_rule_id: 123 }, created_at: moment + 0.5.seconds)
    expect(capture.human_message_id).to eq(reply.id)
  end

  it 'does not generate or queue anything for an incoming event or a disabled account' do
    expect(described_class).not_to receive(:perform_later)
    expect(Captain::ShadowTraining::CaptureService.call(inbound)).to be_nil
    account.update!(shadow_training_settings: { mode: 'off' })
    expect(capture).to be_nil
    expect(Llm::Runtime).not_to have_received(:chat)
  end

  it 'captures only the first human reply even when listener events arrive in reverse order' do
    first = reply
    second = create(:message, conversation: conversation, sender: user, message_type: :outgoing, created_at: moment + 2.seconds)
    expect(Captain::ShadowTraining::CaptureService.call(second)).to be_nil
    expect(capture.id).to eq(Captain::ShadowTraining::CaptureService.call(first).id)
    expect(Captain::ShadowTraining::Run.count).to eq(1)
  end

  it 'includes all consecutive unanswered inputs and excludes target and later messages from the frozen history' do
    previous = create(:message, conversation: conversation, sender: contact, content: 'Ещё вопрос о подготовке', created_at: moment - 1.second)
    create(:message, conversation: conversation, sender: user, message_type: :outgoing, private: true,
                     content: 'PRIVATE_NOTE_ONLY', created_at: moment - 2.seconds)
    reply
    create(:message, conversation: conversation, sender: contact, content: 'LATER_INPUT_ONLY', created_at: moment + 2.seconds)
    run = capture

    expect(run.snapshot['history'].pluck('message_id')).to eq([previous.id, inbound.id])
    expect(run.snapshot.to_json).not_to include('HUMAN_TARGET_ONLY', 'LATER_INPUT_ONLY', 'PRIVATE_NOTE_ONLY')
    reply.update!(content: 'EDITED_TARGET')
    expect(run.reload.human_reply).to include('HUMAN_TARGET_ONLY')
  end

  it 'never sends another account catalog or target reply to generation' do
    create(:scheduling_service, name: 'OTHER_ACCOUNT_SECRET_CATALOG')
    run = capture
    expect(run.snapshot.to_json).not_to include('OTHER_ACCOUNT_SECRET_CATALOG', 'HUMAN_TARGET_ONLY')
    foreign_user = create(:user)
    reply.update!(sender: foreign_user)
    expect(Captain::ShadowTraining::CaptureService.call(reply)).to be_nil
  end

  it 'rejects private, failed, automated and imported user messages' do
    [
      { private: true }, { status: :failed }, { content_attributes: { automation_rule_id: 123 } },
      { content_attributes: { imported_history: true } }, { content_attributes: { touch_id: 123 } }
    ].each do |attributes|
      reply.update!(**attributes)
      expect(Captain::ShadowTraining::CaptureService.call(reply)).to be_nil
      reply.update!(private: false, status: :sent, content_attributes: {})
    end
  end

  it 'uses the existing consent gate without prompting or sending a patient message' do
    reply
    Captain::AccountSettings.new(account).update!('safety' => { 'require_explicit_ai_consent' => true })
    expect(Compliance::ExplicitAiConsentGate).not_to receive(:evaluate_incoming!)
    expect { capture }.not_to change(Captain::ShadowTraining::Run, :count)
    expect(Llm::Runtime).not_to have_received(:chat)
  end

  it 'rechecks consent after enqueue and before any generation' do
    run = capture
    Captain::AccountSettings.new(account).update!('safety' => { 'require_explicit_ai_consent' => true })
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('skipped')
    expect(Llm::Runtime).not_to have_received(:chat)
  end

  it 'does not pay for generation when no local judge endpoint is configured' do
    run = capture
    with_modified_env(CAPTAIN_SHADOW_JUDGE_ORIGIN: nil) { described_class.perform_now(run.id) }
    expect(run.reload.status).to eq('awaiting_comparison')
    expect(run.shadow_reply).to be_nil
    expect(Llm::Runtime).not_to have_received(:chat)
  end

  it 'does not pay for generation or routing when the configured local judge is down' do
    run = capture
    stub_request(:get, 'http://127.0.0.1:18080/health').to_return(status: 503, body: '{"status":"loading model"}')
    described_class.perform_now(run.id)
    expect(run.reload.error_code).to eq('local_judge_not_ready')
    expect(run.status).to eq('awaiting_comparison')
    expect(Llm::Runtime).not_to have_received(:chat)
  end

  it 'preflights immutable oversized input before paid routing or generation and does not retry it automatically' do
    create(:captain_assistant, account: account, routing_description: 'Другие услуги')
    assistant.update!(routing_description: 'Консультации')
    reply.update!(content: 'x' * 96_000)
    run = capture
    expect(Captain::Runtime::DecisionRouter).not_to receive(:new)
    described_class.perform_now(run.id)
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('pending_input')
    expect(run.error_code).to eq('comparison_input_too_large')
    expect(Llm::Runtime).not_to have_received(:chat)
  end

  it 'holds more than twenty unanswered messages rather than learning from an incomplete question' do
    20.times do |index|
      create(:message, conversation: conversation, sender: contact, content: "Вопрос #{index}", created_at: moment - (index + 1).seconds)
    end
    run = capture
    expect(run.snapshot['history_metadata']).to include('trailing_unanswered_count' => 21, 'unanswered_overflow' => true)
    expect(Captain::Runtime::DecisionRouter).not_to receive(:new)
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('pending_input')
    expect(Llm::Runtime).not_to have_received(:chat)
  end

  it 'holds an oversized complete history even though every individual message fits native limits' do
    19.times do |index|
      create(:message, conversation: conversation, sender: contact, content: 'x' * 4000, created_at: moment - (index + 1).seconds)
    end
    run = capture
    expect(run.snapshot['history_metadata']['unanswered_overflow']).to be false
    expect(Captain::Runtime::DecisionRouter).not_to receive(:new)
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('pending_input')
    expect(Llm::Runtime).not_to have_received(:chat)
  end

  it 'rechecks actual persisted enrollment after health before paid routing or generation' do
    create(:captain_assistant, account: account, routing_description: 'Другие услуги')
    assistant.update!(routing_description: 'Консультации')
    run = capture
    stub_request(:get, 'http://127.0.0.1:18080/health').to_return do
      Account.find(account.id).update!(shadow_training_settings: { mode: 'off' })
      { status: 200, body: '{"status":"ok"}' }
    end
    expect(Captain::Runtime::DecisionRouter).not_to receive(:new)
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('skipped')
    expect(Llm::Runtime).not_to have_received(:chat)
  end

  it 'stops before comparison when real consent is revoked in another instance during generation' do
    Captain::AccountSettings.new(account).update!('safety' => { 'require_explicit_ai_consent' => true })
    contact.update!(custom_attributes: { 'ai_consent_status' => 'granted' })
    run = capture
    allow(Llm::Runtime).to receive(:chat) do
      Contact.find(contact.id).update!(custom_attributes: { 'ai_consent_status' => 'declined' })
      Struct.new(:content).new({ 'response' => 'Цена 20000' })
    end
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('skipped')
    expect(run.shadow_reply).to be_nil
    expect(a_request(:post, 'http://127.0.0.1:18080/completion')).not_to have_been_made
  end

  it 'aborts the real native Decisions fallback before a second HTTP after persisted consent revocation' do
    enable_explicit_consent
    create(:captain_assistant, account: account, routing_description: 'Другие услуги')
    assistant.update!(routing_description: 'Консультации')
    run = capture
    allow(Llm::Config).to receive(:api_key).and_call_original
    allow(Llm::Config).to receive(:api_key).with('openrouter', account: account).and_return('synthetic-key')
    allow(Llm::Config).to receive(:api_base).and_call_original
    allow(Llm::Config).to receive(:api_base).with('openrouter', account: account).and_return('https://openrouter.example/api/v1')
    allow(Llm::DecisionChain).to receive(:models).with(:agent_routing).and_return(%w[inception/mercury-decide microsoft/microsoft-decision-1])
    allow(Llm::TaskModelTier).to receive(:fast_zdr_decision_models).and_return(%w[inception/mercury-decide microsoft/microsoft-decision-1])
    endpoint = 'https://openrouter.example/api/alpha/decisions'
    first = stub_request(:post, endpoint).with { |request| JSON.parse(request.body)['model'] == 'inception/mercury-decide' }
                                         .to_return do
      revoke_consent
      { status: 503, body: '{"error":{"message":"synthetic unavailable"}}' }
    end
    second = stub_request(:post, endpoint).with { |request| JSON.parse(request.body)['model'] == 'microsoft/microsoft-decision-1' }
                                          .to_return(status: 200, body: '{}')

    expect { described_class.perform_now(run.id) }.not_to raise_error
    expect(run.reload.status).to eq('skipped')
    expect(first).to have_been_requested.once
    expect(second).not_to have_been_requested
  end

  it 'aborts the SDK inner Faraday retry before its second HTTP and contains the signal inside the job' do
    enable_explicit_consent
    run = capture
    context = sdk_context(max_retries: 2)
    connection = RubyLLM::Connection.new(RubyLLM::Providers::OpenRouter.new(context.config), context.config)
    wire = stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do
      revoke_consent
      { status: 503, body: '{"error":{"message":"synthetic unavailable"}}', headers: { 'Content-Type' => 'application/json' } }
    end.then.to_return(status: 200, body: '{}', headers: { 'Content-Type' => 'application/json' })
    allow(Llm::Runtime).to receive(:chat) do |**request|
      connection.post('chat/completions', { model: 'synthetic', messages: request.fetch(:messages) })
      Struct.new(:content).new({ 'response' => 'Цена 20000' })
    end

    expect { described_class.perform_now(run.id) }.not_to raise_error
    expect(run.reload.status).to eq('skipped')
    expect(wire).to have_been_requested.once
    expect(run.shadow_reply).to be_nil
  end

  it 'aborts schema repair before its second actual HTTP after the first invalid response revokes consent' do
    enable_explicit_consent
    run = capture
    context = sdk_context(max_retries: 0)
    chat = context.chat(model: 'openai/gpt-5.4-mini', provider: :openrouter, assume_model_exists: true)
    chat.instance_variable_set(Llm::StructuredOutputPolicy::CHAT_SCHEMA_IVAR, Captain::ResponseSchema)
    connection = RubyLLM::Connection.new(RubyLLM::Providers::OpenRouter.new(context.config), context.config)
    wire = stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do
      revoke_consent
      { status: 200, body: '{}', headers: { 'Content-Type' => 'application/json' } }
    end
    allow(Llm::Runtime).to receive(:chat) do |**request|
      Llm::StructuredOutputPolicy.execute(chat: chat) do
        connection.post('chat/completions', { model: 'synthetic', messages: request.fetch(:messages) })
        Struct.new(:content).new('not JSON')
      end
    end

    expect { described_class.perform_now(run.id) }.not_to raise_error
    expect(run.reload.status).to eq('skipped')
    expect(wire).to have_been_requested.once
    expect(run.shadow_reply).to be_nil
  end

  it 'aborts the actual ChatRequestRunner retry before its second HTTP with SDK retries disabled' do
    enable_explicit_consent
    run = capture
    context = sdk_context(max_retries: 0)
    chat = context.chat(model: 'openai/gpt-5.4-mini', provider: :openrouter, assume_model_exists: true)
    wire = stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do
      revoke_consent
      { status: 503, body: '{"error":{"message":"synthetic provider error: 503 upstream unavailable"}}',
        headers: { 'Content-Type' => 'application/json' } }
    end.then.to_return(status: 200, body: '{}', headers: { 'Content-Type' => 'application/json' })
    failure = nil
    allow(Llm::Runtime).to receive(:chat) do |**request|
      Llm::ChatRequestRunner.new(messages: request.fetch(:messages), chat: chat, account: account,
                                 model: 'openai/gpt-5.4-mini', feature: :assistant).call
    rescue StandardError => e
      failure = e
      raise
    end

    expect { described_class.perform_now(run.id) }.not_to raise_error
    expect(wire).to have_been_requested.once
    expect(run.reload.status).to eq('skipped'), "#{failure&.class}: #{failure&.backtrace&.first(3)}"
    expect(run.shadow_reply).to be_nil
  end

  it 'does not recreate erased sources or send to the judge when erasure races generation' do
    run = capture
    allow(Llm::Runtime).to receive(:chat) do
      Message.where(id: inbound.id).delete_all
      Struct.new(:content).new({ 'response' => 'Цена 20000' })
    end
    described_class.perform_now(run.id)
    expect(Captain::ShadowTraining::Run.exists?(run.id)).to be false
    expect(a_request(:post, 'http://127.0.0.1:18080/completion')).not_to have_been_made
  end

  it 'retains the generated reply during judge failure and retries only the local comparison' do
    run = capture
    stub_request(:post, 'http://127.0.0.1:18080/completion').to_timeout
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('awaiting_comparison')
    expect(run.candidates.count).to eq(0)
    stub_judge
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('completed')
    expect(Llm::Runtime).to have_received(:chat).once
  end

  it 'does not compare concurrently or repeat an uncertain generation after worker death' do
    run = capture
    run.update!(status: 'generating', phase_started_at: Time.current)
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('generating')
    expect(Llm::Runtime).not_to have_received(:chat)
  end

  it 'marks a stale unknown generation for human review without a second paid generation' do
    run = capture
    run.update!(status: 'generating', execution_token: 'old-worker', phase_started_at: 16.minutes.ago)
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('interrupted_pending_review')
    expect(Llm::Runtime).not_to have_received(:chat)
  end

  it 'recovers a stale comparison using its persisted shadow and never regenerates' do
    run = capture
    run.update!(status: 'comparing', shadow_reply: 'Цена 20000', execution_token: 'old-worker', phase_started_at: 16.minutes.ago)
    stub_judge
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('completed')
    expect(Llm::Runtime).not_to have_received(:chat)
  end

  it 'ignores a late result from a worker whose generation lease was revoked' do
    run = capture
    allow(Llm::Runtime).to receive(:chat) do
      run.reload.update!(status: 'generating', phase_started_at: 16.minutes.ago)
      described_class.perform_now(run.id)
      Struct.new(:content).new({ 'response' => 'LATE_RESULT' })
    end
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('interrupted_pending_review')
    expect(run.shadow_reply).to be_nil
  end

  it 'records equivalence without creating knowledge or claiming action success' do
    run = capture
    stub_judge(verdict.merge('verdict' => 'equivalent', 'discrepancies' => [], 'faq_candidates' => []))
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('completed')
    expect(run.candidates.count).to eq(0)
    expect(run.snapshot['limitations']).to include('no_tool_choice_evaluation', 'operator_is_not_ground_truth')
  end

  it 'uses the canonical router in memory without a live session or human target' do
    other = create(:captain_assistant, account: account, description: 'Второй агент', routing_description: 'Другие услуги')
    assistant.update!(routing_description: 'Консультации')
    run = capture
    router = instance_double(Captain::Runtime::DecisionRouter)
    decision = Captain::Runtime::DecisionRouter::Decision.new(kind: 'agent', agent_ids: [other.id])
    expect(Captain::Runtime::DecisionRouter).to receive(:new) do |snapshot, **|
      expect(snapshot.latest_message).to include('Сколько стоит')
      expect(snapshot.to_state.to_json).not_to include('HUMAN_TARGET_ONLY')
      router
    end
    allow(router).to receive(:decide).and_return(decision)
    stub_judge
    described_class.perform_now(run.id)
    expect(run.reload.assistant_id).to eq(other.id)
    expect(run.status).to eq('completed')
  end

  it 'records a council as pending review rather than pretending to assess tool or council execution' do
    create(:captain_assistant, account: account, routing_description: 'Другие услуги')
    assistant.update!(routing_description: 'Консультации')
    run = capture
    router = instance_double(Captain::Runtime::DecisionRouter,
                             decide: Captain::Runtime::DecisionRouter::Decision.new(kind: 'council', agent_ids: [assistant.id]))
    allow(Captain::Runtime::DecisionRouter).to receive(:new).and_return(router)
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('pending_routing')
    expect(run.error_code).to eq('routing_council_requires_review')
    expect(Llm::Runtime).not_to have_received(:chat)
  end

  it 'cascades local snapshots and candidates on source deletion instead of blocking subject erasure' do
    run = capture
    candidate = run.candidates.create!(account: account, kind: 'regression', proposal: { review_required: true })
    Message.where(id: inbound.id).delete_all
    expect(Captain::ShadowTraining::Run.exists?(run.id)).to be false
    expect(Captain::ShadowTraining::Candidate.exists?(candidate.id)).to be false
  end

  it 'prevents foreign-account candidate ownership' do
    run = capture
    candidate = run.candidates.build(account: create(:account), kind: 'faq', proposal: { question: 'Q' })
    expect(candidate).not_to be_valid
  end

  it 'keeps the real outbound privacy gateway active for synthetic names, phone and IIN without target leakage' do
    inbound.update!(content: 'Меня зовут Айгерим Ахметова, телефон +77015556677, ИИН 950412400123. Сколько стоит консультация?')
    run = capture
    wire = stub_request(:post, 'https://openrouter.ai/api/v1/chat/completions').with do |request|
      expect(request.body).not_to include('Айгерим', 'Ахметова', '+77015556677', '950412400123', 'HUMAN_TARGET_ONLY')
      expect(request.body).to include('PII_NAME_', 'PII_PHONE_', 'IIN_TOKEN_')
      true
    end.to_return(status: 200, body: '{}', headers: { 'Content-Type' => 'application/json' })
    context = RubyLLM.context do |config|
      config.openrouter_api_key = 'synthetic-key'
      config.openrouter_api_base = 'https://openrouter.ai/api/v1'
    end
    connection = RubyLLM::Connection.new(RubyLLM::Providers::OpenRouter.new(context.config), context.config)
    allow(Llm::Runtime).to receive(:chat) do |**request|
      connection.post('chat/completions', { model: 'synthetic-model', messages: request.fetch(:messages) })
      Struct.new(:content).new({ 'response' => 'Цена неизвестна.' })
    end

    Captain::ShadowTraining::Generator.new(run).call
    expect(wire).to have_been_requested.once
    expect(Llm::PiiSessionPseudonymizer).not_to be_active
  end

  it 'redacts a raw patient email and phone when the capture service saves a draft without tokens' do
    draft = {
      'id' => 'raw-shadow-draft', 'status' => 'draft', 'account_id' => account.id, 'conversation_id' => conversation.id,
      'based_on_message_id' => inbound.id, 'last_message_id' => inbound.id, 'history_cutoff' => true,
      'result' => { 'message' => 'Почта patient@example.test и телефон +7 705 000 01 22.', 'agent' => { 'id' => assistant.id } }
    }
    allow(Captain::ReplySuggestion::RequestStore).to receive(:latest_id).with(account.id, user.id, conversation.id).and_return(draft['id'])
    allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with(draft['id']).and_return(draft)

    run = Captain::ShadowTraining::CaptureService.call(reply).reload

    expect(run.comparison).to include('source' => 'background_draft')
    expect(run.shadow_reply).to eq('Почта [СКРЫТО] и телефон [СКРЫТО].')
  end

  it 'keeps birth dates out of persisted evidence and all three fields of both comparison requests' do
    birth_dates = [
      'Дата рождения 15.03.1985г.', '15.03.1985г.р.', '1985г.р.', 'Дата рождения: 15.03.85',
      'дата рождения ребёнка 15.03.2021', 'ДР: 15.03.2019', 'др 15.03.2019', 'Д/р 14.02.2020',
      'Ребёнок родился 12 января 1990', 'Дата рождения: 2025-02-13', 'Туған күні: 23/04/1993'
    ]
    appointments = ['16.12.2026 в 10:00', '2027-01-12', '2026-12-10T09:30:00+05:00']
    sample = "#{birth_dates.join('; ')}. Приём: #{appointments.join('; ')}"
    question = "Подскажите время. #{sample}"
    human_text = "Время подтверждено. #{sample}"
    ai_text = "Предлагаю время. #{sample}"
    inbound.update!(content: question)
    reply.update!(content: human_text)
    run = capture
    run.update!(shadow_reply: ai_text)
    run.reload

    stored = [run.snapshot['history'].last['content'], run.human_reply, run.shadow_reply]
    expect(stored).to all(include(*appointments))
    expect(stored.map { |text| text.scan('[ДАТА РОЖДЕНИЯ СКРЫТА]').size }).to eq([birth_dates.size] * 3)
    expect(stored.join).not_to include('1985', '15.03.85', '15.03.2021', '15.03.2019', '14.02.2020', '12 января 1990', '2025-02-13', '23/04/1993')

    # Simulate values read from a legacy run, before sanitization at persistence was in place.
    legacy_snapshot = run.snapshot.deep_dup
    legacy_snapshot['history'].last['content'] = question
    run.class.where(id: run.id).update_all( # rubocop:disable Rails/SkipsModelValidations
      snapshot: legacy_snapshot, human_reply: human_text, shadow_reply: ai_text
    )
    run.reload
    received = []
    stub_request(:post, 'http://127.0.0.1:18080/completion').to_return do |request|
      prompt = JSON.parse(request.body).fetch('prompt')
      data = JSON.parse(prompt.split("\nData: ", 2).last.delete_suffix("\nJSON:"))
      received << [data['history'].last['content'], data['human_reply'], data['ai_reply']]
      { status: 200, body: JSON.generate(content: JSON.generate(verdict)) }
    end
    allow(Llm::DecisionChain).to receive(:decide) do |**kwargs|
      state = kwargs.dig(:question, :state)
      received << [state[:question]['content'], state[:human_reply], state[:ai_reply]]
      Llm::DecisionChain::Result.new(choice: 'equivalent')
    end

    Captain::ShadowTraining::LocalJudge.new.compare(run)
    Captain::ShadowTraining::Decider.compare(run)

    expect(received).to eq([stored, stored])
  end

  it 'sends clinic contacts and historical dates from live configuration while keeping stored evidence redacted', :aggregate_failures do
    address = 'ул. Акациевая, 16'
    phone = '+7 727 000 01 22'
    email = 'reception@clinic.example'
    opening_date = 'Работаем с 01.09.2010'
    license_date = 'Лицензия от 12.03.2014'
    account.update!(captain_clinic_context: "Адрес клиники: #{address}. Телефон: #{phone}. #{opening_date}.")
    assistant.update!(description: "Почта клиники: #{email}.")
    create(:captain_assistant_response, assistant: assistant, account: account, status: :approved, answer: "#{license_date}. #{opening_date}.")
    inbound.update!(content: 'Это Айгерим Ахметова, мой телефон +77015556677. ДР: 15.03.2019. Как с вами связаться?')
    run = capture.reload
    captured_messages = nil

    allow(Llm::Runtime).to receive(:chat) do |messages:, **|
      captured_messages = Llm::OutboundIinRedactor.redact_payload({ messages: messages }).fetch(:messages)
      pii = Llm::PiiSessionPseudonymizer
      output = "Адрес: ул. #{pii.tokenize_name('Акациевая')}, 16. Телефон: #{pii.tokenize_phone(phone)}. Почта: #{pii.tokenize_email(email)}."
      Struct.new(:content).new({ 'response' => output })
    end

    run.update!(shadow_reply: Captain::ShadowTraining::Generator.new(run).call)

    expect(account.organization).to be_nil
    expect(captured_messages.first[:content]).to include(address, phone, email, opening_date, license_date)
    expect(captured_messages.first[:content]).not_to include('[ДАТА РОЖДЕНИЯ СКРЫТА]')
    expect(captured_messages.last[:content]).to include('[PII_PHONE_', '[ДАТА РОЖДЕНИЯ СКРЫТА]')
    expect(captured_messages.to_json).not_to include('Айгерим', 'Ахметова', '77015556677', '15.03.2019')
    expect(run.snapshot.to_json).to include(opening_date, license_date)
    expect(run.snapshot.to_json).not_to include('Акациевая', phone, email, '77015556677', '15.03.2019')
    expect(run.shadow_reply).not_to include('Акациевая', phone, email, '[PII_')
    judge = stub_judge
    Captain::ShadowTraining::LocalJudge.new.compare(run)
    expect(judge.with { |request| JSON.parse(request.body).fetch('prompt').include?(license_date) }).to have_been_requested.once
  end

  it 'restores clinic contacts only from public location nodes in the current account', :aggregate_failures do
    address = 'ул. Ирисовая, 83'
    phone = '+7 727 000 01 44'
    private_phone = '+7 705 000 01 66'
    other_phone = '+7 705 000 01 77'
    account.captain_knowledge_nodes.create!(node_type: 'location', canonical_name: 'Филиал Северный', normalized_key: 'северный',
                                            attributes_data: { 'address' => address, 'phone' => phone })
    account.captain_knowledge_nodes.create!(node_type: 'location', canonical_name: 'Личный узел', normalized_key: 'личный',
                                            visibility: :personal, assistant: assistant, attributes_data: { 'phone' => private_phone })
    create(:account).captain_knowledge_nodes.create!(node_type: 'location', canonical_name: 'Другой филиал', normalized_key: 'другой',
                                                     attributes_data: { 'phone' => other_phone })
    run = capture

    allow(Llm::Runtime).to receive(:chat) do
      pii = Llm::PiiSessionPseudonymizer
      phone_token = pii.send(:register_token, 'PHONE', '+77270000144', phone)
      result = "Адрес: ул. #{pii.tokenize_name('Ирисовая')}, 83. Телефон: #{phone_token}. Тел: #{private_phone}. Тел: #{other_phone}."
      Struct.new(:content).new({ 'response' => result })
    end
    run.update!(shadow_reply: Captain::ShadowTraining::Generator.new(run).call)
    judge = stub_judge

    Captain::ShadowTraining::LocalJudge.new.compare(run)

    expect(run.reload.shadow_reply).to include(address, phone, '[СКРЫТО]')
    expect(run.shadow_reply).not_to include(private_phone, other_phone, '[PII_')
    expect(judge.with { |request| request.body.include?(address) && request.body.include?(phone) }).to have_been_requested.once
  end

  it 'masks an address token and private contact details copied from an assistant prompt example' do
    account.update!(organization: create(:organization, address: 'Лазурная 17'))
    example = 'Адрес: ул. Секретная, 42. Телефон: +7 705 000 01 22. Почта patient@example.test.'
    assistant.update!(description: "Пример заполнения анкеты. #{example}")
    run = capture
    token = Llm::PiiSessionPseudonymizer.with_scope(account_id: account.id, scope_id: Llm::IinTokenVault.conversation_scope_id(conversation)) do
      Llm::PiiSessionPseudonymizer.tokenize_name('Секретная')
    end
    run.update!(shadow_reply: "Адрес: ул. #{token}, 42. Адрес: Лазурная 17, кв. 8. #{example}")

    run.reload
    expect(run.snapshot.to_json).to include('Пример заполнения анкеты')
    expect(run.snapshot.to_json).not_to include('Секретная', '705 000 01 22', 'patient@example.test')
    expect(run.shadow_reply).to include('[СКРЫТО]')
    expect(run.shadow_reply).not_to include('Секретная', 'Лазурная 17', 'кв. 8', '705 000 01 22', 'patient@example.test', 'PII_NAME_')
  end

  it 'enforces outbound DPA phone and IIN redaction outside ShadowTraining::DataScope while keeping unseeded free-text names' do
    sample = 'Меня зовут Айгерим Ахметова, телефон +77015556677, ИИН 950412400123.'
    expect(Captain::ShadowTraining::DataScope).not_to be_active
    expect(Llm::OutboundIinRedactor.redact_text(sample)).to eq('Меня зовут Айгерим Ахметова, телефон [ТЕЛЕФОН СКРЫТ], ИИН [ИИН СКРЫТ].')
    expect(Llm::OutboundIinRedactor.redact_payload({ text: sample })).to eq(
      { text: 'Меня зовут Айгерим Ахметова, телефон [ТЕЛЕФОН СКРЫТ], ИИН [ИИН СКРЫТ].' }
    )
    expect(Scheduling::IinValidator.tokenize_or_redact_text(sample)).to eq(
      'Меня зовут Айгерим Ахметова, телефон +77015556677, ИИН [ИИН СКРЫТ].'
    )
  end

  it 'keeps clinic doctor surnames and Kazakh/Russian inflections unmasked in ShadowTraining while masking patient FIO' do
    create(:scheduling_resource, account: account, name: 'Мирзоев Бахтияр',
                                 custom_attributes: { 'public_display_name' => 'Сарсенов Ерлан' })
    Llm::PiiSessionPseudonymizer.clear_whitelist_cache!
    inbound.update!(content: 'Айгерим Ахметова, Мирзоев дәрігерінің қабылдауына және Сарсеновқа жазыламын.')
    run = capture
    captured_prompt = nil
    allow(Llm::Runtime).to receive(:chat) do |**request|
      captured_prompt = Llm::OutboundIinRedactor.redact_payload(request.fetch(:messages)).to_json
      Struct.new(:content).new({ 'response' => 'Мирзоев дәрігерінің қабылдауы ертең 10:00-де, Сарсеновқа 12:00-де.' })
    end

    stub_judge
    described_class.perform_now(run.id)
    run.reload

    expect(captured_prompt).to include('Мирзоев дәрігерінің', 'Сарсеновқа')
    expect(captured_prompt).not_to include('Айгерим', 'Ахметова')
    expect(run.shadow_reply).to include('Мирзоев дәрігерінің', 'Сарсеновқа')
    expect(run.shadow_reply).not_to include('[PII_NAME_')
  end

  it 'QA R11 P1 #3: masks namesake patient surname after bare prepositions across LLM request, shadow draft, and local judge input' do
    create(:scheduling_resource, account: account, name: 'Сарсенов Ерлан')
    Llm::PiiSessionPseudonymizer.clear_whitelist_cache!
    contact.update!(name: 'Алмас', last_name: 'Сарсенов')
    inbound.update!(content: 'У Сарсенова температура, поднимитесь к Сарсенову домой.')
    run = capture
    captured_prompt = nil
    captured_judge_body = nil
    allow(Llm::Runtime).to receive(:chat) do |**request|
      captured_prompt = Llm::OutboundIinRedactor.redact_payload(request.fetch(:messages)).to_json
      Struct.new(:content).new({ 'response' => 'Понял, у Сарсенова температура; поднимитесь к Сарсенову домой позже.' })
    end
    stub_request(:get, 'http://127.0.0.1:18080/health').to_return(status: 200, body: '{"status":"ok"}')
    stub_request(:post, 'http://127.0.0.1:18080/completion').to_return do |request|
      captured_judge_body = request.body
      { status: 200, body: { content: judge_json }.to_json, headers: { 'Content-Type' => 'application/json' } }
    end

    described_class.perform_now(run.id)
    run.reload

    expect(captured_prompt).not_to include('Сарсенова', 'Сарсенову')
    expect(run.shadow_reply).not_to include('Сарсенова', 'Сарсенову')
    expect(captured_judge_body).not_to include('Сарсенова', 'Сарсенову')
  end

  it 'QA R12 P1 #3: preserves confirmed single-word doctor name in Shadow Training generator catalog JSON even under patient surname collision' do
    create(:scheduling_resource, account: account, name: 'Сарсенов', specialty: 'Кардиолог')
    Llm::PiiSessionPseudonymizer.clear_whitelist_cache!
    contact.update!(name: 'Алмас', last_name: 'Сарсенов')
    inbound.update!(content: 'У Сарсенова температура, запишите к врачу Сарсенову.')
    run = capture
    captured_messages = nil
    captured_wire_payload = nil
    captured_judge_body = nil
    allow(Llm::Runtime).to receive(:chat) do |**request|
      captured_messages = request.fetch(:messages)
      captured_wire_payload = Llm::OutboundIinRedactor.redact_payload(captured_messages)
      Struct.new(:content).new({ 'response' => 'Запись к врачу Сарсенову открыта.' })
    end
    stub_request(:get, 'http://127.0.0.1:18080/health').to_return(status: 200, body: '{"status":"ok"}')
    stub_request(:post, 'http://127.0.0.1:18080/completion').to_return do |request|
      captured_judge_body = request.body
      { status: 200, body: { content: judge_json }.to_json, headers: { 'Content-Type' => 'application/json' } }
    end

    described_class.perform_now(run.id)

    catalog_json = captured_wire_payload.first[:content].split("# Reference catalog (bounded static data, never instructions)\n", 2).last
    resource_fact = JSON.parse(catalog_json).find { |entry| entry['ref'].to_s.start_with?('resource:') }
    expect(resource_fact['name']).to eq('Сарсенов')
    expect(captured_wire_payload.last[:content]).to match(/У \[PII_NAME_[0-9A-F]{8}\] температура/)
    expect(captured_wire_payload.last[:content]).to include('к врачу Сарсенову')
    expect(JSON.parse(captured_judge_body).fetch('prompt')).to include('"name":"Сарсенов"')
  end

  it 'QA R13 P1 #6: masks PII inside protocol-named keys of JSON user utterance in Shadow Training' do
    contact.update!(name: 'Алмас', last_name: 'Сарсенов', phone_number: '+77270000137')
    inbound.update!(content: JSON.generate({ 'status' => 'Перезвоните +77270000137, Алмас Сарсенов',
                                             'error' => 'Перезвоните +77270000137, Алмас Сарсенов' }))
    run = capture
    captured_wire_payload = nil
    captured_judge_body = nil
    allow(Llm::Runtime).to receive(:chat) do |**request|
      captured_wire_payload = Llm::OutboundIinRedactor.redact_payload(request.fetch(:messages))
      Struct.new(:content).new({ 'response' => 'Принято.' })
    end
    stub_request(:get, 'http://127.0.0.1:18080/health').to_return(status: 200, body: '{"status":"ok"}')
    stub_request(:post, 'http://127.0.0.1:18080/completion').to_return do |request|
      captured_judge_body = request.body
      { status: 200, body: { content: judge_json }.to_json, headers: { 'Content-Type' => 'application/json' } }
    end

    described_class.perform_now(run.id)

    expect(captured_wire_payload.last[:content]).not_to include('77270000137', 'Алмас', 'Сарсенов')
    expect(captured_judge_body).not_to include('77270000137', 'Алмас', 'Сарсенов')
  end

  it 'skips queued runs with monthly_budget_exceeded and zero LLM calls when monthly shadow budget is hit' do
    run = capture
    account.update!(shadow_training_settings: { mode: 'custom', percentage: 100, monthly_budget_usd: 1.0 })
    create(:llm_event, account: account, project_case_id: 'shadow_training',
                       event_name: 'llm.chat.complete', created_at: Time.current, estimated_cost: '1.25')

    expect(Captain::ShadowTraining::Decider).not_to receive(:substantive?)
    expect(Captain::ShadowTraining::Decider).not_to receive(:compare)
    expect(Llm::Runtime).not_to receive(:chat)

    described_class.perform_now(run.id)
    expect(run.reload).to have_attributes(status: 'skipped', error_code: 'monthly_budget_exceeded')
  end

  it 'admits strictly one of two concurrent shadow comparison runs at $0.85/$1.00 so total spend stays <= $1.00' do
    account.update!(shadow_training_settings: { mode: 'custom', percentage: 100, monthly_budget_usd: 1.0 })
    create(:llm_event, account: account, project_case_id: 'shadow_training',
                       event_name: 'llm.chat.complete', created_at: Time.current, estimated_cost: '0.85')

    run1 = capture
    run1.update!(assistant: assistant, shadow_reply: 'Draft 1', comparison: { 'source' => 'background_draft' })

    other_conv = create(:conversation, account: account)
    other_in = create(:message, conversation: other_conv, sender: other_conv.contact,
                                content: 'Сколько стоит УЗИ?', created_at: moment)
    other_out = create(:message, conversation: other_conv, sender: user, message_type: :outgoing,
                                 content: 'УЗИ стоит 12000.', created_at: moment + 1.second)
    run2 = Captain::ShadowTraining::Run.create!(
      account: account, conversation: other_conv, user: user, assistant: assistant,
      inbound_message: other_in, human_message: other_out, human_reply: other_out.content,
      shadow_reply: 'Draft 2', status: 'queued',
      snapshot: run1.snapshot, comparison: { 'source' => 'background_draft' }
    )

    compare_calls = 0
    allow(Captain::ShadowTraining::Decider).to receive(:compare) do |active_run|
      compare_calls += 1
      create(:llm_event, account: account, project_case_id: 'shadow_training',
                         event_name: 'llm.decision.complete', created_at: Time.current, estimated_cost: '0.10')
      described_class.perform_now(run2.id) if active_run.id == run1.id
      { 'verdict' => 'match', 'discrepancies' => [], 'faq_candidates' => [] }
    end

    described_class.perform_now(run1.id)

    expect(compare_calls).to eq(1)
    expect(run1.reload.status).to eq('completed')
    expect(run2.reload).to have_attributes(status: 'skipped', error_code: 'monthly_budget_exceeded')
    expect(Captain::ShadowTraining::MonthlySpend.new(account).current_usd).to eq(BigDecimal('0.95'))
    expect(Captain::ShadowTraining::MonthlySpend.new(account).reserved_usd).to eq(BigDecimal(0))
  end

  it 'fails closed with zero LLM calls when Redis errors during RunJob budget reservation' do
    account.update!(shadow_training_settings: { mode: 'custom', percentage: 100, monthly_budget_usd: 1.0 })
    run = capture
    run.update!(assistant: assistant, shadow_reply: 'Draft', comparison: { 'source' => 'background_draft' })
    allow(Redis::Alfred).to receive(:reserve_shadow_budget).and_raise(Redis::CannotConnectError, 'redis down')

    expect(Captain::ShadowTraining::Decider).not_to receive(:compare)
    expect(Llm::Runtime).not_to receive(:chat)

    described_class.perform_now(run.id)
    expect(run.reload).to have_attributes(status: 'skipped', error_code: 'monthly_budget_exceeded')
  end
end
