require 'rails_helper'

RSpec.describe Captain::ReplySuggestion::StartService do
  subject(:service) do
    described_class.new(account: account, user: agent, conversation: conversation, conversation_display_id: conversation.display_id)
  end

  let(:account) { create(:account) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:inbox) { create(:inbox, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }

  include_context 'with a configured reply suggestion model'

  before do
    Llm::EventSubscriber.install!
    account.enable_features!('captain_integration', 'captain_tasks')
  end

  def start_for(user)
    described_class.new(account: account, user: user, conversation: conversation, conversation_display_id: conversation.display_id).perform
  end

  def unavailable_events
    LlmEvent.where(event_name: 'captain.reply_suggestion.complete', status: 'unavailable')
  end

  describe 'a request that can start' do
    let!(:incoming) { create(:message, conversation: conversation, account: account, message_type: :incoming, content: 'Нужен ЛОР') }

    before { create(:message, conversation: conversation, account: account, message_type: :incoming, content: 'Заметка', private: true) }

    it 'answers 202 with a queued state in the shape the dashboard reads' do
      result = service.perform

      expect(result.http_status).to eq(:accepted)
      expect(result.body).to include(
        status: 'queued', reused: false, engine: 'legacy_prompt', conversation_id: conversation.display_id, conversation_record_id: conversation.id,
        started_at: nil, finished_at: nil, deadline_at: nil, duration_ms: nil, stale: false, progress: nil, result: nil,
        budget_seconds: Captain::ReplySuggestion.budget_seconds
      )
      expect(result.body[:suggestion_request_id]).to match(/\A\h{8}(-\h{4}){3}-\h{12}\z/)
      expect(result.body[:created_at]).to match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z\z/)
    end

    it 'stores the request in Redis, points the latest of the user at it, and queues the job on its own queue' do
      expect { service.perform }.to have_enqueued_job(Captain::ReplySuggestion::GenerateJob).on_queue('captain_suggestions')

      id = Captain::ReplySuggestion::RequestStore.latest_id(account.id, agent.id, conversation.id)
      expect(Captain::ReplySuggestion::RequestStore.fetch_raw(id)).to include(
        'status' => 'queued', 'account_id' => account.id, 'user_id' => agent.id, 'conversation_id' => conversation.id,
        'conversation_display_id' => conversation.display_id, 'based_on_message_id' => incoming.id
      )
    end

    it 'queues the job with the id of the request only' do
      service.perform

      id = Captain::ReplySuggestion::RequestStore.latest_id(account.id, agent.id, conversation.id)
      expect(Captain::ReplySuggestion::GenerateJob).to have_been_enqueued.with(id)
    end

    it 'echoes the id the client sent, not the id of the conversation behind a communication thread' do
      thread_service = described_class.new(account: account, user: agent, conversation: conversation, conversation_display_id: '7001')

      expect(thread_service.perform.body).to include(conversation_id: 7001, conversation_record_id: conversation.id)
    end

    it 'takes the account slot and the lock of the user and conversation' do
      service.perform

      expect(Redis::Alfred.zcard(Captain::ReplySuggestion::RequestLocks.account_active_key(account.id))).to eq(1)
      expect(Redis::Alfred.get(Captain::ReplySuggestion::RequestLocks.active_key(account.id, agent.id, conversation.id))).to be_present
    end
  end

  describe 'the message it is based on' do
    it 'is the latest public customer message of the whole person, also when it came to another channel of the thread' do
      thread = CommunicationThread.find_by(account: account, contact: conversation.contact) ||
               create(:communication_thread, account: account, contact: conversation.contact)
      other_channel = create(:conversation, account: account, contact: conversation.contact, inbox: create(:inbox, account: account))
      [conversation, other_channel].each do |linked|
        CommunicationThreadConversation.where(account_id: account.id, conversation_id: linked.id).delete_all
        create(:communication_thread_conversation, communication_thread: thread, conversation: linked)
        linked.association(:communication_thread_conversation).reset
        linked.association(:communication_thread).reset
      end
      create(:message, conversation: conversation, account: account, message_type: :incoming, content: 'Нужен ЛОР')
      latest = create(:message, conversation: other_channel, account: account, message_type: :incoming, content: 'А на завтра?')
      create(:message, conversation: other_channel, account: account, message_type: :incoming, content: 'Заметка', private: true)
      create(:message, conversation: other_channel, account: account, message_type: :outgoing, content: 'Здравствуйте')

      body = service.perform.body

      expect(Captain::ReplySuggestion::RequestStore.fetch_raw(body[:suggestion_request_id])['based_on_message_id']).to eq(latest.id)
      expect(body[:stale]).to be(false)
    end

    it 'leaves out the messages of another person' do
      mine = create(:message, conversation: conversation, account: account, message_type: :incoming, content: 'Нужен ЛОР')
      create(:message, conversation: create(:conversation, account: account, inbox: inbox), account: account, message_type: :incoming)

      body = service.perform.body

      expect(Captain::ReplySuggestion::RequestStore.fetch_raw(body[:suggestion_request_id])['based_on_message_id']).to eq(mine.id)
    end
  end

  describe 'the engine' do
    it 'is the agent when the account has an enabled agent; the request names no agent, the router or the only agent answers' do
      create(:captain_assistant, account: account, active: true)

      body = service.perform.body
      record = Captain::ReplySuggestion::RequestStore.fetch_raw(body[:suggestion_request_id])

      expect(body[:engine]).to eq('agent')
      expect(record).not_to have_key('assistant_id')
    end

    it 'does not depend on a channel row or on a default agent: the channel needs no AI switch for a suggestion' do
      create(:captain_assistant, account: account, active: true)

      expect(inbox.captain_inbox).to be_nil
      expect(service.perform.http_status).to eq(:accepted)
    end

    it 'is the agent while any agent is on, whichever agent is off' do
      create(:captain_assistant, account: account, active: false)
      create(:captain_assistant, account: account, active: true)

      expect(service.perform.body[:engine]).to eq('agent')
    end

    it 'gives three enabled agents with cards the router: a routed request with the longer budget' do
      3.times { |index| create(:captain_assistant, account: account, active: true, routing_description: "Card #{index}") }

      body = service.perform.body

      expect(body[:engine]).to eq('agent')
      expect(body[:budget_seconds]).to eq(Captain::ReplySuggestion::ROUTER_BUDGET_SECONDS)
    end

    it 'gives a request that the router routes among two or more agents the router budget, and one agent the shorter one' do
      create(:captain_assistant, account: account, active: true, routing_description: 'Запись к ЛОР-врачам')
      solo = service.perform.body
      expect(solo[:budget_seconds]).to eq(Captain::ReplySuggestion::DEFAULT_BUDGET_SECONDS)

      create(:captain_assistant, account: account, active: true, routing_description: 'ЛОР-процедуры')
      Captain::ReplySuggestion::RequestLocks.release_active(account.id, agent.id, conversation.id, solo[:suggestion_request_id])
      routed = service.perform.body

      expect(routed[:budget_seconds]).to eq(Captain::ReplySuggestion::ROUTER_BUDGET_SECONDS)
    end

    it 'is the old prompt only when the account has no external agent at all: it is then the only engine' do
      expect(service.perform.body[:engine]).to eq('legacy_prompt')
    end

    it 'is the old prompt for an account with an internal assistant only (the Workspace MCP account)' do
      create(:captain_assistant, account: account, usage_mode: 'internal_assistant')

      expect(service.perform.body[:engine]).to eq('legacy_prompt')
    end
  end

  describe 'a request that is already running' do
    it 'reuses it: the same state, reused, and no second job' do
      first = service.perform.body

      expect do
        second = described_class.new(
          account: account, user: agent, conversation: conversation, conversation_display_id: conversation.display_id
        ).perform

        expect(second.http_status).to eq(:accepted)
        expect(second.body).to include(suggestion_request_id: first[:suggestion_request_id], status: 'queued', reused: true)
      end.not_to have_enqueued_job(Captain::ReplySuggestion::GenerateJob)
    end

    it 'reuses a run that is already working' do
      first = service.perform.body
      record = Captain::ReplySuggestion::RequestStore.fetch_raw(first[:suggestion_request_id])
      Captain::ReplySuggestion::RequestStore.mark_running!(record, started_at: Time.current, deadline_at: Time.current + 60)

      expect(service.perform.body).to include(suggestion_request_id: first[:suggestion_request_id], status: 'running', reused: true)
    end

    it 'starts a new run once the previous one has ended' do
      first = service.perform.body
      record = Captain::ReplySuggestion::RequestStore.fetch_raw(first[:suggestion_request_id])
      Captain::ReplySuggestion::RequestStore.finish!(record, status: 'draft', result: { 'message' => 'Привет' })

      second = service.perform.body

      expect(second[:suggestion_request_id]).not_to eq(first[:suggestion_request_id])
      expect(second[:reused]).to be(false)
    end

    it 'does not reuse a run the manager cancelled: that run only waits for its next checkpoint' do
      first = service.perform.body
      record = Captain::ReplySuggestion::RequestStore.fetch_raw(first[:suggestion_request_id])
      Captain::ReplySuggestion::RequestStore.mark_running!(record, started_at: Time.current, deadline_at: Time.current + 60)
      Captain::ReplySuggestion::RequestStore.request_cancel!(first[:suggestion_request_id])

      second = service.perform.body

      expect(second[:suggestion_request_id]).not_to eq(first[:suggestion_request_id])
      expect(second).to include(status: 'queued', reused: false)
    end

    it 'takes over the account slot of a cancelled run, so that rapid cancel and restart never hits the account cap' do
      allow(Captain::ReplySuggestion).to receive(:max_active_per_account).and_return(1)
      first = service.perform.body
      Captain::ReplySuggestion::RequestStore.request_cancel!(first[:suggestion_request_id])

      second = service.perform

      expect(second.http_status).to eq(:accepted)
      slots = Redis::Alfred.zrangebyscore(Captain::ReplySuggestion::RequestLocks.account_active_key(account.id), '-inf', '+inf')
      expect(slots).to eq([second.body[:suggestion_request_id]])
    end

    it 'discards the pending approval cards of the earlier suggestions of this manager, and keeps those of other managers' do
      other = create(:user, account: account, role: :agent)
      own_card = store_card('own-card', user: agent, request_id: 'earlier-request')
      foreign_card = store_card('foreign-card', user: other, request_id: 'foreign-request')

      service.perform

      expect(Captain::ReplySuggestion::ActionApprovalService.fetch_record(own_card))
        .to include('status' => 'rejected', 'rejected_reason' => 'suggestion_superseded')
      expect(Captain::ReplySuggestion::ActionApprovalService.fetch_record(foreign_card)).to include('status' => 'pending')
    end

    it 'keeps the pending cards of a suggestion the manager inserted or sent: its action still waits for approval' do
      kept_card = store_card('kept-card', user: agent, request_id: 'applied-request', kept: true)

      service.perform

      expect(Captain::ReplySuggestion::ActionApprovalService.fetch_record(kept_card)).to include('status' => 'pending')
    end

    it 'does not share the run between users' do
      first = service.perform.body
      other = create(:user, account: account, role: :agent)

      second = described_class.new(
        account: account, user: other, conversation: conversation, conversation_display_id: conversation.display_id
      ).perform.body

      expect(second[:suggestion_request_id]).not_to eq(first[:suggestion_request_id])
    end
  end

  def store_card(action_id, user:, request_id:, kept: false)
    Captain::ReplySuggestion::ActionApprovalService.store_record!(
      { 'action_id' => action_id, 'account_id' => account.id, 'conversation_id' => conversation.id, 'status' => 'pending',
        'tool_name' => 'create_appointment', 'digest' => "digest-#{action_id}", 'user_id' => user.id, 'suggestion_request_id' => request_id,
        'kept_at' => (Time.current.iso8601 if kept) }.compact
    )
    action_id
  end

  describe 'the rejections' do
    it 'is 422 no_active_agent when the account has agents and every one is switched off: no old prompt takes their place' do
      create(:captain_assistant, account: account, active: false)
      create(:captain_assistant, account: account, active: false)

      result = nil
      expect { result = service.perform }.not_to have_enqueued_job(Captain::ReplySuggestion::GenerateJob)

      expect(result.http_status).to eq(:unprocessable_content)
      expect(result.body).to include(error: I18n.t('captain.reply_suggestion.errors.no_active_agent'), error_code: 'no_active_agent')
      expect(unavailable_events.pluck(:reason)).to eq(['no_active_agent'])
    end

    it 'is 422 no_routing_cards when two or more agents are on and none has a card to be chosen by' do
      create(:captain_assistant, account: account, active: true)
      create(:captain_assistant, account: account, active: true)

      result = nil
      expect { result = service.perform }.not_to have_enqueued_job(Captain::ReplySuggestion::GenerateJob)

      expect(result.http_status).to eq(:unprocessable_content)
      expect(result.body).to include(error_code: 'no_routing_cards')
      expect(unavailable_events.pluck(:reason)).to eq(['no_routing_cards'])
    end

    it 'starts again as soon as one agent has a card, and as soon as only one agent is on' do
      first = create(:captain_assistant, account: account, active: true)
      second = create(:captain_assistant, account: account, active: true)
      expect(service.perform.body).to include(error_code: 'no_routing_cards')

      first.update!(routing_description: 'Запись к врачам')
      expect(start_for(create(:user, account: account, role: :agent)).http_status).to eq(:accepted)

      first.update!(routing_description: '')
      second.update!(active: false)
      expect(start_for(create(:user, account: account, role: :agent)).http_status).to eq(:accepted)
    end

    it 'is 422 voice_channel_unsupported for a voice conversation: no job, no state, one unavailable event' do
      allow(conversation.inbox).to receive(:channel_type).and_return('Channel::Voice')

      result = nil
      expect { result = service.perform }.not_to have_enqueued_job(Captain::ReplySuggestion::GenerateJob)

      expect(result.http_status).to eq(:unprocessable_content)
      expect(result.body).to eq(error: I18n.t('captain.reply_suggestion.errors.voice_channel_unsupported'), error_code: 'voice_channel_unsupported')
      expect(Captain::ReplySuggestion::RequestStore.latest_id(account.id, agent.id, conversation.id)).to be_nil
      expect(unavailable_events.pluck(:reason)).to eq(['voice_channel_unsupported'])
    end

    it 'is 403 disabled when captain tasks are not on' do
      account.disable_features!('captain_tasks')

      result = service.perform

      expect(result.http_status).to eq(:forbidden)
      expect(result.body).to include(error_code: 'disabled')
      expect(unavailable_events.pluck(:reason)).to eq(['disabled'])
    end

    it 'is 422 api_key_missing, not 401: a 401 would log the manager out' do
      allow(Llm::Config).to receive(:api_key).and_return(nil)

      result = service.perform

      expect(result.http_status).to eq(:unprocessable_content)
      expect(result.body).to include(error_code: 'api_key_missing')
    end

    it 'is 429 quota_exceeded when the cloud quota is spent' do
      allow(ChatwootApp).to receive(:chatwoot_cloud?).and_return(true)
      allow(account).to receive(:captain_quota_available?).and_return(false)

      result = service.perform

      expect(result.http_status).to eq(:too_many_requests)
      expect(result.body).to include(error_code: 'quota_exceeded')
    end

    it 'is 429 busy when the account already has the most runs it may have, and gives the lock of the request back' do
      allow(Captain::ReplySuggestion).to receive(:max_active_per_account).and_return(1)
      Redis::Alfred.zadd(Captain::ReplySuggestion::RequestLocks.account_active_key(account.id), Time.current.to_i + 100, 'another-run')

      result = nil
      expect { result = service.perform }.not_to have_enqueued_job(Captain::ReplySuggestion::GenerateJob)

      expect(result.http_status).to eq(:too_many_requests)
      expect(result.body).to include(error_code: 'busy')
      expect(Redis::Alfred.get(Captain::ReplySuggestion::RequestLocks.active_key(account.id, agent.id, conversation.id))).to be_nil
      expect(unavailable_events.pluck(:reason)).to eq(['busy'])
    end

    it 'says it in the language of the account' do
      account.update!(locale: 'ru')
      account.disable_features!('captain_tasks')

      result = I18n.with_locale(:ru) { service.perform }

      expect(result.body[:error]).to eq('ИИ-функции выключены для аккаунта.')
    end

    it 'lets nothing through when the queue is down: the lock and the slot are given back' do
      allow(Captain::ReplySuggestion::GenerateJob).to receive(:perform_later).and_raise(Redis::CannotConnectError)

      expect { service.perform }.to raise_error(Redis::CannotConnectError)

      expect(Redis::Alfred.get(Captain::ReplySuggestion::RequestLocks.active_key(account.id, agent.id, conversation.id))).to be_nil
      expect(Redis::Alfred.zcard(Captain::ReplySuggestion::RequestLocks.account_active_key(account.id))).to eq(0)
    end
  end

  it 'delivers a validated background draft without queuing a second generation or holding a slot' do
    allow(Captain::ReplySuggestion::BackgroundDraft).to receive(:fresh).and_return(
      { 'id' => SecureRandom.uuid, 'account_id' => account.id, 'user_id' => agent.id, 'conversation_id' => conversation.id,
        'conversation_display_id' => conversation.display_id, 'status' => 'draft',
        'result' => { 'message' => 'Консультация стоит 15000.', 'pending_actions' => [] } }
    )
    expect(Captain::ReplySuggestion::GenerateJob).not_to receive(:perform_later)
    result = service.perform
    expect(result.body).to include(status: 'draft', cached: true)
    expect(result.body.dig(:result, 'message')).to eq('Консультация стоит 15000.')
    expect(Captain::ReplySuggestion::RequestLocks.claim_active(account.id, agent.id, conversation.id, 'probe')).to be_nil
  end

  it 'keeps a background request out of the manager latest-state pointer' do
    result = service.perform(background: true)
    expect(result.http_status).to eq(:accepted)
    expect(Captain::ReplySuggestion::RequestStore.latest_id(account.id, agent.id, conversation.id)).to be_nil
    record = Captain::ReplySuggestion::RequestStore.fetch_raw(result.body[:suggestion_request_id])
    expect(record).to include('background' => true, 'status' => 'queued')
  end

  it 'serializes overlapping cache deliveries across users and consumes the draft once' do
    drafts = Captain::ReplySuggestion::BackgroundDraft
    actions = Captain::ReplySuggestion::ActionApprovalService
    other = create(:user, account: account, role: :agent)
    cached = { 'id' => SecureRandom.uuid, 'account_id' => account.id, 'user_id' => agent.id, 'conversation_id' => conversation.id,
               'conversation_display_id' => conversation.display_id, 'status' => 'draft',
               'result' => { 'message' => 'Cached draft', 'pending_actions' => [] } }
    Redis::Alfred.set(drafts.key(conversation, agent.id), { record: cached }.to_json)
    allow(drafts).to receive(:fresh) { |conv, user_id| drafts.read(conv, user_id)&.fetch('record') }
    allow(actions).to receive(:activate_for_request!).and_wrap_original do |original, **kwargs|
      # Both overlapping starts must stop before cache validation or active-lock takeover.
      expect(start_for(agent).body).to include(error_code: 'busy')
      expect(start_for(other).body).to include(error_code: 'busy')
      original.call(**kwargs)
    end

    expect(service.perform.body).to include(cached: true, suggestion_request_id: cached['id'])
    expect(Redis::Alfred.get(drafts.key(conversation, agent.id))).to be_nil
    expect(service.perform.body).to include(status: 'queued')
    expect(actions).to have_received(:activate_for_request!).once
  end

  it 'releases delivery and active locks if cached activation fails' do
    drafts = Captain::ReplySuggestion::BackgroundDraft
    allow(drafts).to receive(:fresh).and_return({ 'id' => SecureRandom.uuid })
    allow(Captain::ReplySuggestion::ActionApprovalService).to receive(:activate_for_request!).and_raise(Redis::BaseError)
    expect { service.perform }.to raise_error(Redis::BaseError)
    allow(drafts).to receive(:fresh).and_return(nil)
    expect(service.perform.body).to include(status: 'queued')
  end

  it 'does not serve a stale pre-fix draft stored under the legacy unversioned BackgroundDraft key' do
    drafts = Captain::ReplySuggestion::BackgroundDraft
    legacy_key = "captain:background_draft:#{conversation.account_id}:#{conversation.id}:#{agent.id}"
    stale_record = {
      'id' => SecureRandom.uuid, 'account_id' => account.id, 'user_id' => agent.id,
      'conversation_id' => conversation.id, 'conversation_display_id' => conversation.display_id,
      'status' => 'draft', 'created_at' => Time.current.iso8601,
      'result' => { 'message' => 'Stale draft with leaked broadcast', 'pending_actions' => [] }
    }
    Redis::Alfred.set(
      legacy_key,
      JSON.generate('record' => stale_record, 'calendar' => drafts.stamp(conversation), 'last_message_id' => nil),
      ex: 3600
    )

    result = service.perform

    expect(result.body).to include(status: 'queued')
    expect(result.body[:cached]).to be_nil
  end

  it 'does not serve cached: true after catalog sync reclassifies a linked-inbox template as MARKETING' do
    account.update!(shadow_training_settings: { mode: 'custom', percentage: 100 })
    wa_channel = create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud',
                                           validate_provider_config: false, sync_templates: false, message_templates: [])
    InboxMember.find_or_create_by!(user: agent, inbox: inbox)
    InboxMember.find_or_create_by!(user: agent, inbox: wa_channel.inbox)
    wa_conv = create(:conversation, account: account, inbox: wa_channel.inbox, contact: conversation.contact)
    thread = create(:communication_thread, account: account, contact: conversation.contact)
    create(:communication_thread_conversation, communication_thread: thread, conversation: conversation)
    create(:communication_thread_conversation, communication_thread: thread, conversation: wa_conv)
    conversation.association(:communication_thread_conversation).reset
    conversation.association(:communication_thread).reset

    create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, content: 'Сколько стоит УЗИ?')
    promo = create(:message, account: account, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                             content: 'Акция на check-up',
                             additional_attributes: { 'template_params' => { 'name' => 'promo_sync', 'language' => 'ru' } })
    drafts = Captain::ReplySuggestion::BackgroundDraft
    draft_record = {
      'id' => SecureRandom.uuid, 'account_id' => account.id, 'user_id' => agent.id,
      'conversation_id' => conversation.id, 'conversation_display_id' => conversation.display_id,
      'status' => 'draft', 'created_at' => Time.current.iso8601,
      'result' => { 'message' => 'Draft built before catalog sync', 'pending_actions' => [] }
    }
    drafts.store(draft_record, calendar: drafts.stamp(conversation), last_message_id: promo.id)
    expect(drafts.fresh(conversation, agent.id)).to include('id' => draft_record['id'])

    wa_channel.update_column( # rubocop:disable Rails/SkipsModelValidations
      :message_templates,
      [{ 'name' => 'promo_sync', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' }]
    )

    result = service.perform
    expect(result.body).to include(status: 'queued')
    expect(result.body[:cached]).to be_nil
  end

  it 'does not serve cached: true after a double-space template name changes from UTILITY to MARKETING' do
    account.update!(shadow_training_settings: { mode: 'custom', percentage: 100 })
    wa_channel = create(
      :channel_whatsapp, account: account, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false,
                         message_templates: [{ 'name' => 'promo  v1', 'language' => 'ru', 'category' => 'UTILITY', 'status' => 'APPROVED' }]
    )
    InboxMember.find_or_create_by!(user: agent, inbox: inbox)
    InboxMember.find_or_create_by!(user: agent, inbox: wa_channel.inbox)
    wa_conv = create(:conversation, account: account, inbox: wa_channel.inbox, contact: conversation.contact)
    thread = create(:communication_thread, account: account, contact: conversation.contact)
    create(:communication_thread_conversation, communication_thread: thread, conversation: conversation)
    create(:communication_thread_conversation, communication_thread: thread, conversation: wa_conv)
    conversation.association(:communication_thread_conversation).reset
    conversation.association(:communication_thread).reset

    create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, content: 'Цена?')
    promo = create(:message, account: account, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                             content: 'Акция', additional_attributes: { 'template_params' => { 'name' => 'promo  v1', 'language' => 'ru' } })
    drafts = Captain::ReplySuggestion::BackgroundDraft
    draft_record = {
      'id' => SecureRandom.uuid, 'account_id' => account.id, 'user_id' => agent.id,
      'conversation_id' => conversation.id, 'conversation_display_id' => conversation.display_id,
      'status' => 'draft', 'created_at' => Time.current.iso8601,
      'result' => { 'message' => 'Draft built before double-space change', 'pending_actions' => [] }
    }
    drafts.store(draft_record, calendar: drafts.stamp(conversation), last_message_id: promo.id)
    expect(drafts.fresh(conversation, agent.id)).to include('id' => draft_record['id'])

    wa_channel.update_column( # rubocop:disable Rails/SkipsModelValidations
      :message_templates,
      [{ 'name' => 'promo  v1', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' }]
    )

    result = service.perform
    expect(result.body).to include(status: 'queued')
    expect(result.body[:cached]).to be_nil
  end

  it 'anchors last_message_id only on inboxes visible to the requesting regular agent' do
    restricted_inbox = create(:inbox, account: account)
    InboxMember.find_or_create_by!(user: agent, inbox: inbox)
    InboxMember.where(user: agent, inbox: restricted_inbox).delete_all
    restricted_conv = create(:conversation, account: account, inbox: restricted_inbox, contact: conversation.contact)
    thread = create(:communication_thread, account: account, contact: conversation.contact)
    create(:communication_thread_conversation, communication_thread: thread, conversation: conversation)
    create(:communication_thread_conversation, communication_thread: thread, conversation: restricted_conv)
    conversation.association(:communication_thread_conversation).reset
    conversation.association(:communication_thread).reset

    visible = create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, content: 'Доступное')
    create(:message, account: account, inbox: restricted_inbox, conversation: restricted_conv, message_type: :incoming, content: 'Закрытое')

    body = service.perform.body
    record = Captain::ReplySuggestion::RequestStore.fetch_raw(body[:suggestion_request_id])
    expect(record['last_message_id']).to eq(visible.id)
    expect(record['based_on_message_id']).to eq(visible.id)
    expect(body[:stale]).to be(false)
  end

  it 'keeps prefetched draft cached: true and stale: false when a newer hidden incoming exists in an inaccessible linked inbox' do
    account.update!(shadow_training_settings: { mode: 'custom', percentage: 100 })
    restricted_inbox = create(:inbox, account: account)
    InboxMember.find_or_create_by!(user: agent, inbox: inbox)
    InboxMember.where(user: agent, inbox: restricted_inbox).delete_all
    restricted_conv = create(:conversation, account: account, inbox: restricted_inbox, contact: conversation.contact)
    thread = create(:communication_thread, account: account, contact: conversation.contact)
    create(:communication_thread_conversation, communication_thread: thread, conversation: conversation)
    create(:communication_thread_conversation, communication_thread: thread, conversation: restricted_conv)
    conversation.association(:communication_thread_conversation).reset
    conversation.association(:communication_thread).reset

    visible = create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, content: 'Видимый вопрос')
    create(:message, account: account, inbox: restricted_inbox, conversation: restricted_conv, message_type: :incoming, content: 'Скрытый вопрос')

    prefetched = service.perform(background: true, inbound_message: visible)
    store = Captain::ReplySuggestion::RequestStore
    bg_record = store.fetch_raw(prefetched.body[:suggestion_request_id])
    finished = store.finish!(bg_record, status: 'draft', result: { 'message' => 'Черновик по видимому', 'pending_actions' => [] })
    Captain::ReplySuggestion::RequestLocks.release!(bg_record)
    Captain::ReplySuggestion::BackgroundDraft.store(
      finished, calendar: finished['calendar_stamp'], last_message_id: visible.id, history_stamp: finished['history_stamp'], user: agent
    )

    manual = service.perform
    expect(manual.body).to include(status: 'draft', cached: true, stale: false)
    presented = Captain::ReplySuggestion::StatePresenter.new(store.fetch_raw(manual.body[:suggestion_request_id])).as_json
    expect(presented).to include(stale: false)
  end
end
