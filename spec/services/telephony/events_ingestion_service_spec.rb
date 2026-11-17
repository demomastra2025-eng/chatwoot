require 'rails_helper'

RSpec.describe Telephony::EventsIngestionService do
  describe '#perform' do
    let(:account) { create(:account) }
    let(:payload) do
      {
        event_key: 'evt-retry-1',
        account_id: account.id.to_s,
        call_ref: 'call-retry-1',
        event: 'answered',
        status: 'answered',
        direction: 'FROM_PSTN'
      }
    end
    let(:service) { described_class.new(payload: payload) }
    let!(:existing_call_session) do
      create(
        :telephony_call_session,
        account: account,
        external_call_ref: 'call-retry-1',
        direction: 'inbound',
        status: 'ringing',
        metadata: { 'existing' => true }
      )
    end

    hidden_numbers = %w[unknown anonymous <unknown> not-a-phone]
    %w[inbound outbound].each do |direction|
      hidden_numbers.each do |hidden_number|
        it "ingests #{direction} #{hidden_number} without persisting an invalid contact phone" do
          connection = create(:telephony_provider_connection, account: account, provider_kind: 'wazo')
          channel = create(:channel_voice, account: account, provider: 'wazo', phone_number: '+19995550110',
                                           provider_config: { number_ref: 'synthetic-hidden-did', provider_connection_id: connection.id })
          ref = "synthetic-hidden-#{direction}"
          event_payload = {
            account_id: account.id, inbox_id: channel.inbox.id, provider: 'wazo', direction: direction,
            call_ref: ref, event_key: "#{ref}-ringing", event: 'ringing', status: 'ringing',
            from_number: direction == 'inbound' ? hidden_number : channel.phone_number,
            to_number: direction == 'outbound' ? hidden_number : channel.phone_number
          }
          session = described_class.new(payload: event_payload).perform

          expect(session.contact.phone_number).to be_nil
          expect(session.conversation.contact_inbox.source_id).to start_with('voice-anonymous:')
          expect(account.telephony_events.find_by!(event_key: event_payload[:event_key])).to be_processed
          expect { described_class.new(payload: event_payload).perform }.not_to change(account.contacts, :count)
        end
      end
    end

    it 'upgrades an anonymous conversation when a later event identifies the caller' do
      contact = create(:contact, account: account, phone_number: '+77011234567')
      prior = create(:conversation, account: account, contact: contact)
      real_thread = Conversations::CommunicationThreadResolver.new(conversation: prior).perform
      channel = create(:channel_voice, :sipuni, account: account, phone_number: '+77070001001')
      event = { account_id: account.id, inbox_id: channel.inbox.id, provider: 'sipuni', direction: 'inbound',
                call_ref: 'late-caller-id', event_key: 'late-caller-ringing', event: 'ringing', status: 'ringing',
                from_number: 'unknown', to_number: channel.phone_number }
      session = described_class.new(payload: event).perform
      conversation_id = session.conversation_id
      expect(session.conversation.contact_inbox.source_id).to start_with('voice-anonymous:')
      result = described_class.new(payload: event.merge(event_key: 'late-caller-answered', event: 'answered', status: 'answered',
                                                        from_number: '0077011234567')).perform
      expect(result.reload.contact).to eq(contact)
      expect(result.conversation_id).to eq(conversation_id)
      expect(result.conversation.reload.communication_thread).to eq(real_thread)
      expect(result.conversation.contact_inbox.source_id).to eq('+77011234567')
    end

    it 'preserves completed structured transcription on later voice event sync' do
      existing_call_session.update!(metadata: {
                                      'recording' => { 'transcription' => {
                                        'status' => 'completed', 'text' => '[00:02] Сотрудник: Добрый день',
                                        'transcript_items' => [{ 'speaker' => 'operator', 'timestamp' => '00:02', 'text' => 'Добрый день' }],
                                        'summary' => 'Пациент записался.', 'outcome' => 'booked', 'topics' => ['запись']
                                      } }
                                    })
      message = create(:message, account: account, conversation: existing_call_session.conversation,
                                 inbox: existing_call_session.inbox, content_type: :voice_call,
                                 source_id: existing_call_session.voice_call_source_id,
                                 content_attributes: { 'data' => { 'transcript' => 'старый текст' } })

      service.send(:sync_voice_message_without_group_lock!, existing_call_session)

      expect(message.reload.content_attributes['data']).to include(
        'transcript' => '[00:02] Сотрудник: Добрый день', 'transcript_summary' => 'Пациент записался.',
        'transcript_outcome' => 'booked', 'transcript_topics' => ['запись']
      )
    end

    it 'classifies Wazo lifecycle events as native SIP events' do
      expect(described_class::NATIVE_SIP_PROVIDERS).to include('wazo')
      expect(service.send(:native_sip_provider?, 'wazo')).to be(true)
    end

    it 'assigns the caller when a later outbound call event identifies the operator' do
      account.update!(conversation_assign_on_first_reply_enabled: true, conversation_auto_assignment_enabled: false)
      agent = create(:user, account: account, role: :agent)
      binding = create(:telephony_agent_binding, account: account, user: agent)
      conversation = existing_call_session.conversation
      conversation.update!(assignee: nil)
      existing_call_session.update!(direction: 'outbound', agent_binding: binding)
      message = build(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                                message_type: :outgoing, content_type: :voice_call,
                                source_id: "voice_call:#{existing_call_session.external_call_ref}",
                                content_attributes: { 'data' => { 'status' => 'ringing' } })
      message.sender = nil
      message.save!

      service.send(:sync_voice_message_without_group_lock!, existing_call_session)

      expect(message.reload.sender).to eq(agent)
      expect(conversation.reload.assignee).to eq(agent)
    end

    it 'assigns an answered inbound call to its identified operator' do
      account.update!(conversation_assign_on_first_reply_enabled: true, conversation_auto_assignment_enabled: false)
      agent = create(:user, account: account, role: :agent)
      binding = create(:telephony_agent_binding, account: account, user: agent)
      existing_call_session.update!(agent_binding: binding, answered_at: Time.current, answered_by: 'operator_device')
      existing_call_session.conversation.update!(assignee: nil)

      service.send(:assign_answered_inbound_call!, existing_call_session)

      expect(existing_call_session.conversation.reload.assignee).to eq(agent)
    end

    it 'does not treat an AI answered call as a human first reply' do
      account.update!(conversation_assign_on_first_reply_enabled: true, conversation_auto_assignment_enabled: false)
      binding = create(:telephony_agent_binding, account: account)
      existing_call_session.update!(agent_binding: binding, answered_at: Time.current, answered_by: 'ai_agent')
      existing_call_session.conversation.update!(assignee: nil)

      service.send(:assign_answered_inbound_call!, existing_call_session)

      expect(existing_call_session.conversation.reload.assignee).to be_nil
    end

    it 'retries uniqueness conflicts outside the failed transaction and reuses the persisted call session' do
      expected_conversation_id = existing_call_session.conversation_id
      expected_contact_id = existing_call_session.contact_id
      expected_inbox_id = existing_call_session.inbox_id
      expected_number_binding_id = existing_call_session.number_binding_id
      save_attempts = 0

      allow(service).to receive(:save_call_session!).and_wrap_original do |original, call_session, attributes|
        save_attempts += 1
        raise ActiveRecord::RecordNotUnique if save_attempts == 1

        original.call(call_session, attributes)
      end

      result = service.perform

      expect(result).to eq(existing_call_session)
      expect(save_attempts).to eq(2)
      expect(account.telephony_events.find_by!(event_key: 'evt-retry-1')).to be_processed
      expect(existing_call_session.reload).to have_attributes(
        conversation_id: expected_conversation_id,
        contact_id: expected_contact_id,
        inbox_id: expected_inbox_id,
        number_binding_id: expected_number_binding_id,
        status: 'in_progress'
      )
      expect(existing_call_session.metadata).to include(
        'existing' => true,
        'last_payload' => payload.deep_stringify_keys
      )
    end

    it 'uses nested runtime direction when the top-level event scope predates direction propagation' do
      existing_call_session.update!(direction: 'outbound')
      nested_direction_service = described_class.new(
        payload: payload.except(:direction).merge(
          event_key: 'evt-nested-inbound-direction-1',
          event: 'call_started',
          payload: { direction: 'inbound' }
        )
      )
      allow(nested_direction_service).to receive(:run_side_effects!)

      result = nested_direction_service.perform

      expect(result.reload.direction).to eq('inbound')
    end

    it 'does not replace a Janus dual-channel recording with a late browser fallback' do
      janus_storage_key = 'voice-recordings/janus/1/call/dual.wav'
      existing_call_session.update!(
        recording_ref: janus_storage_key,
        metadata: {
          'recording' => {
            'recording_ref' => janus_storage_key,
            'storage_key' => janus_storage_key,
            'recorded_by' => 'janus',
            'layout' => 'dual_channel',
            'sha256' => 'janus-sha256'
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-late-browser-recording-ready',
          event: 'recording_ready',
          recording_ref: 'voice-recordings/sipuni/1/call/browser.webm',
          storage_key: 'voice-recordings/sipuni/1/call/browser.webm',
          content_type: 'audio/webm',
          sha256: 'browser-sha256',
          duration_seconds: 5,
          metadata: {
            recording: {
              writer: 'browser_janus_media_recorder',
              storage_provider: 'local',
              recorded_by: 'browser'
            }
          }
        )
      ).perform

      expect(result.reload.recording_ref).to eq(janus_storage_key)
      expect(result.metadata['recording']).to include(
        'recording_ref' => janus_storage_key,
        'storage_key' => janus_storage_key,
        'recorded_by' => 'janus',
        'layout' => 'dual_channel',
        'sha256' => 'janus-sha256'
      )
    end

    it 'replaces the browser recording URL and token in the voice message when Janus recording arrives' do
      browser_storage_key = 'voice-recordings/sipuni/1/call/browser.webm'
      janus_storage_key = 'voice-recordings/janus/1/call/dual.wav'
      browser_result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-browser-recording-before-janus',
          event: 'recording_ready',
          recording_ref: browser_storage_key,
          storage_key: browser_storage_key,
          content_type: 'audio/webm',
          sha256: 'browser-sha256',
          recorded_by: 'browser',
          duration_seconds: 5,
          metadata: { recording: { writer: 'browser_janus_media_recorder', storage_provider: 'local' } }
        )
      ).perform
      browser_message = browser_result.exact_voice_message
      expect(browser_message.content_attributes.dig('data', 'recording_ref')).to eq(browser_storage_key)

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-janus-recording-after-browser',
          event: 'recording_ready',
          recording_ref: janus_storage_key,
          storage_key: janus_storage_key,
          content_type: 'audio/wav',
          sha256: 'janus-sha256',
          recorded_by: 'janus',
          layout: 'dual_channel',
          duration_seconds: 5,
          metadata: { recording: { writer: 'janus_recording_postprocessor', storage_provider: 'local' } }
        )
      ).perform

      message_data = result.exact_voice_message.reload.content_attributes.fetch('data')
      recording_url = message_data.fetch('recording_url')
      recording_token = Rack::Utils.parse_nested_query(URI.parse(recording_url).query).fetch('recording_token')
      expect(result.reload.recording_ref).to eq(janus_storage_key)
      expect(message_data['recording_ref']).to eq(janus_storage_key)
      expect(message_data.dig('recording', 'storage_key')).to eq(janus_storage_key)
      expect(Telephony::CallRecordingPlaybackUrl.valid?(token: recording_token, call_session: result,
                                                        storage_key: janus_storage_key)).to be(true)
      expect(Telephony::CallRecordingPlaybackUrl.valid?(token: recording_token, call_session: result,
                                                        storage_key: browser_storage_key)).to be(false)
    end

    it 'rejects a call session linked to a conversation from another account before side effects' do
      foreign_account = create(:account)
      foreign_conversation = create(:conversation, account: foreign_account)
      original_status = foreign_conversation.status
      original_attributes = foreign_conversation.additional_attributes.deep_dup
      original_message_count = foreign_conversation.messages.count
      existing_call_session.update_column(:conversation_id, foreign_conversation.id) # rubocop:disable Rails/SkipsModelValidations

      expect { service.perform }.to raise_error(Telephony::Error) do |error|
        expect(error.code).to eq('CALL_SESSION_TENANT_MISMATCH')
      end

      expect(foreign_conversation.reload).to have_attributes(status: original_status, additional_attributes: original_attributes)
      expect(foreign_conversation.messages.count).to eq(original_message_count)
      expect(account.telephony_events.find_by!(event_key: 'evt-retry-1')).to be_failed
    end

    it 'rejects an existing conversation without a matching contact inbox before side effects' do
      conversation = existing_call_session.conversation
      original_message_count = conversation.messages.count
      conversation.update_column(:contact_inbox_id, nil) # rubocop:disable Rails/SkipsModelValidations

      expect { service.perform }.to raise_error(Telephony::Error) do |error|
        expect(error.code).to eq('CALL_SESSION_TENANT_MISMATCH')
      end

      expect(conversation.reload.messages.count).to eq(original_message_count)
      expect(account.telephony_events.find_by!(event_key: 'evt-retry-1')).to be_failed
    end

    it 'rejects same-account inbox and conversation links that do not describe the same call scope' do
      mismatched_inbox = create(:inbox, account: account)
      original_status = existing_call_session.conversation.status
      original_message_count = existing_call_session.conversation.messages.count
      existing_call_session.update_column(:inbox_id, mismatched_inbox.id) # rubocop:disable Rails/SkipsModelValidations
      allow(ActionCable.server).to receive(:broadcast)

      expect { service.perform }.to raise_error(Telephony::Error) do |error|
        expect(error.code).to eq('CALL_SESSION_TENANT_MISMATCH')
      end

      expect(existing_call_session.conversation.reload.status).to eq(original_status)
      expect(existing_call_session.conversation.messages.count).to eq(original_message_count)
      expect(ActionCable.server).not_to have_received(:broadcast)
      expect(account.telephony_events.find_by!(event_key: 'evt-retry-1')).to be_failed
    end

    it 'rejects a number binding owned by another account before side effects' do
      foreign_account = create(:account)
      foreign_number_binding = create(:telephony_number_binding, account: foreign_account)
      existing_call_session.update_column(:number_binding_id, foreign_number_binding.id) # rubocop:disable Rails/SkipsModelValidations

      expect { service.perform }.to raise_error(Telephony::Error) do |error|
        expect(error.code).to eq('CALL_SESSION_TENANT_MISMATCH')
      end

      expect(account.telephony_events.find_by!(event_key: 'evt-retry-1')).to be_failed
    end

    it 'rejects a number binding from another inbox in the same account before side effects' do
      mismatched_inbox = create(:inbox, account: account)
      mismatched_number_binding = create(:telephony_number_binding, account: account, inbox: mismatched_inbox)
      original_status = existing_call_session.conversation.status
      original_message_count = existing_call_session.conversation.messages.count
      existing_call_session.update_column(:number_binding_id, mismatched_number_binding.id) # rubocop:disable Rails/SkipsModelValidations
      allow(ActionCable.server).to receive(:broadcast)

      expect { service.perform }.to raise_error(Telephony::Error) do |error|
        expect(error.code).to eq('CALL_SESSION_TENANT_MISMATCH')
      end

      expect(existing_call_session.conversation.reload.status).to eq(original_status)
      expect(existing_call_session.conversation.messages.count).to eq(original_message_count)
      expect(ActionCable.server).not_to have_received(:broadcast)
      expect(account.telephony_events.find_by!(event_key: 'evt-retry-1')).to be_failed
    end

    it 'rejects an agent binding owned by another account before side effects' do
      foreign_account = create(:account)
      foreign_agent_binding = create(:telephony_agent_binding, account: foreign_account)
      existing_call_session.update_column(:agent_binding_id, foreign_agent_binding.id) # rubocop:disable Rails/SkipsModelValidations

      expect { service.perform }.to raise_error(Telephony::Error) do |error|
        expect(error.code).to eq('CALL_SESSION_TENANT_MISMATCH')
      end

      expect(account.telephony_events.find_by!(event_key: 'evt-retry-1')).to be_failed
    end

    it 'revalidates tenant ownership before returning a processed event' do
      result = service.perform
      event = account.telephony_events.find_by!(event_key: 'evt-retry-1')
      foreign_account = create(:account)
      result.update_column(:account_id, foreign_account.id) # rubocop:disable Rails/SkipsModelValidations

      expect { service.perform }.to raise_error(Telephony::Error) do |error|
        expect(error.code).to eq('CALL_SESSION_TENANT_MISMATCH')
      end

      expect(event.reload).to be_failed
    end

    it 'revalidates number binding inbox scope before returning a processed event' do
      result = service.perform
      event = account.telephony_events.find_by!(event_key: 'evt-retry-1')
      mismatched_inbox = create(:inbox, account: account)
      mismatched_number_binding = create(:telephony_number_binding, account: account, inbox: mismatched_inbox)
      result.update_column(:number_binding_id, mismatched_number_binding.id) # rubocop:disable Rails/SkipsModelValidations

      expect { service.perform }.to raise_error(Telephony::Error) do |error|
        expect(error.code).to eq('CALL_SESSION_TENANT_MISMATCH')
      end

      expect(event.reload).to be_failed
    end

    it 'keeps terminal recovery scoped to native SIP call sessions' do
      allow(Twilio::VoiceWebhookSetupService).to receive(:new)
        .and_return(instance_double(Twilio::VoiceWebhookSetupService, perform: "AP#{SecureRandom.hex(8)}"))
      voice_inbox = create(:channel_voice, account: account, phone_number: '+15555551910').inbox
      existing_call_session.update!(
        conversation: nil,
        contact: nil,
        inbox: voice_inbox,
        number_binding: nil,
        provider: 'twilio',
        direction: 'inbound',
        status: 'completed',
        from_number: '+15555551919'
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-non-native-recording-ready-1',
          provider: 'twilio',
          event: 'recording_ready',
          status: 'completed',
          from_number: '+15555551919',
          recording_ref: 'recordings/non-native-call.wav'
        )
      ).perform

      expect(result.reload.conversation).to be_present
      expect(result.conversation.identifier).to eq(result.external_call_ref)
      expect(result.conversation.identifier).not_to start_with('voice-recovery:')
    end

    it 'stops stale terminal side effects when a concurrent event makes the call nonterminal' do
      existing_call_session.update!(provider: 'sipuni', status: 'completed')
      allow(existing_call_session).to receive(:with_lock).and_wrap_original do |original, *args, &block|
        existing_call_session.update_column(:status, 'in_progress') # rubocop:disable Rails/SkipsModelValidations
        original.call(*args, &block)
      end
      event = instance_double(Telephony::Event, id: 1, account_id: account.id, event_type: 'recording_ready')
      lifecycle_service = described_class.new(payload: payload.merge(event: 'recording_ready'))

      expect(lifecycle_service).not_to receive(:ensure_conversation!)
      expect(lifecycle_service).not_to receive(:apply_call_status!)
      expect(lifecycle_service).not_to receive(:sync_voice_message!)

      lifecycle_service.send(:run_side_effects!, existing_call_session, account, event)
      expect(existing_call_session.reload.status).to eq('in_progress')
    end

    it 'marks a non-retryable terminal recovery error as failed without detaching the call session' do
      existing_call_session.update!(provider: 'sipuni', status: 'completed')
      existing_call_session.conversation.messages.voice_calls.delete_all
      original_conversation = existing_call_session.conversation
      lifecycle_service = described_class.new(
        payload: payload.merge(
          event_key: 'evt-terminal-recovery-failure-1',
          provider: 'sipuni',
          event: 'recording_ready'
        )
      )
      allow(lifecycle_service).to receive(:ensure_conversation!).and_raise(RuntimeError, 'recovery failed')

      result = lifecycle_service.perform

      expect(result.reload.conversation).to eq(original_conversation)
      expect(account.telephony_events.find_by!(event_key: 'evt-terminal-recovery-failure-1')).to have_attributes(
        status: 'failed',
        error_message: 'recovery failed'
      )
    end

    it 'reuses the exact voice call bubble when message creation races with the WhatsApp webhook' do
      existing_message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'ringing', 'call_sid' => 'call-retry-1' } }
      )
      service = described_class.new(payload: payload)
      messages = existing_call_session.conversation.messages
      allow(existing_call_session.conversation).to receive(:messages).and_return(messages)
      allow(messages).to receive(:create!).and_raise(ActiveRecord::RecordNotUnique)

      message = service.send(:build_voice_message!, existing_call_session)

      expect(message).to eq(existing_message)
    end

    it 'normalizes caller_hung_up finalize status into the exact voice bubble canonical status' do
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'in_progress', 'call_sid' => 'call-retry-1' } }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-finalize-caller-hung-up-1',
          event: 'finalize',
          event_type: 'finalize',
          status: 'caller_hung_up',
          reason: 'caller_hangup'
        )
      ).perform

      expect(result.reload.status).to eq('cancelled')
      expect(message.reload.content_attributes.dig('data', 'status')).to eq('cancelled')
    end

    it 'stores native answered audit fields using canonical lifecycle status' do
      occurred_at = Time.zone.parse(1.minute.ago.iso8601)

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-native-answered-1',
          event: 'answered',
          status: 'answered',
          occurred_at: occurred_at.iso8601,
          answered_by: 'agent:42'
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'in_progress',
        answered_at: occurred_at,
        answered_by: 'agent:42'
      )
      expect(result.legs).to include(
        hash_including(
          'event_key' => 'evt-native-answered-1',
          'event_type' => 'answered',
          'status' => 'in_progress',
          'answered_by' => 'agent:42'
        )
      )
    end

    it 'does not regress an in-progress call when a late event has no timestamp' do
      existing_call_session.update!(status: 'in_progress', answered_at: 1.minute.ago)

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-late-session-started-without-time-1',
          event: 'session_started',
          status: 'ringing'
        ).except(:occurred_at)
      ).perform

      expect(result.reload.status).to eq('in_progress')
    end

    it 'uses the persisted inbound caller when a later provider event omits phone fields' do
      caller_number = '+77014181818'
      voice_inbox = create(:channel_voice, :sipuni, account: account).inbox
      Telephony::NumberBinding.sync_from_voice_channel!(voice_inbox.channel)
      existing_call_session.update!(
        conversation: nil,
        contact: nil,
        inbox: voice_inbox,
        number_binding: voice_inbox.reload.telephony_number_binding,
        provider: 'sipuni',
        direction: 'inbound',
        status: 'ringing',
        from_number: caller_number
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-provider-answered-without-phone-fields-1',
          provider: 'sipuni',
          event: 'operator_answered',
          status: 'answered'
        ).except(:from_number, :fromNumber, :caller_number, :callerNumber, :from)
      ).perform

      aggregate_failures do
        expect(result.reload.conversation).to be_present
        expect(result.contact.phone_number).to eq(caller_number)
        expect(result.conversation.contact_inbox.source_id).to eq(caller_number)
        expect(account.telephony_events.find_by!(event_key: 'evt-provider-answered-without-phone-fields-1')).to be_processed
      end
    end

    it 'preserves the caller when a later provider event sends unknown' do
      caller_number = '+77014181818'
      voice_inbox = create(:channel_voice, :sipuni, account: account).inbox
      Telephony::NumberBinding.sync_from_voice_channel!(voice_inbox.channel)
      existing_call_session.update!(
        conversation: nil,
        contact: nil,
        inbox: voice_inbox,
        number_binding: voice_inbox.reload.telephony_number_binding,
        provider: 'sipuni',
        direction: 'inbound',
        status: 'ringing',
        from_number: caller_number
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-provider-answered-unknown-phone-1',
          provider: 'sipuni',
          event: 'operator_answered',
          status: 'answered', from_number: 'unknown'
        )
      ).perform

      aggregate_failures do
        expect(result.reload.conversation).to be_present
        expect(result.contact.phone_number).to eq(caller_number)
        expect(result.conversation.contact_inbox.source_id).to eq(caller_number)
        expect(account.telephony_events.find_by!(event_key: 'evt-provider-answered-unknown-phone-1')).to be_processed
      end
    end

    it 'keeps native SIP AI conversations pending while operator conversations remain open' do
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        status: 'ringing',
        metadata: {}
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-native-ai-pending-1',
          provider: 'sipuni',
          event: 'session_started',
          status: 'ringing',
          metadata: { route_action: 'ai' }
        )
      ).perform

      expect(result.conversation.reload).to be_pending

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-native-operator-open-1',
          provider: 'sipuni',
          event: 'operator_ringing',
          status: 'ringing',
          metadata: { route_action: 'operator' }
        )
      ).perform

      expect(result.conversation.reload).to be_open
    end

    it 'broadcasts lightweight realtime status updates without waiting for message broadcasts' do
      operator = create(:user, account: account)
      create(:inbox_member, inbox: existing_call_session.inbox, user: operator)
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        metadata: {
          'operator_claim' => {
            'user_id' => operator.id,
            'internal_extension' => '202'
          },
          'metadata' => {
            'logical_call_key' => 'native-sip:serialized-runtime-status',
            'logical_call_group_ref' => existing_call_session.external_call_ref,
            'telephony_sip_profile_id' => 79,
            'janus_session_key' => 'sip_profile:79'
          }
        }
      )
      allow(ActionCable.server).to receive(:broadcast)

      described_class.new(
        payload: payload.merge(
          event_key: 'evt-direct-terminal-status-1',
          provider: 'sipuni',
          event: 'session_completed',
          status: 'completed'
        )
      ).perform

      expect(ActionCable.server).to have_received(:broadcast).with(
        operator.pubsub_token,
        hash_including(
          event: 'voice_call.status_changed',
          data: hash_including(
            callSid: 'call-retry-1',
            status: 'completed',
            logical_call_terminal: true,
            provider: existing_call_session.provider,
            inbox_id: existing_call_session.inbox_id,
            operator_internal_extension: '202'
          )
        )
      )
      message_data = existing_call_session.conversation.messages.voice_calls.find_by!(
        source_id: "voice_call:#{existing_call_session.external_call_ref}"
      ).content_attributes.fetch('data')
      expect(message_data).to include(
        'logical_call_terminal' => true,
        'logicalCallTerminal' => true,
        'sip_profile_id' => 79,
        'sipProfileId' => 79,
        'janus_session_key' => 'sip_profile:79',
        'janusSessionKey' => 'sip_profile:79'
      )
      expect(message_data).not_to have_key('show_calls_handled_by_other_operators')
    end

    it 'uses the canonical operator claim without marking the group terminal while another branch is active' do
      operator = create(:user, account: account)
      stale_operator = create(:user, account: account)
      logical_call_key = 'native-sip:shared-operator-claim'
      root_ref = 'sipuni:janus:operator-202'
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: root_ref,
        status: 'in_progress',
        started_at: 1.minute.ago,
        metadata: {
          'metadata' => {
            'logical_call_key' => logical_call_key,
            'logical_call_group_ref' => root_ref,
            'target_sip_profile_id' => 79
          },
          'operator_claim' => {
            'user_id' => operator.id,
            'user_name' => operator.name,
            'sip_profile_id' => 79,
            'internal_extension' => '202'
          }
        }
      )
      sibling = create(
        :telephony_call_session,
        account: account,
        inbox: existing_call_session.inbox,
        number_binding: existing_call_session.number_binding,
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'sipuni:janus:operator-207',
        status: 'completed',
        started_at: existing_call_session.started_at,
        answered_at: existing_call_session.started_at + 2.seconds,
        ended_at: existing_call_session.started_at + 20.seconds,
        metadata: {
          'metadata' => {
            'logical_call_key' => logical_call_key,
            'logical_call_group_ref' => root_ref,
            'target_sip_profile_id' => 81
          },
          'operator_claim' => {
            'user_id' => stale_operator.id,
            'user_name' => stale_operator.name,
            'sip_profile_id' => 81,
            'internal_extension' => '207'
          }
        }
      )

      service = described_class.new(payload: payload)
      realtime_payload = service.send(:realtime_call_status_payload, sibling)

      expect(realtime_payload).to include(
        logical_call_key: logical_call_key,
        logical_call_terminal: false,
        operator_internal_extension: '202',
        operator_claim: include(
          'user_id' => operator.id,
          'sip_profile_id' => 79,
          'internal_extension' => '202'
        )
      )
      expect(service.send(:realtime_call_status_user_ids, sibling)).to include(operator.id)
    end

    it 'sends a native SIP physical branch status only to its routed operator' do
      target_operator = create(:user, account: account)
      other_member = create(:user, account: account)
      create(:inbox_member, inbox: existing_call_session.inbox, user: target_operator)
      create(:inbox_member, inbox: existing_call_session.inbox, user: other_member)
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'sipuni:janus:branch-204',
        metadata: {
          'metadata' => {
            'target_user_id' => target_operator.id,
            'logical_call_key' => 'native-sip:canonical',
            'call_group_key' => 'native-sip:canonical',
            'logical_call_group_ref' => 'sipuni:janus:branch-204'
          }
        }
      )
      allow(ActionCable.server).to receive(:broadcast)

      described_class.new(
        payload: payload.merge(
          event_key: 'evt-native-targeted-terminal-status',
          call_ref: existing_call_session.external_call_ref,
          provider: 'sipuni',
          event: 'operator_no_answer',
          status: 'no_answer'
        )
      ).perform

      expect(ActionCable.server).to have_received(:broadcast).with(
        target_operator.pubsub_token,
        hash_including(event: 'voice_call.status_changed')
      )
      expect(ActionCable.server).not_to have_received(:broadcast).with(
        other_member.pubsub_token,
        anything
      )
    end

    it 'keeps other inbox operators out of native SIP statuses whatever an old channel setting says' do
      target_operator = create(:user, account: account)
      other_member = create(:user, account: account)
      foreign_account = create(:account)
      foreign_member = create(:user, account: foreign_account)
      channel = create(
        :channel_voice,
        :sipuni,
        account: account,
        phone_number: '+17775550125',
        provider_config: { show_calls_handled_by_other_operators: true }
      )
      create(:inbox_member, inbox: channel.inbox, user: target_operator)
      create(:inbox_member, inbox: channel.inbox, user: other_member)
      create(:inbox_member, inbox: channel.inbox, user: foreign_member)
      existing_call_session.update!(
        inbox: channel.inbox,
        provider: 'sipuni',
        direction: 'inbound',
        metadata: {
          'operator_claim' => { 'user_id' => target_operator.id },
          'metadata' => {
            'target_user_id' => target_operator.id,
            'logical_call_key' => 'native-sip:observer-status',
            'logical_call_group_ref' => existing_call_session.external_call_ref
          }
        }
      )

      tokens = described_class.new(payload: payload).send(
        :realtime_call_status_pubsub_tokens,
        existing_call_session
      )

      expect(tokens).to include(target_operator.pubsub_token)
      expect(tokens).not_to include(other_member.pubsub_token, foreign_member.pubsub_token)

      meta = described_class.new(payload: payload).send(:voice_message_meta, existing_call_session)
      expect(meta['target_user_id']).to eq(target_operator.id)
      expect(meta['operator_candidate_user_ids']).to eq([target_operator.id])

      existing_call_session.update!(direction: 'outbound')
      outbound_tokens = described_class.new(payload: payload).send(
        :realtime_call_status_pubsub_tokens,
        existing_call_session
      )
      expect(outbound_tokens).to include(target_operator.pubsub_token)
      expect(outbound_tokens).not_to include(other_member.pubsub_token, foreign_member.pubsub_token)
    end

    it 'announces the operator activity of the call after a status event' do
      broadcaster = instance_double(Telephony::OperatorActivityBroadcaster, perform: nil)
      allow(Telephony::OperatorActivityBroadcaster).to receive(:new).and_return(broadcaster)

      service.perform

      expect(Telephony::OperatorActivityBroadcaster).to have_received(:new).with(call_session: existing_call_session)
      expect(broadcaster).to have_received(:perform)
    end

    it 'does not rebroadcast a realtime status update for an already processed event' do
      operator = create(:user, account: account)
      create(:inbox_member, inbox: existing_call_session.inbox, user: operator)
      allow(ActionCable.server).to receive(:broadcast)

      duplicate_payload = payload.merge(
        event_key: 'evt-direct-terminal-status-duplicate-1',
        event: 'session_completed',
        status: 'completed'
      )

      described_class.new(payload: duplicate_payload).perform
      described_class.new(payload: duplicate_payload).perform

      expect(ActionCable.server).to have_received(:broadcast).with(
        operator.pubsub_token,
        hash_including(
          event: 'voice_call.status_changed',
          data: hash_including(callSid: 'call-retry-1', status: 'completed')
        )
      ).once
    end

    it 'retries transient database conflicts while syncing the voice call side effects' do
      service = described_class.new(
        payload: payload.merge(
          event_key: 'evt-side-effect-deadlock-retry-1',
          event: 'session_started',
          status: 'ringing'
        )
      )
      sync_attempts = 0

      allow(service).to receive(:sync_voice_message!).and_wrap_original do |original, call_session|
        sync_attempts += 1
        raise ActiveRecord::Deadlocked if sync_attempts == 1

        original.call(call_session)
      end

      result = service.perform

      expect(sync_attempts).to eq(2)
      expect(result.reload.status).to eq('ringing')
      expect(result.voice_message_for_current_call.content_attributes.dig('data', 'status')).to eq('ringing')
      expect(account.telephony_events.find_by!(event_key: 'evt-side-effect-deadlock-retry-1')).to be_processed
    end

    it 'retries voice message uniqueness races while syncing side effects' do
      service = described_class.new(
        payload: payload.merge(
          event_key: 'evt-side-effect-record-not-unique-retry-1',
          event: 'session_started',
          status: 'ringing'
        )
      )
      sync_attempts = 0

      allow(service).to receive(:sync_voice_message!).and_wrap_original do |original, call_session|
        sync_attempts += 1
        raise ActiveRecord::RecordNotUnique if sync_attempts == 1

        original.call(call_session)
      end

      result = service.perform

      expect(sync_attempts).to eq(2)
      expect(result.reload.status).to eq('ringing')
      expect(result.voice_message_for_current_call.content_attributes.dig('data', 'status')).to eq('ringing')
      expect(account.telephony_events.find_by!(event_key: 'evt-side-effect-record-not-unique-retry-1')).to be_processed
    end

    it 'projects the logical call key into voice call message data and meta' do
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        status: 'ringing',
        metadata: {
          'metadata' => {
            'logical_call_key' => 'native-sip-inbound:shared-key',
            'call_group_key' => 'native-sip-inbound:shared-key'
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-logical-call-key-1',
          provider: 'sipuni',
          event: 'operator_ringing',
          status: 'ringing'
        )
      ).perform

      message_data = result.voice_message_for_current_call.content_attributes['data']
      expect(message_data).to include(
        'logical_call_key' => 'native-sip-inbound:shared-key',
        'logicalCallKey' => 'native-sip-inbound:shared-key',
        'call_group_key' => 'native-sip-inbound:shared-key',
        'callGroupKey' => 'native-sip-inbound:shared-key'
      )
      expect(message_data['meta']).to include(
        'logical_call_key' => 'native-sip-inbound:shared-key',
        'call_group_key' => 'native-sip-inbound:shared-key'
      )
    end

    it 'does not let a delayed lifecycle event overwrite canonical native SIP grouping' do
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        status: 'ringing',
        metadata: {
          'metadata' => {
            'source' => 'browser_janus_sip',
            'logical_call_key' => 'native-sip-inbound:canonical',
            'call_group_key' => 'native-sip-inbound:canonical',
            'logical_call_group_ref' => 'sipuni:janus:canonical-root'
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-delayed-stale-logical-group',
          provider: 'sipuni',
          event: 'session_started',
          status: 'ringing',
          metadata: {
            logical_call_key: 'native-sip-inbound:stale',
            call_group_key: 'native-sip-inbound:stale',
            logical_call_group_ref: 'sipuni:janus:intermediate-branch'
          }
        )
      ).perform

      expect(result.reload.metadata.fetch('metadata')).to include(
        'logical_call_key' => 'native-sip-inbound:canonical',
        'call_group_key' => 'native-sip-inbound:canonical',
        'logical_call_group_ref' => 'sipuni:janus:canonical-root'
      )
    end

    it 'removes a delayed ringing bubble through a transitive native SIP group after the root completed' do
      conversation = existing_call_session.conversation
      root_ref = 'sipuni:janus:root-202'
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: root_ref,
        status: 'completed',
        started_at: 30.seconds.ago,
        answered_at: 10.seconds.ago,
        ended_at: Time.current,
        metadata: {
          'metadata' => {
            'logical_call_key' => 'native-sip:root-key',
            'call_group_key' => 'native-sip:root-key',
            'logical_call_group_ref' => root_ref
          },
          'operator_claim' => { 'user_id' => 1, 'user_name' => 'Ahan' }
        }
      )
      root_message = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: "voice_call:#{root_ref}",
        content_attributes: {
          'data' => {
            'status' => 'completed',
            'call_sid' => root_ref,
            'call_direction' => 'inbound',
            'provider' => 'sipuni',
            'logical_call_key' => 'native-sip:root-key'
          }
        }
      )
      branch = create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        contact: existing_call_session.contact,
        inbox: existing_call_session.inbox,
        number_binding: existing_call_session.number_binding,
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'sipuni:janus:branch-206',
        status: 'ringing',
        started_at: existing_call_session.reload.started_at + 1.second,
        metadata: {
          'metadata' => {
            'logical_call_key' => 'native-sip:late-key',
            'call_group_key' => 'native-sip:late-key',
            'logical_call_group_ref' => root_ref
          }
        }
      )
      stale_message = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: branch.inbox,
        content_type: 'voice_call',
        source_id: "voice_call:#{branch.external_call_ref}",
        content_attributes: {
          'data' => {
            'status' => 'ringing',
            'call_sid' => branch.external_call_ref,
            'call_direction' => 'inbound',
            'provider' => 'sipuni',
            'logical_call_key' => 'native-sip:late-key'
          }
        }
      )

      described_class.new(
        payload: payload.merge(
          event_key: 'evt-delayed-native-sip-ringing-branch',
          call_ref: branch.external_call_ref,
          provider: 'sipuni',
          event: 'session_started',
          status: 'ringing'
        )
      ).perform

      expect(conversation.messages.voice_calls.reload).to contain_exactly(root_message)
      expect(root_message.reload.content_attributes.dig('data', 'status')).to eq('completed')
      expect(Message.exists?(stale_message.id)).to be(false)
    end

    it 'does not create a second voice bubble for an unanswered linked native SIP inbound branch' do
      conversation = existing_call_session.conversation
      parent_session = existing_call_session
      parent_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'parent-operator-ref',
        status: 'completed'
      )
      parent_message = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: parent_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:parent-operator-ref',
        content_attributes: {
          'data' => {
            'status' => 'completed',
            'call_sid' => 'parent-operator-ref',
            'call_direction' => 'inbound'
          }
        }
      )
      child_session = create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        contact: parent_session.contact,
        inbox: parent_session.inbox,
        number_binding: parent_session.number_binding,
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'missed-operator-ref',
        status: 'ringing',
        metadata: {
          'metadata' => {
            'logical_call_group_ref' => 'parent-operator-ref'
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-linked-missed-1',
          provider: 'sipuni',
          call_ref: child_session.external_call_ref,
          event: 'operator_no_answer',
          status: 'no_answer',
          direction: 'FROM_PSTN'
        )
      ).perform

      expect(result.reload).to have_attributes(status: 'no_answer')
      expect(conversation.messages.voice_calls.reload).to contain_exactly(parent_message)
      expect(parent_message.reload.content_attributes.dig('data', 'status')).to eq('completed')
    end

    it 'does not create a second voice bubble for an unanswered native SIP fan-out branch with the same logical key' do
      conversation = existing_call_session.conversation
      parent_session = existing_call_session
      parent_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'answered-fanout-ref',
        status: 'completed',
        metadata: {
          'metadata' => {
            'logical_call_key' => 'native-sip-inbound:fanout-shared-key',
            'call_group_key' => 'native-sip-inbound:fanout-shared-key'
          }
        }
      )
      parent_message = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: parent_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:answered-fanout-ref',
        content_attributes: {
          'data' => {
            'status' => 'completed',
            'call_sid' => 'answered-fanout-ref',
            'call_direction' => 'inbound',
            'logical_call_key' => 'native-sip-inbound:fanout-shared-key',
            'call_group_key' => 'native-sip-inbound:fanout-shared-key'
          }
        }
      )
      child_session = create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        contact: parent_session.contact,
        inbox: parent_session.inbox,
        number_binding: parent_session.number_binding,
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'missed-fanout-ref',
        status: 'ringing',
        metadata: {
          'metadata' => {
            'logical_call_key' => 'native-sip-inbound:fanout-shared-key',
            'call_group_key' => 'native-sip-inbound:fanout-shared-key'
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-fanout-missed-1',
          provider: 'sipuni',
          call_ref: child_session.external_call_ref,
          event: 'operator_no_answer',
          status: 'no_answer',
          direction: 'FROM_PSTN'
        )
      ).perform

      expect(result.reload).to have_attributes(status: 'no_answer')
      expect(conversation.messages.voice_calls.reload).to contain_exactly(parent_message)
    end

    it 'collapses missed native SIP fan-out branches with the same logical key into one voice bubble' do
      conversation = existing_call_session.conversation
      logical_key = 'native-sip-inbound:fanout-all-missed-key'
      started_at = Time.current
      first_session = existing_call_session
      first_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'missed-fanout-505',
        status: 'missed',
        from_number: '+77070001002',
        to_number: '+77070001001',
        started_at: started_at,
        ended_at: started_at + 30.seconds,
        metadata: {
          'metadata' => {
            'logical_call_key' => logical_key,
            'call_group_key' => logical_key,
            'target_extension' => '505'
          }
        }
      )
      first_message = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: first_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:missed-fanout-505',
        content_attributes: {
          'data' => {
            'provider' => 'sipuni',
            'status' => 'missed',
            'call_sid' => 'missed-fanout-505',
            'call_direction' => 'inbound',
            'from_number' => '+77070001002',
            'to_number' => '+77070001001',
            'logical_call_key' => logical_key,
            'call_group_key' => logical_key
          }
        }
      )
      second_session = create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        contact: first_session.contact,
        inbox: first_session.inbox,
        number_binding: first_session.number_binding,
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'missed-fanout-504',
        status: 'ringing',
        from_number: '+77070001002',
        to_number: '+77070001001',
        started_at: started_at + 1.second,
        metadata: {
          'metadata' => {
            'logical_call_key' => logical_key,
            'call_group_key' => logical_key,
            'target_extension' => '504'
          }
        }
      )
      conversation.update!(
        additional_attributes: {
          'telephony_call_ref' => first_session.external_call_ref,
          'call_status' => 'missed',
          'call_direction' => 'inbound'
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-fanout-all-missed-504',
          provider: 'sipuni',
          call_ref: second_session.external_call_ref,
          event: 'session_completed',
          status: 'missed',
          end_reason: 'voice_stream_ended_before_operator_answer',
          direction: 'FROM_PSTN'
        )
      ).perform

      expect(result.reload).to have_attributes(status: 'missed')
      expect(conversation.messages.voice_calls.reload).to contain_exactly(first_message)
      expect(conversation.reload.additional_attributes).to include(
        'telephony_call_ref' => first_session.external_call_ref,
        'call_status' => 'missed'
      )
    end

    it 'preserves separate voice bubbles when native SIP logical keys differ at a bucket boundary' do
      conversation = existing_call_session.conversation
      parent_session = existing_call_session
      parent_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'answered-context-ref',
        status: 'completed',
        from_number: '+77070001002',
        to_number: '+77070001001',
        started_at: Time.current
      )
      parent_message = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: parent_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:answered-context-ref',
        created_at: parent_session.started_at,
        content_attributes: {
          'data' => {
            'provider' => 'sipuni',
            'status' => 'completed',
            'call_sid' => 'answered-context-ref',
            'call_direction' => 'inbound',
            'from_number' => '+77070001002',
            'to_number' => '+77070001001',
            'logical_call_key' => 'native-sip-inbound:bucket-before'
          }
        }
      )
      child_session = create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        contact: parent_session.contact,
        inbox: parent_session.inbox,
        number_binding: parent_session.number_binding,
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'missed-context-ref',
        status: 'ringing',
        from_number: '+77070001002',
        to_number: '+77070001001',
        started_at: parent_session.started_at + 3.seconds,
        metadata: {
          'metadata' => {
            'logical_call_key' => 'native-sip-inbound:bucket-after',
            'call_group_key' => 'native-sip-inbound:bucket-after'
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-fanout-context-missed-1',
          provider: 'sipuni',
          call_ref: child_session.external_call_ref,
          event: 'operator_no_answer',
          status: 'no_answer',
          direction: 'FROM_PSTN'
        )
      ).perform

      expect(result.reload).to have_attributes(status: 'no_answer')
      child_message = conversation.messages.voice_calls.find_by!(source_id: child_session.voice_call_source_id)
      expect(child_message.content_attributes.dig('data', 'status')).to eq('no_answer')
      expect(conversation.messages.voice_calls.reload).to contain_exactly(parent_message, child_message)
    end

    it 'does not let an unanswered native SIP fan-out branch overwrite the answered conversation state' do
      conversation = existing_call_session.conversation
      logical_key = 'native-sip-inbound:fanout-answered-key'
      answered_session = existing_call_session
      answered_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'answered-state-ref',
        status: 'completed',
        from_number: '+77070001002',
        to_number: '+77070001001',
        started_at: Time.current,
        answered_at: 3.seconds.from_now,
        metadata: {
          'metadata' => {
            'logical_call_key' => logical_key,
            'call_group_key' => logical_key,
            'target_extension' => '505'
          },
          'operator_claim' => {
            'user_id' => 4,
            'user_name' => 'Answered Operator'
          }
        }
      )
      child_session = create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        contact: answered_session.contact,
        inbox: answered_session.inbox,
        number_binding: answered_session.number_binding,
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'missed-state-ref',
        status: 'no_answer',
        from_number: '+77070001002',
        to_number: '+77070001001',
        started_at: answered_session.started_at + 1.second,
        metadata: {
          'metadata' => {
            'logical_call_key' => logical_key,
            'call_group_key' => logical_key,
            'target_extension' => '504'
          }
        }
      )
      conversation.update!(
        additional_attributes: {
          'telephony_call_ref' => answered_session.external_call_ref,
          'call_status' => 'completed',
          'call_direction' => 'inbound',
          'from_number' => '+77070001002',
          'to_number' => '+77070001001'
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-fanout-no-answer-recording-ready',
          provider: 'sipuni',
          call_ref: child_session.external_call_ref,
          event: 'recording_ready',
          recording_ref: 'voice-recordings/janus/1/missed-state-ref.wav',
          storage_key: 'voice-recordings/janus/1/missed-state-ref.wav',
          duration_seconds: 0
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'no_answer',
        recording_ref: 'voice-recordings/janus/1/missed-state-ref.wav'
      )
      expect(conversation.reload.additional_attributes).to include(
        'telephony_call_ref' => answered_session.external_call_ref,
        'call_status' => 'completed'
      )
      expect(
        conversation.messages.voice_calls.where(source_id: "voice_call:#{child_session.external_call_ref}")
      ).to be_empty
    end

    it 'removes an earlier unanswered native SIP fan-out bubble when the answered branch completes' do
      conversation = existing_call_session.conversation
      missed_message = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:missed-fanout-before-answer',
        content_attributes: {
          'data' => {
            'status' => 'missed',
            'call_sid' => 'missed-fanout-before-answer',
            'call_direction' => 'inbound',
            'logical_call_key' => 'native-sip-inbound:fanout-shared-key',
            'call_group_key' => 'native-sip-inbound:fanout-shared-key'
          }
        }
      )
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        status: 'in_progress',
        metadata: {
          'metadata' => {
            'logical_call_key' => 'native-sip-inbound:fanout-shared-key',
            'call_group_key' => 'native-sip-inbound:fanout-shared-key'
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-fanout-completed-1',
          provider: 'sipuni',
          event: 'session_completed',
          status: 'completed',
          direction: 'FROM_PSTN'
        )
      ).perform

      expect(result.reload).to have_attributes(status: 'completed')
      expect(conversation.messages.voice_calls.reload.pluck(:id)).not_to include(missed_message.id)
      expect(conversation.messages.voice_calls.count).to eq(1)
      expect(conversation.messages.voice_calls.first.content_attributes.dig('data', 'status')).to eq('completed')
    end

    it 'preserves an earlier rejected native SIP bubble when no reliable group identity links it' do
      conversation = existing_call_session.conversation
      started_at = Time.current
      phone_attrs = {
        'provider' => 'sipuni',
        'call_direction' => 'inbound',
        'from_number' => '+77070001002',
        'to_number' => '+77070001001'
      }
      rejected_message = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:rejected-fanout-before-answer',
        created_at: started_at,
        content_attributes: {
          'data' => phone_attrs.merge(
            'status' => 'rejected',
            'call_sid' => 'rejected-fanout-before-answer',
            'logical_call_key' => 'native-sip-inbound:rejected-branch'
          )
        }
      )
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        status: 'in_progress',
        from_number: phone_attrs['from_number'],
        to_number: phone_attrs['to_number'],
        started_at: started_at + 1.second,
        metadata: { 'metadata' => { 'logical_call_key' => 'native-sip-inbound:answered-branch' } }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-fanout-completed-after-rejected-1',
          provider: 'sipuni',
          event: 'session_completed',
          status: 'completed',
          direction: 'FROM_PSTN'
        )
      ).perform

      expect(result.reload).to have_attributes(status: 'completed')
      expect(conversation.messages.voice_calls.reload.pluck(:id)).to include(rejected_message.id)
      expect(conversation.messages.voice_calls.count).to eq(2)
      expect(conversation.messages.voice_calls.where(source_id: existing_call_session.voice_call_source_id)).to exist
    end

    it 'uses the answered timestamp for active native SIP conversation state' do
      started_at = Time.zone.parse(30.seconds.ago.iso8601)
      answered_at = Time.zone.parse(10.seconds.ago.iso8601)
      existing_call_session.update!(
        provider: 'sipuni',
        status: 'ringing',
        started_at: started_at,
        last_event_at: started_at
      )
      existing_call_session.conversation.update!(
        additional_attributes: {
          'call_status' => 'ringing',
          'telephony_call_ref' => 'call-retry-1',
          'call_started_at' => 100,
          'call_ended_at' => 120,
          'call_duration' => 20
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-active-answered-timer-1',
          provider: 'sipuni',
          event: 'operator_answered',
          status: 'answered',
          occurred_at: answered_at.iso8601,
          answered_at: answered_at.iso8601,
          answered_by: 'operator_device'
        )
      ).perform

      attrs = result.conversation.reload.additional_attributes
      aggregate_failures do
        expect(result.reload).to have_attributes(status: 'in_progress', answered_at: answered_at)
        expect(attrs['call_status']).to eq('in_progress')
        expect(attrs['call_started_at']).to eq(answered_at.to_i)
        expect(attrs).not_to have_key('call_ended_at')
        expect(attrs).not_to have_key('call_duration')
      end
    end

    it 'keeps outbound CRM direction when a native SIP operator leg reports inbound runtime direction' do
      existing_call_session.update!(
        direction: 'outbound',
        status: 'ringing',
        metadata: {
          'metadata' => {
            'mode' => 'operator',
            'routing_mode' => 'operator',
            'direction' => 'outbound',
            'call_direction' => 'outbound'
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-outbound-operator-leg-answered-1',
          event: 'operator_answered',
          status: 'answered',
          callDirection: 'inbound',
          call_direction: 'inbound',
          routingMode: 'operator',
          routing_mode: 'operator',
          leg: 'operator'
        )
      ).perform

      expect(result.reload).to have_attributes(
        direction: 'outbound',
        status: 'in_progress'
      )
      expect(result.legs.last).to include(
        'direction' => 'outbound',
        'leg' => 'operator',
        'status' => 'in_progress'
      )
    end

    it 'exposes latest native leg metadata in the voice call message for outbound UI stages' do
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'outbound',
        status: 'ringing'
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-outbound-callee-ringing-stage-1',
          provider: 'sipuni',
          event: 'dial_status',
          status: 'ringing',
          raw_status: 'RINGING',
          leg: 'callee',
          callDirection: 'outbound',
          call_direction: 'outbound'
        )
      ).perform

      message_data = result.conversation.messages.voice_calls.last.content_attributes['data']

      expect(result.legs.last).to include(
        'event_type' => 'dial_status',
        'leg' => 'callee',
        'raw_status' => 'RINGING',
        'status' => 'ringing'
      )
      expect(message_data['meta']).to include(
        'latest_event_type' => 'dial_status',
        'latest_leg' => 'callee',
        'latest_leg_status' => 'ringing',
        'latest_raw_status' => 'RINGING'
      )
    end

    it 'keeps newer answered leg metadata when a stale customer ringing event arrives later' do
      answered_at = 30.seconds.ago
      stale_ringing_at = 45.seconds.ago
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'outbound',
        status: 'ringing',
        last_event_at: stale_ringing_at - 5.seconds
      )

      described_class.new(
        payload: payload.merge(
          event_key: 'evt-outbound-callee-answered-stage-1',
          provider: 'sipuni',
          event: 'callee_answered',
          status: 'answered',
          raw_status: 'UP',
          leg: 'callee',
          occurred_at: answered_at.iso8601,
          answered_at: answered_at.iso8601,
          callDirection: 'outbound',
          call_direction: 'outbound'
        )
      ).perform

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-outbound-stale-ringing-stage-1',
          provider: 'sipuni',
          event: 'dial_status',
          status: 'ringing',
          raw_status: 'RINGING',
          leg: 'callee',
          occurred_at: stale_ringing_at.iso8601,
          callDirection: 'outbound',
          call_direction: 'outbound'
        )
      ).perform

      message_data = result.conversation.messages.voice_calls.last.content_attributes['data']

      expect(result.reload).to have_attributes(status: 'in_progress')
      expect(result.answered_at).to eq(Time.zone.parse(answered_at.iso8601))
      expect(message_data['meta']).to include(
        'latest_event_type' => 'callee_answered',
        'latest_leg' => 'callee',
        'latest_leg_status' => 'in_progress',
        'latest_raw_status' => 'UP'
      )
    end

    it 'keeps outbound direction for OneLink initiated native SIP calls without nested route metadata' do
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'outbound',
        status: 'ringing',
        metadata: {
          'bridge_response' => {
            'provider' => 'sipuni',
            'call_ref' => existing_call_session.external_call_ref
          },
          'telephony_call_ref' => existing_call_session.external_call_ref
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-outbound-operator-leg-answered-no-route-meta-1',
          provider: 'sipuni',
          event: 'operator_answered',
          status: 'answered',
          callDirection: 'inbound',
          call_direction: 'inbound',
          routingMode: 'operator',
          routing_mode: 'operator',
          leg: 'operator'
        )
      ).perform

      expect(result.reload).to have_attributes(
        direction: 'outbound',
        status: 'in_progress'
      )
      expect(result.legs.last).to include(
        'direction' => 'outbound',
        'leg' => 'operator',
        'status' => 'in_progress'
      )
    end

    it 'preserves outbound customer number when operator-first events report the internal extension as to_number' do
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'outbound',
        status: 'ringing',
        from_number: '+77172705175',
        to_number: '+77070001002',
        metadata: {
          'bridge_response' => {
            'from' => '9098',
            'to' => '+77070001002',
            'providerTo' => 'sip:1001@operator.cloud.vconsult.kz'
          },
          'telephony_call_ref' => existing_call_session.external_call_ref
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-outbound-internal-extension-does-not-replace-target-1',
          provider: 'sipuni',
          event: 'session_started',
          status: 'ringing',
          direction: 'outbound',
          ingress_number: '9098',
          to_number: '9098',
          from_number: '9098',
          metadata: {
            outbound_target_number: '+77070001002'
          }
        )
      ).perform

      expect(result.reload).to have_attributes(
        direction: 'outbound',
        from_number: '+77172705175',
        to_number: '+77070001002'
      )
      expect(result.conversation.reload.additional_attributes).to include(
        'to_number' => '+77070001002'
      )
    end

    it 'closes an outbound operator-first call as no_answer when the customer never answered' do
      started_at = Time.zone.parse(45.seconds.ago.iso8601)
      ended_at = started_at + 18.seconds
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'outbound',
        status: 'ringing',
        started_at: started_at,
        last_event_at: started_at,
        to_number: '+77070001002',
        metadata: {
          'bridge_response' => {
            'from' => '9098',
            'to' => '+77070001002'
          },
          'telephony_call_ref' => existing_call_session.external_call_ref
        },
        legs: [
          {
            'event_key' => 'evt-outbound-trying-1',
            'event_type' => 'dial_status',
            'status' => 'ringing',
            'direction' => 'outbound'
          }
        ]
      )
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: {
          'data' => {
            'call_sid' => 'call-retry-1',
            'status' => 'ringing',
            'call_direction' => 'outbound'
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-outbound-operator-hangup-before-customer-answer-1',
          provider: 'sipuni',
          event: 'session_completed',
          status: 'completed',
          direction: 'outbound',
          occurred_at: ended_at.iso8601,
          ended_at: ended_at.iso8601,
          ended_by: 'operator',
          end_reason: 'operator_hangup'
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'no_answer',
        ended_at: ended_at,
        ended_by: 'operator',
        end_reason: 'operator_hangup',
        duration_seconds: 18
      )
      expect(message.reload.content_attributes.dig('data', 'status')).to eq('no_answer')
      expect(result.conversation.reload.additional_attributes).to include(
        'call_status' => 'no_answer',
        'telephony_call_ref' => existing_call_session.external_call_ref,
        'to_number' => '+77070001002'
      )
    end

    it 'keeps an outbound operator-mode call completed when the terminal payload shows the customer answered' do
      started_at = Time.zone.parse(45.seconds.ago.iso8601)
      answered_at = started_at + 10.seconds
      ended_at = answered_at + 4.seconds
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'outbound',
        status: 'ringing',
        started_at: started_at,
        last_event_at: started_at,
        to_number: '+77070001002'
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-outbound-terminal-callee-answered-1',
          provider: 'sipuni',
          event: 'session_completed',
          status: 'completed',
          direction: 'outbound',
          routingMode: 'operator',
          leg: 'callee',
          calleeLegAnswered: true,
          targetLegAnswered: true,
          answered_at: answered_at.iso8601,
          occurred_at: ended_at.iso8601,
          ended_at: ended_at.iso8601,
          ended_by: 'caller',
          end_reason: 'remote_hangup'
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'completed',
        answered_at: answered_at,
        ended_at: ended_at,
        duration_seconds: 4
      )
    end

    it 'repairs an early outbound no-answer terminal when a later completed event includes answer evidence' do
      started_at = Time.zone.parse(60.seconds.ago.iso8601)
      answered_at = started_at + 12.seconds
      early_ended_at = started_at + 30.seconds
      final_ended_at = answered_at + 4.seconds
      later_event_at = Time.zone.parse(Time.current.iso8601)
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'outbound',
        status: 'no_answer',
        started_at: started_at,
        ended_at: early_ended_at,
        ended_by: 'operator',
        end_reason: 'operator_hangup',
        duration_seconds: 30,
        last_event_at: later_event_at,
        to_number: '+77070001002'
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-outbound-no-answer-repaired-by-completed-1',
          provider: 'sipuni',
          event: 'session_completed',
          status: 'completed',
          direction: 'outbound',
          routingMode: 'operator',
          leg: 'callee',
          callee_leg_answered: true,
          target_leg_answered: true,
          answered_at: answered_at.iso8601,
          occurred_at: final_ended_at.iso8601,
          ended_at: final_ended_at.iso8601,
          ended_by: 'caller',
          end_reason: 'remote_hangup'
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'completed',
        answered_at: answered_at,
        ended_at: final_ended_at,
        ended_by: 'caller',
        end_reason: 'remote_hangup',
        duration_seconds: 4,
        last_event_at: later_event_at
      )
    end

    it 'keeps an outbound browser SIP call completed when prior recording_ready proved the customer answered' do
      started_at = Time.zone.parse(60.seconds.ago.iso8601)
      recording_ready_at = started_at + 18.seconds
      ended_at = recording_ready_at + 1.second
      existing_call_session.update!(
        provider: 'asterisk_analog',
        direction: 'outbound',
        status: 'ringing',
        started_at: started_at,
        last_event_at: started_at,
        to_number: '+77070001002'
      )

      described_class.new(
        payload: payload.merge(
          event_key: 'evt-browser-recording-callee-answered-1',
          provider: 'asterisk_analog',
          event: 'recording_ready',
          direction: 'outbound',
          occurred_at: recording_ready_at.iso8601,
          duration_ms: 6445,
          duration_seconds: 6,
          callee_leg_answered: true,
          recording_ref: 'voice-recordings/asterisk_analog/1/call.webm',
          storage_key: 'voice-recordings/asterisk_analog/1/call.webm',
          content_type: 'audio/webm',
          sha256: 'abc123'
        )
      ).perform

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-browser-sip-remote-hangup-after-recording-answer-1',
          provider: 'asterisk_analog',
          event: 'session_completed',
          status: 'completed',
          direction: 'outbound',
          occurred_at: ended_at.iso8601,
          ended_at: ended_at.iso8601,
          ended_by: 'user:179',
          end_reason: 'remote_hangup'
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'completed',
        ended_at: ended_at,
        ended_by: 'user:179',
        end_reason: 'remote_hangup',
        duration_seconds: 6
      )
      expect(result.legs).to include(
        include(
          'event_key' => 'evt-browser-recording-callee-answered-1',
          'event_type' => 'recording_ready',
          'callee_leg_answered' => true
        )
      )
    end

    it 'keeps an outbound browser SIP call completed when the remote party hangs up' do
      started_at = Time.zone.parse(45.seconds.ago.iso8601)
      ended_at = started_at + 15.seconds
      existing_call_session.update!(
        provider: 'asterisk_analog',
        direction: 'outbound',
        status: 'ringing',
        started_at: started_at,
        last_event_at: started_at,
        to_number: '+77070001002'
      )
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: {
          'data' => {
            'call_sid' => 'call-retry-1',
            'status' => 'ringing',
            'call_direction' => 'outbound'
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-browser-sip-remote-hangup-completed-1',
          provider: 'asterisk_analog',
          event: 'session_completed',
          status: 'completed',
          direction: 'outbound',
          occurred_at: ended_at.iso8601,
          ended_at: ended_at.iso8601,
          ended_by: 'user:179',
          end_reason: 'remote_hangup',
          metadata: {
            webphone_action: 'operator_release',
            release_reason: 'remote_hangup',
            release_status: 'completed'
          }
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'completed',
        ended_at: ended_at,
        ended_by: 'user:179',
        end_reason: 'remote_hangup',
        duration_seconds: 15
      )
      expect(message.reload.content_attributes.dig('data', 'status')).to eq('completed')
      expect(result.conversation.reload.additional_attributes).to include(
        'call_status' => 'completed',
        'to_number' => '+77070001002'
      )

      described_class.new(
        payload: payload.merge(
          event_key: 'evt-browser-sip-remote-hangup-recording-ready-1',
          provider: 'asterisk_analog',
          event: 'recording_ready',
          direction: 'outbound',
          occurred_at: (ended_at + 3.seconds).iso8601,
          recording_ref: 'voice-recordings/asterisk_analog/1/remote-hangup.webm',
          storage_key: 'voice-recordings/asterisk_analog/1/remote-hangup.webm',
          content_type: 'audio/webm',
          duration_seconds: 5
        )
      ).perform

      expect(message.reload.content_attributes.dig('data', 'recording_url')).to be_present
      expect(message.content_attributes.dig('data', 'recording_ref')).to eq(
        'voice-recordings/asterisk_analog/1/remote-hangup.webm'
      )
    end

    it 'repairs an already completed outbound terminal with a stale no-answer duration' do
      started_at = Time.zone.parse(60.seconds.ago.iso8601)
      answered_at = started_at + 12.seconds
      ended_at = answered_at + 4.seconds
      later_event_at = Time.zone.parse(Time.current.iso8601)
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'outbound',
        status: 'completed',
        started_at: started_at,
        answered_at: answered_at,
        ended_at: ended_at,
        ended_by: 'caller',
        end_reason: 'remote_hangup',
        duration_seconds: 30,
        last_event_at: later_event_at,
        to_number: '+77070001002'
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-outbound-completed-duration-repaired-1',
          provider: 'sipuni',
          event: 'session_completed',
          status: 'completed',
          direction: 'outbound',
          routingMode: 'operator',
          leg: 'callee',
          callee_leg_answered: true,
          target_leg_answered: true,
          answered_at: answered_at.iso8601,
          occurred_at: ended_at.iso8601,
          ended_at: ended_at.iso8601,
          ended_by: 'caller',
          end_reason: 'remote_hangup'
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'completed',
        answered_at: answered_at,
        ended_at: ended_at,
        ended_by: 'caller',
        end_reason: 'remote_hangup',
        duration_seconds: 4,
        last_event_at: later_event_at
      )
    end

    it 'keeps an outbound call completed when a customer answer event was observed before hangup' do
      started_at = Time.zone.parse(60.seconds.ago.iso8601)
      answered_at = started_at + 8.seconds
      ended_at = answered_at + 22.seconds
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'outbound',
        status: 'ringing',
        started_at: started_at,
        last_event_at: started_at,
        to_number: '+77070001002'
      )

      described_class.new(
        payload: payload.merge(
          event_key: 'evt-outbound-customer-answer-1',
          provider: 'sipuni',
          event: 'call_status',
          status: 'answered',
          direction: 'outbound',
          occurred_at: answered_at.iso8601,
          answered_at: answered_at.iso8601,
          answered_by: 'provider'
        )
      ).perform

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-outbound-completed-after-customer-answer-1',
          provider: 'sipuni',
          event: 'session_completed',
          status: 'completed',
          direction: 'outbound',
          occurred_at: ended_at.iso8601,
          ended_at: ended_at.iso8601,
          ended_by: 'operator',
          end_reason: 'operator_hangup'
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'completed',
        answered_at: answered_at,
        ended_at: ended_at,
        duration_seconds: 22
      )
    end

    it 'attaches a new native SIP call event to the existing open contact conversation' do
      voice_channel = create(:channel_voice, :sipuni, account: account, phone_number: '+15551230000')
      voice_inbox = voice_channel.inbox
      contact = create(:contact, account: account, phone_number: '+15550001111')
      contact_inbox = create(:contact_inbox, contact: contact, inbox: voice_inbox, source_id: contact.phone_number)
      existing_conversation = create(
        :conversation,
        account: account,
        inbox: voice_inbox,
        contact: contact,
        contact_inbox: contact_inbox,
        status: :resolved,
        identifier: 'sipuni-previous-call',
        additional_attributes: {
          'call_direction' => 'outbound',
          'call_status' => 'completed',
          'telephony_call_ref' => 'sipuni-previous-call',
          'call_started_at' => 100,
          'call_ended_at' => 120,
          'call_duration' => 20,
          'recording_ref' => 'old-recording.wav',
          'recording' => { 'storage_key' => 'old-recording.wav' },
          'from_number' => '+15559990000',
          'to_number' => '+15550000000'
        }
      )
      create(
        :message,
        account: account,
        conversation: existing_conversation,
        inbox: voice_inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:sipuni-previous-call',
        content_attributes: { 'data' => { 'call_sid' => 'sipuni-previous-call', 'status' => 'completed' } }
      )

      result = nil
      expect do
        result = described_class.new(
          payload: {
            event_key: 'evt-native-sip-reuse-existing-conversation-1',
            account_id: account.id,
            provider: 'sipuni',
            call_ref: 'sipuni-new-outbound-call-1',
            event: 'call_created',
            status: 'ringing',
            direction: 'outbound',
            inbox_id: voice_inbox.id,
            from_number: voice_channel.phone_number,
            to_number: contact.phone_number,
            occurred_at: Time.current.iso8601
          }
        ).perform
      end.not_to(change { account.conversations.where(inbox_id: voice_inbox.id, contact_id: contact.id).count })

      existing_conversation.reload
      new_message = existing_conversation.messages.voice_calls.find_by!(source_id: 'voice_call:sipuni-new-outbound-call-1')

      aggregate_failures do
        expect(result.reload.conversation_id).to eq(existing_conversation.id)
        expect(existing_conversation.identifier).to eq('sipuni-previous-call')
        expect(existing_conversation).to be_open
        expect(existing_conversation.additional_attributes).to include(
          'call_direction' => 'outbound',
          'telephony_call_ref' => 'sipuni-new-outbound-call-1',
          'from_number' => voice_channel.phone_number,
          'to_number' => contact.phone_number
        )
        expect(existing_conversation.additional_attributes).not_to have_key('call_started_at')
        expect(existing_conversation.additional_attributes).not_to have_key('call_ended_at')
        expect(existing_conversation.additional_attributes).not_to have_key('call_duration')
        expect(existing_conversation.additional_attributes).not_to have_key('recording_ref')
        expect(existing_conversation.additional_attributes).not_to have_key('recording')
        expect(new_message.content_attributes.dig('data', 'call_sid')).to eq('sipuni-new-outbound-call-1')
        expect(new_message.content_attributes.dig('data', 'status')).to eq('ringing')
        expect(new_message.content_attributes.dig('data', 'provider')).to eq('sipuni')
        expect(new_message.content_attributes.dig('data', 'inbox_id')).to eq(voice_inbox.id)
      end
    end

    it 'recomputes zero completed duration for answered calls with a later ended_at' do
      answered_at = Time.zone.parse(2.minutes.ago.iso8601)
      ended_at = Time.zone.parse(30.seconds.ago.iso8601)
      expected_duration = ended_at.to_i - answered_at.to_i
      existing_call_session.update!(
        status: 'in_progress',
        started_at: answered_at - 5.seconds,
        answered_at: answered_at,
        duration_seconds: 0,
        last_event_at: answered_at
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-native-completed-duration-1',
          event: 'session_completed',
          status: 'completed',
          occurred_at: ended_at.iso8601,
          ended_at: ended_at.iso8601
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'completed',
        ended_at: ended_at,
        duration_seconds: expected_duration
      )
      expect(result.conversation.reload.additional_attributes).to include(
        'call_ended_at' => ended_at.to_i,
        'call_duration' => expected_duration
      )
    end

    it 'repairs zero duration on a stale completed retry after a later diagnostic event' do
      answered_at = Time.zone.parse(3.minutes.ago.iso8601)
      ended_at = Time.zone.parse(2.minutes.ago.iso8601)
      later_event_at = ended_at + 30.seconds
      expected_duration = ended_at.to_i - answered_at.to_i
      existing_call_session.update!(
        status: 'completed',
        started_at: answered_at - 5.seconds,
        answered_at: answered_at,
        ended_at: ended_at,
        duration_seconds: 0,
        last_event_at: later_event_at
      )
      existing_call_session.conversation.update!(
        additional_attributes: {
          'call_status' => 'completed',
          'call_started_at' => (answered_at - 5.seconds).to_i,
          'call_ended_at' => ended_at.to_i,
          'call_duration' => 0
        }
      )
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'completed', 'duration' => 0, 'call_sid' => 'call-retry-1' } }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-stale-completed-duration-repair-1',
          event: 'session_completed',
          status: 'completed',
          occurred_at: ended_at.iso8601,
          ended_at: ended_at.iso8601
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'completed',
        ended_at: ended_at,
        duration_seconds: expected_duration,
        last_event_at: later_event_at
      )
      expect(result.conversation.reload.additional_attributes).to include(
        'call_ended_at' => ended_at.to_i,
        'call_duration' => expected_duration
      )
      expect(message.reload.content_attributes.dig('data', 'duration')).to eq(expected_duration)
    end

    it 'repairs a shorter early terminal duration when the final session_completed arrives later' do
      answered_at = Time.zone.parse(45.seconds.ago.iso8601)
      early_ended_at = answered_at + 5.seconds
      final_ended_at = answered_at + 28.seconds
      expected_duration = final_ended_at.to_i - answered_at.to_i
      existing_call_session.update!(
        provider: 'sipuni',
        status: 'completed',
        started_at: answered_at - 8.seconds,
        answered_at: answered_at,
        ended_at: early_ended_at,
        ended_by: 'caller',
        end_reason: 'remote_hangup',
        duration_seconds: 5,
        last_event_at: early_ended_at
      )
      existing_call_session.conversation.update!(
        additional_attributes: {
          'call_status' => 'completed',
          'call_started_at' => answered_at.to_i,
          'call_ended_at' => early_ended_at.to_i,
          'call_duration' => 5
        }
      )
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'completed', 'duration' => 5, 'call_sid' => 'call-retry-1' } }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-late-session-completed-duration-repair-1',
          event: 'session_completed',
          status: 'completed',
          occurred_at: final_ended_at.iso8601,
          ended_by: 'caller',
          end_reason: 'caller_hangup'
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'completed',
        ended_at: final_ended_at,
        ended_by: 'caller',
        end_reason: 'caller_hangup',
        duration_seconds: expected_duration,
        last_event_at: final_ended_at
      )
      expect(result.conversation.reload.additional_attributes).to include(
        'call_ended_at' => final_ended_at.to_i,
        'call_duration' => expected_duration
      )
      expect(message.reload.content_attributes.dig('data', 'duration')).to eq(expected_duration)
    end

    it 'keeps a webphone session_completed release authoritative even when it arrives slightly behind the latest terminal timestamp' do
      ended_at = Time.zone.parse(4.seconds.ago.iso8601)
      later_last_event_at = ended_at + 0.5.seconds

      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'outbound',
        status: 'no_answer',
        started_at: ended_at - 17.seconds,
        answered_at: ended_at - 7.seconds,
        ended_at: ended_at,
        ended_by: 'user:179',
        end_reason: 'remote_hangup',
        duration_seconds: 17,
        last_event_at: later_last_event_at
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'webphone:completed-call-repair-1',
          event: 'session_completed',
          status: 'completed',
          occurred_at: ended_at.iso8601,
          ended_at: ended_at.iso8601,
          ended_by: 'user:179',
          reason: 'remote_hangup',
          metadata: {
            'webphone_action' => 'operator_release',
            'release_status' => 'completed',
            'release_reason' => 'remote_hangup',
            'chatwoot_user_id' => 179
          }
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'completed',
        ended_at: ended_at,
        ended_by: 'user:179',
        end_reason: 'remote_hangup',
        duration_seconds: 7,
        last_event_at: later_last_event_at
      )
    end

    it 'preserves distinct native terminal reasons instead of collapsing them to failed or no-answer' do
      answered_at = Time.zone.parse(2.minutes.ago.iso8601)
      ended_at = Time.zone.parse(30.seconds.ago.iso8601)
      existing_call_session.update!(status: 'in_progress', answered_at: answered_at, last_event_at: answered_at)

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-native-busy-1',
          event: 'dial_status',
          status: 'busy',
          occurred_at: ended_at.iso8601,
          ended_at: ended_at.iso8601,
          answered_by: 'agent:42',
          ended_by: 'callee',
          end_reason: 'callee_busy',
          duration: 90
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'busy',
        answered_at: answered_at,
        answered_by: 'agent:42',
        ended_at: ended_at,
        ended_by: 'callee',
        end_reason: 'callee_busy',
        duration_seconds: 90
      )
      expect(account.telephony_events.find_by!(event_key: 'evt-native-busy-1')).to be_processed
    end

    it 'closes operator no-answer lifecycle events as native no_answer terminal state' do
      occurred_at = Time.zone.parse(15.seconds.ago.iso8601)
      existing_call_session.update!(status: 'ringing', last_event_at: 1.minute.ago)

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-operator-no-answer-1',
          event: 'operator_no_answer',
          occurred_at: occurred_at.iso8601,
          ended_by: 'operator',
          end_reason: 'operator_timeout'
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'no_answer',
        ended_at: occurred_at,
        ended_by: 'operator',
        end_reason: 'operator_timeout'
      )
      expect(result.legs.last).to include(
        'event_key' => 'evt-operator-no-answer-1',
        'event_type' => 'operator_no_answer',
        'status' => 'no_answer'
      )
    end

    it 'marks inbound calls missed when caller hangs up before the operator answers' do
      occurred_at = Time.zone.parse(15.seconds.ago.iso8601)
      started_at = occurred_at - 10.seconds
      existing_call_session.update!(
        status: 'ringing',
        direction: 'inbound',
        started_at: started_at,
        answered_at: nil,
        last_event_at: 1.minute.ago
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-inbound-operator-unanswered-1',
          event: 'session_completed',
          callDirection: 'inbound',
          occurred_at: occurred_at.iso8601,
          ended_by: 'caller',
          end_reason: 'voice_stream_ended_before_operator_answer'
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'missed',
        ended_at: occurred_at,
        ended_by: 'caller',
        end_reason: 'voice_stream_ended_before_operator_answer',
        answered_at: nil,
        duration_seconds: 10
      )
      expect(result.latest_voice_message.content_attributes.dig('data', 'status')).to eq('missed')
      expect(result.latest_voice_message.content_attributes.dig('data', 'duration')).to eq(10)
      expect(result.legs.last).to include(
        'event_key' => 'evt-inbound-operator-unanswered-1',
        'event_type' => 'session_completed',
        'status' => 'missed',
        'direction' => 'inbound'
      )

      recording_result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-inbound-operator-unanswered-recording-1',
          event: 'recording_ready',
          occurred_at: (occurred_at + 3.seconds).iso8601,
          recording_ref: 'voice-recordings/janus/530/call-retry-1/empty.wav',
          duration: 2
        )
      ).perform

      expect(recording_result.reload).to have_attributes(
        status: 'missed',
        duration_seconds: 10
      )
      expect(recording_result.latest_voice_message.content_attributes.dig('data', 'status')).to eq('missed')
      expect(recording_result.latest_voice_message.content_attributes.dig('data', 'duration')).to eq(10)
    end

    it 'normalizes call_ended caller_hangup reasons to cancelled' do
      occurred_at = Time.zone.parse(15.seconds.ago.iso8601)
      existing_call_session.update!(status: 'in_progress', last_event_at: 1.minute.ago)

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-call-ended-caller-hangup-1',
          event: 'call_ended',
          status: 'completed',
          occurred_at: occurred_at.iso8601,
          ended_by: 'caller',
          metadata: { hangup_reason: 'caller_hangup' }
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'cancelled',
        ended_at: occurred_at,
        ended_by: 'caller',
        end_reason: 'caller_hangup'
      )
      expect(result.legs.last).to include(
        'event_key' => 'evt-call-ended-caller-hangup-1',
        'event_type' => 'call_ended',
        'status' => 'cancelled'
      )
    end

    it 'keeps the backend-claimed operator when provider answered metadata is late or ambiguous' do
      claimed_binding = create(:telephony_agent_binding, :registered, account: account, user: create(:user, account: account, role: :agent))
      provider_binding = create(:telephony_agent_binding, :registered, account: account, user: create(:user, account: account, role: :agent))
      create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        content_attributes: { 'data' => { 'status' => 'ringing' } }
      )
      existing_call_session.update!(
        status: 'connecting',
        agent_binding: claimed_binding,
        metadata: {
          'metadata' => {
            'operator_pool' => true,
            'operator_pool_size' => 2,
            'operator_candidates' => [
              { 'agent_ref' => claimed_binding.agent_ref, 'user_id' => claimed_binding.user_id },
              { 'agent_ref' => provider_binding.agent_ref, 'user_id' => provider_binding.user_id }
            ],
            'operator_candidate_user_ids' => [claimed_binding.user_id, provider_binding.user_id],
            'operator_candidate_agent_refs' => [claimed_binding.agent_ref, provider_binding.agent_ref]
          },
          'operator_claim' => {
            'agent_binding_id' => claimed_binding.id,
            'user_id' => claimed_binding.user_id
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-operator-answered-claimed-1',
          event: 'operator_answered',
          occurred_at: Time.current.iso8601,
          metadata: { agent_ref: provider_binding.agent_ref, user_id: provider_binding.user_id }
        )
      ).perform

      expect(result.reload).to have_attributes(status: 'in_progress', agent_binding_id: claimed_binding.id)
      expect(result.latest_voice_message.content_attributes.dig('data', 'meta', 'operator_claim', 'user_id')).to eq(claimed_binding.user_id)
      expect(result.latest_voice_message.content_attributes.dig('data', 'accepted_by', 'name')).to eq(
        claimed_binding.user.display_name.presence || claimed_binding.user.name.presence || claimed_binding.user.email
      )
      expect(result.latest_voice_message.content_attributes.dig('data', 'meta', 'operator_candidate_agent_refs')).to contain_exactly(
        claimed_binding.agent_ref,
        provider_binding.agent_ref
      )
    end

    it 'does not downgrade a terminal call session when a late non-terminal event arrives' do
      existing_call_session.update!(status: 'completed', ended_at: 1.minute.ago)
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'completed', 'call_sid' => 'call-retry-1' } }
      )
      original_content_attributes = message.content_attributes.deep_dup

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-late-answered-1',
          event: 'answered',
          status: 'answered'
        )
      ).perform

      expect(result.reload.status).to eq('completed')
      expect(message.reload.content_attributes).to eq(original_content_attributes)
      expect(message.content_attributes.dig('data', 'status')).to eq('completed')
      expect(account.telephony_events.find_by!(event_key: 'evt-late-answered-1')).to be_processed
    end

    it 'does not rewrite a terminal remote hangup with a later operator terminal event' do
      remote_ended_at = 20.seconds.ago
      existing_call_session.update!(
        status: 'completed',
        ended_at: remote_ended_at,
        ended_by: 'caller',
        end_reason: 'remote_hangup',
        last_event_at: remote_ended_at
      )
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'completed', 'call_sid' => 'call-retry-1' } }
      )
      original_content_attributes = message.content_attributes.deep_dup

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-late-operator-terminal-1',
          event: 'session_completed',
          status: 'completed',
          ended_at: 10.seconds.ago.iso8601,
          ended_by: 'operator',
          end_reason: 'operator_hangup'
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'completed',
        ended_by: 'caller',
        end_reason: 'remote_hangup'
      )
      expect(result.ended_at.to_i).to eq(remote_ended_at.to_i)
      expect(message.reload.content_attributes).to eq(original_content_attributes)
      expect(account.telephony_events.find_by!(event_key: 'evt-late-operator-terminal-1')).to be_processed
    end

    it 'repairs a stale ringing voice bubble when a duplicate terminal event arrives after the call is terminal' do
      ended_at = Time.zone.parse(20.seconds.ago.iso8601)
      existing_call_session.update!(
        status: 'rejected',
        ended_at: ended_at,
        ended_by: 'system',
        end_reason: 'rejected_by_policy',
        last_event_at: ended_at
      )
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'ringing', 'call_sid' => 'call-retry-1' } }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-late-terminal-message-repair-1',
          event: 'rejected',
          status: 'rejected',
          ended_at: (ended_at + 1.second).iso8601,
          ended_by: 'system',
          reason: 'rejected_by_policy'
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'rejected',
        ended_by: 'system',
        end_reason: 'rejected_by_policy'
      )
      expect(result.ended_at.to_i).to eq(ended_at.to_i)
      expect(message.reload.content_attributes.dig('data', 'status')).to eq('rejected')
      expect(account.telephony_events.find_by!(event_key: 'evt-late-terminal-message-repair-1')).to be_processed
    end

    it 'still runs voice bubble side effects for a local webphone release after the terminal state was applied' do
      ended_at = Time.zone.parse(10.seconds.ago.iso8601)
      existing_call_session.update!(
        status: 'rejected',
        ended_at: ended_at,
        ended_by: 'user:7',
        end_reason: 'operator_rejected_from_browser',
        last_event_at: ended_at
      )
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'ringing', 'call_sid' => 'call-retry-1' } }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'webphone:rejected:call-retry-1:7',
          event: 'rejected',
          status: 'rejected',
          ended_at: (ended_at + 1.second).iso8601,
          ended_by: 'user:7',
          reason: 'operator_rejected_from_browser',
          metadata: { webphone_action: 'operator_release', chatwoot_user_id: 7 }
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'rejected',
        answered_by: nil,
        ended_by: 'user:7',
        end_reason: 'operator_rejected_from_browser'
      )
      expect(message.reload.content_attributes.dig('data', 'status')).to eq('rejected')
      expect(account.telephony_events.find_by!(event_key: 'webphone:rejected:call-retry-1:7')).to be_processed
    end

    it 'lets an earlier remote terminal event correct an operator hangup race' do
      operator_ended_at = 10.seconds.ago
      remote_ended_at = operator_ended_at - 2.seconds
      existing_call_session.update!(
        status: 'completed',
        ended_at: operator_ended_at,
        ended_by: 'operator',
        end_reason: 'operator_hangup',
        last_event_at: operator_ended_at
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-earlier-remote-terminal-1',
          event: 'call_status',
          status: 'completed',
          ended_at: remote_ended_at.iso8601,
          ended_by: 'caller',
          end_reason: 'remote_hangup'
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'completed',
        ended_by: 'caller',
        end_reason: 'remote_hangup'
      )
      expect(result.ended_at.to_i).to eq(remote_ended_at.to_i)
      expect(account.telephony_events.find_by!(event_key: 'evt-earlier-remote-terminal-1')).to be_processed
    end

    it 'closes a linked runtime child session when the parent bridge session is terminal' do
      ended_at = Time.zone.parse(10.seconds.ago.iso8601)
      answered_at = ended_at - 20.seconds
      child_session = create(
        :telephony_call_session,
        account: account,
        conversation: existing_call_session.conversation,
        contact: existing_call_session.contact,
        inbox: existing_call_session.inbox,
        number_binding: existing_call_session.number_binding,
        external_call_ref: 'runtime-child-call-1',
        status: 'ringing',
        last_event_at: 1.minute.ago
      )
      child_voice_message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:runtime-child-call-1',
        content_attributes: { 'data' => { 'status' => 'ringing', 'call_sid' => 'runtime-child-call-1' } }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-parent-terminal-child-close-1',
          event: 'session_completed',
          runtime_call_ref: 'runtime-child-call-1',
          answered_at: answered_at.iso8601,
          answered_by: 'user:42',
          occurred_at: ended_at.iso8601,
          ended_at: ended_at.iso8601,
          ended_by: 'caller',
          end_reason: 'media_stream_closed_after_audio'
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'completed',
        ended_at: ended_at,
        ended_by: 'caller',
        end_reason: 'media_stream_closed_after_audio'
      )
      expect(child_session.reload).to have_attributes(
        status: 'completed',
        answered_at: answered_at,
        answered_by: 'user:42',
        ended_at: ended_at,
        ended_by: 'caller',
        end_reason: 'media_stream_closed_after_audio'
      )
      expect(child_session.metadata.dig('ai_voice', 'linked_parent_terminal')).to include(
        'bridge_call_ref' => 'call-retry-1',
        'runtime_call_ref' => 'runtime-child-call-1',
        'event_key' => 'evt-parent-terminal-child-close-1'
      )
      expect(child_voice_message.reload.content_attributes.dig('data', 'status')).to eq('completed')
      expect(child_voice_message.content_attributes.dig('data', 'ai_voice')).to include(
        'enabled' => true,
        'state' => 'completed'
      )
      expect(child_session.legs.last).to include(
        'event_key' => 'evt-parent-terminal-child-close-1',
        'event_type' => 'session_completed',
        'status' => 'completed',
        'leg' => 'ai'
      )
    end

    it 'resyncs a terminal linked runtime child voice message on parent terminal retry' do
      ended_at = Time.zone.parse(15.seconds.ago.iso8601)
      answered_at = ended_at - 30.seconds
      child_session = create(
        :telephony_call_session,
        account: account,
        conversation: existing_call_session.conversation,
        contact: existing_call_session.contact,
        inbox: existing_call_session.inbox,
        number_binding: existing_call_session.number_binding,
        external_call_ref: 'runtime-child-call-retry-1',
        status: 'completed',
        ended_at: ended_at,
        ended_by: 'caller',
        end_reason: 'media_stream_closed_after_audio',
        last_event_at: ended_at,
        metadata: { 'ai_voice' => { 'enabled' => true } }
      )
      child_voice_message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:runtime-child-call-retry-1',
        content_attributes: { 'data' => { 'status' => 'ringing', 'call_sid' => 'runtime-child-call-retry-1' } }
      )

      described_class.new(
        payload: payload.merge(
          event_key: 'evt-parent-terminal-child-retry-sync-1',
          event: 'session_completed',
          runtime_call_ref: 'runtime-child-call-retry-1',
          answered_at: answered_at.iso8601,
          answered_by: 'user:42',
          occurred_at: ended_at.iso8601,
          ended_at: ended_at.iso8601,
          ended_by: 'caller',
          end_reason: 'media_stream_closed_after_audio'
        )
      ).perform

      expect(child_session.reload).to have_attributes(
        status: 'completed',
        answered_at: answered_at,
        answered_by: 'user:42',
        last_event_at: ended_at
      )
      expect(child_voice_message.reload.content_attributes.dig('data', 'status')).to eq('completed')
      expect(child_voice_message.content_attributes.dig('data', 'ai_voice')).to include('state' => 'completed')
    end

    it 'does not resurrect a linked runtime child when late runtime events arrive after parent terminal cleanup' do
      ended_at = Time.zone.parse(20.seconds.ago.iso8601)
      child_session = create(
        :telephony_call_session,
        account: account,
        conversation: existing_call_session.conversation,
        contact: existing_call_session.contact,
        inbox: existing_call_session.inbox,
        number_binding: existing_call_session.number_binding,
        external_call_ref: 'runtime-child-call-2',
        status: 'ringing',
        last_event_at: 1.minute.ago
      )

      described_class.new(
        payload: payload.merge(
          event_key: 'evt-parent-terminal-child-close-2',
          event: 'session_completed',
          runtime_call_ref: 'runtime-child-call-2',
          occurred_at: ended_at.iso8601,
          ended_at: ended_at.iso8601,
          ended_by: 'caller',
          end_reason: 'media_stream_closed_after_audio'
        )
      ).perform

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-late-runtime-child-ai-answered-1',
          call_ref: 'runtime-child-call-2',
          event: 'ai_answered',
          occurred_at: 5.seconds.ago.iso8601
        )
      ).perform

      expect(result).to eq(child_session)
      expect(child_session.reload).to have_attributes(
        status: 'completed',
        ended_at: ended_at,
        ended_by: 'caller',
        end_reason: 'media_stream_closed_after_audio'
      )
    end

    it 'treats late AI runtime events after finalize as diagnostic-only without mutating the finalized parent or bubble' do
      finalized_at = Time.zone.parse(30.seconds.ago.iso8601)
      existing_call_session.update!(
        status: 'completed',
        ended_at: finalized_at,
        ended_by: 'caller',
        end_reason: 'caller_hangup',
        duration_seconds: 18,
        recording_ref: 'voice-recordings/1/stable-parent.wav',
        metadata: {
          'ai_voice' => {
            'finalize' => {
              'event_id' => 'evt-finalize-stable-parent-1',
              'status' => 'completed',
              'reason' => 'caller_hangup',
              'recording_ref' => 'voice-recordings/1/stable-parent.wav'
            },
            'final_transcript' => [
              { 'speaker' => 'ai', 'text' => 'Стабильный финальный текст', 'at' => finalized_at.iso8601 }
            ]
          },
          'recording' => {
            'recording_ref' => 'voice-recordings/1/stable-parent.wav',
            'storage_key' => 'voice-recordings/1/stable-parent.wav'
          }
        }
      )
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: {
          'data' => {
            'call_sid' => 'call-retry-1',
            'status' => 'completed',
            'recording_ref' => 'voice-recordings/1/stable-parent.wav',
            'recording' => { 'storage_key' => 'voice-recordings/1/stable-parent.wav' },
            'duration' => 18,
            'ai_voice' => { 'enabled' => true, 'state' => 'completed' }
          }
        }
      )
      original_message_data = message.content_attributes.deep_dup

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-late-provider-stream-closed-after-finalize-1',
          event: 'session_failed',
          bridge_call_ref: 'call-retry-1',
          runtime_call_ref: 'runtime-late-after-finalize-1',
          occurred_at: Time.current.iso8601,
          ended_by: 'ai',
          end_reason: 'provider_stream_closed',
          duration: 310,
          recording_url: 'voice-recordings/1/late-provider.wav',
          payload: {
            reason: 'provider_stream_closed',
            recording_ref: 'voice-recordings/1/late-provider.wav'
          }
        )
      ).perform

      expect(result).to eq(existing_call_session)
      expect(account.telephony_events.find_by!(event_key: 'evt-late-provider-stream-closed-after-finalize-1')).to be_processed
      expect(existing_call_session.reload).to have_attributes(
        status: 'completed',
        ended_at: finalized_at,
        ended_by: 'caller',
        end_reason: 'caller_hangup',
        duration_seconds: 18,
        recording_ref: 'voice-recordings/1/stable-parent.wav'
      )
      expect(existing_call_session.metadata.dig('ai_voice', 'finalize', 'reason')).to eq('caller_hangup')
      expect(existing_call_session.metadata.dig('recording', 'storage_key')).to eq('voice-recordings/1/stable-parent.wav')
      expect(message.reload.content_attributes).to eq(original_message_data)
    end

    it 'does not create or activate a late runtime child when its bridge parent is already finalized' do
      finalized_at = Time.zone.parse(25.seconds.ago.iso8601)
      existing_call_session.update!(
        status: 'completed',
        ended_at: finalized_at,
        ended_by: 'caller',
        end_reason: 'caller_hangup',
        metadata: {
          'ai_voice' => {
            'finalize' => {
              'event_id' => 'evt-finalize-parent-for-late-child-1',
              'status' => 'completed',
              'reason' => 'caller_hangup'
            }
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-late-runtime-child-after-parent-finalize-1',
          call_ref: 'runtime-child-after-finalize-1',
          bridge_call_ref: 'call-retry-1',
          event: 'app_received_call',
          occurred_at: Time.current.iso8601
        )
      ).perform

      expect(result).to eq(existing_call_session)
      expect(account.telephony_call_sessions.find_by(external_call_ref: 'runtime-child-after-finalize-1')).to be_nil
      expect(existing_call_session.reload).to have_attributes(
        status: 'completed',
        ended_at: finalized_at,
        ended_by: 'caller',
        end_reason: 'caller_hangup'
      )
      expect(existing_call_session.legs).to be_blank
    end

    it 'ignores older event state when a timestamp shows the session already moved forward' do
      last_event_at = Time.zone.parse(2.minutes.ago.iso8601)
      existing_call_session.update!(status: 'in_progress', last_event_at: last_event_at)

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-stale-ringing-1',
          event: 'session_started',
          status: 'ringing',
          occurred_at: 5.minutes.ago.iso8601
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'in_progress',
        last_event_at: last_event_at
      )
      expect(account.telephony_events.find_by!(event_key: 'evt-stale-ringing-1')).to be_processed
    end

    it 'converges a stale AI answer without regressing terminal state or event time' do
      answered_at = Time.zone.parse(2.minutes.ago.iso8601)
      ended_at = Time.zone.parse(1.minute.ago.iso8601)
      last_event_at = Time.zone.parse(30.seconds.ago.iso8601)
      existing_call_session.update!(
        status: 'completed',
        started_at: answered_at - 10.seconds,
        answered_at: nil,
        answered_by: nil,
        ended_at: ended_at,
        ended_by: 'caller',
        end_reason: 'caller_hangup',
        duration_seconds: 60,
        last_event_at: last_event_at,
        metadata: { 'ai_voice' => { 'finalize' => { 'event_id' => 'evt-finalized-before-answer' } } }
      )
      finalized_metadata = existing_call_session.metadata.deep_dup

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-stale-ai-answered-1',
          event: 'ai_answered',
          occurred_at: answered_at.iso8601,
          metadata: { provider: 'openrouter' }
        )
      ).perform

      expect(result.reload).to have_attributes(
        status: 'completed',
        answered_at: answered_at,
        answered_by: 'ai_agent',
        ended_at: ended_at,
        ended_by: 'caller',
        end_reason: 'caller_hangup',
        duration_seconds: 60,
        last_event_at: last_event_at
      )
      expect(result.legs).to include(
        hash_including(
          'event_key' => 'evt-stale-ai-answered-1',
          'event_type' => 'ai_answered',
          'status' => 'in_progress',
          'leg' => 'ai',
          'answered_by' => 'ai_agent'
        )
      )
      expect(result.metadata).to eq(finalized_metadata)
    end

    it 'fails closed for terminal AI answer events without proven stale ordering' do
      last_event_at = Time.zone.parse(30.seconds.ago.iso8601)
      existing_call_session.update!(
        status: 'completed',
        answered_at: nil,
        answered_by: nil,
        ended_at: last_event_at,
        last_event_at: last_event_at,
        metadata: { 'ai_voice' => { 'finalize' => { 'event_id' => 'evt-finalized' } } }
      )

      {
        'equal' => last_event_at,
        'future' => last_event_at + 1.second,
        'missing' => nil
      }.each do |suffix, occurred_at|
        described_class.new(
          payload: payload.merge(
            event_key: "evt-terminal-ai-answer-#{suffix}",
            event: 'ai_answered',
            occurred_at: occurred_at&.iso8601
          )
        ).perform
      end

      result = existing_call_session.reload
      expect(result).to have_attributes(status: 'completed', answered_at: nil, answered_by: nil)
      expect(result.legs).not_to include(hash_including('event_type' => 'ai_answered'))
      expect(result.metadata.dig('ai_voice', 'finalize')).to eq('event_id' => 'evt-finalized')
    end

    it 'does not let a repairable stale AI answer replace accepted runtime telemetry' do
      accepted_at = Time.zone.parse(10.seconds.ago.iso8601)
      accepted = described_class.new(
        payload: payload.merge(
          event_key: 'evt-runtime-accepted',
          event: 'runtime_connected',
          occurred_at: accepted_at.iso8601,
          runtime_engine: 'pipecat',
          runtime_session_id: 'runtime-current',
          metadata: {
            ai_voice_event: { payload: { ai_provider: 'openrouter', pipeline_version: '2.0.0' } }
          }
        )
      ).perform
      expect(accepted.reload.metadata.fetch('ai_voice')).to include(
        'runtime_session_id' => 'runtime-current',
        'ai_provider' => 'openrouter',
        'pipeline_version' => '2.0.0'
      )

      stale = described_class.new(
        payload: payload.merge(
          event_key: 'evt-ai-answer-stale',
          event: 'ai_answered',
          occurred_at: (accepted_at - 1.second).iso8601,
          runtime_engine: 'pipecat',
          runtime_session_id: 'runtime-stale',
          metadata: {
            ai_voice_event: { payload: { provider: 'gemini-live', pipeline_version: '1.0.0' } }
          }
        )
      ).perform

      expect(stale.reload.metadata.fetch('ai_voice')).to include(
        'runtime_session_id' => 'runtime-current',
        'ai_provider' => 'openrouter',
        'pipeline_version' => '2.0.0'
      )
    end

    it 'maps AI voice lifecycle events to native call status, AI leg audit and voice bubble state' do
      occurred_at = Time.zone.parse(30.seconds.ago.iso8601)
      existing_call_session.update!(provider: 'asterisk_analog')
      create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        content_attributes: { 'data' => { 'status' => 'ringing' } }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-ai-answered-1',
          event: 'ai_answered',
          occurred_at: occurred_at.iso8601,
          runtime_engine: 'pipecat',
          metadata: { ai_provider: 'fish', provider: 'fish' }
        )
      ).perform

      expect(result.reload).to have_attributes(
        provider: 'asterisk_analog',
        status: 'in_progress',
        answered_at: occurred_at,
        answered_by: 'ai_agent'
      )
      expect(result.legs).to include(
        hash_including(
          'event_key' => 'evt-ai-answered-1',
          'event_type' => 'ai_answered',
          'status' => 'in_progress',
          'leg' => 'ai',
          'answered_by' => 'ai_agent'
        )
      )
      expect(result.latest_voice_message.content_attributes.dig('data', 'ai_voice')).to include(
        'enabled' => true,
        'answered' => true,
        'state' => 'answered',
        'latest_event' => 'ai_answered'
      )
      expect(result.metadata.dig('ai_voice', 'ai_provider')).to eq('fish')
    end

    it 'returns the AI voice bubble to answered after speaking stops' do
      create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        content_attributes: { 'data' => { 'status' => 'in_progress' } }
      )
      existing_call_session.update!(status: 'in_progress', answered_by: 'ai_agent')

      started = described_class.new(
        payload: payload.merge(
          event_key: 'evt-ai-speaking-started',
          event: 'ai_speaking',
          occurred_at: 1.second.ago.iso8601,
          metadata: { state: 'started' }
        )
      ).perform
      expect(started.latest_voice_message.reload.content_attributes.dig('data', 'ai_voice', 'state')).to eq('speaking')

      stopped = described_class.new(
        payload: payload.merge(
          event_key: 'evt-ai-speaking-stopped',
          event: 'ai_speaking',
          occurred_at: Time.current.iso8601,
          metadata: { state: 'stopped' }
        )
      ).perform
      expect(stopped.latest_voice_message.reload.content_attributes.dig('data', 'ai_voice', 'state')).to eq('answered')
    end

    it 'keeps caller interruptions and tool events non-terminal while preserving audit legs and voice bubble tools' do
      create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        content_attributes: { 'data' => { 'status' => 'in_progress' } }
      )
      existing_call_session.update!(status: 'in_progress')

      %w[caller_interrupted tool_started tool_completed tool_failed tool_suppressed tool_async_completed tool_async_failed post_tool_model_stall
         tool_result_deferred tool_result_delivery_completed tool_result_delivery_failed terminal_confirmation_missing direct_tool_context_barrier_timeout
         direct_tool_speech_deferred direct_tool_speech_not_started ai_speaking].each do |event_name|
        result = described_class.new(
          payload: payload.merge(
            event_key: "evt-#{event_name}",
            event: event_name,
            occurred_at: Time.current.iso8601,
            payload: {
              tool_name: 'faq_lookup',
              request_id: 'tool-req-1',
              ok: event_name.include?('completed'),
              input: { query: 'цена' },
              output: event_name.include?('completed') ? { answer: '1000 тг' } : nil
            }.compact
          )
        ).perform

        expect(result.reload.status).to eq('in_progress')
        expect(result.legs.last['event_type']).to eq(event_name)
      end

      tools = existing_call_session.latest_voice_message.reload.content_attributes.dig('data', 'tools')
      expect(tools.map { |tool| tool['event'] }).to include(
        'tool_started', 'tool_completed', 'tool_failed', 'tool_suppressed', 'tool_async_completed', 'tool_async_failed'
      )
      expect(tools.map { |tool| tool['name'] }).to all(eq('faq_lookup'))
      expect(tools.filter_map { |tool| tool['request_id'] }).to all(eq('tool-req-1'))
      expect(tools.map { |tool| tool['call_ref'] }).to all(eq(existing_call_session.external_call_ref))
      expect(tools.map { |tool| tool['runtime_call_ref'] }).to all(eq(existing_call_session.external_call_ref))
      expect(tools.map { |tool| tool['conversation_id'] }).to all(eq(existing_call_session.conversation_id))
      expect(tools.map { |tool| tool['input'] }).to all(eq({ 'query' => 'цена' }))
      completed_tool = tools.find { |tool| tool['event'] == 'tool_completed' }
      expect(completed_tool['output']).to eq({ 'answer' => '1000 тг' })
    end

    it 'preserves false tool input and output values in voice bubble traces' do
      create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        content_attributes: { 'data' => { 'status' => 'in_progress' } }
      )
      existing_call_session.update!(status: 'in_progress')

      described_class.new(
        payload: payload.merge(
          event_key: 'evt-tool-false-output',
          event: 'tool_completed',
          occurred_at: Time.current.iso8601,
          payload: {
            tool_name: 'availability_check',
            request_id: 'tool-req-false',
            ok: true,
            input: false,
            output: false
          },
          metadata: {
            input: { query: 'fallback input' },
            output: { answer: 'fallback output' }
          }
        )
      ).perform

      tools = existing_call_session.latest_voice_message.reload.content_attributes.dig('data', 'tools')
      tool = tools.find { |item| item['request_id'] == 'tool-req-false' }
      expect(tool['input']).to be(false)
      expect(tool['output']).to be(false)
    end

    it 'stores first_audio_out_write as non-terminal AI telemetry with stream correlation' do
      existing_call_session.update!(status: 'in_progress', answered_by: 'ai_agent')
      voice_message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'in_progress' } }
      )
      legacy_message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        content_attributes: { 'data' => { 'status' => 'ringing' } }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-first-audio-out-write-1',
          event: 'first_audio_out_write',
          occurred_at: Time.current.iso8601,
          media_session_ref: 'media-session-telemetry',
          stream_ref: 'stream-telemetry',
          payload: {
            first_audio_out_write_at: '2026-05-17T12:00:00.000Z',
            first_audio_out_write_bytes: 320,
            first_audio_out_write_kind: 'keepalive_silence',
            first_audio_out_non_zero_ratio: 0,
            first_audio_out_rms: 0
          }
        )
      ).perform

      expect(result.reload.status).to eq('in_progress')
      expect(result.legs.last).to include(
        'event_key' => 'evt-first-audio-out-write-1',
        'event_type' => 'first_audio_out_write',
        'status' => 'in_progress',
        'leg' => 'ai',
        'media_session_ref' => 'media-session-telemetry',
        'stream_ref' => 'stream-telemetry'
      )
      expect(result.metadata.dig('last_payload', 'payload')).to include(
        'first_audio_out_write_at' => '2026-05-17T12:00:00.000Z',
        'first_audio_out_write_bytes' => 320,
        'first_audio_out_write_kind' => 'keepalive_silence',
        'first_audio_out_non_zero_ratio' => 0,
        'first_audio_out_rms' => 0
      )
      expect(voice_message.reload.content_attributes.dig('data', 'ai_voice')).to include(
        'latest_event' => 'first_audio_out_write',
        'state' => 'answered'
      )
      expect(legacy_message.reload.content_attributes.dig('data', 'ai_voice')).to be_blank
    end

    it 'stores OneLink runtime recording_ready metadata after finalize without changing terminal call state' do
      existing_call_session.update!(
        status: 'completed',
        ended_at: 1.minute.ago,
        metadata: {
          'ai_voice' => {
            'finalize' => {
              'event_id' => 'evt-finalize-before-recording-ready-1',
              'status' => 'completed',
              'reason' => 'caller_hangup'
            }
          }
        }
      )
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'completed' } }
      )
      legacy_message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        content_attributes: { 'data' => { 'status' => 'completed' } }
      )

      account.update!(call_transcriptions: true)

      result = nil

      expect do
        result = described_class.new(
          payload: payload.merge(
            event_key: 'evt-recording-ready-1',
            event: 'recording_ready',
            occurred_at: Time.current.iso8601,
            payload: {
              recording_ref: 'recordings/accounts/1/calls/call-retry-1.wav',
              storage_key: 'voice-recordings/1/call-retry-1.wav',
              byte_size: 12_345,
              content_type: 'audio/wav',
              sha256: 'abc123',
              duration_ms: 90_000,
              recorded_by: 'onelink-ai-voice',
              mode: 'ai_voice',
              layout: 'dual_channel_stereo',
              channel_layout: { left: 'caller', right: 'voice_agent' },
              inbound_bytes: 4096,
              outbound_bytes: 2048
            },
            metadata: {
              recording: {
                writer: 'onelink-ai-voice',
                storage_provider: 'local'
              }
            }
          )
        ).perform

        expect(result.reload).to have_attributes(
          status: 'completed',
          recording_ref: 'recordings/accounts/1/calls/call-retry-1.wav',
          duration_seconds: 90
        )
        expect(result.metadata.dig('recording', 'storage_key')).to eq('voice-recordings/1/call-retry-1.wav')
        expect(result.metadata.dig('recording', 'byte_size')).to eq(12_345)
        expect(result.metadata.dig('recording', 'source')).to eq('onelink_runtime')
        expect(result.metadata.dig('recording', 'layout')).to eq('dual_channel_stereo')
        expect(result.metadata.dig('recording', 'channel_layout')).to eq({ 'left' => 'caller', 'right' => 'voice_agent' })
        expect(result.metadata.dig('recording', 'inbound_bytes')).to eq(4096)
        expect(result.metadata.dig('recording', 'outbound_bytes')).to eq(2048)
        expect(result.metadata.dig('recording', 'transcription', 'status')).to eq('queued')
        expect(result.metadata.dig('metadata', 'recording', 'writer')).to eq('onelink-ai-voice')
        expect(result.conversation.additional_attributes.dig('recording', 'storage_key')).to eq('voice-recordings/1/call-retry-1.wav')
        expect(message.reload.content_attributes.dig('data', 'recording', 'storage_key')).to eq('voice-recordings/1/call-retry-1.wav')
        recording_url = message.content_attributes.dig('data', 'recording_url')
        expect(recording_url).to start_with("/api/v1/accounts/#{account.id}/telephony/calls/call-retry-1/recording?")
        expect(recording_url).to include('recording_token=')
        expect(message.content_attributes.dig('data', 'status')).to eq('completed')
      end.to have_enqueued_job(Telephony::CallRecordingTranscriptionJob).with(existing_call_session.id)

      expect(result.reload).to have_attributes(
        status: 'completed',
        recording_ref: 'recordings/accounts/1/calls/call-retry-1.wav',
        duration_seconds: 90
      )
      expect(result.metadata.dig('recording', 'storage_key')).to eq('voice-recordings/1/call-retry-1.wav')
      expect(result.metadata.dig('recording', 'byte_size')).to eq(12_345)
      expect(result.metadata.dig('recording', 'source')).to eq('onelink_runtime')
      expect(result.metadata.dig('recording', 'layout')).to eq('dual_channel_stereo')
      expect(result.metadata.dig('recording', 'channel_layout')).to eq({ 'left' => 'caller', 'right' => 'voice_agent' })
      expect(result.metadata.dig('metadata', 'recording', 'writer')).to eq('onelink-ai-voice')
      expect(result.conversation.additional_attributes.dig('recording', 'storage_key')).to eq('voice-recordings/1/call-retry-1.wav')
      expect(message.reload.content_attributes.dig('data', 'recording', 'storage_key')).to eq('voice-recordings/1/call-retry-1.wav')
      recording_url = message.content_attributes.dig('data', 'recording_url')
      expect(recording_url).to start_with("/api/v1/accounts/#{account.id}/telephony/calls/call-retry-1/recording?")
      expect(recording_url).to include('recording_token=')
      expect(message.content_attributes.dig('data', 'status')).to eq('completed')
      expect(legacy_message.reload.content_attributes.dig('data', 'recording')).to be_blank
      expect(legacy_message.content_attributes.dig('data', 'recording_ref')).to be_blank
    end

    it 'keeps playable recording metadata while flagging missing voice-agent outbound audio as degraded' do
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'completed' } }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-recording-ready-degraded-outbound-1',
          event: 'recording_ready',
          occurred_at: Time.current.iso8601,
          payload: {
            recording_ref: 'recordings/accounts/1/calls/call-retry-1.wav',
            storage_key: 'voice-recordings/1/call-retry-1.wav',
            byte_size: 12_345,
            content_type: 'audio/wav',
            duration_ms: 30_000,
            recorded_by: 'onelink-ai-voice',
            mode: 'ai_voice',
            layout: 'dual_channel_stereo',
            channel_layout: { left: 'caller', right: 'voice_agent' },
            inbound_bytes: 4096,
            outbound_bytes: 0,
            recording_status: 'degraded',
            degraded: true,
            missing_direction: 'outbound',
            reason: 'voice_agent_audio_missing'
          }
        )
      ).perform

      expect(result.reload.metadata['recording']).to include(
        'storage_key' => 'voice-recordings/1/call-retry-1.wav',
        'inbound_bytes' => 4096,
        'outbound_bytes' => 0,
        'recording_status' => 'degraded',
        'degraded' => true,
        'missing_direction' => 'outbound',
        'reason' => 'voice_agent_audio_missing'
      )
      expect(message.reload.content_attributes.dig('data', 'recording')).to include(
        'recording_status' => 'degraded',
        'degraded' => true,
        'missing_direction' => 'outbound'
      )
      expect(message.content_attributes.dig('data', 'recording_url')).to be_present
    end

    it 'attaches an outbound recording to the existing call session when a technical ingress belongs to another channel' do
      other_account = create(:account)
      create(:telephony_number_binding, account: other_account, phone_number: '9098', ingress_number: '9098')
      voice_channel = create(:channel_voice, :sipuni, account: account, phone_number: '+77070001001')
      voice_inbox = voice_channel.inbox
      number_binding = Telephony::NumberBinding.find_by!(account: account, inbox: voice_inbox)
      conversation = existing_call_session.conversation
      contact_inbox = create(:contact_inbox, contact: conversation.contact, inbox: voice_inbox)
      conversation.update!(inbox: voice_inbox, contact_inbox: contact_inbox)
      answered_at = Time.zone.parse(45.seconds.ago.iso8601)
      ended_at = answered_at + 12.seconds
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'outbound',
        status: 'completed',
        inbox: voice_inbox,
        number_binding: number_binding,
        from_number: '+77070001001',
        to_number: '+77070001002',
        answered_at: answered_at,
        ended_at: ended_at,
        duration_seconds: 12
      )
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: voice_inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: {
          'data' => {
            'status' => 'completed',
            'call_sid' => 'call-retry-1',
            'call_direction' => 'outbound'
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-outbound-recording-technical-ingress-1',
          provider: 'sipuni',
          event: 'recording_ready',
          status: 'completed',
          direction: 'outbound',
          ingress_number: '9098',
          caller_number: '',
          occurred_at: ended_at.iso8601,
          recording_ref: 'voice-recordings/janus/8/call-retry-1/audio.wav',
          storage_key: 'voice-recordings/janus/8/call-retry-1/audio.wav',
          byte_size: 195_884,
          duration_seconds: 12
        )
      ).perform

      expect(result.reload).to have_attributes(
        inbox_id: voice_inbox.id,
        number_binding_id: number_binding.id,
        recording_ref: 'voice-recordings/janus/8/call-retry-1/audio.wav',
        status: 'completed'
      )
      expect(message.reload.content_attributes.dig('data', 'recording_url')).to be_present
    end

    it 'does not expose or transcribe outbound recordings when the customer never answered' do
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'outbound',
        status: 'no_answer',
        answered_at: nil,
        started_at: 30.seconds.ago,
        ended_at: 5.seconds.ago,
        duration_seconds: 25
      )
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'no_answer' } }
      )
      account.update!(call_transcriptions: true)

      result = nil

      expect do
        result = described_class.new(
          payload: payload.merge(
            event_key: 'evt-outbound-no-answer-recording-ready-1',
            provider: 'sipuni',
            direction: 'outbound',
            call_direction: 'outbound',
            event: 'recording_ready',
            status: 'no_answer',
            payload: {
              recording_ref: 'recordings/accounts/1/calls/call-retry-1.wav',
              storage_key: 'voice-recordings/1/no-answer-call-retry-1.wav',
              content_type: 'audio/wav',
              duration_ms: 25_000
            }
          )
        ).perform
      end.not_to have_enqueued_job(Telephony::CallRecordingTranscriptionJob)

      aggregate_failures do
        expect(result.reload.recording_ref).to eq('recordings/accounts/1/calls/call-retry-1.wav')
        expect(result.metadata.dig('recording', 'storage_key')).to eq('voice-recordings/1/no-answer-call-retry-1.wav')
        expect(message.reload.content_attributes.dig('data', 'recording')).to be_blank
        expect(message.content_attributes.dig('data', 'recording_ref')).to be_blank
        expect(message.content_attributes.dig('data', 'recording_url')).to be_blank
        expect(result.metadata.dig('recording', 'transcription')).to be_blank
      end
    end

    it 'recreates the canonical terminal native SIP bubble when only a branch bubble remains' do
      conversation = existing_call_session.conversation
      voice_channel = create(:channel_voice, :sipuni, account: account, phone_number: '+77000001001')
      voice_inbox = voice_channel.inbox
      contact_inbox = create(
        :contact_inbox,
        contact: conversation.contact,
        inbox: voice_inbox,
        source_id: '+77000001002'
      )
      conversation.update!(
        inbox: voice_inbox,
        contact_inbox: contact_inbox,
        identifier: existing_call_session.external_call_ref
      )
      old_started_at = Time.zone.parse(10.minutes.ago.iso8601)
      new_started_at = Time.zone.parse(1.minute.ago.iso8601)
      old_logical_key = 'native-sip-inbound:old-missing-message'
      new_logical_key = 'native-sip-inbound:new-current-call'
      existing_call_session.update!(
        inbox: voice_inbox, number_binding: voice_inbox.telephony_number_binding,
        provider: 'sipuni', direction: 'inbound', status: 'completed',
        started_at: old_started_at, answered_at: old_started_at + 2.seconds, ended_at: old_started_at + 20.seconds,
        duration_seconds: 18, last_event_at: old_started_at + 20.seconds,
        from_number: '+77000001002', to_number: '+77000001001',
        metadata: { 'metadata' => { 'logical_call_key' => old_logical_key, 'call_group_key' => old_logical_key } }
      )
      conversation.messages.voice_calls.delete_all
      branch_call_session = create(
        :telephony_call_session,
        account: account, conversation: conversation, contact: existing_call_session.contact,
        inbox: voice_inbox, number_binding: existing_call_session.number_binding,
        provider: 'sipuni', direction: 'inbound', external_call_ref: 'old-branch-call-ref', status: 'no_answer',
        created_at: old_started_at + 1.second, started_at: old_started_at + 1.second, ended_at: old_started_at + 19.seconds,
        from_number: '+77000001002', to_number: '+77000001001',
        metadata: {
          'metadata' => {
            'logical_call_key' => old_logical_key,
            'call_group_key' => old_logical_key,
            'logical_call_group_ref' => existing_call_session.external_call_ref
          }
        }
      )
      branch_message = create(
        :message,
        account: account, conversation: conversation, inbox: voice_inbox,
        content_type: 'voice_call', source_id: branch_call_session.voice_call_source_id,
        content_attributes: {
          'data' => {
            'call_sid' => branch_call_session.external_call_ref,
            'status' => 'ringing',
            'logical_call_key' => old_logical_key,
            'call_group_key' => old_logical_key
          }
        }
      )
      expect(existing_call_session.reload.logical_group_sessions.map(&:id)).to include(branch_call_session.id)
      new_call_session = create(
        :telephony_call_session,
        account: account, conversation: conversation, contact: existing_call_session.contact,
        inbox: existing_call_session.inbox, number_binding: existing_call_session.number_binding,
        provider: 'sipuni', direction: 'inbound', external_call_ref: 'new-current-call-ref', status: 'ringing',
        started_at: new_started_at, from_number: '+77000001002', to_number: '+77000001001',
        metadata: { 'metadata' => { 'logical_call_key' => new_logical_key, 'call_group_key' => new_logical_key } }
      )
      conversation.update!(
        additional_attributes: {
          'telephony_call_ref' => new_call_session.external_call_ref,
          'call_status' => 'ringing',
          'call_direction' => 'inbound',
          'meta' => { 'initiated_at' => new_started_at.to_i }
        }
      )
      create(
        :message,
        account: account,
        conversation: conversation,
        inbox: voice_inbox,
        content_type: 'voice_call',
        source_id: new_call_session.voice_call_source_id,
        content_attributes: { 'data' => { 'call_sid' => new_call_session.external_call_ref, 'status' => 'completed' } }
      )

      service = described_class.new(
        payload: payload.merge(
          event_key: 'evt-late-terminal-missing-message-recovery-1',
          provider: 'sipuni',
          event: 'session_completed',
          status: 'completed',
          occurred_at: existing_call_session.ended_at.iso8601
        )
      )
      expect(service).to receive(:reconcile_stale_terminal_voice_message!).and_call_original

      result = service.perform

      expect(result).to eq(existing_call_session)
      recovered_conversation = result.reload.conversation
      expect(recovered_conversation).to eq(conversation)
      message = recovered_conversation.messages.voice_calls.find_by!(source_id: existing_call_session.voice_call_source_id)
      expect(message.content_attributes.dig('data', 'status')).to eq('completed')
      expect(Message.exists?(branch_message.id)).to be(false)
      expect(conversation.messages.voice_calls.where(source_id: existing_call_session.voice_call_source_id)).to exist
      expect(conversation.reload.additional_attributes).to include(
        'telephony_call_ref' => new_call_session.external_call_ref,
        'call_status' => 'ringing'
      )
    end

    it 'attaches a terminal-first duplicate broadcast branch without duplicate or recovery bubbles' do
      conversation = existing_call_session.conversation
      voice_channel = create(:channel_voice, :sipuni, account: account, phone_number: '+15555551001')
      voice_inbox = voice_channel.inbox
      contact_inbox = create(
        :contact_inbox,
        contact: conversation.contact,
        inbox: voice_inbox,
        source_id: '+15555551002'
      )
      logical_key = 'native-sip-inbound:fanout-regression'
      started_at = 1.minute.ago
      conversation.update!(
        inbox: voice_inbox,
        contact_inbox: contact_inbox,
        identifier: existing_call_session.external_call_ref,
        additional_attributes: {
          'telephony_call_ref' => existing_call_session.external_call_ref,
          'call_status' => 'ringing',
          'call_direction' => 'inbound'
        }
      )
      existing_call_session.update!(
        provider: 'sipuni', direction: 'inbound', status: 'ringing',
        inbox: voice_inbox, number_binding: voice_inbox.telephony_number_binding,
        started_at: started_at, from_number: '+15555551002', to_number: '+15555551001',
        metadata: {
          'metadata' => {
            'logical_call_key' => logical_key,
            'call_group_key' => logical_key,
            'route_reason' => 'operator_route'
          }
        }
      )
      canonical_message = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: voice_inbox,
        content_type: 'voice_call',
        source_id: existing_call_session.voice_call_source_id,
        content_attributes: {
          'data' => {
            'provider' => 'sipuni',
            'call_sid' => existing_call_session.external_call_ref,
            'status' => 'ringing',
            'logical_call_key' => logical_key,
            'call_group_key' => logical_key
          }
        }
      )
      duplicate_session = create(
        :telephony_call_session,
        account: account,
        conversation: nil,
        contact: nil,
        inbox: voice_inbox,
        number_binding: voice_inbox.telephony_number_binding,
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'duplicate-branch-206',
        status: 'no_answer',
        started_at: started_at + 1.second,
        ended_at: Time.current,
        from_number: '+15555551002',
        to_number: '+15555551001',
        metadata: {
          'metadata' => {
            'logical_call_key' => logical_key,
            'call_group_key' => logical_key,
            'logical_call_group_ref' => existing_call_session.external_call_ref,
            'logical_call_root_ref' => existing_call_session.external_call_ref,
            'route_reason' => 'duplicate_broadcast_branch'
          }
        }
      )
      linked_runtime_session = create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        contact: existing_call_session.contact,
        inbox: voice_inbox,
        number_binding: voice_inbox.telephony_number_binding,
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'duplicate-runtime-child-206',
        status: 'ringing',
        started_at: started_at + 2.seconds,
        metadata: { 'ai_voice' => { 'enabled' => true } }
      )

      service = described_class.new(
        payload: payload.merge(
          event_key: 'evt-duplicate-branch-ended-1',
          call_ref: duplicate_session.external_call_ref,
          provider: 'sipuni',
          event: 'session_completed',
          runtime_call_ref: linked_runtime_session.external_call_ref,
          status: 'no_answer',
          direction: 'inbound',
          occurred_at: Time.current.iso8601
        )
      )
      expect(service).to receive(:enqueue_external_recording_cache).with(existing_call_session).and_call_original

      expect do
        service.perform
      end.not_to change(Conversation, :count)

      expect(duplicate_session.reload.conversation).to eq(conversation)
      expect(linked_runtime_session.reload).to be_terminal
      expect(linked_runtime_session.ended_at).to be_present
      expect(conversation.messages.voice_calls.pluck(:source_id)).to contain_exactly(
        canonical_message.source_id,
        linked_runtime_session.voice_call_source_id
      )
      expect(conversation.messages.voice_calls.where(source_id: duplicate_session.voice_call_source_id)).to be_empty
      expect(account.conversations.where(identifier: "voice-recovery:#{duplicate_session.id}")).to be_empty
    end

    it 'creates an absent canonical conversation with the root ref before attaching a duplicate branch' do
      voice_channel = create(:channel_voice, :sipuni, account: account, phone_number: '+15551202001')
      voice_inbox = voice_channel.inbox
      logical_key = 'native-sip-inbound:duplicate-first'
      started_at = 1.minute.ago
      canonical_session = create(
        :telephony_call_session,
        account: account,
        conversation: nil,
        contact: nil,
        inbox: voice_inbox,
        number_binding: voice_inbox.telephony_number_binding,
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'canonical-root-207',
        status: 'ringing',
        started_at: started_at,
        from_number: '+15551202002',
        to_number: '+15551202001',
        metadata: {
          'metadata' => {
            'logical_call_key' => logical_key,
            'call_group_key' => logical_key,
            'route_reason' => 'operator_route'
          }
        }
      )
      duplicate_session = create(
        :telephony_call_session,
        account: account,
        conversation: nil,
        contact: nil,
        inbox: voice_inbox,
        number_binding: voice_inbox.telephony_number_binding,
        provider: 'sipuni',
        direction: 'inbound',
        external_call_ref: 'duplicate-branch-207',
        status: 'ringing',
        started_at: started_at + 1.second,
        from_number: '+15551202002',
        to_number: '+15551202001',
        metadata: {
          'metadata' => {
            'logical_call_key' => logical_key,
            'call_group_key' => logical_key,
            'logical_call_group_ref' => canonical_session.external_call_ref,
            'logical_call_root_ref' => canonical_session.external_call_ref,
            'route_reason' => 'duplicate_broadcast_branch'
          }
        }
      )
      service = described_class.new(
        payload: payload.merge(
          event_key: 'evt-duplicate-branch-started-before-root-conversation-1',
          call_ref: duplicate_session.external_call_ref,
          provider: 'sipuni',
          event: 'session_started',
          status: 'ringing',
          direction: 'inbound',
          from_number: '+15551202002',
          to_number: '+15551202001',
          occurred_at: duplicate_session.started_at.iso8601
        )
      )
      expect(service).to receive(:enqueue_external_recording_cache).with(canonical_session).and_call_original

      expect { service.perform }.to change(Conversation, :count).by(1)

      canonical_conversation = canonical_session.reload.conversation
      expect(canonical_conversation.additional_attributes).to include(
        'telephony_call_ref' => canonical_session.external_call_ref,
        'call_status' => 'ringing'
      )
      expect(duplicate_session.reload.conversation).to eq(canonical_conversation)
      expect(canonical_conversation.messages.voice_calls.pluck(:source_id)).to eq([canonical_session.voice_call_source_id])
    end

    it 'collapses a rapid terminal Janus handoff after syncing the current voice message' do
      current_created_at = Time.current.change(usec: 0)
      identity = {
        'telephony_sip_profile_id' => 70,
        'registration_instance_id' => 'registration-instance-handoff',
        'janus_session_id' => 'janus-session-handoff',
        'janus_handle_id' => 'janus-handle-handoff'
      }
      previous = create(
        :telephony_call_session,
        account: account,
        conversation: existing_call_session.conversation,
        contact: existing_call_session.contact,
        inbox: existing_call_session.inbox,
        number_binding: existing_call_session.number_binding,
        provider: 'binotel',
        direction: 'inbound',
        external_call_ref: 'binotel:janus:70:previous-handoff',
        status: 'no_answer',
        started_at: current_created_at - 18.seconds,
        ended_at: current_created_at - 1.second,
        end_reason: 'remote_hangup',
        from_number: '+770****7060',
        to_number: '+770****1744',
        created_at: current_created_at - 18.seconds,
        metadata: {
          'metadata' => identity.merge(
            'logical_call_key' => 'janus-inbound:previous-handoff',
            'logical_call_group_ref' => 'binotel:janus:70:previous-handoff'
          )
        }
      )
      existing_call_session.update!(
        provider: 'binotel',
        direction: 'inbound',
        external_call_ref: 'binotel:janus:70:current-handoff',
        status: 'ringing',
        started_at: current_created_at,
        from_number: '+770****7060',
        to_number: '+770****1744',
        created_at: current_created_at,
        metadata: {
          'metadata' => identity.merge(
            'logical_call_key' => 'janus-inbound:current-handoff',
            'logical_call_group_ref' => 'binotel:janus:70:current-handoff'
          )
        }
      )
      previous_message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: previous.voice_call_source_id,
        content_attributes: { 'data' => { 'call_sid' => previous.external_call_ref, 'status' => 'no_answer' } }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-terminal-native-sip-handoff',
          call_ref: existing_call_session.external_call_ref,
          provider: 'binotel',
          event: 'operator_no_answer',
          status: 'no_answer',
          direction: 'inbound',
          reason: 'remote_hangup',
          occurred_at: (current_created_at + 10.seconds).iso8601
        )
      ).perform

      expect(result.reload.logical_call_key).to eq('janus-inbound:current-handoff')
      expect(result.logical_history_key).to eq(previous.reload.logical_history_key)
      expect(Message.exists?(previous_message.id)).to be(false)
      expect(result.exact_voice_message).to be_present
    end

    it 'preserves a nearby redial without explicit native SIP group identity' do
      conversation = existing_call_session.conversation
      new_started_at = Time.zone.parse(1.minute.ago.iso8601)
      old_started_at = new_started_at - 45.seconds
      old_message = create(
        :message,
        account: account, conversation: conversation, inbox: existing_call_session.inbox,
        content_type: 'voice_call', source_id: 'voice_call:older-distinct-call', created_at: old_started_at,
        content_attributes: {
          'data' => {
            'provider' => 'sipuni', 'status' => 'completed', 'call_sid' => 'older-distinct-call',
            'call_direction' => 'inbound', 'from_number' => '+770****1002', 'to_number' => '+770****1001'
          }
        }
      )
      existing_call_session.update!(
        provider: 'sipuni', direction: 'inbound', status: 'no_answer',
        started_at: new_started_at, answered_at: nil, ended_at: new_started_at + 15.seconds,
        from_number: '+770****1002', to_number: '+770****1001',
        metadata: { 'metadata' => {} }
      )
      conversation.update!(
        additional_attributes: {
          'telephony_call_ref' => existing_call_session.external_call_ref,
          'call_status' => 'no_answer',
          'call_direction' => 'inbound',
          'meta' => { 'initiated_at' => new_started_at.to_i }
        }
      )

      described_class.new(payload: payload).send(:sync_voice_message!, existing_call_session.reload)

      expect(Message.exists?(old_message.id)).to be(true)
      expect(conversation.messages.voice_calls.where(source_id: existing_call_session.voice_call_source_id)).to exist
    end

    it 'keeps newer native SIP conversation state when an unlinked older outbound recording arrives late' do
      conversation = existing_call_session.conversation
      contact = conversation.contact
      contact.update!(phone_number: '+77000002002')
      voice_channel = create(:channel_voice, :sipuni, account: account, phone_number: '+77000002001')
      voice_inbox = voice_channel.inbox
      contact_inbox = create(:contact_inbox, contact: contact, inbox: voice_inbox, source_id: '+77000002002')
      conversation.update!(
        inbox: voice_inbox,
        contact_inbox: contact_inbox,
        identifier: existing_call_session.external_call_ref
      )
      old_started_at = Time.zone.parse(35.minutes.ago.iso8601)
      old_ended_at = old_started_at + 8.seconds
      new_started_at = Time.zone.parse(1.minute.ago.iso8601)
      existing_call_session.update!(
        inbox: voice_inbox,
        number_binding: voice_inbox.telephony_number_binding,
        provider: 'sipuni',
        direction: 'outbound',
        status: 'no_answer',
        started_at: old_started_at,
        ended_at: old_ended_at,
        duration_seconds: 8,
        last_event_at: old_ended_at,
        from_number: '+77000002001',
        to_number: '+77000002002'
      )
      new_call_session = create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        contact: contact,
        inbox: voice_inbox,
        number_binding: nil,
        provider: 'sipuni',
        external_call_ref: 'call-current-1',
        direction: 'outbound',
        status: 'in_progress',
        started_at: new_started_at,
        answered_at: new_started_at + 2.seconds,
        last_event_at: new_started_at + 2.seconds
      )
      conversation.update!(
        additional_attributes: {
          'telephony_provider' => 'sipuni',
          'call_direction' => 'outbound',
          'call_status' => 'in_progress',
          'telephony_call_ref' => new_call_session.external_call_ref,
          'from_number' => new_call_session.from_number,
          'to_number' => new_call_session.to_number,
          'call_started_at' => new_call_session.answered_at.to_i,
          'meta' => { 'initiated_at' => new_started_at.to_i }
        }
      )
      old_message = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: voice_inbox,
        content_type: 'voice_call',
        source_id: existing_call_session.voice_call_source_id,
        content_attributes: {
          'data' => {
            'call_sid' => existing_call_session.external_call_ref,
            'status' => 'ringing',
            'provider' => 'sipuni'
          }
        }
      )
      lock_transaction_states = []
      connection = ActiveRecord::Base.connection
      allow(connection).to receive(:execute).and_wrap_original do |original, statement, *args|
        lock_transaction_states << connection.transaction_open? if statement.include?('pg_advisory_xact_lock')
        original.call(statement, *args)
      end

      service = described_class.new(
        payload: payload.merge(
          event_key: 'evt-late-old-native-sip-recording-ready-1',
          provider: 'sipuni',
          event: 'recording_ready',
          occurred_at: Time.current.iso8601,
          recording_ref: 'voice-recordings/janus/530/call-retry-1/late.wav',
          duration: 1800
        )
      )
      recovery_attempts = 0
      allow(service).to receive(:move_native_sip_recovery_messages!).and_wrap_original do |original, messages, target_conversation|
        recovery_attempts += 1
        if recovery_attempts == 1
          messages.first.update!(conversation: target_conversation, inbox: target_conversation.inbox)
          raise ActiveRecord::Deadlocked, 'retry stale recovery after partial move'
        end

        original.call(messages, target_conversation)
      end
      result = service.perform

      attrs = conversation.reload.additional_attributes
      recovered_conversation = result.reload.conversation
      recovered_message = recovered_conversation.messages.voice_calls.find_by!(source_id: result.voice_call_source_id)
      recovered_message_data = recovered_message.content_attributes['data']
      aggregate_failures do
        expect(recovery_attempts).to eq(2)
        expect(lock_transaction_states).to be_present.and all(be(true))
        expect(recovered_message.id).to eq(old_message.id)
        expect(recovered_conversation).to eq(conversation)
        expect(result.reload).to have_attributes(
          status: 'no_answer',
          ended_at: old_ended_at,
          duration_seconds: 8,
          last_event_at: old_ended_at,
          recording_ref: 'voice-recordings/janus/530/call-retry-1/late.wav'
        )
        expect(attrs).to include(
          'call_status' => 'in_progress',
          'telephony_call_ref' => new_call_session.external_call_ref,
          'from_number' => new_call_session.from_number,
          'to_number' => new_call_session.to_number
        )
        expect(attrs['recording_ref']).to be_blank
        expect(attrs['recording']).to be_blank
        expect(conversation.messages.voice_calls.where(id: old_message.id)).to exist
        expect(recovered_message_data).to include(
          'status' => 'no_answer',
          'duration' => 8,
          'recording_ref' => 'voice-recordings/janus/530/call-retry-1/late.wav'
        )
      end
    end

    it 'allows a newer native SIP call to replace an older reusable conversation state' do
      conversation = existing_call_session.conversation
      old_started_at = Time.zone.parse(10.minutes.ago.iso8601)
      new_started_at = Time.zone.parse(30.seconds.ago.iso8601)
      existing_call_session.update!(
        provider: 'sipuni',
        external_call_ref: 'call-retry-1',
        status: 'completed',
        started_at: old_started_at,
        ended_at: old_started_at + 20.seconds,
        duration_seconds: 20,
        last_event_at: old_started_at + 20.seconds
      )
      conversation.update!(
        additional_attributes: {
          'telephony_provider' => 'sipuni',
          'call_status' => 'completed',
          'telephony_call_ref' => 'call-retry-1',
          'call_started_at' => old_started_at.to_i,
          'call_ended_at' => (old_started_at + 20.seconds).to_i,
          'call_duration' => 20,
          'meta' => { 'initiated_at' => old_started_at.to_i }
        }
      )
      newer_call_session = create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        contact: existing_call_session.contact,
        inbox: existing_call_session.inbox,
        number_binding: existing_call_session.number_binding,
        provider: 'sipuni',
        external_call_ref: 'call-newer-terminal-1',
        direction: 'outbound',
        status: 'ringing',
        started_at: new_started_at,
        last_event_at: new_started_at
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-newer-native-sip-terminal-replaces-old-state-1',
          call_ref: newer_call_session.external_call_ref,
          provider: 'sipuni',
          event: 'session_completed',
          status: 'completed',
          direction: 'outbound',
          occurred_at: (new_started_at + 12.seconds).iso8601,
          ended_at: (new_started_at + 12.seconds).iso8601,
          ended_by: 'operator',
          end_reason: 'operator_hangup'
        )
      ).perform

      attrs = conversation.reload.additional_attributes
      aggregate_failures do
        expect(result.reload).to have_attributes(status: 'no_answer', duration_seconds: 12)
        expect(attrs).to include(
          'call_status' => 'no_answer',
          'telephony_call_ref' => newer_call_session.external_call_ref,
          'call_duration' => 12
        )
        expect(attrs['call_ended_at']).to eq((new_started_at + 12.seconds).to_i)
      end
    end

    it 'stores recording scoped errors as recording metadata without failing the live call' do
      existing_call_session.update!(status: 'in_progress', last_event_at: 1.minute.ago)
      create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'in_progress' } }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'evt-recording-error-1',
          event: 'error',
          occurred_at: Time.current.iso8601,
          payload: {
            scope: 'recording',
            error_code: 'upload_failed',
            error_message: 'storage temporarily unavailable'
          }
        )
      ).perform

      expect(result.reload.status).to eq('in_progress')
      expect(result.metadata.dig('recording', 'error', 'code')).to eq('upload_failed')
      expect(result.metadata.dig('recording', 'error', 'scope')).to eq('recording')
      expect(result.latest_voice_message.content_attributes.dig('data', 'recording', 'error', 'code')).to eq('upload_failed')
    end

    it 'maps transfer lifecycle events without losing the AI call session' do
      existing_call_session.update!(status: 'in_progress')

      started = described_class.new(
        payload: payload.merge(
          event_key: 'evt-transfer-started-1',
          event: 'transfer_started',
          occurred_at: Time.current.iso8601
        )
      ).perform
      expect(started.reload.status).to eq('in_progress')
      expect(started.legs.last).to include('leg' => 'operator', 'status' => 'connecting')

      answered = described_class.new(
        payload: payload.merge(
          event_key: 'evt-transfer-answered-1',
          event: 'transfer_answered',
          occurred_at: Time.current.iso8601,
          answered_by: 'operator:42'
        )
      ).perform
      expect(answered.reload).to have_attributes(status: 'in_progress', answered_by: 'operator:42')

      completed = described_class.new(
        payload: payload.merge(
          event_key: 'evt-transfer-completed-1',
          event: 'transfer_completed',
          occurred_at: Time.current.iso8601,
          ended_by: 'operator:42',
          end_reason: 'operator_completed'
        )
      ).perform
      expect(completed.reload).to have_attributes(status: 'completed', ended_by: 'operator:42', end_reason: 'operator_completed')
    end

    it 'resolves bridge event ownership from number binding before unscoped call_ref lookup' do
      other_account = create(:account)
      other_session = create(:telephony_call_session, account: other_account, external_call_ref: 'shared-bridge-call-ref', status: 'ringing')
      target_voice_channel = create(:channel_voice, :sipuni, account: account, phone_number: '+1555889010')
      Telephony::NumberBinding.sync_from_voice_channel!(target_voice_channel)
      target_binding = target_voice_channel.inbox.telephony_number_binding
      target_conversation = create(:conversation, account: account, inbox: target_voice_channel.inbox)
      target_session = create(
        :telephony_call_session,
        account: account,
        conversation: target_conversation,
        contact: target_conversation.contact,
        inbox: target_voice_channel.inbox,
        number_binding: target_binding,
        external_call_ref: 'shared-bridge-call-ref',
        status: 'ringing'
      )

      result = described_class.new(
        payload: {
          event_key: 'evt-shared-bridge-call-ref',
          call_ref: 'shared-bridge-call-ref',
          number_ref: target_binding.number_ref,
          event: 'answered'
        }
      ).perform

      expect(result).to eq(target_session)
      expect(account.telephony_events.find_by!(event_key: 'evt-shared-bridge-call-ref').call_session).to eq(target_session)
      expect(other_account.telephony_events.find_by(event_key: 'evt-shared-bridge-call-ref')).to be_nil
      expect(other_session.reload.status).to eq('ringing')
    end

    it 'resolves native SIP runtime events from OneLink metadata when top-level account context is blank' do
      target_voice_channel = create(:channel_voice, :sipuni, account: account, phone_number: '+1555889011')
      Telephony::NumberBinding.sync_from_voice_channel!(target_voice_channel)
      target_binding = target_voice_channel.inbox.telephony_number_binding

      result = described_class.new(
        payload: {
          event_key: 'evt-onelink-runtime-metadata-context',
          call_ref: 'runtime-call-with-onelink-metadata',
          accountId: '',
          inboxId: '',
          provider: 'sipuni',
          event: 'session_started',
          status: 'ringing',
          direction: 'FROM_PSTN',
          callerNumber: '+15558890001',
          metadata: {
            onelink_account_id: account.id,
            onelink_inbox_id: target_voice_channel.inbox.id,
            onelink_number_binding_id: target_binding.id,
            provider_kind: 'sipuni'
          }
        }
      ).perform

      expect(result.reload).to have_attributes(
        account_id: account.id,
        inbox_id: target_voice_channel.inbox.id,
        number_binding_id: target_binding.id,
        provider: 'sipuni',
        status: 'ringing'
      )
      expect(account.telephony_events.find_by!(event_key: 'evt-onelink-runtime-metadata-context')).to be_processed
    end

    it 'resolves bridge event ownership from a unique existing call_ref when late events omit account context' do
      existing_call_session.update!(status: 'completed', ended_at: 1.minute.ago)

      result = described_class.new(
        payload: {
          event_key: 'evt-unique-call-ref-recording-ready',
          callRef: 'call-retry-1',
          event: 'recording_ready',
          recordingUrl: 'https://cloud.vconsult.kz/api/recordings/call-retry-1.wav'
        }
      ).perform

      expect(result).to eq(existing_call_session)
      expect(account.telephony_events.find_by!(event_key: 'evt-unique-call-ref-recording-ready')).to be_processed
      expect(result.reload.recording_ref).to eq('https://cloud.vconsult.kz/api/recordings/call-retry-1.wav')
      expect(result.metadata.dig('recording', 'recording_url')).to eq('https://cloud.vconsult.kz/api/recordings/call-retry-1.wav')
      expect(result.latest_voice_message.content_attributes.dig('data', 'recording_url')).to eq(
        'https://cloud.vconsult.kz/api/recordings/call-retry-1.wav'
      )
    end

    it 'keeps Sipuni recordings behind the signed same-origin playback route' do
      external_url = 'https://sipuni.com/api/crm/record?id=1782816260.483832&hash=recording-signature&user=015856'
      existing_call_session.update!(provider: 'sipuni', status: 'completed', ended_at: 1.minute.ago)

      result = nil
      expect do
        result = described_class.new(
          payload: {
            event_key: 'evt-sipuni-recording-ready',
            provider: 'sipuni',
            callRef: 'call-retry-1',
            event: 'recording_ready',
            recordingUrl: external_url
          }
        ).perform
      end.to have_enqueued_job(Telephony::ExternalRecordingCacheJob).with(existing_call_session.id)

      recording_url = result.latest_voice_message.content_attributes.dig('data', 'recording_url')

      expect(result.reload.recording_ref).to eq(external_url)
      expect(result.metadata.dig('recording', 'recording_url')).to eq(external_url)
      expect(recording_url).to start_with("/api/v1/accounts/#{account.id}/telephony/calls/call-retry-1/recording?")
        .and include('recording_token=')
      expect(result.latest_voice_message.content_attributes.dig('data', 'recording', 'recording_url')).to eq(recording_url)
      data = result.latest_voice_message.content_attributes.fetch('data')
      presented_ref = "external:#{Digest::SHA256.hexdigest(external_url).first(24)}"
      expect([data['recording_ref'], data.dig('recording', 'recording_ref')]).to eq([presented_ref] * 2)
      expect([data, result.conversation.reload.additional_attributes].to_json).not_to include('recording-signature')
    end

    it 'stores a late Sipuni terminal recording after the webphone already closed the call' do
      external_url = 'https://sipuni.com/api/crm/record?id=1782820473.488058&hash=recording-signature&user=015856'
      ended_at = Time.zone.parse(10.seconds.ago.iso8601)
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        status: 'completed',
        ended_at: ended_at,
        last_event_at: ended_at
      )
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'completed', 'call_sid' => 'call-retry-1' } }
      )

      service = described_class.new(
        payload: payload.merge(
          event_key: 'sipuni:call-retry-1:2:ANSWER:recording',
          provider: 'sipuni',
          event: 'session_completed',
          status: 'completed',
          ended_at: (ended_at + 1.second).iso8601,
          recording_url: external_url
        )
      )

      result = nil
      expect { result = service.perform }.to have_enqueued_job(Telephony::ExternalRecordingCacheJob).with(existing_call_session.id)

      data = message.reload.content_attributes.fetch('data')

      expect(result.reload.recording_ref).to eq(external_url)
      expect(result.metadata.dig('last_payload', 'recording_url')).to eq(external_url)
      expect(data['recording_url']).to start_with("/api/v1/accounts/#{account.id}/telephony/calls/call-retry-1/recording?")
      expect(data['recording_url']).to include('recording_token=')
      expect(data.dig('recording', 'recording_url')).to eq(data['recording_url'])
    end

    it 'does not cache or expose a Sipuni recording URL for a call nobody answered' do
      external_url = 'https://sipuni.com/api/crm/record?id=1790593304.1311701&hash=recording-signature&user=015856'
      existing_call_session.update!(provider: 'sipuni', direction: 'inbound', status: 'ringing', answered_at: nil)
      message = create(
        :message,
        account: account,
        conversation: existing_call_session.conversation,
        inbox: existing_call_session.inbox,
        content_type: 'voice_call',
        source_id: 'voice_call:call-retry-1',
        content_attributes: { 'data' => { 'status' => 'ringing', 'call_sid' => 'call-retry-1' } }
      )

      service = described_class.new(
        payload: payload.merge(
          event_key: 'sipuni:call-retry-1:2:NOANSWER:recording',
          provider: 'sipuni',
          event: 'missed',
          status: 'missed',
          ended_at: Time.current.iso8601,
          recording_url: external_url
        )
      )

      result = nil
      expect { result = service.perform }.not_to have_enqueued_job(Telephony::ExternalRecordingCacheJob)

      expect(result.reload).to be_unanswered_terminal
      data = message.reload.content_attributes.fetch('data')
      conversation_attributes = result.conversation.reload.additional_attributes
      expect(data['recording_url']).to be_nil
      expect(data.dig('recording', 'recording_url')).to be_nil
      expect(conversation_attributes.dig('recording', 'recording_url')).to be_nil
      presented_refs = [data['recording_ref'], data.dig('recording', 'recording_ref'),
                        conversation_attributes['recording_ref'], conversation_attributes.dig('recording', 'recording_ref')]
      expect(presented_refs).to eq(["external:#{Digest::SHA256.hexdigest(external_url).first(24)}"] * 4)
      expect([data, conversation_attributes].to_json).not_to include('recording-signature')
    end

    it 'keeps Sipuni operator leg metadata when a later external summary event arrives' do
      existing_call_session.update!(
        provider: 'sipuni',
        direction: 'inbound',
        status: 'in_progress',
        metadata: {
          'metadata' => {
            'sipuni_operator_leg' => 'true',
            'sipuni_leg_kind' => 'operator',
            'operator_candidate_sip_profile_ids' => [39],
            'operator_candidate_user_ids' => [179]
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'sipuni:call-retry-1:2:ANSWER:summary',
          provider: 'sipuni',
          event: 'session_completed',
          status: 'completed',
          metadata: {
            sipuni_operator_leg: 'false',
            sipuni_leg_kind: 'external',
            sipuni_status: 'ANSWER'
          }
        )
      ).perform

      expect(result.reload.metadata.dig('metadata', 'sipuni_operator_leg')).to be(true)
      expect(result.metadata.dig('metadata', 'sipuni_leg_kind')).to eq('operator')
      expect(result.metadata.dig('metadata', 'sipuni_status')).to eq('ANSWER')
    end

    it 'keeps a Sipuni Janus operator leg an operator leg when the external leg of the call is reported' do
      janus_session = create(
        :telephony_call_session,
        account: account,
        provider: 'sipuni',
        direction: 'inbound',
        status: 'ringing',
        external_call_ref: 'sipuni:janus:104:raw-invite@sipuni-host:8201',
        metadata: {
          'metadata' => {
            'source' => 'browser_janus_sip',
            'route_action' => 'operator',
            'route_reason' => 'operator_route',
            'operator_candidate_user_ids' => [137]
          }
        }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'sipuni:janus-leg-1:1:ringing',
          call_ref: janus_session.external_call_ref,
          provider: 'sipuni',
          event: 'session_started',
          status: 'ringing',
          metadata: { sipuni_operator_leg: false, sipuni_leg_kind: 'external', sipuni_event: '1' }
        )
      ).perform

      expect(result.reload.metadata.dig('metadata', 'sipuni_operator_leg')).to be(true)
      expect(result.metadata.dig('metadata', 'sipuni_leg_kind')).to eq('operator')
      expect(result.metadata.dig('metadata', 'sipuni_event')).to eq('1')
      expect(result.metadata.dig('metadata', 'operator_candidate_user_ids')).to eq([137])
    end

    context 'when a Sipuni webhook report of another operator extension reaches a Janus operator leg' do
      let(:janus_session) do
        create(
          :telephony_call_session,
          account: account,
          provider: 'sipuni',
          direction: 'inbound',
          status: 'ringing',
          external_call_ref: 'sipuni:janus:104:raw-invite@sipuni-host:8201',
          metadata: {
            'metadata' => {
              'source' => 'browser_janus_sip',
              'route_action' => 'operator',
              'route_reason' => 'operator_route',
              'target_user_id' => 137,
              'target_extension' => '205',
              'target_sip_profile_id' => 104,
              'operator_internal_extension' => '205',
              'operator_pool' => true,
              'operator_pool_size' => 2,
              'operator_candidate_user_ids' => [137, 145],
              'operator_candidate_sip_profile_ids' => [104, 105]
            }
          }
        )
      end
      let(:sipuni_report_metadata) do
        {
          source: 'sipuni_http_api',
          sipuni_event: '1',
          sipuni_operator_leg: true,
          sipuni_leg_kind: 'operator',
          operator_internal_extension: '202',
          operator_pool: true,
          operator_pool_size: 1,
          operator_candidates: [{ user_id: 145, sip_profile_id: 105, internal_extension: '202' }],
          operator_candidate_user_ids: [145],
          operator_candidate_sip_profile_ids: [105],
          target_user_id: 145,
          target_extension: '202'
        }
      end

      def report_to(call_session, metadata)
        described_class.new(
          payload: payload.merge(
            event_key: 'sipuni:janus-leg-2:1:ringing',
            call_ref: call_session.external_call_ref,
            provider: 'sipuni',
            event: 'session_started',
            status: 'ringing',
            metadata: metadata
          )
        ).perform
      end

      it 'keeps the target and the candidates the browser route wrote' do
        result = report_to(janus_session, sipuni_report_metadata)

        expect(result.reload.metadata.fetch('metadata')).to include(
          'target_user_id' => 137,
          'target_extension' => '205',
          'target_sip_profile_id' => 104,
          'operator_internal_extension' => '205',
          'operator_pool_size' => 2,
          'operator_candidate_user_ids' => [137, 145],
          'operator_candidate_sip_profile_ids' => [104, 105]
        )
        expect(result.metadata.dig('metadata', 'operator_candidates')).to be_nil
      end

      it 'still merges the rest of the report' do
        result = report_to(janus_session, sipuni_report_metadata)

        expect(result.reload.metadata.dig('metadata', 'sipuni_event')).to eq('1')
        expect(result.metadata.dig('metadata', 'sipuni_leg_kind')).to eq('operator')
      end

      it 'lets the route of the browser itself refresh the candidates' do
        result = report_to(janus_session, source: 'browser_janus_sip', operator_candidate_user_ids: [137],
                                          operator_candidate_sip_profile_ids: [104])

        expect(result.reload.metadata.dig('metadata', 'operator_candidate_user_ids')).to eq([137])
        expect(result.metadata.dig('metadata', 'operator_candidate_sip_profile_ids')).to eq([104])
      end

      it 'takes the candidates of a report on a Sipuni session that did not come through the browser' do
        provider_session = create(
          :telephony_call_session,
          account: account,
          provider: 'sipuni',
          direction: 'inbound',
          status: 'ringing',
          external_call_ref: 'sipuni:provider-operator-leg-1',
          metadata: { 'metadata' => { 'route_action' => 'operator', 'operator_candidate_user_ids' => [137] } }
        )

        result = report_to(provider_session, sipuni_report_metadata)

        expect(result.reload.metadata.dig('metadata', 'operator_candidate_user_ids')).to eq([145])
      end
    end

    it 'stores an external leg report on a Sipuni session that did not come through the browser' do
      provider_session = create(
        :telephony_call_session,
        account: account,
        provider: 'sipuni',
        direction: 'inbound',
        status: 'ringing',
        external_call_ref: 'sipuni:provider-external-leg-1',
        metadata: { 'metadata' => { 'route_action' => 'operator' } }
      )

      result = described_class.new(
        payload: payload.merge(
          event_key: 'sipuni:provider-external-leg-1:1:ringing',
          call_ref: provider_session.external_call_ref,
          provider: 'sipuni',
          event: 'session_started',
          status: 'ringing',
          metadata: { sipuni_operator_leg: false, sipuni_leg_kind: 'external' }
        )
      ).perform

      expect(result.reload.metadata.dig('metadata', 'sipuni_operator_leg')).to be(false)
      expect(result.metadata.dig('metadata', 'sipuni_leg_kind')).to eq('external')
    end

    it 'reuses a local outbound Sipuni call session when provider call id arrives later' do
      local_call_session = create(
        :telephony_call_session,
        account: account,
        provider: 'sipuni',
        external_call_ref: 'sipuni:local:outbound-1',
        provider_call_sid: '1782816207.483780',
        direction: 'outbound',
        status: 'in_progress',
        to_number: '+77070001002'
      )

      result = described_class.new(
        payload: {
          event_key: 'evt-sipuni-provider-call-id-completed',
          account_id: account.id,
          provider: 'sipuni',
          call_ref: 'sipuni:1782816207.483780',
          provider_call_sid: '1782816207.483780',
          event: 'session_completed',
          status: 'completed',
          answered_at: 10.seconds.ago.iso8601
        }
      ).perform

      expect(result).to eq(local_call_session)
      expect(result.reload).to have_attributes(status: 'completed')
      expect(account.telephony_call_sessions.where(provider_call_sid: '1782816207.483780').count).to eq(1)
      expect(account.telephony_call_sessions.find_by(external_call_ref: 'sipuni:1782816207.483780')).to be_nil
    end

    it 'does not resolve ambiguous bridge event ownership from call_ref alone' do
      other_account = create(:account)
      create(:telephony_call_session, account: other_account, external_call_ref: 'ambiguous-bridge-call-ref', status: 'ringing')
      create(:telephony_call_session, account: account, external_call_ref: 'ambiguous-bridge-call-ref', status: 'ringing')

      expect do
        described_class.new(
          payload: {
            event_key: 'evt-ambiguous-bridge-call-ref',
            call_ref: 'ambiguous-bridge-call-ref',
            event: 'answered'
          }
        ).perform
      end.to raise_error(Telephony::Error, /Unable to resolve account/)
    end

    it 'rejects an explicit account_id paired with another account number_ref' do
      other_account = create(:account)
      other_voice_channel = create(:channel_voice, :sipuni, account: other_account, phone_number: '+1555889030')
      Telephony::NumberBinding.sync_from_voice_channel!(other_voice_channel)

      expect do
        described_class.new(
          payload: {
            event_key: 'evt-mismatched-number-ref',
            account_id: account.id,
            call_ref: 'mismatched-number-call',
            number_ref: other_voice_channel.inbox.telephony_number_binding.number_ref,
            event: 'answered'
          }
        ).perform
      end.to raise_error(Telephony::Error, /number_ref/)

      event = account.telephony_events.find_by!(event_key: 'evt-mismatched-number-ref')
      expect(event).to be_failed
      expect(account.telephony_call_sessions.find_by(external_call_ref: 'mismatched-number-call')).to be_nil
    end
  end
end
