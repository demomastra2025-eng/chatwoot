require 'rails_helper'

RSpec.describe Telephony::AiVoice::ToolDispatchService do
  describe '.catalog' do
    let(:account) { create(:account) }
    let(:assistant) { create(:captain_assistant, account: account) }

    it 'bounds Captain discovery without interrupting local tool loading' do
      stub_const("#{described_class}::VOICE_CONTEXT_CAPTAIN_CATALOG_TIMEOUT_SECONDS", 0.001)
      allow(Captain::Mcp::ToolCatalog).to receive(:with_runtime_cache).and_call_original
      allow(Captain::Mcp::ToolCatalog).to receive(:without_discovery).and_call_original
      enabled_servers = instance_double(ActiveRecord::Relation, exists?: true)
      allow(assistant.account.captain_mcp_servers).to receive(:enabled).and_return(enabled_servers)
      release_discovery = Queue.new
      allow(described_class).to receive(:captain_tool_catalog) do
        release_discovery.pop unless Thread.current == Thread.main
        [{ 'name' => 'faq_lookup' }]
      end

      names = described_class.catalog(captain_assistant: assistant).pluck('name')
      release_discovery << true
      described_class.send(:captain_catalog_cache_entry, assistant).dig(:discovery, :thread).join

      expect(names).to include('end_call', 'request_transfer', 'faq_lookup')
      expect(Captain::Mcp::ToolCatalog).to have_received(:with_runtime_cache).once
      expect(Captain::Mcp::ToolCatalog).to have_received(:without_discovery).once
    ensure
      release_discovery << true
    end

    it 'returns local tools without starting discovery when no MCP server is enabled' do
      allow(Captain::Mcp::ToolCatalog).to receive(:with_runtime_cache).and_call_original
      allow(Captain::Mcp::ToolCatalog).to receive(:without_discovery).and_call_original
      allow(described_class).to receive(:captain_tool_catalog).and_return([{ 'name' => 'faq_lookup' }])

      names = described_class.catalog(captain_assistant: assistant).pluck('name')

      expect(names).to include('end_call', 'request_transfer', 'faq_lookup')
      expect(Captain::Mcp::ToolCatalog).not_to have_received(:with_runtime_cache)
      expect(Captain::Mcp::ToolCatalog).to have_received(:without_discovery).once
    end

    it 'coalesces concurrent catalog builds for the same assistant' do
      allow(described_class).to receive(:captain_tool_catalog) do
        sleep 0.05
        [{ 'name' => 'faq_lookup' }]
      end

      results = Array.new(4) do
        Thread.new { described_class.catalog(captain_assistant: assistant).pluck('name') }
      end.map(&:value)

      expect(results).to all(include('end_call', 'request_transfer', 'faq_lookup'))
      expect(described_class).to have_received(:captain_tool_catalog).once
    end

    it 'reuses an in-flight discovery after the local catalog cache expires' do
      stub_const("#{described_class}::VOICE_CONTEXT_CAPTAIN_CATALOG_TIMEOUT_SECONDS", 0.001)
      stub_const("#{described_class}::VOICE_CONTEXT_CAPTAIN_CATALOG_CACHE_TTL_SECONDS", 0.0)
      allow(Captain::Mcp::ToolCatalog).to receive(:with_runtime_cache).and_call_original
      enabled_servers = instance_double(ActiveRecord::Relation, exists?: true)
      allow(assistant.account.captain_mcp_servers).to receive(:enabled).and_return(enabled_servers)
      discovery_started = Queue.new
      release_discovery = Queue.new
      allow(described_class).to receive(:captain_tool_catalog) do
        if Thread.current == Thread.main
          [{ 'name' => 'faq_lookup' }]
        else
          discovery_started << true
          release_discovery.pop
          [{ 'name' => 'mcp__calendar__availability' }]
        end
      end

      first_names = described_class.catalog(captain_assistant: assistant).pluck('name')
      discovery_started.pop
      second_names = described_class.catalog(captain_assistant: assistant).pluck('name')

      expect(first_names).to include('faq_lookup')
      expect(second_names).to include('faq_lookup')
      expect(Captain::Mcp::ToolCatalog).to have_received(:with_runtime_cache).once
      release_discovery << true
      described_class.send(:captain_catalog_cache_entry, assistant).dig(:discovery, :thread).join
    ensure
      release_discovery << true
    end

    it 'does not start another discovery when the assistant version changes while discovery is running' do
      stub_const("#{described_class}::VOICE_CONTEXT_CAPTAIN_CATALOG_TIMEOUT_SECONDS", 0.001)
      stub_const("#{described_class}::VOICE_CONTEXT_CAPTAIN_CATALOG_CACHE_TTL_SECONDS", 0.0)
      allow(assistant).to receive(:cache_key_with_version).and_return('captain/assistants/1-v1', 'captain/assistants/1-v2')
      allow(Captain::Mcp::ToolCatalog).to receive(:with_runtime_cache).and_call_original
      enabled_servers = instance_double(ActiveRecord::Relation, exists?: true)
      allow(assistant.account.captain_mcp_servers).to receive(:enabled).and_return(enabled_servers)
      discovery_started = Queue.new
      release_discovery = Queue.new
      allow(described_class).to receive(:captain_tool_catalog) do
        if Thread.current == Thread.main
          [{ 'name' => 'faq_lookup' }]
        else
          discovery_started << true
          release_discovery.pop
          [{ 'name' => 'mcp__calendar__availability' }]
        end
      end

      first_names = described_class.catalog(captain_assistant: assistant).pluck('name')
      discovery_started.pop
      second_names = described_class.catalog(captain_assistant: assistant).pluck('name')

      expect(first_names).to include('faq_lookup')
      expect(second_names).to include('faq_lookup')
      expect(Captain::Mcp::ToolCatalog).to have_received(:with_runtime_cache).once
      release_discovery << true
      described_class.send(:captain_catalog_cache_entry, assistant).dig(:discovery, :thread).join
    ensure
      release_discovery << true
    end

    it 'resolves only agent-scope Captain tools for the voice catalog' do
      allow(assistant).to receive(:voice_runtime_agent_tools).and_return([{ id: 'faq_lookup' }, { id: 'handoff' }])
      expect(assistant).not_to receive(:available_assistant_tools)

      names = described_class.catalog(captain_assistant: assistant).pluck('name')
      definition_ids = described_class.captain_tool_definitions(assistant).pluck(:id)

      expect(names).to include('faq_lookup', 'end_call')
      expect(names).not_to include('handoff')
      expect(definition_ids).to contain_exactly('faq_lookup')
    end

    it 'publishes native Captain parameter definitions to the realtime provider' do
      allow(assistant).to receive(:voice_runtime_agent_tools).and_return([{ id: 'faq_lookup' }])

      faq = described_class.catalog(captain_assistant: assistant).find { |tool| tool.fetch('name') == 'faq_lookup' }

      expect(faq.dig('parameters', 'required')).to eq(['query'])
      expect(faq.dig('parameters', 'properties', 'query')).to include(
        'type' => 'string',
        'description' => a_string_including('FAQ')
      )
      expect(faq['foreground_wait_ms']).to eq(2_800)
    end

    it 'publishes only the canonical knowledge tool when overlapping tools are selected' do
      allow(assistant).to receive(:voice_runtime_agent_tools).and_return(
        [{ id: 'faq_lookup' }, { id: 'search_documentation' }]
      )

      names = described_class.catalog(captain_assistant: assistant).pluck('name')

      expect(names).to include('faq_lookup')
      expect(names).not_to include('search_documentation')
    end

    it 'adds voice data-integrity guidance to mutating Captain tools' do
      allow(assistant).to receive(:voice_runtime_agent_tools).and_return(
        [{ id: 'create_deal' }, { id: 'add_contact_note' }]
      )

      catalog = described_class.catalog(captain_assistant: assistant).index_by { |tool| tool.fetch('name') }

      expect(catalog.dig('create_deal', 'description')).to include('actual call channel')
      expect(catalog.dig('create_deal', 'description')).to include('same turn')
      expect(catalog.dig('create_deal', 'description')).to include('choose a short neutral title')
      expect(catalog.dig('add_contact_note', 'description')).to include('explicitly confirms')
      expect(catalog.dig('add_contact_note', 'parameters', 'properties', 'voice_caller_confirmed')).to include(
        'type' => 'boolean',
        'description' => a_string_including('complete phone number')
      )
    end

    it 'publishes valid item schemas for native array parameters' do
      allow(assistant).to receive(:voice_runtime_agent_tools).and_return([{ id: 'create_deal' }])

      create_deal = described_class.catalog(captain_assistant: assistant).find { |tool| tool.fetch('name') == 'create_deal' }

      expect(create_deal.dig('parameters', 'properties', 'closing_reasons', 'items')).to eq('type' => 'string')
    end
  end

  describe '#ensure_voice_crm_source!' do
    let(:account) { create(:account) }
    let(:conversation) { create(:conversation, account: account) }
    let(:provider) { 'asterisk_analog' }
    let(:call_ref) { 'asterisk_analog:test-call' }
    let!(:call_session) do
      create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        provider: provider,
        external_call_ref: call_ref
      )
    end

    def source_guard_service(title)
      described_class.new(
        tool_name: 'create_deal',
        payload: {
          account_id: account.id,
          call_ref: call_session.external_call_ref,
          arguments: { title: title }
        }
      )
    end

    it 'rejects an unrelated messaging source on a phone call' do
      expect { source_guard_service('Лид из Telegram: клиент').send(:ensure_voice_crm_source!) }
        .to raise_error(Telephony::Error) { |error| expect(error.code).to eq('VOICE_CRM_SOURCE_MISMATCH') }
    end

    it 'allows a source-neutral deal title on a phone call' do
      expect(source_guard_service('Входящий телефонный звонок').send(:ensure_voice_crm_source!)).to be_nil
    end

    context 'when the call uses WhatsApp voice' do
      let(:provider) { 'whatsapp_cloud' }
      let(:call_ref) { 'whatsapp:test-call' }

      it 'allows the matching WhatsApp source' do
        expect(source_guard_service('Лид из WhatsApp: клиент').send(:ensure_voice_crm_source!)).to be_nil
      end
    end
  end

  describe '#captain_tool_result_envelope' do
    subject(:service) { described_class.new(tool_name: 'update_deal', payload: {}) }

    it 'keeps successful Captain output backward compatible' do
      expect(service.send(:captain_tool_result_envelope, '{"action":"update_deal"}')).to eq(
        action: 'captain_tool',
        tool_name: 'update_deal',
        result: '{"action":"update_deal"}'
      )
    end

    it 'promotes Captain error strings to a typed non-retryable business failure' do
      result = service.send(
        :captain_tool_result_envelope,
        Captain::ToolResult.failure_output(error: ArgumentError.new('target is ambiguous'), retryable: false)
      )

      expect(result).to include(
        status: 'failed',
        error: 'captain_tool_business_failed',
        code: 'CAPTAIN_TOOL_BUSINESS_FAILED',
        retryable: false,
        message: a_string_including('target is ambiguous')
      )
    end
  end

  describe 'selected deal context' do
    let(:account) { create(:account) }
    let(:contact) { create(:contact, account: account) }
    let(:conversation) { create(:conversation, account: account, contact: contact) }
    let!(:call_session) do
      create(
        :telephony_call_session,
        account: account,
        contact: contact,
        conversation: conversation,
        inbox: conversation.inbox,
        external_call_ref: 'selected-deal-context'
      )
    end
    let(:deal) { create(:crm_deal, account: account) }

    def selected_deal_service(tool_name)
      described_class.new(
        tool_name: tool_name,
        payload: {
          account_id: account.id,
          call_ref: call_session.external_call_ref,
          arguments: {}
        }
      )
    end

    it 'persists one unambiguous search result with call and tenant scope' do
      result = JSON.generate(total_count: 1, deals: [{ id: deal.id, title: deal.title }])

      service = selected_deal_service('search_deals')
      attempt = service.send(:begin_selected_deal_attempt!)
      service.send(:finalize_selected_deal_attempt!, attempt, result)

      expect(call_session.reload.metadata['captain_selected_deal']).to include(
        'deal_id' => deal.id,
        'account_id' => account.id,
        'conversation_id' => conversation.id,
        'contact_id' => contact.id,
        'source_tool' => 'search_deals',
        'selected_at' => be_present
      )
    end

    it 'invalidates an older selection when a newer search is ambiguous' do
      call_session.update!(metadata: { 'captain_selected_deal' => { 'deal_id' => deal.id } })
      result = JSON.generate(total_count: 2, deals: [{ id: deal.id }, { id: deal.id + 1 }])

      service = selected_deal_service('search_deals')
      attempt = service.send(:begin_selected_deal_attempt!)
      service.send(:finalize_selected_deal_attempt!, attempt, result)

      expect(call_session.reload.metadata).not_to have_key('captain_selected_deal')
    end

    it 'invalidates an older selection when a newer selection attempt fails' do
      call_session.update!(metadata: { 'captain_selected_deal' => { 'deal_id' => deal.id } })
      service = selected_deal_service('search_deals')
      attempt = service.send(:begin_selected_deal_attempt!)

      expect(call_session.reload.metadata).not_to have_key('captain_selected_deal')
      service.send(:finalize_selected_deal_attempt!, attempt, nil)
      expect(call_session.reload.metadata).not_to have_key('captain_selected_deal')
    end

    it 'keeps selection invalidated when tool construction fails before execution' do
      call_session.update!(metadata: { 'captain_selected_deal' => { 'deal_id' => deal.id } })
      service = selected_deal_service('search_deals')
      allow(service).to receive(:ensure_voice_crm_source!)
      allow(service).to receive(:captain_tool_definition).and_return({})
      allow(Captain::ToolCatalog).to receive(:build_tool).and_return(nil)

      expect { service.send(:perform_captain_tool) }
        .to raise_error(Telephony::AiVoice::ToolDispatchService::UnknownToolError)
      expect(call_session.reload.metadata).not_to have_key('captain_selected_deal')
    end

    it 'does not let an older late result overwrite a newer ambiguous attempt' do
      service = selected_deal_service('search_deals')
      older_attempt = service.send(:begin_selected_deal_attempt!)
      newer_attempt = service.send(:begin_selected_deal_attempt!)
      successful_result = JSON.generate(total_count: 1, deals: [{ id: deal.id }])

      service.send(:finalize_selected_deal_attempt!, newer_attempt, JSON.generate(total_count: 0, deals: []))
      service.send(:finalize_selected_deal_attempt!, older_attempt, successful_result)

      expect(call_session.reload.metadata).not_to have_key('captain_selected_deal')
    end

    it 'does not create a selection from a parseable failed payload' do
      service = selected_deal_service('get_deal')
      attempt = service.send(:begin_selected_deal_attempt!)
      failed_result = JSON.generate(status: 'failed', error: 'not_found', deal: { id: deal.id })

      service.send(:finalize_selected_deal_attempt!, attempt, failed_result)

      expect(call_session.reload.metadata).not_to have_key('captain_selected_deal')
    end

    it 'atomically claims the one-use selection before an update' do
      call_session.update!(metadata: { 'captain_selected_deal' => { 'deal_id' => deal.id } })

      first_claim = selected_deal_service('update_deal').send(:claim_selected_deal_context!)
      second_claim = selected_deal_service('update_deal').send(:claim_selected_deal_context!)

      expect(first_claim).to eq('deal_id' => deal.id)
      expect(second_claim).to be_nil
      expect(call_session.reload.metadata).not_to have_key('captain_selected_deal')
    end
  end

  describe '#captain_tool_arguments' do
    let(:account) { create(:account) }
    let(:conversation) { create(:conversation, account: account) }
    let!(:call_session) do
      create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        provider: 'asterisk_analog',
        external_call_ref: 'asterisk_analog:phone-guard'
      )
    end

    def phone_guard_service(arguments)
      described_class.new(
        tool_name: 'add_contact_note',
        payload: { account_id: account.id, call_ref: call_session.external_call_ref, arguments: arguments }
      )
    end

    it 'rejects an incomplete phone number even when confirmation is asserted' do
      service = phone_guard_service(content: 'Телефон клиента: +7 708 34', voice_caller_confirmed: true)

      expect { service.send(:captain_tool_arguments) }
        .to raise_error(Telephony::Error) { |error| expect(error.code).to eq('VOICE_CRM_PHONE_INCOMPLETE') }
    end

    it 'requires explicit caller confirmation for a complete phone number' do
      service = phone_guard_service(content: 'Телефон клиента: +7 708 123 45 67')

      expect { service.send(:captain_tool_arguments) }
        .to raise_error(Telephony::Error) { |error| expect(error.code).to eq('VOICE_CRM_PHONE_CONFIRMATION_REQUIRED') }
    end

    it 'passes only native tool arguments after a complete confirmed number' do
      service = phone_guard_service(content: 'Телефон клиента: +7 708 123 45 67', voice_caller_confirmed: true)

      expect(service.send(:captain_tool_arguments)).to eq(content: 'Телефон клиента: +7 708 123 45 67')
    end
  end

  describe '#captain_runtime_state' do
    let(:account) { create(:account, captain_runtime: { 'assistant_thinking_effort' => 'low' }) }
    let(:whatsapp_channel) do
      create(
        :channel_whatsapp,
        account: account,
        provider: 'whatsapp_cloud',
        provider_config: { 'ai_voice_enabled' => true },
        sync_templates: false,
        validate_provider_config: false
      )
    end
    let(:inbox) { whatsapp_channel.inbox }
    let(:conversation) { create(:conversation, account: account, inbox: inbox) }
    let(:assistant) { create(:captain_assistant, account: account) }
    let(:call_session) do
      create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        inbox: inbox,
        number_binding: nil,
        external_call_ref: 'whatsapp:wacid-test-call'
      )
    end

    before do
      create(:captain_inbox, inbox: inbox, captain_assistant: assistant)
    end

    it 'holds the shared assignment fence while yielding the current assistant' do
      service = described_class.new(
        tool_name: 'faq_lookup',
        payload: { account_id: account.id, call_ref: call_session.external_call_ref, arguments: {} }
      )

      expect(Telephony::AiVoice::AssistantAssignmentLock).to receive(:with_lock!).with(inbox.id).and_call_original

      service.with_captain_assistant_assignment_lock do |assistant_id|
        expect(assistant_id).to eq(assistant.id)
      end
    end

    it 'uses lightweight runtime preferences instead of full captain preferences for Captain tools' do
      service = described_class.new(
        tool_name: 'faq_lookup',
        payload: {
          account_id: account.id,
          call_ref: call_session.external_call_ref,
          arguments: {}
        }
      )
      resolved_account = service.send(:account)

      expect(resolved_account).not_to receive(:captain_preferences)
      expect(resolved_account).to receive(:captain_runtime_preferences).and_call_original

      state = service.send(:captain_runtime_state)

      expect(state[:captain_runtime]['assistant_thinking_effort']).to eq('low')
    end

    it 'does not build unrelated conversation prompt context for realtime FAQ lookup' do
      service = described_class.new(
        tool_name: 'faq_lookup',
        payload: {
          account_id: account.id,
          call_ref: call_session.external_call_ref,
          arguments: {}
        }
      )

      expect(Captain::ContextFields).not_to receive(:runtime_state_for)
      expect(assistant).not_to receive(:prompt_context_state)

      state = service.send(:captain_runtime_state)

      expect(state).to include(account_id: account.id, assistant_id: assistant.id, source: 'voice_ai')
      expect(state[:conversation]).to include(id: conversation.id, display_id: conversation.display_id)
      expect(state).not_to have_key(:prompt_context)
    end

    it 'keeps another clinical patient out of the eager state for native Captain tools' do
      account.enable_features!('scheduling')
      assistant.update!(usage_mode: 'external_agent')
      own = create(:scheduling_appointment, account: account, contact: conversation.contact,
                                            starts_at: 2.hours.from_now, ends_at: 150.minutes.from_now)
      child = create(:contact, account: account)
      create(:scheduling_appointment, account: account, contact: conversation.contact, patient_contact: child,
                                      conversation: conversation, starts_at: 10.minutes.from_now, ends_at: 40.minutes.from_now,
                                      client_comment: 'Private child clinical comment')
      service = described_class.new(
        tool_name: 'list_my_appointments',
        payload: { account_id: account.id, call_ref: call_session.external_call_ref, arguments: {} }
      )

      state = service.send(:captain_runtime_state)

      expect(state.dig(:appointment, :id)).to eq(own.id)
      expect(state.fetch(:appointment).keys).to contain_exactly(:id, :resource_name, :start_date, :start_time, :status, :summary)
      summary = state.dig(:appointment, :summary)
      expect(summary).to include(shown: 1, total: 1, scope: { kind: 'current_contact', contact_id: conversation.contact_id })
      expect(summary[:groups].flat_map { |group| group[:items].pluck(:id) }).to eq([own.id])
      expect(state.to_json).not_to include('Private child clinical comment')
    end
  end

  describe '#with_captain_assistant_assignment_lock' do
    let(:account) { create(:account) }
    let(:inbox) { create_voice_inbox(account) }
    let(:conversation) { create(:conversation, account: account, inbox: inbox) }
    let(:call_session) do
      create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        inbox: inbox,
        number_binding: nil,
        external_call_ref: 'asterisk_analog:assignment-snapshot'
      )
    end

    def create_thread_conversation(thread:, inbox:)
      contact_inbox = create(:contact_inbox, contact: thread.contact, inbox: inbox)
      target = create(
        :conversation,
        account: account,
        inbox: inbox,
        contact: thread.contact,
        contact_inbox: contact_inbox
      )
      link = CommunicationThreadConversation.find_by!(account_id: account.id, conversation_id: target.id)
      link.update!(
        communication_thread: thread,
        inbox: inbox,
        contact_inbox: contact_inbox,
        primary: CommunicationThreadConversation.where(communication_thread_id: thread.id).where.not(id: link.id).none?
      )
      target.association(:communication_thread_conversation).reset
      target.association(:communication_thread).reset
      target
    end

    it 'uses the conversation-first transaction lock path for conversation, confirmation, and contact-merge mutations' do
      tool_ids = described_class::CONVERSATION_MUTATING_TOOL_IDS
      tool_ids.each do |tool_id|
        service = described_class.new(
          tool_name: tool_id,
          payload: { account_id: account.id, call_ref: call_session.external_call_ref, arguments: {} }
        )
        acquired_inboxes = []
        allow(Telephony::AiVoice::AssistantAssignmentLock).to receive(:acquire!).and_wrap_original do |original, inbox_id|
          acquired_inboxes << inbox_id
          original.call(inbox_id)
        end

        service.with_captain_assistant_assignment_lock { |_assistant_id| true }

        expect(acquired_inboxes).to include(inbox.id), "#{tool_id} did not take the transaction-scoped assignment lock"
      end
    end

    it 'includes an explicit account-scoped target conversation in the lock set' do
      target_conversation = create(:conversation, account: account, inbox: create(:inbox, account: account))
      service = described_class.new(
        tool_name: 'assign_conversation',
        payload: {
          account_id: account.id,
          call_ref: call_session.external_call_ref,
          arguments: { conversation_id: target_conversation.display_id }
        }
      )

      expect(service.send(:conversation_mutation_conversation_ids)).to contain_exactly(conversation.id, target_conversation.id)
    end

    it 'resolves a colliding conversation display ID before a primary key like native Captain tools' do
      primary_key_conversation = create(:conversation, account: account, inbox: inbox)
      display_id_conversation = create(:conversation, account: account, inbox: inbox)
      primary_key_conversation.update_column(:display_id, 2_000_000 + primary_key_conversation.id) # rubocop:disable Rails/SkipsModelValidations
      display_id_conversation.update_column(:display_id, primary_key_conversation.id) # rubocop:disable Rails/SkipsModelValidations
      service = described_class.new(
        tool_name: 'add_private_note',
        payload: {
          account_id: account.id,
          call_ref: call_session.external_call_ref,
          arguments: { conversation_id: primary_key_conversation.id }
        }
      )

      expect(service.send(:voice_target_conversation, primary_key_conversation.id)).to eq(display_id_conversation)
      expect(service.send(:conversation_mutation_conversation_ids))
        .to contain_exactly(conversation.id, display_id_conversation.id)
    end

    it 'includes every account conversation on a mergee contact in the pre-action lock set' do
      base_contact = create(:contact, account: account)
      mergee_contact = create(:contact, account: account)
      mergee_inbox = create(:inbox, account: account)
      mergee_conversation = create(:conversation, account: account, inbox: mergee_inbox, contact: mergee_contact)
      service = described_class.new(
        tool_name: 'merge_contacts',
        payload: {
          account_id: account.id,
          call_ref: call_session.external_call_ref,
          arguments: { base_contact_id: base_contact.id, mergee_contact_id: mergee_contact.id }
        }
      )

      expect(service.send(:conversation_mutation_conversation_ids))
        .to contain_exactly(conversation.id, mergee_conversation.id)
    end

    it 'locks the account-scoped conversation attached to a native message target' do
      target_conversation = create(:conversation, account: account, inbox: create(:inbox, account: account))
      target_message = create(
        :message,
        account: account,
        inbox: target_conversation.inbox,
        conversation: target_conversation,
        message_type: :outgoing,
        content: 'Existing message'
      )
      service = described_class.new(
        tool_name: 'edit_message',
        payload: {
          account_id: account.id,
          call_ref: call_session.external_call_ref,
          arguments: { message_id: target_message.id }
        }
      )

      expect(service.send(:conversation_mutation_conversation_ids))
        .to contain_exactly(conversation.id, target_conversation.id)
    end

    it 'locks every account conversation linked to an explicit communication thread target' do
      target_inbox = create(:inbox, account: account)
      target_contact_inbox = create(:contact_inbox, contact: conversation.contact, inbox: target_inbox)
      target_conversation = create(
        :conversation,
        account: account,
        inbox: target_inbox,
        contact: conversation.contact,
        contact_inbox: target_contact_inbox
      )
      thread = create(:communication_thread, account: account, contact: conversation.contact)
      create(
        :communication_thread_conversation,
        communication_thread: thread,
        conversation: target_conversation,
        account: account,
        inbox: target_inbox,
        contact_inbox: target_contact_inbox
      )
      service = described_class.new(
        tool_name: 'send_message_to_conversation',
        payload: {
          account_id: account.id,
          call_ref: call_session.external_call_ref,
          arguments: { communication_thread_id: thread.id, content: 'Reply' }
        }
      )

      expect(service.send(:conversation_mutation_conversation_ids))
        .to contain_exactly(conversation.id, target_conversation.id)
    end

    it 'locks the linked conversations for a colliding display ID before a primary key' do
      account.enable_features!('communication_threads')
      primary_key_thread = conversation.communication_thread || create(:communication_thread, account: account, contact: conversation.contact)
      display_id_thread = create(:communication_thread, account: account)
      primary_key_thread.update_column(:display_id, 2_000_000 + primary_key_thread.id) # rubocop:disable Rails/SkipsModelValidations
      display_id_thread.update_column(:display_id, primary_key_thread.id) # rubocop:disable Rails/SkipsModelValidations

      primary_inbox = create(:inbox, account: account)
      display_inbox = create(:inbox, account: account)
      create_thread_conversation(thread: primary_key_thread, inbox: primary_inbox)
      create_thread_conversation(thread: display_id_thread, inbox: display_inbox)
      service = described_class.new(
        tool_name: 'send_message_to_conversation',
        payload: {
          account_id: account.id,
          call_ref: call_session.external_call_ref,
          arguments: { communication_thread_id: primary_key_thread.id, content: 'Reply' }
        }
      )
      acquired_inboxes = []
      allow(Telephony::AiVoice::AssistantAssignmentLock).to receive(:acquire!).and_wrap_original do |original, inbox_id|
        acquired_inboxes << inbox_id
        original.call(inbox_id)
      end

      expect(service.send(:voice_target_communication_thread, primary_key_thread.id, conversation))
        .to eq(display_id_thread)
      service.with_captain_assistant_assignment_lock { |_assistant_id| true }

      expect(acquired_inboxes).to include(display_inbox.id)
      expect(acquired_inboxes).not_to include(primary_inbox.id)
    end

    it 'keeps a missing assignment stable after the lock is released' do
      service = described_class.new(
        tool_name: 'create_note',
        payload: { account_id: account.id, call_ref: call_session.external_call_ref, arguments: {} }
      )

      service.with_captain_assistant_assignment_lock do |assistant_id|
        expect(assistant_id).to be_nil
      end
      assistant = create(:captain_assistant, account: account)
      create(:captain_inbox, inbox: inbox, captain_assistant: assistant)
      assignment_inbox = service.send(:assignment_inbox)
      assignment_inbox.association(:captain_inbox).reset
      assignment_inbox.association(:captain_assistant).reset

      expect(service.captain_assistant_id).to be_nil
    end
  end

  describe '#perform end_call' do
    let(:account) { create(:account) }
    let(:provider) { double('provider', terminate_call: true) }
    let(:media_client) { instance_double(Whatsapp::MediaServerClient, terminate_session: true) }
    let(:whatsapp_call) do
      create(
        :call,
        account: account,
        status: 'in_progress',
        provider_call_id: 'wacid.IhggMDBENkUxMUQ3QTNGMzZGMjE0QjVBMTA0QUYwNzM0MjUcGAs3NzA4MDA4NzQyMRUCABUIAA==',
        media_session_id: 'sess_20260520062333_1'
      )
    end
    let(:call_session) do
      create(
        :telephony_call_session,
        account: account,
        conversation: whatsapp_call.conversation,
        inbox: whatsapp_call.inbox,
        contact: whatsapp_call.contact,
        number_binding: nil,
        provider: 'whatsapp_cloud',
        external_call_ref: "whatsapp:#{whatsapp_call.provider_call_id}",
        status: 'in_progress',
        metadata: {
          'ai_voice' => {
            'transport' => 'whatsapp_cloud',
            'media_session_id' => whatsapp_call.media_session_id
          },
          'whatsapp_cloud' => {
            'provider_call_id' => whatsapp_call.provider_call_id
          }
        }
      )
    end

    before do
      allow_any_instance_of(Channel::Whatsapp).to receive(:provider_service).and_return(provider)
      allow(Whatsapp::MediaServerClient).to receive(:new).and_return(media_client)
      allow(ActionCable.server).to receive(:broadcast)
    end

    it 'terminates the WhatsApp provider call and media-server session, not just local UI state' do
      result = described_class.new(
        tool_name: 'end_call',
        payload: {
          account_id: account.id,
          call_ref: call_session.external_call_ref,
          arguments: {
            ended_by: 'user',
            reason: 'user requested to end the call'
          }
        }
      ).perform

      expect(result).to include(action: 'end_call', status: 'completed', transport_terminate_requested: true)
      expect(provider).to have_received(:terminate_call).with(whatsapp_call.provider_call_id).once
      expect(media_client).to have_received(:terminate_session).with(whatsapp_call.media_session_id).once
      expect(call_session.reload).to have_attributes(
        status: 'completed',
        ended_by: 'user',
        end_reason: 'user requested to end the call'
      )
      expect(whatsapp_call.reload.status).to eq('completed')
    end

    it 'does not terminate an unrelated WhatsApp call when a non-WhatsApp call ref collides' do
      unrelated_provider_call_id = 'shared-call-ref-1'
      unrelated_whatsapp_call = create(
        :call,
        account: account,
        status: 'in_progress',
        provider_call_id: unrelated_provider_call_id,
        media_session_id: 'unrelated-media-session'
      )
      fonoster_session = create(
        :telephony_call_session,
        account: account,
        conversation: create(:conversation, account: account),
        provider: 'sipuni',
        external_call_ref: unrelated_provider_call_id,
        status: 'in_progress',
        metadata: {}
      )

      result = described_class.new(
        tool_name: 'end_call',
        payload: {
          account_id: account.id,
          call_ref: fonoster_session.external_call_ref,
          arguments: { reason: 'caller requested hangup' }
        }
      ).perform

      expect(result).to include(action: 'end_call', status: 'completed', transport_terminate_requested: false)
      expect(provider).not_to have_received(:terminate_call)
      expect(media_client).not_to have_received(:terminate_session)
      expect(fonoster_session.reload).to have_attributes(status: 'completed', end_reason: 'caller requested hangup')
      expect(unrelated_whatsapp_call.reload.status).to eq('in_progress')
    end

    it 'serializes stale end_call dispatches and preserves the first terminal outcome' do
      first_dispatch = described_class.new(
        tool_name: 'end_call',
        payload: {
          account_id: account.id,
          call_ref: call_session.external_call_ref,
          arguments: { ended_by: 'ai_agent', reason: 'first terminal reason' }
        }
      )
      stale_dispatch = described_class.new(
        tool_name: 'end_call',
        payload: {
          account_id: account.id,
          call_ref: call_session.external_call_ref,
          arguments: { ended_by: 'user', reason: 'stale overwrite' }
        }
      )
      stale_dispatch.send(:call_session)

      first_dispatch.perform

      expect { stale_dispatch.perform }.to raise_error(Telephony::Error) do |error|
        expect(error.code).to eq('CALL_SESSION_TERMINAL')
      end
      expect(provider).to have_received(:terminate_call).with(whatsapp_call.provider_call_id).once
      expect(media_client).to have_received(:terminate_session).with(whatsapp_call.media_session_id).once
      expect(call_session.reload).to have_attributes(
        status: 'completed',
        ended_by: 'ai_agent',
        end_reason: 'first terminal reason'
      )
    end
  end

  describe '#perform request_transfer' do
    let(:account) { create(:account) }
    let(:inbox) { create_voice_inbox(account) }
    let(:number_binding) { create(:telephony_number_binding, account: account, inbox: inbox) }
    let(:assistant) { create(:captain_assistant, account: account) }
    let(:conversation) { create(:conversation, account: account, inbox: inbox, status: 'pending') }
    let(:call_session) do
      create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        inbox: inbox,
        number_binding: number_binding,
        external_call_ref: 'manager-handoff-call',
        status: 'in_progress'
      )
    end
    let(:routing_policy) do
      create(
        :telephony_routing_policy,
        account: account,
        number_binding: number_binding,
        operator_agent_aor: nil,
        ai_voice_settings: voice_settings
      )
    end
    let(:voice_settings) do
      {
        'manager_handoff_mode' => 'callback',
        'callback_message' => 'Наш менеджер вам перезвонит.'
      }
    end

    before do
      routing_policy
      create(:captain_inbox, inbox: inbox, captain_assistant: assistant)
    end

    it 'uses the native Captain handoff and returns a callback terminal action without a SIP target' do
      result = described_class.new(
        tool_name: 'request_transfer',
        payload: {
          account_id: account.id,
          call_ref: call_session.external_call_ref,
          arguments: { reason: 'Клиент попросил связаться с менеджером' }
        }
      ).perform

      expect(result).to include(
        action: 'callback_handoff',
        status: 'accepted',
        message: 'Наш менеджер вам перезвонит.'
      )
      expect(conversation.reload).to have_attributes(status: 'open')
      expect(conversation.waiting_since).to be_present
      expect(conversation.messages.last).to have_attributes(
        private: true,
        content: 'Клиент попросил связаться с менеджером'
      )

      expect do
        described_class.new(
          tool_name: 'request_transfer',
          payload: {
            account_id: account.id,
            call_ref: call_session.external_call_ref,
            arguments: { reason: 'Повторный вызов' }
          }
        ).perform
      end.not_to(change { conversation.messages.count })
    end

    it 'excludes request_transfer from the catalog when manager handoff is disabled' do
      catalog = described_class.catalog(voice_settings: { 'manager_handoff_mode' => 'disabled' })
      tool_names = catalog.map { |tool| tool.fetch('name') }

      expect(tool_names).not_to include('request_transfer')
      expect(tool_names).to include('end_call')
    end

    context 'when live transfer has no configured target' do
      let(:voice_settings) do
        {
          'manager_handoff_mode' => 'live_transfer',
          'transfer_failure_mode' => 'callback',
          'transfer_failure_message' => 'Соединить не удалось. Менеджер вам перезвонит.'
        }
      end

      it 'falls back to the already-created native manager handoff' do
        result = described_class.new(
          tool_name: 'request_transfer',
          payload: {
            account_id: account.id,
            call_ref: call_session.external_call_ref,
            arguments: { reason: 'Нужен специалист' }
          }
        ).perform

        expect(result).to include(
          action: 'callback_handoff',
          fallback_from: 'transfer',
          message: 'Соединить не удалось. Менеджер вам перезвонит.'
        )
        expect(conversation.reload.status).to eq('open')
      end
    end

    context 'when a missing live-transfer target must end the call' do
      let(:voice_settings) do
        {
          'manager_handoff_mode' => 'live_transfer',
          'transfer_failure_mode' => 'end_call',
          'transfer_failure_message' => 'Соединить не удалось. Завершаю звонок.'
        }
      end

      it 'returns an announced end-call action instead of raising a target error' do
        result = described_class.new(
          tool_name: 'request_transfer',
          payload: {
            account_id: account.id,
            call_ref: call_session.external_call_ref,
            arguments: { reason: 'Нужен специалист' }
          }
        ).perform

        expect(result).to include(
          action: 'end_call',
          fallback_from: 'transfer',
          message: 'Соединить не удалось. Завершаю звонок.'
        )
      end
    end
  end

  describe 'PII boundary for external HTTP custom tools vs internal voice tools' do
    let(:account) { create(:account) }
    let(:voice_channel) { create(:channel_voice, :sipuni, account: account) }
    let(:conversation) { create(:conversation, account: account, inbox: voice_channel.inbox) }
    let(:number_binding) do
      Telephony::NumberBinding.sync_from_voice_channel!(voice_channel)
      voice_channel.inbox.reload.telephony_number_binding
    end
    let(:call_session) do
      create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        inbox: voice_channel.inbox,
        number_binding: number_binding,
        external_call_ref: 'custom-http-pii-boundary-call',
        status: 'in_progress'
      )
    end

    it 'never unmasks phone or IIN tokens when dispatching an external HTTP custom tool' do
      custom_tool = create(
        :captain_custom_tool,
        :with_post,
        account: account,
        slug: 'custom_external_booking_lookup',
        title: 'External booking lookup',
        endpoint_url: 'https://example.com/bookings',
        request_template: '{ "phone": "{{ phone }}", "iin": "{{ iin }}" }',
        response_template: 'Booking: {{ response.status }}',
        param_schema: [
          { 'name' => 'phone', 'type' => 'string', 'description' => 'Phone', 'required' => true },
          { 'name' => 'iin', 'type' => 'string', 'description' => 'IIN', 'required' => true }
        ]
      )
      assistant = create(
        :captain_assistant,
        account: account,
        description: "Use [Lookup](tool://#{custom_tool.slug}).",
        config: { tool_access: { agent: { enabled: true, tool_ids: [custom_tool.slug] } } }
      )
      create(:captain_inbox, captain_assistant: assistant, inbox: voice_channel.inbox)

      captured_body = nil
      stub_request(:post, 'https://example.com/bookings').to_return do |req|
        captured_body = req.body
        { status: 200, body: { status: 'ok' }.to_json, headers: { 'Content-Type' => 'application/json' } }
      end

      v_scope_id = Llm::IinTokenVault.voice_scope_id(call_session)
      phone_token = nil
      iin_token = nil
      Llm::PiiSessionPseudonymizer.with_session_scope(
        account_id: account.id, scope_id: v_scope_id, conversation: conversation, contact: conversation.contact
      ) do
        phone_token = Llm::PiiSessionPseudonymizer.mask_text('+77075551122')
        iin_token = Llm::IinTokenVault.tokenize(account_id: account.id, scope_id: v_scope_id, iin: '940720300129')
        described_class.new(
          tool_name: custom_tool.slug,
          payload: {
            account_id: account.id,
            call_ref: call_session.external_call_ref,
            arguments: { phone: phone_token, iin: iin_token },
            pii_token_map: {
              phone_token => '+77075551122',
              iin_token => '940720300129'
            }
          }
        ).perform
      end

      expect(captured_body).to include(phone_token, iin_token)
      expect(captured_body).not_to include('7075551122', '940720300129')
    end
  end
end
