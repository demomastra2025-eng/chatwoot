# frozen_string_literal: true

require 'rails_helper'
require Rails.root.join 'spec/models/concerns/liquidable_shared.rb'

RSpec.describe Message do
  before do
    # rubocop:disable RSpec/AnyInstance
    allow_any_instance_of(described_class).to receive(:reindex_for_search).and_return(true)
    # rubocop:enable RSpec/AnyInstance
  end

  context 'with validations' do
    it { is_expected.to validate_presence_of(:inbox_id) }
    it { is_expected.to validate_presence_of(:conversation_id) }
    it { is_expected.to validate_presence_of(:account_id) }
  end

  describe 'associations' do
    it { is_expected.to have_one(:meta_ad_referral).dependent(:nullify) }
  end

  describe '.without_imported_history' do
    it 'supports serialized hashes, native JSON objects, and malformed opaque legacy values' do
      regular_message = create(:message)
      serialized_history = create(:message, content_attributes: { imported_history: true })
      native_json_history = create(:message)
      opaque_legacy_message = create(:message)
      malformed_legacy_message = create(:message)
      connection = described_class.connection
      connection.execute(
        "UPDATE messages SET content_attributes = #{connection.quote({ imported_history: true }.to_json)}::json " \
        "WHERE id = #{native_json_history.id}"
      )
      connection.execute(
        "UPDATE messages SET content_attributes = #{connection.quote('opaque'.to_json)}::json " \
        "WHERE id = #{opaque_legacy_message.id}"
      )
      connection.execute(
        "UPDATE messages SET content_attributes = #{connection.quote('{legacy opaque value'.to_json)}::json " \
        "WHERE id = #{malformed_legacy_message.id}"
      )

      visible_ids = described_class.where(
        id: [regular_message.id, serialized_history.id, native_json_history.id, opaque_legacy_message.id,
             malformed_legacy_message.id]
      ).without_imported_history.pluck(:id)

      expect(visible_ids).to contain_exactly(regular_message.id, opaque_legacy_message.id, malformed_legacy_message.id)
    end
  end

  describe 'length validations' do
    let!(:message) { create(:message) }

    context 'when it validates name length' do
      it 'valid when within limit' do
        message.content = 'a' * 120_000
        expect(message.valid?).to be true
      end

      it 'invalid when crossed the limit' do
        message.content = 'a' * 150_001
        message.processed_message_content = 'a' * 150_001
        message.valid?

        too_long_error = I18n.t('errors.messages.too_long', count: 150_000)
        expect(message.errors[:processed_message_content]).to include(too_long_error)
        expect(message.errors[:content]).to include(too_long_error)
      end

      it 'adds error in case of message flooding' do
        with_modified_env 'CONVERSATION_MESSAGE_PER_MINUTE_LIMIT': '2' do
          conversation = message.conversation
          create(:message, conversation: conversation)
          conv_new_message = build(:message, conversation: message.conversation)

          expect(conv_new_message.valid?).to be false
          expect(conv_new_message.errors[:base]).to eq(['Too many messages'])
        end
      end
    end

    context 'when it validates source_id length' do
      it 'valid when source_id is within text limit (20000 chars)' do
        long_source_id = 'a' * 10_000
        message.source_id = long_source_id
        expect(message.valid?).to be true
      end

      it 'valid when source_id is exactly 20000 characters' do
        long_source_id = 'a' * 20_000
        message.source_id = long_source_id
        expect(message.valid?).to be true
      end

      it 'invalid when source_id exceeds text limit (20000 chars)' do
        long_source_id = 'a' * 20_001
        message.source_id = long_source_id
        message.valid?

        expect(message.errors[:source_id]).to include('is too long (maximum is 20000 characters)')
      end

      it 'handles long email Message-ID headers correctly' do
        # Simulate a long Message-ID like some email systems generate
        long_message_id = "msg-#{SecureRandom.hex(240)}@verylongdomainname.example.com"[0...500]
        message.source_id = long_message_id
        message.content_type = 'incoming_email'

        expect(message.valid?).to be true
        expect(message.source_id.length).to eq(500)
      end

      it 'allows nil source_id' do
        message.source_id = nil
        expect(message.valid?).to be true
      end

      it 'allows empty string source_id' do
        message.source_id = ''
        expect(message.valid?).to be true
      end
    end
  end

  describe 'concerns' do
    it_behaves_like 'liqudable'
  end

  describe 'message_filter_helpers' do
    context 'when webhook_sendable?' do
      [
        { type: :incoming, expected: true },
        { type: :outgoing, expected: true },
        { type: :template, expected: true },
        { type: :activity, expected: false }
      ].each do |scenario|
        it "returns #{scenario[:expected]} for #{scenario[:type]} message" do
          message = create(:message, message_type: scenario[:type])
          expect(message.webhook_sendable?).to eq(scenario[:expected])
        end
      end
    end
  end

  describe '#push_event_data' do
    subject(:push_event_data) { message.push_event_data }

    let(:account) do
      create(:account).tap { |record| record.enable_features!('communication_threads') }
    end
    let(:conversation) { create(:conversation, account: account) }
    let(:message) do
      create(:message, account: account, conversation: conversation, inbox: conversation.inbox, echo_id: 'random-echo_id')
    end

    let(:expected_data) do
      {

        account_id: message.account_id,
        additional_attributes: message.additional_attributes,
        channel: message.inbox.channel_type,
        communication_thread_id: message.conversation.communication_thread.display_id,
        contact_inbox_id: message.conversation.contact_inbox_id,
        content_attributes: message.content_attributes,
        content_type: message.content_type,
        content: message.content,
        conversation_id: message.conversation.display_id,
        created_at: message.created_at.to_i,
        external_source_ids: message.external_source_ids,
        id: message.id,
        inbox_id: message.inbox_id,
        inbox_name: message.inbox.name,
        medium: message.inbox.channel.respond_to?(:medium) ? message.inbox.channel.medium : nil,
        message_type: message.message_type_before_type_cast,
        private: message.private,
        processed_message_content: message.processed_message_content,
        sender_id: message.sender_id,
        sender_type: message.sender_type,
        source_id: message.source_id,
        status: message.status,
        updated_at: message.updated_at,
        conversation: {
          assignee_id: message.conversation.assignee_id,
          campaign: message.conversation.campaign,
          campaign_id: message.conversation.campaign_id,
          contact_inbox: {
            source_id: message.conversation.contact_inbox.source_id
          },
          last_activity_at: message.conversation.last_activity_at.to_i,
          unread_count: message.conversation.unread_incoming_messages_count
        },
        sentiment: {},
        sender: message.sender.push_event_data,
        echo_id: 'random-echo_id'
      }
    end

    it 'returns push event payload' do
      expect(push_event_data).to eq(expected_data)
    end

    it 'can omit communication thread metadata for customer-facing broadcasts' do
      expect(message.push_event_data(include_communication_thread: false)).not_to include(
        :communication_thread_id,
        :inbox_name,
        :channel,
        :medium,
        :contact_inbox_id
      )
    end

    it 'uses a preloaded conversation unread count when provided' do
      expect(message.conversation).not_to receive(:unread_incoming_messages_count)

      payload = message.push_event_data(conversation_unread_count: 7)

      expect(payload.dig(:conversation, :unread_count)).to eq(7)
    end

    it 'omits communication thread metadata when the feature is disabled' do
      disabled_message = create(:message, echo_id: 'random-echo_id')

      expect(disabled_message.push_event_data).not_to include(
        :communication_thread_id,
        :inbox_name,
        :channel,
        :medium,
        :contact_inbox_id
      )
    end
  end

  describe 'external AI payloads' do
    let(:account) { create(:account) }
    let(:conversation) { create(:conversation, account: account) }
    let(:assistant) { create(:captain_assistant, account: account, description: 'Private agent instructions') }
    let(:trace) { { 'tool_steps' => [{ 'result' => 'Private tool result' }], 'reasoning' => 'Private reasoning' } }
    let(:message) do
      create(
        :message,
        account: account,
        inbox: conversation.inbox,
        conversation: conversation,
        sender: assistant,
        message_type: :outgoing,
        content: 'Здравствуйте',
        additional_attributes: { 'captain_trace' => trace, 'agent_name' => 'internal_agent', 'source' => 'campaign' },
        content_attributes: { 'prompt' => 'Private prompt', 'visible' => 'value' }
      )
    end

    it 'keeps the trace in dashboard events and removes internal data from external events' do
      expect(message.push_event_data.dig(:additional_attributes, 'captain_trace')).to eq(trace)

      payload = message.external_push_event_data
      expect(payload[:content]).to eq('Здравствуйте')
      expect(payload[:sender]).not_to have_key(:description)
      expect(payload[:additional_attributes]).to eq('source' => 'campaign')
      expect(payload[:content_attributes]).to eq('visible' => 'value')
    end

    it 'removes internal data from message and nested conversation webhooks' do
      conversation.update!(additional_attributes: {
                             'captain_agent_session' => { 'operations' => { 'result' => 'Private tool result' } },
                             'referer' => 'https://example.test'
                           })

      expect(message.webhook_data[:additional_attributes]).to eq('source' => 'campaign')
      expect(message.webhook_data[:content_attributes]).to eq('visible' => 'value')
      expect(message.webhook_data[:sender]).not_to have_key(:description)
      expect(conversation.webhook_data[:messages].last[:additional_attributes]).to eq('source' => 'campaign')
      expect(conversation.webhook_data[:additional_attributes]).to eq('referer' => 'https://example.test')
      expect(conversation.external_push_event_data[:additional_attributes]).to eq('referer' => 'https://example.test')
      expect(conversation.push_event_data[:additional_attributes]).to have_key('captain_agent_session')
    end

    it 'removes old and new internal attributes from customer update changes' do
      changes = { additional_attributes: [{ 'captain_trace' => trace }, { 'captain_trace' => trace, 'source' => 'campaign' }],
                  content_attributes: [{ 'prompt' => 'old' }, { 'prompt' => 'new', 'in_reply_to' => 42 }],
                  content: %w[old new] }

      expect(message.external_previous_changes(changes)).to eq(
        additional_attributes: [{}, { 'source' => 'campaign' }],
        content_attributes: [{}, { 'in_reply_to' => 42 }],
        content: %w[old new]
      )
    end

    it 'strips captain_pending_handoff and captain_handoff_token from all message and ActionCable projections' do
      pending_marker = {
        'handoff_token' => 'tok-123', 'handoff_reason' => 'Internal escalation',
        'reasoning' => 'Hidden chain of thought', 'captain_trace' => trace
      }
      message.update!(additional_attributes: message.additional_attributes.merge(
        'captain_pending_handoff' => pending_marker, 'captain_handoff_token' => 'tok-123'
      ))
      broadcasts = []
      allow(ActionCableListener.instance).to receive(:broadcast) { |*_args, payload| broadcasts << payload }
      ActionCableListener.instance.message_created(Events::Base.new('message.created', Time.zone.now, message: message))

      projections = [
        message.push_event_data, message.external_push_event_data,
        message.webhook_push_event_data, message.webhook_data, *broadcasts
      ]
      expect(projections.to_json).not_to include('captain_pending_handoff', 'captain_handoff_token', 'Hidden chain of thought')
      expect(message.external_push_event_data.to_json).not_to include('Internal escalation')
      changes = { additional_attributes: [{ 'captain_pending_handoff' => pending_marker }, { 'source' => 'campaign' }] }
      expect(message.public_previous_changes(changes)[:additional_attributes]).to eq([{}, { 'source' => 'campaign' }])
    end

    it 'P1-1: strips internal runtime and AI keys when additional_attributes or previous_changes are JSON-object strings' do
      json_attrs = JSON.generate(
        'captain_pending_handoff' => { 'handoff_token' => 'tok-json', 'reasoning' => 'Secret reasoning' },
        'captain_handoff_token' => 'tok-json', 'captain_trace' => trace, 'agent_name' => 'internal_agent', 'source' => 'campaign'
      )
      described_class.connection.exec_update(
        'UPDATE messages SET additional_attributes = $1::jsonb WHERE id = $2', 'spec', [json_attrs.to_json, message.id]
      )
      expect(message.reload.additional_attributes).to be_a(String)
      expect(message.public_additional_attributes).to eq('captain_trace' => trace, 'agent_name' => 'internal_agent', 'source' => 'campaign')

      rendered_api = ApplicationController.render(partial: 'api/v1/models/message', formats: [:json], locals: { message: message })
      serialized = [message.push_event_data, message.external_push_event_data, message.webhook_data, rendered_api].to_json
      expect(serialized).not_to include('captain_pending_handoff', 'captain_handoff_token', 'Secret reasoning')
      expect(message.external_push_event_data[:additional_attributes]).to eq('source' => 'campaign')

      str_changes = { additional_attributes: [json_attrs, JSON.generate('captain_handoff_token' => 'tok-2', 'source' => 'organic')] }
      expect(message.public_previous_changes(str_changes)[:additional_attributes]).to eq(
        [{ 'captain_trace' => trace, 'agent_name' => 'internal_agent', 'source' => 'campaign' }, { 'source' => 'organic' }]
      )
      expect(message.external_previous_changes(str_changes)[:additional_attributes]).to eq(
        [{ 'source' => 'campaign' }, { 'source' => 'organic' }]
      )
    end

    it 'P1-1 (R4): never leaks internal markers on depth-105, extreme-depth, or unparseable JSON-string attributes' do
      deep_user = (1..105).reduce('leaf') { |acc, _| { 'nested' => acc } }
      deep_json = JSON.generate(
        {
          'user_tree' => deep_user, 'source' => 'campaign', 'captain_trace' => trace,
          'captain_pending_handoff' => { 'handoff_token' => 'tok-deep', 'reasoning' => 'Deep secret' },
          'captain_handoff_token' => 'tok-deep'
        },
        max_nesting: false
      )
      extreme_json = "#{'{"a":' * 2100}{\"captain_pending_handoff\":\"tok-extreme\"}#{'}' * 2100}"
      broken_json = '{"captain_pending_handoff":{"handoff_token":"tok-broken","reasoning":"Broken secret"}'
      described_class.connection.exec_update(
        'UPDATE messages SET additional_attributes = $1::jsonb WHERE id = $2', 'spec', [deep_json.to_json, message.id]
      )
      expect(message.reload.additional_attributes).to be_a(String)

      rendered_api = ApplicationController.render(partial: 'api/v1/models/message', formats: [:json], locals: { message: message })
      changes = { additional_attributes: [deep_json, extreme_json, broken_json] }
      serialized = [
        message.public_additional_attributes, message.push_event_data, message.external_push_event_data,
        message.webhook_data, rendered_api, message.public_previous_changes(changes), message.external_previous_changes(changes)
      ].to_json
      expect(serialized).not_to include(
        'captain_pending_handoff', 'captain_handoff_token', 'tok-deep', 'tok-extreme', 'tok-broken', 'Deep secret', 'Broken secret'
      )
      expect(message.external_push_event_data[:additional_attributes]).to eq('user_tree' => deep_user, 'source' => 'campaign')
      expect(message.public_previous_changes(changes)[:additional_attributes].last(2)).to eq([{}, {}])
      expect(message.external_previous_changes(changes)[:additional_attributes].last(2)).to eq([{}, {}])
    end
  end

  describe 'message create event' do
    let!(:conversation) { create(:conversation) }

    before do
      conversation.reload
    end

    it 'updates the conversation first reply created at if it is the first outgoing message' do
      expect(conversation.first_reply_created_at).to be_nil
      expect(conversation.waiting_since).to eq conversation.created_at

      outgoing_message = create(:message, message_type: :outgoing, conversation: conversation)

      expect(conversation.first_reply_created_at).to eq outgoing_message.created_at
      expect(conversation.waiting_since).to be_nil
    end

    it 'does not update the conversation first reply created at if the message is incoming' do
      expect(conversation.first_reply_created_at).to be_nil
      expect(conversation.waiting_since).to eq conversation.created_at

      create(:message, message_type: :incoming, conversation: conversation)

      expect(conversation.first_reply_created_at).to be_nil
      expect(conversation.waiting_since).to eq conversation.created_at
    end

    it 'does not update the conversation first reply created at if the message is template' do
      expect(conversation.first_reply_created_at).to be_nil
      expect(conversation.waiting_since).to eq conversation.created_at

      create(:message, message_type: :template, conversation: conversation)

      expect(conversation.first_reply_created_at).to be_nil
      expect(conversation.waiting_since).to eq conversation.created_at
    end

    it 'does not update the conversation first reply created at if the message is activity' do
      expect(conversation.first_reply_created_at).to be_nil
      expect(conversation.waiting_since).to eq conversation.created_at

      create(:message, message_type: :activity, conversation: conversation)

      expect(conversation.first_reply_created_at).to be_nil
      expect(conversation.waiting_since).to eq conversation.created_at
    end

    it 'does not update the conversation first reply created at if the message is a private message' do
      expect(conversation.first_reply_created_at).to be_nil
      expect(conversation.waiting_since).to eq conversation.created_at

      create(:message, message_type: :outgoing, conversation: conversation, private: true)

      expect(conversation.first_reply_created_at).to be_nil
      expect(conversation.waiting_since).to eq conversation.created_at

      next_message = create(:message, message_type: :outgoing, conversation: conversation)
      expect(conversation.first_reply_created_at).to eq next_message.created_at
      expect(conversation.waiting_since).to be_nil
    end

    it 'does not update first reply if the message is sent as campaign' do
      expect(conversation.first_reply_created_at).to be_nil
      expect(conversation.waiting_since).to eq conversation.created_at

      create(:message, message_type: :outgoing, conversation: conversation, additional_attributes: { campaign_id: 1 })

      expect(conversation.first_reply_created_at).to be_nil
      expect(conversation.waiting_since).to eq conversation.created_at
    end

    it 'does not update first reply if the message is sent by automation' do
      expect(conversation.first_reply_created_at).to be_nil
      expect(conversation.waiting_since).to eq conversation.created_at

      create(:message, message_type: :outgoing, conversation: conversation, content_attributes: { automation_rule_id: 1 })

      expect(conversation.first_reply_created_at).to be_nil
      expect(conversation.waiting_since).to eq conversation.created_at
    end

    it 'reschedules pending relative touches anchored to the last outgoing message' do
      first_outgoing = create(
        :message,
        account: conversation.account,
        inbox: conversation.inbox,
        conversation: conversation,
        message_type: :outgoing,
        private: false
      )
      reminder = create(
        :reminder,
        account: conversation.account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: conversation,
        timing_mode: :relative,
        relative_anchor: 'conversation.last_outgoing_message_at',
        relative_offset_seconds: 1800,
        scheduled_at: nil
      )

      expect(reminder.reload.scheduled_at.to_i).to eq(
        (first_outgoing.created_at + 30.minutes).to_i
      )

      second_outgoing = create(
        :message,
        account: conversation.account,
        inbox: conversation.inbox,
        conversation: conversation,
        message_type: :outgoing,
        private: false
      )

      expect(reminder.reload.scheduled_at.to_i).to eq(
        (second_outgoing.created_at + 30.minutes).to_i
      )
    end

    it 'does not reschedule the touch that created the outgoing message itself' do
      create(
        :message,
        account: conversation.account,
        inbox: conversation.inbox,
        conversation: conversation,
        message_type: :outgoing,
        private: false
      )
      reminder = create(
        :reminder,
        account: conversation.account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: conversation,
        timing_mode: :relative,
        relative_anchor: 'conversation.last_outgoing_message_at',
        relative_offset_seconds: 1800,
        scheduled_at: nil
      )
      original_schedule = reminder.reload.scheduled_at

      create(
        :message,
        account: conversation.account,
        inbox: conversation.inbox,
        conversation: conversation,
        message_type: :outgoing,
        private: false,
        content_attributes: { touch_id: reminder.id }
      )

      expect(reminder.reload.scheduled_at.to_i).to eq(original_schedule.to_i)
    end

    it 'moves waiting-since touches back to draft when an outgoing reply clears waiting' do
      reminder = create(
        :reminder,
        account: conversation.account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: conversation,
        timing_mode: :relative,
        relative_anchor: 'conversation.waiting_since',
        relative_offset_seconds: 900,
        scheduled_at: nil
      )

      expect(reminder.reload).to be_pending
      expect(reminder.scheduled_at).to be_present

      create(
        :message,
        account: conversation.account,
        inbox: conversation.inbox,
        conversation: conversation,
        message_type: :outgoing,
        private: false
      )

      reminder.reload
      expect(reminder).to be_draft
      expect(reminder.scheduled_at).to be_nil
    end
  end

  describe '#reopen_conversation' do
    let(:conversation) { create(:conversation) }
    let(:message) { build(:message, message_type: :incoming, conversation: conversation) }

    it 'reopens resolved conversation when the message is from a contact' do
      conversation.resolved!
      message.save!
      expect(message.conversation.open?).to be true
    end

    it 'starts a new communication thread session before reopening a resolved thread' do
      account = conversation.account
      account.enable_features!('communication_threads')
      previous_message = create(
        :message,
        account: account,
        inbox: conversation.inbox,
        conversation: conversation,
        message_type: :outgoing,
        created_at: 2.days.ago
      )
      conversation.resolved!
      communication_thread = conversation.reload.refresh_communication_thread!

      message.save!

      expect(communication_thread.reload.session_started_at).to be_within(0.001.seconds).of(message.created_at)
      administrator = create(:user, :administrator, account: account)
      allow(administrator).to receive(:account).and_return(account)
      visible_messages = CommunicationThreadMessageFinder.new(
        communication_thread: communication_thread,
        current_user: administrator
      ).perform
      expect(visible_messages).to include(previous_message, message)
    end

    it 'locks the conversation before its resolved communication thread' do
      account = conversation.account
      account.enable_features!('communication_threads')
      conversation.resolved!
      communication_thread = conversation.reload.refresh_communication_thread!
      message.created_at = Time.current
      lock_order = []
      allow(conversation).to receive(:communication_thread).and_return(communication_thread)
      allow(conversation).to receive(:with_lock).and_wrap_original do |method, *args, **kwargs, &block|
        lock_order << :conversation
        method.call(*args, **kwargs, &block)
      end
      allow(communication_thread).to receive(:with_lock).and_wrap_original do |method, *args, **kwargs, &block|
        lock_order << :communication_thread
        method.call(*args, **kwargs, &block)
      end

      message.send(:reopen_resolved_conversation)

      # Conversations::StatusTransitionService re-enters the conversation row lock
      # this transaction already holds; no lock is taken before the conversation.
      expect(lock_order).to eq([:conversation, :communication_thread, :conversation])
      expect(conversation.reload).to be_open
    end

    it 'reopens a resolved conversation when its communication thread is already open' do
      account = conversation.account
      account.enable_features!('communication_threads')
      conversation.resolved!
      communication_thread = conversation.reload.refresh_communication_thread!
      previous_session_started_at = communication_thread.session_started_at
      communication_thread.update!(status: :open)
      message.created_at = Time.current

      message.send(:reopen_resolved_conversation)

      expect(conversation.reload).to be_open
      expect(communication_thread.reload.session_started_at).to eq(previous_session_started_at)
    end

    it 'rechecks stale conversation state under lock before deciding whether to reopen' do
      account = conversation.account
      account.enable_features!('communication_threads')
      communication_thread = conversation.refresh_communication_thread!
      # rubocop:disable Rails/SkipsModelValidations
      Conversation.where(id: conversation.id).update_all(status: Conversation.statuses[:resolved])
      CommunicationThread.where(id: communication_thread.id).update_all(status: CommunicationThread.statuses[:resolved])
      # rubocop:enable Rails/SkipsModelValidations

      expect(conversation).to be_open
      message.save!

      expect(conversation.reload).to be_open
    end

    it 'reopens snoozed conversation when the message is from a contact' do
      conversation.snoozed!
      message.save!
      expect(message.conversation.open?).to be true
    end

    it 'will not reopen if the conversation is muted' do
      conversation.resolved!
      conversation.mute!
      message.save!
      expect(message.conversation.open?).to be false
    end

    it 'will mark the conversation as pending if the bot is active' do
      create(:integrations_hook, :dialogflow, account: conversation.account, inbox: conversation.inbox)
      conversation.resolved!
      message.save!
      expect(conversation.open?).to be false
      expect(conversation.pending?).to be true
    end

    context 'when a human operator manually sends a public outgoing reply' do
      let(:agent) { create(:user, account: conversation.account) }

      it 'reopens a resolved conversation directly to open on interactive UI reply even when a bot is active',
         :aggregate_failures do
        create(:integrations_hook, :dialogflow, account: conversation.account, inbox: conversation.inbox)
        conversation.resolved!

        Current.with_interactive_ui_request do
          create(:message, conversation: conversation, account: conversation.account, message_type: :outgoing, sender: agent)
        end

        expect(conversation.reload).to be_open
        expect(conversation.status_transitions.last).to have_attributes(from_status: 'resolved', to_status: 'open', actor: agent)
      end

      it 'reopens a resolved communication thread and advances session_started_at on interactive UI reply',
         :aggregate_failures do
        account = conversation.account
        account.enable_features!('communication_threads')
        create(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                         message_type: :incoming, created_at: 2.days.ago)
        conversation.resolved!
        communication_thread = conversation.reload.refresh_communication_thread!

        reply = Current.with_interactive_ui_request do
          create(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                           message_type: :outgoing, sender: agent)
        end

        expect(conversation.reload).to be_open
        expect(communication_thread.reload).to be_open
        expect(communication_thread.session_started_at).to be_within(0.001.seconds).of(reply.created_at)
      end

      it 'reopens on live native external_echo (including TelegramPersonal skip_runtime_events) unless imported',
         :aggregate_failures do
        account = conversation.account
        account.enable_features!('communication_threads')
        conversation.resolved!
        thread = conversation.reload.refresh_communication_thread!

        conversation.messages.create!(account: account, inbox: conversation.inbox, message_type: :outgoing, content: 'Old',
                                      skip_runtime_events: true, content_attributes: { external_echo: true, imported_history: true })
        expect(conversation.reload).to be_resolved

        Current.with_runtime_events_suppressed do
          conversation.messages.create!(account: account, inbox: conversation.inbox, message_type: :outgoing, content: 'Bulk',
                                        content_attributes: { external_echo: true })
        end
        expect(conversation.reload).to be_resolved

        conversation.messages.create!(account: account, inbox: conversation.inbox, message_type: :outgoing, content: 'Phone reply',
                                      skip_runtime_events: true, content_attributes: { external_echo: true })
        expect(conversation.reload).to be_open
        expect(thread.reload).to be_open
      end

      it 'does not reopen for in-flight unsourced automated sends, non-UI sends, or confirmation deliveries',
         :aggregate_failures do
        conversation.resolved!

        create(:message, conversation: conversation, account: conversation.account, message_type: :outgoing, sender: agent,
                         source_id: nil)
        conversation.messages.create!(account: conversation.account, inbox: conversation.inbox, message_type: :outgoing,
                                      content: 'Raced echo', content_attributes: { external_echo: true })
        expect(conversation.reload).to be_resolved

        Current.with_interactive_ui_request do
          create(:message, conversation: conversation, account: conversation.account, message_type: :outgoing, sender: agent,
                           content_attributes: { confirmation_request_id: 99 })
        end
        expect(conversation.reload).to be_resolved
      end
    end
  end

  describe '#mark_pending_conversation_as_open_for_human_response' do
    let(:conversation) { create(:conversation, status: :pending) }

    it 'keeps the conversation pending when an active bot handles the inbox' do
      create(:integrations_hook, :dialogflow, account: conversation.account, inbox: conversation.inbox)
      conversation.inbox.reload

      create(:message, message_type: :outgoing, conversation: conversation)

      expect(conversation.reload.pending?).to be true
    end
  end

  describe 'automated outbound messages' do
    let(:account) { create(:account) }
    let(:agent) { create(:user, account: account) }
    let(:assistant) { create(:captain_assistant, account: account) }

    def automated_message(kind, conversation)
      message = build(:message, account: account, inbox: conversation.inbox, conversation: conversation, message_type: :outgoing)
      case kind
      when :touch_from_user
        message.sender = agent
        message.content_attributes = { touch_id: 1, touch_source: 'touch' }
      when :touch_from_assistant
        message.sender = assistant
        message.content_attributes = { touch_id: 1, touch_source: 'touch' }
      when :automation_rule
        message.sender = nil
        message.content_attributes = { automation_rule_id: 1 }
      when :campaign
        message.sender = agent
        message.additional_attributes = { campaign_id: 1 }
      end
      message
    end

    automated_kinds = %i[touch_from_user touch_from_assistant automation_rule campaign]
    %i[open pending snoozed resolved].each do |status|
      automated_kinds.each do |kind|
        it "leaves a #{status} conversation #{status} for a #{kind} message" do
          conversation = create(:conversation, account: account, status: status)

          automated_message(kind, conversation).save!

          expect(conversation.reload.status).to eq(status.to_s)
          expect(conversation.status_transitions).to be_empty
        end
      end
    end

    it 'does not change the status of a resolved conversation for a private note' do
      conversation = create(:conversation, account: account, status: :resolved)

      create(:message, account: account, inbox: conversation.inbox, conversation: conversation, message_type: :outgoing, private: true)

      expect(conversation.reload).to be_resolved
    end

    it 'recognizes automated outbound messages and not the messages of people', :aggregate_failures do
      conversation = create(:conversation, account: account)

      %i[touch_from_user touch_from_assistant automation_rule campaign].each do |kind|
        expect(automated_message(kind, conversation)).to be_automated_outbound_message
      end

      reply = build(:message, account: account, inbox: conversation.inbox, conversation: conversation, message_type: :outgoing)
      incoming = build(:message, account: account, inbox: conversation.inbox, conversation: conversation, message_type: :incoming,
                                 content_attributes: { touch_id: 1 })
      private_note = automated_message(:touch_from_user, conversation).tap { |message| message.private = true }
      expect(reply).not_to be_automated_outbound_message
      expect(incoming).not_to be_automated_outbound_message
      expect(private_note).not_to be_automated_outbound_message
    end
  end

  describe 'a contact reply to a closed automated notification conversation' do
    let(:account) { create(:account) }
    let(:notification_attributes) { { 'outbound_automated' => true } }

    def reply_to(conversation)
      create(:message, account: account, inbox: conversation.inbox, conversation: conversation, message_type: :incoming)
    end

    it 'opens the conversation' do
      conversation = create(:conversation, account: account, status: :resolved, additional_attributes: notification_attributes)

      reply_to(conversation)

      expect(conversation.reload).to be_open
    end

    it 'moves the conversation to pending when the inbox has an active bot' do
      bot_inbox = create(:inbox)
      create(:integrations_hook, :dialogflow, account: bot_inbox.account, inbox: bot_inbox)
      conversation = create(:conversation, inbox: bot_inbox, status: :resolved, additional_attributes: notification_attributes)
      expect(conversation).to be_resolved

      create(:message, conversation: conversation, message_type: :incoming)

      expect(conversation.reload).to be_pending
    end

    it 'opens the conversation and starts a new communication thread session when communication threads are enabled', :aggregate_failures do
      conversation = create(:conversation, account: account, status: :resolved, additional_attributes: notification_attributes)
      account.enable_features!('communication_threads')
      communication_thread = conversation.reload.refresh_communication_thread!
      expect(communication_thread).to be_resolved

      reply = reply_to(conversation)

      expect(conversation.reload).to be_open
      expect(communication_thread.reload).to be_open
      expect(communication_thread.session_started_at).to be_within(0.001.seconds).of(reply.created_at)
    end

    context 'when communication threads are enabled and the notifications were sent while the thread was closed' do
      let(:administrator) { create(:user, :administrator, account: account) }
      let(:conversation) { create(:conversation, account: account, status: :resolved, additional_attributes: notification_attributes) }
      let!(:communication_thread) do
        conversation
        account.enable_features!('communication_threads')
        conversation.reload.refresh_communication_thread!
      end

      def send_message(created_at:, automated: true)
        attributes = automated ? { content_attributes: { touch_id: 1, touch_source: 'touch' } } : {}
        create(:message, account: account, inbox: conversation.inbox, conversation: conversation, message_type: :outgoing,
                         created_at: created_at, **attributes)
      end

      def visible_messages
        allow(administrator).to receive(:account).and_return(account)
        CommunicationThreadMessageFinder.new(communication_thread: communication_thread.reload, current_user: administrator).perform
      end

      it 'starts the thread session at the oldest unanswered notification so that it stays visible', :aggregate_failures do
        first_notification = send_message(created_at: 3.hours.ago)
        second_notification = send_message(created_at: 2.hours.ago)

        reply = reply_to(conversation)

        expect(conversation.reload).to be_open
        expect(communication_thread.reload.session_started_at).to be_within(0.001.seconds).of(first_notification.created_at)
        expect(visible_messages).to include(first_notification, second_notification, reply)
      end

      it 'does not reach back before a reply of an agent that answered the earlier notifications' do
        send_message(created_at: 4.hours.ago)
        send_message(created_at: 3.hours.ago, automated: false)
        unanswered_notification = send_message(created_at: 2.hours.ago)

        reply_to(conversation)

        expect(communication_thread.reload.session_started_at).to be_within(0.001.seconds).of(unanswered_notification.created_at)
      end

      context 'when the conversation is not a notification conversation' do
        let(:notification_attributes) { {} }

        it 'starts the thread session at the reply' do
          send_message(created_at: 2.hours.ago)

          reply = reply_to(conversation)

          expect(communication_thread.reload.session_started_at).to be_within(0.001.seconds).of(reply.created_at)
        end
      end
    end
  end

  describe '#waiting since' do
    let(:conversation) { create(:conversation) }
    let(:agent) { create(:user, account: conversation.account) }
    let(:message) { build(:message, conversation: conversation) }

    it 'resets the waiting_since if an agent sent a reply' do
      message.message_type = :outgoing
      message.sender = agent
      message.save!

      expect(conversation.waiting_since).to be_nil
    end

    it 'sets the waiting_since if there is an incoming message' do
      conversation.update(waiting_since: nil)
      message.message_type = :incoming
      message.save!

      expect(conversation.waiting_since).not_to be_nil
    end

    it 'does not overwrite the previous value if there are newer messages' do
      old_waiting_since = conversation.waiting_since
      message.message_type = :incoming
      message.save!
      conversation.reload

      expect(conversation.waiting_since).to eq old_waiting_since
    end

    context 'when an AI assistant has responded to the conversation' do
      let(:assistant) { create(:captain_assistant, account: conversation.account) }

      before do
        # Create initial customer message
        create(:message, conversation: conversation, message_type: :incoming,
                         created_at: 2.hours.ago)
        conversation.update(waiting_since: 2.hours.ago)

        # Bot responds
        create(:message, conversation: conversation, message_type: :outgoing,
                         sender: assistant, created_at: 1.hour.ago)
      end

      it 'resets waiting_since when customer sends a new message after bot response' do
        new_message = build(:message, conversation: conversation, message_type: :incoming)
        new_message.save!

        conversation.reload
        expect(conversation.waiting_since).to be_within(1.second).of(new_message.created_at)
      end

      it 'does not reset waiting_since if last response was from human agent' do
        # Human agent responds (clears waiting_since)
        create(:message, conversation: conversation, message_type: :outgoing,
                         sender: agent)
        conversation.reload
        expect(conversation.waiting_since).to be_nil

        # Customer sends new message
        new_message = build(:message, conversation: conversation, message_type: :incoming)
        new_message.save!

        conversation.reload
        expect(conversation.waiting_since).to be_within(1.second).of(new_message.created_at)
      end

      it 'clears waiting_since when bot responds' do
        # After the bot response in before block, waiting_since should already be cleared
        conversation.reload
        expect(conversation.waiting_since).to be_nil

        # Customer sends another message
        create(:message, conversation: conversation, message_type: :incoming,
                         created_at: 30.minutes.ago)
        conversation.reload
        expect(conversation.waiting_since).to be_within(1.second).of(30.minutes.ago)

        # Another bot response should clear it again
        create(:message, conversation: conversation, message_type: :outgoing,
                         sender: assistant, created_at: 15.minutes.ago)

        conversation.reload
        expect(conversation.waiting_since).to be_nil
      end
    end

    context 'when an AI assistant response should preserve waiting_since' do
      let(:assistant) { create(:captain_assistant, account: conversation.account) }

      it 'does not clear waiting_since when preserve_waiting_since is set' do
        original_waiting_since = 45.minutes.ago
        conversation.update!(waiting_since: original_waiting_since)

        create(
          :message,
          conversation: conversation,
          message_type: :outgoing,
          sender: assistant,
          preserve_waiting_since: true
        )

        expect(conversation.reload.waiting_since).to be_within(1.second).of(original_waiting_since)
      end
    end
  end

  context 'with webhook_data' do
    it 'includes the delivery status' do
      message = create(:message, status: :delivered)

      expect(message.webhook_data[:status]).to eq('delivered')
    end

    it 'contains the message attachment when attachment is present' do
      message = create(:message)
      attachment = message.attachments.new(account_id: message.account_id, file_type: :image)
      attachment.file.attach(io: Rails.root.join('spec/assets/avatar.png').open, filename: 'avatar.png', content_type: 'image/png')
      attachment.save!
      expect(message.webhook_data.key?(:attachments)).to be true
    end

    it 'does not contain the message attachment when attachment is not present' do
      message = create(:message)
      expect(message.webhook_data.key?(:attachments)).to be false
    end

    it 'uses raw content without markdown rendering for webhook content' do
      message = create(:message, content: 'Test **bold** content')

      webhook_data = message.webhook_data
      expect(webhook_data[:content]).to eq('Test **bold** content')
    end

    it 'includes CSAT survey link in webhook content for input_csat messages' do
      account = create(:account, limits: { non_web_inboxes: 10 })
      api_channel = build(:channel_api, account: account)
      inbox = create(:inbox, channel: api_channel, account: account)
      conversation = create(:conversation, inbox: inbox, account: account)
      message = create(:message, conversation: conversation, content_type: 'input_csat', content: 'Rate your experience')

      expect(message.webhook_data[:content]).to include('survey/responses/')
    end
  end

  context 'when message is created' do
    let(:message) { build(:message, account: create(:account)) }

    it 'updates conversation last_activity_at when created' do
      message.save!
      expect(message.created_at).to eq message.conversation.last_activity_at
    end

    # The updated_at of a conversation decides the status of its communication thread; a message that only records a
    # change of the person (a label) moves the last activity and leaves it.
    it 'moves the last activity but not the updated_at of the conversation for an activity message that preserves it' do
      conversation = create(:conversation)
      # rubocop:disable Rails/SkipsModelValidations
      conversation.update_columns(updated_at: 1.hour.ago, last_activity_at: 1.hour.ago)
      # rubocop:enable Rails/SkipsModelValidations
      updated_at = conversation.reload.updated_at

      activity = conversation.messages.create!(account_id: conversation.account_id, inbox_id: conversation.inbox_id, message_type: :activity,
                                               content: 'Agent added vip', preserve_conversation_updated_at: true)

      expect(conversation.reload.updated_at).to eq(updated_at)
      expect(conversation.last_activity_at.to_i).to eq(activity.created_at.to_i)
    end

    it 'moves the updated_at of the conversation for any other activity message' do
      conversation = create(:conversation)
      # rubocop:disable Rails/SkipsModelValidations
      conversation.update_columns(updated_at: 1.hour.ago, last_activity_at: 1.hour.ago)
      # rubocop:enable Rails/SkipsModelValidations

      expect do
        conversation.messages.create!(account_id: conversation.account_id, inbox_id: conversation.inbox_id, message_type: :activity,
                                      content: 'Agent resolved the conversation')
      end.to(change { conversation.reload.updated_at })
    end

    it 'does not move conversation or contact activity backwards when an older imported history message arrives later' do
      conversation = create(:conversation)
      sender = conversation.contact

      travel_to 2.hours.ago do
        create(
          :message,
          account: conversation.account,
          inbox: conversation.inbox,
          conversation: conversation,
          sender: sender
        )
      end

      latest_activity_at = conversation.reload.last_activity_at
      latest_contact_activity_at = sender.reload.last_activity_at

      build(
        :message,
        account: conversation.account,
        inbox: conversation.inbox,
        conversation: conversation,
        sender: sender,
        created_at: 2.days.ago,
        content_attributes: { imported_history: true }
      ).save!

      expect(conversation.reload.last_activity_at.to_i).to eq(latest_activity_at.to_i)
      expect(sender.reload.last_activity_at.to_i).to eq(latest_contact_activity_at.to_i)
    end

    it 'updates contact last_activity_at when created' do
      expect { message.save! }.to(change { message.sender.last_activity_at })
    end

    it 'does not fire contact.updated when only the contact last activity moves' do
      dispatched = []
      allow(Rails.configuration.dispatcher).to receive(:dispatch) { |name, *| dispatched << name }
      sender = create(:contact, account: message.account)
      message.sender = sender

      expect { message.save! }.to(change { sender.reload.last_activity_at })

      expect(dispatched).to include('message.created')
      expect(dispatched).not_to include('contact.updated')
      expect(sender.updated_at).to be_within(5.seconds).of(Time.current)
    end

    it 'still fires contact.updated when the contact has other pending changes' do
      dispatched = []
      allow(Rails.configuration.dispatcher).to receive(:dispatch) { |name, *| dispatched << name }
      sender = create(:contact, account: message.account)
      message.sender = sender
      sender.name = 'Renamed with the message'

      message.save!

      expect(sender.reload.name).to eq('Renamed with the message')
      expect(dispatched).to include('contact.updated')
    end

    it 'keeps the contact list ordered by the latest inbound message without a contact update event' do
      account = message.account
      older_contact = create(:contact, account: account)
      newer_contact = create(:contact, account: account)
      inbox = create(:inbox, account: account)
      [older_contact, newer_contact].each_with_index do |contact, index|
        conversation = create(:conversation, account: account, inbox: inbox, contact: contact,
                                             contact_inbox: create(:contact_inbox, contact: contact, inbox: inbox))
        travel_to((10 - index).minutes.ago) { create(:message, account: account, conversation: conversation, sender: contact) }
      end
      expect(account.contacts.order_on_last_activity_at('desc').first(2)).to eq([newer_contact, older_contact])

      dispatched = []
      allow(Rails.configuration.dispatcher).to receive(:dispatch) { |name, *| dispatched << name }
      create(:message, account: account, conversation: older_contact.conversations.first, sender: older_contact)

      expect(account.contacts.order_on_last_activity_at('desc').first(2)).to eq([older_contact, newer_contact])
      expect(dispatched).not_to include('contact.updated')
    end

    it 'triggers ::MessageTemplates::HookExecutionService' do
      hook_execution_service = double
      allow(MessageTemplates::HookExecutionService).to receive(:new).and_return(hook_execution_service)
      allow(hook_execution_service).to receive(:perform).and_return(true)

      message.save!

      expect(MessageTemplates::HookExecutionService).to have_received(:new).with(message: message)
      expect(hook_execution_service).to have_received(:perform)
    end

    context 'with conversation continuity' do
      let(:inbox_with_continuity) do
        create(:inbox, account: message.account,
                       channel: build(:channel_widget, account: message.account, continuity_via_email: true))
      end

      it 'schedules email notification for outgoing messages in website channel' do
        message.inbox = inbox_with_continuity
        message.conversation.update!(inbox: inbox_with_continuity)
        message.conversation.contact.update!(email: 'test@example.com')
        message.message_type = 'outgoing'

        ActiveJob::Base.queue_adapter = :test
        allow(Redis::Alfred).to receive(:set).and_return(true)
        perform_enqueued_jobs(only: SendReplyJob) do
          expect { message.save! }.to have_enqueued_job(ConversationReplyEmailJob).with(message.conversation.id, kind_of(Integer)).on_queue('mailers')
        end
      end

      it 'does not schedule email for website channel if continuity is disabled' do
        inbox_without_continuity = create(:inbox, account: message.account,
                                                  channel: build(:channel_widget, account: message.account, continuity_via_email: false))
        message.inbox = inbox_without_continuity
        message.conversation.update!(inbox: inbox_without_continuity)
        message.conversation.contact.update!(email: 'test@example.com')
        message.message_type = 'outgoing'

        ActiveJob::Base.queue_adapter = :test
        expect { message.save! }.not_to have_enqueued_job(ConversationReplyEmailJob)
      end

      it 'does not schedule email for private notes' do
        message.inbox = inbox_with_continuity
        message.conversation.update!(inbox: inbox_with_continuity)
        message.conversation.contact.update!(email: 'test@example.com')
        message.private = true
        message.message_type = 'outgoing'

        ActiveJob::Base.queue_adapter = :test
        expect { message.save! }.not_to have_enqueued_job(ConversationReplyEmailJob)
      end

      it 'calls SendReplyJob for outgoing messages' do
        allow(SendReplyJob).to receive(:perform_later).and_return(true)
        message.message_type = 'outgoing'
        message.save!
        expect(SendReplyJob).to have_received(:perform_later).with(message.id)
      end

      it 'does not call SendReplyJob for incoming messages' do
        allow(SendReplyJob).to receive(:perform_later).and_return(true)
        message.message_type = 'incoming'
        message.save!
        expect(SendReplyJob).not_to have_received(:perform_later)
      end
    end
  end

  context 'with communication thread callbacks' do
    let(:account) do
      create(:account).tap { |record| record.enable_features!('communication_threads') }
    end
    let(:conversation) { create(:conversation, account: account) }

    it 'finishes the thread refresh before enqueueing an outgoing reply' do
      conversation.refresh_communication_thread!
      message = build(
        :message,
        account: account,
        inbox: conversation.inbox,
        conversation: conversation,
        message_type: :outgoing
      )

      expect(message).to receive(:refresh_communication_thread).ordered.and_call_original
      expect(SendReplyJob).to receive(:perform_later).with(kind_of(Integer)).ordered

      message.save!
    end

    it 'does not refresh the thread for provider delivery metadata updates' do
      message = create(
        :message,
        account: account,
        inbox: conversation.inbox,
        conversation: conversation,
        message_type: :incoming
      )

      expect(message).not_to receive(:refresh_communication_thread)

      message.update!(source_id: 'provider-message-id', status: :sent)
    end

    it 'refreshes the thread when unread message context changes' do
      message = create(
        :message,
        account: account,
        inbox: conversation.inbox,
        conversation: conversation,
        message_type: :incoming
      )

      expect(message).to receive(:refresh_communication_thread).once.and_call_original

      message.update!(private: !message.private?)
    end
  end

  context 'when content_type is blank' do
    let(:message) { build(:message, content_type: nil, account: create(:account)) }

    it 'sets content_type as text' do
      message.save!
      expect(message.content_type).to eq 'text'
    end
  end

  context 'when processed_message_content is blank' do
    let(:message) { build(:message, content_type: :text, account: create(:account), content: 'Processed message content') }

    it 'sets content_type as text' do
      message.save!
      expect(message.processed_message_content).to eq message.content
    end
  end

  context 'when attachments size maximum' do
    let(:message) { build(:message, content_type: nil, account: create(:account)) }

    it 'add errors to message for attachment size is more than allowed limit' do
      16.times.each do
        attachment = message.attachments.new(account_id: message.account_id, file_type: :image)
        attachment.file.attach(io: Rails.root.join('spec/assets/avatar.png').open, filename: 'avatar.png', content_type: 'image/png')
      end

      expect(message.errors.messages).to eq({ attachments: ['exceeded maximum allowed'] })
    end
  end

  context 'when email notifiable message' do
    let(:message) { build(:message, content_type: nil, account: create(:account)) }

    it 'return false if private message' do
      message.private = true
      message.message_type = 'outgoing'
      expect(message.email_notifiable_message?).to be false
    end

    it 'return false if incoming message' do
      message.private = false
      message.message_type = 'incoming'
      expect(message.email_notifiable_message?).to be false
    end

    it 'return false if activity message' do
      message.private = false
      message.message_type = 'activity'
      expect(message.email_notifiable_message?).to be false
    end

    it 'return false if message type is template and content type is not input_csat or text' do
      message.private = false
      message.message_type = 'template'
      message.content_type = 'incoming_email'
      expect(message.email_notifiable_message?).to be false
    end

    it 'return true if not private and not incoming and message content type is input_csat or text' do
      message.private = false
      message.message_type = 'template'
      message.content_type = 'text'
      expect(message.email_notifiable_message?).to be true
    end
  end

  context 'when facebook channel with unavailable story link' do
    let(:instagram_message) { create(:message, :instagram_story_mention) }

    before do
      # stubbing the request to facebook api during the message creation
      stub_request(:get, %r{https://graph.facebook.com/.*}).to_return(status: 200, body: {
        story: { mention: { link: 'http://graph.facebook.com/test-story-mention', id: '17920786367196703' } },
        from: { username: 'Sender-id-1', id: 'Sender-id-1' },
        id: 'instagram-message-id-1234'
      }.to_json, headers: {})
    end

    it 'keeps the attachment for deleted stories' do
      expect(instagram_message.attachments.count).to eq 1
      stub_request(:get, %r{https://graph.facebook.com/.*}).to_return(status: 404)
      instagram_message.push_event_data
      expect(instagram_message.reload.attachments.count).to eq 1
    end

    it 'keeps the attachment for expired stories' do
      expect(instagram_message.attachments.count).to eq 1
      # for expired stories, the link will be empty
      stub_request(:get, %r{https://graph.facebook.com/.*}).to_return(status: 200, body: {
        story: { mention: { link: '', id: '17920786367196703' } }
      }.to_json, headers: {})
      instagram_message.push_event_data
      expect(instagram_message.reload.attachments.count).to eq 1
    end
  end

  describe '#ensure_in_reply_to' do
    let(:conversation) { create(:conversation) }
    let(:message) { create(:message, conversation: conversation, source_id: 12_345) }

    context 'when in_reply_to is present' do
      let(:content_attributes) { { in_reply_to: message.id } }
      let(:new_message) { build(:message, conversation: conversation, content_attributes: content_attributes) }

      it 'sets in_reply_to_external_id based on the source_id of the referenced message' do
        new_message.send(:ensure_in_reply_to)
        expect(new_message.content_attributes[:in_reply_to_external_id]).to eq(message.source_id)
      end
    end

    context 'when in_reply_to is not present' do
      let(:content_attributes) { { in_reply_to_external_id: message.source_id } }
      let(:new_message) { build(:message, conversation: conversation, content_attributes: content_attributes) }

      it 'sets in_reply_to based on the source_id of the referenced message' do
        new_message.send(:ensure_in_reply_to)
        expect(new_message.content_attributes[:in_reply_to]).to eq(message.id)
      end
    end

    context 'when the referenced message is not found' do
      let(:content_attributes) { { in_reply_to: message.id + 1 } }
      let(:new_message) { build(:message, conversation: conversation, content_attributes: content_attributes) }

      it 'does not set in_reply_to_external_id' do
        new_message.send(:ensure_in_reply_to)
        expect(new_message.content_attributes[:in_reply_to_external_id]).to be_nil
      end
    end

    context 'when the source message is not found' do
      let(:content_attributes) { { in_reply_to_external_id: 'source-id-that-does-not-exist' } }
      let(:new_message) { build(:message, conversation: conversation, content_attributes: content_attributes) }

      it 'does not set in_reply_to' do
        new_message.send(:ensure_in_reply_to)
        expect(new_message.content_attributes[:in_reply_to]).to be_nil
      end
    end
  end

  describe '#content' do
    let(:conversation) { create(:conversation) }

    context 'when message is not input_csat' do
      let(:message) { create(:message, conversation: conversation, content_type: 'text', content: 'Regular message') }

      it 'returns original content' do
        expect(message.content).to eq('Regular message')
      end
    end

    context 'when message is input_csat' do
      let(:message) { create(:message, conversation: conversation, content_type: 'input_csat', content: 'Rate your experience') }

      context 'when inbox is web widget' do
        before do
          allow(message.inbox).to receive(:web_widget?).and_return(true)
        end

        it 'returns original content without survey URL' do
          expect(message.content).to eq('Rate your experience')
        end
      end

      context 'when inbox is not web widget' do
        before do
          allow(message.inbox).to receive(:web_widget?).and_return(false)
        end

        it 'returns only the stored content (clean for dashboard)' do
          expect(message.content).to eq('Rate your experience')
        end

        it 'returns only the base content without URL when survey_url stored separately' do
          message.content_attributes = { 'survey_url' => 'https://one-link.kz/survey/responses/12345' }
          expect(message.content).to eq('Rate your experience')
        end
      end
    end
  end

  describe '#outgoing_content' do
    let(:conversation) { create(:conversation) }
    let(:message) { create(:message, conversation: conversation, content_type: 'text', content: 'Regular message') }

    it 'delegates to MessageContentPresenter' do
      presenter = instance_double(MessageContentPresenter)
      allow(MessageContentPresenter).to receive(:new).with(message).and_return(presenter)
      allow(presenter).to receive(:outgoing_content).and_return('Presented content')

      expect(message.outgoing_content).to eq('Presented content')
      expect(MessageContentPresenter).to have_received(:new).with(message)
      expect(presenter).to have_received(:outgoing_content)
    end
  end

  describe '#auto_reply_email?' do
    context 'when message is not an incoming email and inbox is not email' do
      let(:conversation) { create(:conversation) }
      let(:message) { create(:message, conversation: conversation, message_type: :outgoing) }

      it 'returns false' do
        expect(message.auto_reply_email?).to be false
      end
    end

    context 'when message is an incoming email' do
      let(:email_channel) { create(:channel_email) }
      let(:email_inbox) { create(:inbox, channel: email_channel) }
      let(:conversation) { create(:conversation, inbox: email_inbox) }

      it 'returns false when auto_reply is not set to true' do
        message = create(
          :message,
          conversation: conversation,
          message_type: :incoming,
          content_type: 'incoming_email',
          content_attributes: {}
        )
        expect(message.auto_reply_email?).to be false
      end

      it 'returns true when auto_reply is set to true' do
        message = create(
          :message,
          conversation: conversation,
          message_type: :incoming,
          content_type: 'incoming_email',
          content_attributes: { email: { auto_reply: true } }
        )
        expect(message.auto_reply_email?).to be true
      end
    end

    context 'when inbox is email' do
      let(:email_channel) { create(:channel_email) }
      let(:email_inbox) { create(:inbox, channel: email_channel) }
      let(:conversation) { create(:conversation, inbox: email_inbox) }

      it 'returns false when auto_reply is not set to true' do
        message = create(
          :message,
          conversation: conversation,
          message_type: :outgoing,
          content_attributes: {}
        )
        expect(message.auto_reply_email?).to be false
      end

      it 'returns true when auto_reply is set to true' do
        message = create(
          :message,
          conversation: conversation,
          message_type: :outgoing,
          content_attributes: { email: { auto_reply: true } }
        )
        expect(message.auto_reply_email?).to be true
      end
    end
  end

  describe '#should_index?' do
    let(:account) { create(:account) }
    let(:conversation) { create(:conversation, account: account) }
    let(:message) { create(:message, conversation: conversation, account: account) }

    before do
      allow(ChatwootApp).to receive(:advanced_search_allowed?).and_return(true)
      account.enable_features('advanced_search_indexing')
    end

    context 'when advanced search is not allowed globally' do
      before do
        allow(ChatwootApp).to receive(:advanced_search_allowed?).and_return(false)
      end

      it 'returns false' do
        expect(message.should_index?).to be false
      end
    end

    context 'when advanced search feature is not enabled for account on chatwoot cloud' do
      before do
        allow(ChatwootApp).to receive(:chatwoot_cloud?).and_return(true)
        account.disable_features('advanced_search_indexing')
      end

      it 'returns false' do
        expect(message.should_index?).to be false
      end
    end

    context 'when advanced search feature is not enabled for account on self-hosted' do
      before do
        allow(ChatwootApp).to receive(:chatwoot_cloud?).and_return(false)
        account.disable_features('advanced_search_indexing')
      end

      it 'returns true' do
        expect(message.should_index?).to be true
      end
    end

    context 'when message type is not incoming or outgoing' do
      before do
        message.message_type = 'activity'
      end

      it 'returns false' do
        expect(message.should_index?).to be false
      end
    end

    context 'when all conditions are met' do
      it 'returns true for incoming message' do
        message.message_type = 'incoming'
        expect(message.should_index?).to be true
      end

      it 'returns true for outgoing message' do
        message.message_type = 'outgoing'
        expect(message.should_index?).to be true
      end
    end
  end

  describe '#reindex_for_search callback' do
    let(:account) { create(:account) }
    let(:conversation) { create(:conversation, account: account) }

    before do
      allow(ChatwootApp).to receive(:advanced_search_allowed?).and_return(true)
      account.enable_features('advanced_search_indexing')
    end

    context 'when message should be indexed' do
      it 'calls reindex_for_search for incoming message on create' do
        message = build(:message, conversation: conversation, account: account, message_type: :incoming)
        expect(message).to receive(:reindex_for_search)
        message.save!
      end

      it 'calls reindex_for_search for outgoing message on update' do
        # rubocop:disable RSpec/AnyInstance
        allow_any_instance_of(described_class).to receive(:reindex_for_search).and_return(true)
        # rubocop:enable RSpec/AnyInstance
        message = create(:message, conversation: conversation, account: account, message_type: :outgoing)
        expect(message).to receive(:reindex_for_search).and_return(true)
        message.update!(content: 'Updated content')
      end
    end

    context 'when message should not be indexed' do
      it 'does not call reindex_for_search for activity message' do
        message = build(:message, conversation: conversation, account: account, message_type: :activity)
        expect(message).not_to receive(:reindex_for_search)
        message.save!
      end

      it 'does not call reindex_for_search for unpaid account on cloud' do
        allow(ChatwootApp).to receive(:chatwoot_cloud?).and_return(true)
        account.disable_features('advanced_search_indexing')
        message = build(:message, conversation: conversation, account: account, message_type: :incoming)
        expect(message).not_to receive(:reindex_for_search)
        message.save!
      end

      it 'does not call reindex_for_search when advanced search is not allowed' do
        allow(ChatwootApp).to receive(:advanced_search_allowed?).and_return(false)
        message = build(:message, conversation: conversation, account: account, message_type: :incoming)
        expect(message).not_to receive(:reindex_for_search)
        message.save!
      end
    end
  end

  describe '#content_for_llm' do
    it 'uses parsed document text when Captain document reading is enabled' do
      account = create(:account, captain_runtime: { 'web_document_parse_enabled' => true })
      conversation = create(:conversation, account: account)
      message = create(:message, conversation: conversation, content: nil)
      message.attachments.create!(
        account: account,
        file_type: :file,
        meta: { 'parsed_text' => 'Parsed file text' }
      )

      expect(message.content_for_llm).to eq('[File Attachment] Parsed file text')
    end

    it 'returns the phone call transcript for voice_call messages when available' do
      conversation = create(:conversation)
      message = create(
        :message,
        conversation: conversation,
        content: 'Voice Call',
        content_type: :voice_call,
        content_attributes: {
          'data' => {
            'transcript' => "Оператор: Чем могу помочь?\nКлиент: Нужно перенести запись"
          }
        }
      )

      expect(message.content_for_llm).to eq("[Voice Call] Сотрудник: Чем могу помочь?\nКлиент: Нужно перенести запись")
    end

    it 'includes call summary, topics and timestamped role turns for Captain' do
      message = create(
        :message, conversation: create(:conversation), content_type: :voice_call,
                  content_attributes: { 'data' => {
                    'transcript_summary' => 'Пациент записался.', 'transcript_topics' => ['запись'],
                    'transcript_items' => [{ 'speaker' => 'operator', 'start_sec' => 2, 'text' => 'Добрый день' }]
                  } }
      )

      expect(message.content_for_llm).to include('Итог звонка: Пациент записался.', 'Темы: запись', '[00:02] Сотрудник: Добрый день')
    end
  end

  describe 'stale external_echo defense-in-depth' do
    let(:account) { create(:account) }
    let(:inbox) { create(:inbox, account: account) }
    let(:contact) { create(:contact, account: account) }
    let(:contact_inbox) { create(:contact_inbox, contact: contact, inbox: inbox) }

    def create_echo(conversation, external_created_at:, ingested_at: Time.current, created_at: external_created_at)
      create(
        :message,
        account: account,
        inbox: inbox,
        conversation: conversation,
        message_type: :outgoing,
        status: :delivered,
        sender: nil,
        source_id: "echo-#{SecureRandom.hex(4)}",
        created_at: created_at,
        content_attributes: {
          'external_echo' => true,
          'external_created_at' => external_created_at.iso8601,
          'whatsapp_ingested_at' => ingested_at.iso8601(6)
        }
      )
    end

    it 'does not reopen a resolved conversation or open a pending conversation when external_echo is stale' do
      resolved_conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox, status: :resolved)
      create_echo(resolved_conv, external_created_at: 25.minutes.ago)
      expect(resolved_conv.reload).to be_resolved

      pending_conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox, status: :pending)
      create_echo(pending_conv, external_created_at: 25.minutes.ago)
      expect(pending_conv.reload).to be_pending

      captain_inbox = create(:inbox, account: account)
      create(:captain_assistant, account: account)
      create(:captain_inbox, inbox: captain_inbox)
      captain_ci = create(:contact_inbox, contact: contact, inbox: captain_inbox)
      captain_pending = create(:conversation, account: account, inbox: captain_inbox, contact: contact, contact_inbox: captain_ci, status: :pending)
      create(
        :message,
        account: account,
        inbox: captain_inbox,
        conversation: captain_pending,
        message_type: :outgoing,
        status: :delivered,
        sender: nil,
        source_id: 'echo-captain-stale',
        created_at: 25.minutes.ago,
        content_attributes: {
          'external_echo' => true,
          'external_created_at' => 25.minutes.ago.iso8601,
          'whatsapp_ingested_at' => Time.current.iso8601(6)
        }
      )
      expect(captain_pending.reload).to be_pending
    end

    it 'still reopens a resolved conversation for a fresh (< 10m) external_echo' do
      resolved_conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox, status: :resolved)
      create_echo(resolved_conv, external_created_at: 2.minutes.ago)
      expect(resolved_conv.reload).to be_open
    end

    it 'does not clear a newer waiting_since when an older/stale outgoing echo arrives, even if first_reply_created_at is nil' do
      newer_waiting = 1.hour.ago.change(usec: 0)
      open_conv = create(
        :conversation,
        account: account,
        inbox: inbox,
        contact: contact,
        contact_inbox: contact_inbox,
        status: :open,
        created_at: newer_waiting,
        first_reply_created_at: nil
      )

      create_echo(open_conv, external_created_at: 3.days.ago)
      expect(open_conv.reload.waiting_since).to be_within(1.second).of(newer_waiting)
      expect(open_conv.first_reply_created_at).to be_nil

      create_echo(open_conv, external_created_at: 1.minute.ago)
      expect(open_conv.reload.waiting_since).to be_nil
    end

    it 'clears waiting_since and records first_reply_created_at for live User replies even when provider clock is +2m ahead of Rails' do
      wa_channel = create(:channel_whatsapp_web, account: account)
      wa_inbox = wa_channel.inbox
      operator = create(:user, account: account, role: :agent)
      create(:inbox_member, user: operator, inbox: wa_inbox)

      base_rails_time = Time.zone.parse('2026-11-24 12:00:00 UTC')
      provider_skewed_time = base_rails_time + 2.minutes

      travel_to(base_rails_time) do
        WhatsappWeb::IncomingMessageService.new(
          inbox: wa_inbox,
          outgoing_echo: false,
          params: {
            key: { id: 'skew-incoming-1', remoteJid: '15551112222@s.whatsapp.net', fromMe: false },
            pushName: 'Skewed Customer',
            messageTimestamp: provider_skewed_time.to_i,
            message: { conversation: 'Hello from skewed provider clock' }
          }
        ).perform
      end

      skew_conv = wa_inbox.conversations.last.reload
      expect(skew_conv.waiting_since).to be_within(1.second).of(provider_skewed_time)
      expect(skew_conv.first_reply_created_at).to be_nil

      # Stale echo arrives before operator replies: must keep newer waiting_since intact
      travel_to(base_rails_time + 10.seconds) do
        stale_ts = base_rails_time - 30.minutes
        echo_attrs = { 'external_echo' => true, 'external_created_at' => stale_ts.iso8601, 'whatsapp_ingested_at' => Time.current.iso8601(6) }
        create(:message, account: account, inbox: wa_inbox, conversation: skew_conv, message_type: :outgoing, status: :delivered,
                         sender: nil, source_id: 'skew-stale-echo-before-reply', created_at: stale_ts, content_attributes: echo_attrs)
      end
      expect(skew_conv.reload.waiting_since).to be_within(1.second).of(provider_skewed_time)
      expect(skew_conv.first_reply_created_at).to be_nil

      # Operator replies from UI at 12:00:20 (100s behind provider's 12:02:00 waiting_since)
      reply_rails_time = base_rails_time + 20.seconds
      travel_to(reply_rails_time) do
        create(:message, account: account, inbox: wa_inbox, conversation: skew_conv, message_type: :outgoing,
                         sender: operator, content: 'Live operator UI reply', skip_send_reply: true)
      end

      skew_conv.reload
      expect(skew_conv.waiting_since).to be_nil
      expect(skew_conv.first_reply_created_at).to be_within(1.second).of(reply_rails_time)
    end

    it 'does not rewind conversation.last_activity_at on Message#set_conversation_activity when a concurrent newer message already updated DB' do
      initial_time = 2.hours.ago.change(usec: 0)
      newer_db_time = 5.minutes.ago.change(usec: 0)
      older_msg_time = 1.hour.ago.change(usec: 0)

      conv = create(
        :conversation,
        account: account,
        inbox: inbox,
        contact: contact,
        contact_inbox: contact_inbox,
        last_activity_at: initial_time
      )
      Conversation.where(id: conv.id).update_all(last_activity_at: newer_db_time) # rubocop:disable Rails/SkipsModelValidations

      msg = conv.messages.build(
        account: account,
        inbox: inbox,
        message_type: :outgoing,
        status: :delivered,
        content: 'Historical message on stale in-memory conversation',
        created_at: older_msg_time,
        content_attributes: { 'imported_history' => true, 'external_created_at' => older_msg_time.iso8601 }
      )
      msg.skip_runtime_events = true
      msg.save!

      expect(conv.reload.last_activity_at).to be_within(1.second).of(newer_db_time)
    end

    it 'R2 P2-5: evaluates prior_eligible_first_reply_exists? in 1 SQL query across 10,000 automated User messages and honours all exclusions' do
      operator = create(:user, account: account, role: :agent)
      assistant = create(:captain_assistant, account: account)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox, first_reply_created_at: nil)
      now = Time.current.change(usec: 0)
      base_row = {
        account_id: account.id, inbox_id: inbox.id, conversation_id: conv.id,
        message_type: described_class.message_types[:outgoing], content_type: described_class.content_types[:text],
        private: false, sender_type: 'User', sender_id: operator.id,
        content: 'Auto', additional_attributes: {}, created_at: now - 2.hours, updated_at: now - 2.hours
      }
      rows = Array.new(10_000) do |idx|
        base_row.merge(content_attributes: { automation_rule_id: 1 }, created_at: now - 2.hours + (idx % 60).seconds)
      end
      described_class.insert_all!(rows) # rubocop:disable Rails/SkipsModelValidations
      described_class.where(conversation_id: conv.id).where('id % 2 = 0')
                     .update_all("content_attributes = '{\"automation_rule_id\": 1}'::json") # rubocop:disable Rails/SkipsModelValidations
      stale_echo_ca = { external_echo: true, external_created_at: 25.minutes.ago.iso8601, whatsapp_ingested_at: now.iso8601(6) }
      described_class.insert_all!([ # rubocop:disable Rails/SkipsModelValidations
                                    base_row.merge(content_attributes: { touch_id: 9 }),
                                    base_row.merge(content_attributes: {}, additional_attributes: { touch_id: 9 }),
                                    base_row.merge(content_attributes: {}, additional_attributes: { campaign_id: 5 }),
                                    base_row.merge(content_attributes: { imported_history: true }),
                                    base_row.merge(content_attributes: {}, private: true),
                                    base_row.merge(content_attributes: {}, sender_type: 'Captain::Assistant', sender_id: assistant.id),
                                    base_row.merge(content_attributes: stale_echo_ca, sender_type: nil, sender_id: nil)
                                  ])

      candidate = conv.messages.build(account: account, inbox: inbox, message_type: :outgoing, sender: operator,
                                      content: 'Real human reply', created_at: now)
      queries = []
      subscriber = lambda do |_name, _start, _finish, _id, payload|
        sql = payload[:sql].to_s
        queries << sql unless payload[:name] == 'SCHEMA' || sql.match?(/\A(BEGIN|COMMIT|SAVEPOINT|RELEASE)/i)
      end
      result = nil
      ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') do
        result = candidate.send(:prior_eligible_first_reply_exists?)
      end

      expect(result).to be(false)
      expect(queries.size).to eq(1)

      candidate.skip_send_reply = true
      candidate.save!
      expect(conv.reload.first_reply_created_at).to be_within(1.second).of(now)
    end

    it 'R2 P2-6a: records first_reply_created_at and dispatches FIRST_REPLY_CREATED once when two User replies commit before after_commit' do
      agent_one = create(:user, account: account, role: :agent)
      agent_two = create(:user, account: account, role: :agent)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox, first_reply_created_at: nil)
      first_reply_events = []
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_wrap_original do |orig, event_name, *args|
        first_reply_events << event_name if event_name == Events::Types::FIRST_REPLY_CREATED
        orig.call(event_name, *args)
      end

      reply_one = nil
      described_class.transaction do
        reply_one = create(:message, account: account, inbox: inbox, conversation: conv,
                                     message_type: :outgoing, sender: agent_one, content: 'Simultaneous 1', skip_send_reply: true)
        create(:message, account: account, inbox: inbox, conversation: conv,
                         message_type: :outgoing, sender: agent_two, content: 'Simultaneous 2', skip_send_reply: true)
      end

      conv.reload
      expect(conv.first_reply_created_at).to be_within(1.second).of(reply_one.created_at)
      expect(conv.waiting_since).to be_nil
      expect(first_reply_events.size).to eq(1)
    end

    it 'R2 P2-6b: records first_reply_created_at even when the later committed reply runs dispatch_create_events before the earlier reply' do
      agent_one = create(:user, account: account, role: :agent)
      agent_two = create(:user, account: account, role: :agent)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox, first_reply_created_at: nil)
      r1 = create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing,
                            sender: agent_one, content: 'Earlier', skip_runtime_events: true, skip_send_reply: true)
      r2 = create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing,
                            sender: agent_two, content: 'Later', skip_runtime_events: true, skip_send_reply: true)
      Conversation.where(id: conv.id).update_all(first_reply_created_at: nil, waiting_since: conv.created_at) # rubocop:disable Rails/SkipsModelValidations

      first_reply_events = []
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_wrap_original do |orig, event_name, *args|
        first_reply_events << event_name if event_name == Events::Types::FIRST_REPLY_CREATED
        orig.call(event_name, *args)
      end

      described_class.find(r2.id).send(:dispatch_create_events)
      described_class.find(r1.id).send(:dispatch_create_events)

      conv.reload
      expect(conv.first_reply_created_at).to be_within(1.second).of(r1.created_at)
      expect(conv.waiting_since).to be_nil
      expect(first_reply_events.size).to eq(1)
    end

    it 'R3 P2-3: maintains 100% parity between Ruby first_reply_eligible_message? and PG16 prior_eligible_first_reply_exists? in 1 query' do
      operator = create(:user, account: account, role: :agent)
      now = Time.zone.parse('2026-11-25 03:00:00 UTC')
      stale_sec = (now - 2.hours).to_i
      fresh_sec = (now - 2.minutes).to_i
      ingested_iso = now.iso8601
      edge_cases = [
        [{ external_echo: true, external_created_at: (now - 2.hours).iso8601, whatsapp_ingested_at: ingested_iso }, {}],
        [{ external_echo: true, external_created_at: stale_sec, whatsapp_ingested_at: ingested_iso }, {}],
        [{ external_echo: true, external_created_at: stale_sec.to_s, whatsapp_ingested_at: ingested_iso }, {}],
        [{ external_echo: true, external_created_at: stale_sec * 1000, whatsapp_ingested_at: ingested_iso }, {}],
        [{ external_echo: true, external_created_at: { low: stale_sec, high: 0 }, whatsapp_ingested_at: ingested_iso }, {}],
        [{ external_echo: true, external_created_at: { low: fresh_sec, high: 0 }, whatsapp_ingested_at: ingested_iso }, {}],
        [{ external_echo: true, external_created_at: 'dddddd', whatsapp_ingested_at: ingested_iso }, {}],
        [{ external_echo: true, external_created_at: 'bad', whatsapp_ingested_at: ingested_iso }, {}],
        [{ external_echo: true, external_created_at: '20261125', whatsapp_ingested_at: ingested_iso }, {}],
        [{ external_echo: true, external_created_at: 'Infinity', whatsapp_ingested_at: ingested_iso }, {}],
        [{ external_echo: true, external_created_at: '-Infinity', whatsapp_ingested_at: ingested_iso }, {}],
        [{ external_echo: true, external_created_at: '00001700000000', whatsapp_ingested_at: ingested_iso }, {}],
        [{ external_echo: true, external_created_at: "0000#{fresh_sec}", whatsapp_ingested_at: ingested_iso }, {}],
        [{ external_echo: true, external_created_at: "0000#{stale_sec * 1000}", whatsapp_ingested_at: ingested_iso }, {}],
        [{ imported_history: 'legacy' }, {}], [{ imported_history: true }, {}], [{ imported_history: 'no' }, {}],
        [{ imported_history: 'False' }, {}], [{ imported_history: 'Off' }, {}],
        [{ imported_history: 'FALSE' }, {}], [{ imported_history: 'OFF' }, {}],
        [{ imported_history: 'F' }, {}], [{ imported_history: '0' }, {}], [{ imported_history: 0 }, {}], [{ imported_history: 0.0 }, {}],
        [{ imported_history: false }, {}], [{ imported_history: nil }, {}], [{ imported_history: '' }, {}], [{ imported_history: 'false' }, {}],
        [{ touch_id: "\t" }, {}], [{ touch_id: " \r\n\t " }, {}], [{}, { touch_id: "\t" }], [{ touch_id: '42' }, {}]
      ]

      travel_to(now) do
        mismatches = edge_cases.filter_map do |content_attrs, add_attrs|
          conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
          prior = create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing,
                                   sender: content_attrs[:external_echo] ? nil : operator, content: 'Prior',
                                   content_attributes: content_attrs, additional_attributes: add_attrs,
                                   created_at: now - 1.minute, skip_runtime_events: true, skip_send_reply: true)
          probe = conv.messages.build(account: account, inbox: inbox, message_type: :outgoing, sender: operator, created_at: now)
          sql_queries = []
          sub = lambda do |*, payload|
            sql = payload[:sql].to_s
            sql_queries << sql unless payload[:name] == 'SCHEMA' || sql.match?(/\A(BEGIN|COMMIT|SAVEPOINT|RELEASE)/i)
          end
          sql_result = ActiveSupport::Notifications.subscribed(sub, 'sql.active_record') { probe.send(:prior_eligible_first_reply_exists?) }
          ruby_result = prior.send(:first_reply_eligible_message?)
          [content_attrs, add_attrs, ruby_result, sql_result, sql_queries.size] if ruby_result != sql_result || sql_queries.size != 1
        end

        expect(mismatches).to be_empty
      end
    end

    it 'R3 P2-4: clears concurrent DB waiting_since when claiming first reply from a stale in-memory conversation with waiting_since=nil' do
      agent = create(:user, account: account, role: :agent)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      Conversation.where(id: conv.id).update_all(first_reply_created_at: nil, waiting_since: nil) # rubocop:disable Rails/SkipsModelValidations

      stale_conv = Conversation.find(conv.id)
      cached_inbox = stale_conv.inbox
      allow(stale_conv).to receive(:reload).and_call_original
      expect(stale_conv.waiting_since).to be_nil

      concurrent_wait_at = 30.seconds.ago.change(usec: 0)
      Conversation.find(conv.id).update!(waiting_since: concurrent_wait_at)

      reply = create(:message, account: account, inbox: inbox, conversation: stale_conv,
                               message_type: :outgoing, sender: agent, content: 'First reply', skip_send_reply: true)

      fresh_conv = Conversation.find(conv.id)
      expect(stale_conv).not_to have_received(:reload)
      expect(stale_conv.inbox).to be(cached_inbox)
      expect(fresh_conv.first_reply_created_at).to be_within(1.second).of(reply.created_at)
      expect(fresh_conv.waiting_since).to be_nil
    end

    it 'R4 P2-3: matches Ruby and PG16 eligibility on case-sensitive FALSE_VALUES and leading-zero epoch seconds in 1 SELECT' do
      operator = create(:user, account: account, role: :agent)
      now = Time.zone.parse('2026-11-25 03:00:00 UTC')
      cases = [
        [{ imported_history: 'False' }, false],
        [{ imported_history: 'Off' }, false],
        [{ imported_history: 'FALSE' }, true],
        [{ imported_history: 'OFF' }, true],
        [{ external_echo: true, external_created_at: '00001700000000', whatsapp_ingested_at: now.iso8601 }, false]
      ]

      travel_to(now) do
        results = cases.map do |attrs, expected|
          conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
          prior = create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing,
                                   sender: attrs[:external_echo] ? nil : operator, content: 'Prior', content_attributes: attrs,
                                   created_at: now - 1.minute, skip_runtime_events: true, skip_send_reply: true)
          probe = conv.messages.build(account: account, inbox: inbox, message_type: :outgoing, sender: operator, created_at: now)
          selects = []
          sub = ->(*, payload) { selects << payload[:sql] if payload[:name] != 'SCHEMA' && payload[:sql].to_s.start_with?('SELECT') }
          sql_val = ActiveSupport::Notifications.subscribed(sub, 'sql.active_record') { probe.send(:prior_eligible_first_reply_exists?) }
          [prior.send(:first_reply_eligible_message?), sql_val, expected, selects.size]
        end

        expect(results).to all(satisfy { |(ruby_v, sql_v, exp_v, q_cnt)| ruby_v == exp_v && sql_v == exp_v && q_cnt == 1 })
      end
    end

    it 'R4 P2-4a: preserves a concurrent later DB waiting_since > created_at when claiming first reply from waiting_since=nil' do
      agent = create(:user, account: account, role: :agent)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      Conversation.where(id: conv.id).update_all(first_reply_created_at: nil, waiting_since: nil) # rubocop:disable Rails/SkipsModelValidations

      stale_conv = Conversation.find(conv.id)
      cached_inbox = stale_conv.inbox
      allow(stale_conv).to receive(:reload).and_call_original
      reply_time = Time.current.change(usec: 0)
      later_wait_at = reply_time + 10.seconds
      Conversation.find(conv.id).update!(waiting_since: later_wait_at)

      reply = create(:message, account: account, inbox: inbox, conversation: stale_conv, created_at: reply_time,
                               message_type: :outgoing, sender: agent, content: 'Earlier first reply', skip_send_reply: true)

      fresh_conv = Conversation.find(conv.id)
      expect(stale_conv).not_to have_received(:reload)
      expect(stale_conv.inbox).to be(cached_inbox)
      expect(stale_conv.waiting_since).to eq(later_wait_at)
      expect(fresh_conv.first_reply_created_at).to eq(reply.created_at)
      expect(fresh_conv.waiting_since).to eq(later_wait_at)
    end

    it 'R4 P2-4b: preserves a later waiting_since > created_at written between advisory-locked pick and update' do
      agent = create(:user, account: account, role: :agent)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      Conversation.where(id: conv.id).update_all(first_reply_created_at: nil, waiting_since: nil) # rubocop:disable Rails/SkipsModelValidations
      reply_time = Time.current.change(usec: 0)
      later_wait_at = reply_time + 10.seconds
      reply = create(:message, account: account, inbox: inbox, conversation: conv, created_at: reply_time,
                               message_type: :outgoing, sender: agent, content: 'Interleaved reply',
                               skip_runtime_events: true, skip_send_reply: true)
      stale_conv = reply.conversation
      allow(stale_conv).to receive(:reload).and_call_original
      allow(reply).to receive(:persist_claimed_first_reply!).and_wrap_original do |orig, *args|
        Conversation.find(conv.id).update!(waiting_since: later_wait_at)
        orig.call(*args)
      end

      expect(reply.send(:claim_first_reply!)).to be(true)

      fresh_conv = Conversation.find(conv.id)
      expect(stale_conv).not_to have_received(:reload)
      expect(stale_conv.waiting_since).to eq(later_wait_at)
      expect(fresh_conv.first_reply_created_at).to eq(reply_time)
      expect(fresh_conv.waiting_since).to eq(later_wait_at)
    end

    it 'R5 P2-1b: preserves concurrent later waiting_since > created_at when initial waiting_since was non-nil T-10s on first and next replies' do
      agent = create(:user, account: account, role: :agent)
      reply_time = Time.current.change(usec: 0)
      earlier_wait = reply_time - 10.seconds
      later_wait = reply_time + 10.seconds
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      Conversation.where(id: conv.id).update_all(first_reply_created_at: nil, waiting_since: earlier_wait) # rubocop:disable Rails/SkipsModelValidations

      reply = create(:message, account: account, inbox: inbox, conversation: Conversation.find(conv.id), created_at: reply_time,
                               message_type: :outgoing, sender: agent, content: 'First reply', skip_runtime_events: true, skip_send_reply: true)
      stale_conv = reply.conversation
      cached_inbox = stale_conv.inbox
      allow(stale_conv).to receive(:reload).and_call_original
      allow(reply).to receive(:persist_claimed_first_reply!).and_wrap_original do |orig, *args|
        Conversation.where(id: conv.id).update_all(waiting_since: later_wait) # rubocop:disable Rails/SkipsModelValidations
        orig.call(*args)
      end

      expect(reply.send(:claim_first_reply!)).to be(true)
      expect(stale_conv).not_to have_received(:reload)
      expect(stale_conv.inbox).to be(cached_inbox)
      expect(Conversation.find(conv.id)).to have_attributes(first_reply_created_at: reply_time, waiting_since: later_wait)

      Conversation.where(id: conv.id).update_all(waiting_since: earlier_wait) # rubocop:disable Rails/SkipsModelValidations
      stale_next = Conversation.find(conv.id)
      Conversation.where(id: conv.id).update_all(waiting_since: later_wait) # rubocop:disable Rails/SkipsModelValidations
      create(:message, account: account, inbox: inbox, conversation: stale_next, created_at: reply_time,
                       message_type: :outgoing, sender: agent, content: 'Second reply', skip_send_reply: true)
      expect(Conversation.find(conv.id).waiting_since).to eq(later_wait)
    end

    it 'R5 P2-3: matches Ruby and PG16 eligibility on Protobuf Long low/high strings with leading zeros and 32-bit bounds in 1 SELECT' do
      operator = create(:user, account: account, role: :agent)
      now = Time.zone.parse('2026-11-25 03:00:00 UTC')
      fresh_sec = (now - 2.minutes).to_i
      long_cases = [
        { low: '00001700000000', high: 0 },
        { low: '00001700000000', high: '000000000000' },
        { low: '00001700000000' },
        { low: "0000#{fresh_sec}", high: '000000000000' },
        { low: '00003487918080', high: '00000000000395' },
        { low: '-0000807049216', high: '00000000000395' },
        { low: '000000000000', high: '000000000000' },
        { low: '-000000000000', high: '-000000000000' },
        { low: '00004294967295', high: '000000000000' },
        { low: '00004294967296', high: '000000000000' },
        { low: '00001700000000', high: '00004294967296' },
        { low: '-00002147483648', high: '000000000000' },
        { low: '-00002147483649', high: '000000000000' },
        { low: "#{'0' * 1000}1700000000", high: "#{'0' * 1000}0" },
        { low: '9' * 1000, high: 0 },
        { low: '0000170000abc', high: 0 }
      ]

      travel_to(now) do
        mismatches = long_cases.filter_map do |long_ts|
          attrs = { external_echo: true, external_created_at: long_ts, whatsapp_ingested_at: now.iso8601 }
          conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
          prior = create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing,
                                   sender: nil, content: 'Prior Long', content_attributes: attrs,
                                   created_at: now - 1.minute, skip_runtime_events: true, skip_send_reply: true)
          probe = conv.messages.build(account: account, inbox: inbox, message_type: :outgoing, sender: operator, created_at: now)
          selects = []
          sub = ->(*, payload) { selects << payload[:sql] if payload[:name] != 'SCHEMA' && payload[:sql].to_s.start_with?('SELECT') }
          sql_val = ActiveSupport::Notifications.subscribed(sub, 'sql.active_record') { probe.send(:prior_eligible_first_reply_exists?) }
          ruby_val = prior.send(:first_reply_eligible_message?)
          [long_ts, ruby_val, sql_val, selects.size] if ruby_val != sql_val || selects.size != 1
        end

        expect(mismatches).to be_empty
        expect(Whatsapp::ProviderTimestamp.normalize({ low: '00001700000000', high: '000000000000' }, now: now)).to eq(1_700_000_000)
      end
    end

    it 'R6 P2-1a: preserves unsaved conversation.priority on first reply and omits it from CONVERSATION_UPDATED' do
      agent = create(:user, account: account, role: :agent)
      reply_time = Time.current.change(usec: 0)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox, priority: nil)
      Conversation.where(id: conv.id).update_all(first_reply_created_at: nil, waiting_since: reply_time - 20.seconds) # rubocop:disable Rails/SkipsModelValidations

      first_conv = Conversation.find(conv.id)
      first_conv.priority = :urgent
      dispatched = []
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_wrap_original do |orig, event_name, *args|
        payload = args.last.is_a?(Hash) ? args.last : {}
        dispatched << payload[:changed_attributes] if event_name == Events::Types::CONVERSATION_UPDATED
        orig.call(event_name, *args)
      end

      create(:message, account: account, inbox: inbox, conversation: first_conv, created_at: reply_time,
                       message_type: :outgoing, sender: agent, content: 'First reply', skip_send_reply: true)

      expect(dispatched.flat_map(&:keys)).to include('first_reply_created_at', 'waiting_since')
      expect(dispatched.flat_map(&:keys)).not_to include('priority')
      expect(first_conv.previous_changes.keys).not_to include('priority')
      expect(first_conv.will_save_change_to_priority?).to be(true)
      expect(Conversation.uncached { Conversation.find(conv.id).priority }).to be_nil

      first_conv.save!
      expect(Conversation.uncached { Conversation.find(conv.id) }).to have_attributes(
        priority: 'urgent', first_reply_created_at: reply_time, waiting_since: nil
      )
    end

    it 'R6 P2-1b: preserves unsaved conversation.priority on subsequent replies and omits it from CONVERSATION_UPDATED' do
      agent = create(:user, account: account, role: :agent)
      reply_time = Time.current.change(usec: 0)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox, priority: nil)
      Conversation.where(id: conv.id).update_all(first_reply_created_at: reply_time - 30.seconds, waiting_since: reply_time - 5.seconds) # rubocop:disable Rails/SkipsModelValidations

      next_conv = Conversation.find(conv.id)
      next_conv.priority = :urgent
      dispatched = []
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_wrap_original do |orig, event_name, *args|
        payload = args.last.is_a?(Hash) ? args.last : {}
        dispatched << payload[:changed_attributes] if event_name == Events::Types::CONVERSATION_UPDATED
        orig.call(event_name, *args)
      end

      create(:message, account: account, inbox: inbox, conversation: next_conv, created_at: reply_time + 5.seconds,
                       message_type: :outgoing, sender: agent, content: 'Subsequent reply', skip_send_reply: true)

      expect(dispatched.flat_map(&:keys)).to include('waiting_since')
      expect(dispatched.flat_map(&:keys)).not_to include('priority')
      expect(next_conv.previous_changes.keys).not_to include('priority')
      expect(next_conv.will_save_change_to_priority?).to be(true)
      expect(Conversation.uncached { Conversation.find(conv.id).priority }).to be_nil

      next_conv.save!
      expect(Conversation.uncached { Conversation.find(conv.id) }).to have_attributes(
        priority: 'urgent', first_reply_created_at: reply_time - 30.seconds, waiting_since: nil
      )
    end

    it 'R6 P2-3: enforces 100% Ruby and PG16 parity on DD/MM/YYYY, ISO-8601, epoch/Long, and malformed timestamps' do
      operator = create(:user, account: account, role: :agent)
      now = Time.utc(2026, 11, 25, 12, 0, 0)
      ingested = '2026-11-25T12:00:00Z'
      fresh_sec = (now - 2.minutes).to_i
      stale_sec = (now - 2.hours).to_i
      ts_cases = [
        '24/11/2026 12:00:00', '05/11/2026 12:00:00', '11/24/2026 12:00:00', '24-11-2026 12:00:00',
        '2026-11-24T12:00:00Z', '2026-11-25T11:55:00Z', '2026-11-25 11:45:00.0000005Z', '2026-11-25 11:55:00 UTC',
        '2026-11-25T12:55:00+01:00', '2026-11-25 11:55:00 +0000', '2026-11-25T11:55:00', '  2026-11-24T12:00:00Z  ',
        fresh_sec, stale_sec * 1000, "0000#{fresh_sec}", { low: stale_sec, high: 0 }, { low: fresh_sec, high: 0 },
        '2026-02-29T12:00:00Z', '0000-01-01T00:00:00Z', '2026-11-25T24:00:00Z', '2026-11-25T23:59:60Z',
        '2026-11-25T12:00:00+16:00', 'hello 12:00', '2026-11-25 trailing', 'yesterday', 'Infinity', ''
      ]

      Time.use_zone('UTC') do
        travel_to(now) do
          e2e_conv = create(:conversation, account: account, inbox: inbox, contact: contact,
                                           contact_inbox: contact_inbox, created_at: now - 5.minutes)
          dmy_echo = create(:message, account: account, inbox: inbox, conversation: e2e_conv, message_type: :outgoing,
                                      sender: nil, content: 'DMY echo', created_at: now - 1.minute, skip_send_reply: true,
                                      content_attributes: { external_echo: true, external_created_at: '24/11/2026 12:00:00',
                                                            whatsapp_ingested_at: ingested })
          probe_after_dmy = e2e_conv.messages.build(account: account, inbox: inbox, message_type: :outgoing,
                                                    sender: operator, created_at: now)
          expect(dmy_echo.send(:first_reply_eligible_message?)).to eq(probe_after_dmy.send(:prior_eligible_first_reply_exists?))
          expect(e2e_conv.reload.first_reply_created_at).to eq(dmy_echo.created_at)

          mismatches = ['ISO, MDY', 'ISO, DMY'].flat_map do |datestyle|
            described_class.connection.execute("SET LOCAL DateStyle = '#{datestyle}'")
            ts_cases.filter_map do |ext_ts|
              attrs = { external_echo: true, external_created_at: ext_ts, whatsapp_ingested_at: ingested }
              conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
              prior = create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing,
                                       sender: nil, content: 'Parity probe', content_attributes: attrs,
                                       created_at: now - 1.minute, skip_runtime_events: true, skip_send_reply: true)
              probe = conv.messages.build(account: account, inbox: inbox, message_type: :outgoing, sender: operator, created_at: now)
              ruby_val = prior.send(:first_reply_eligible_message?)
              sql_val = probe.send(:prior_eligible_first_reply_exists?)
              [datestyle, ext_ts, ruby_val, sql_val] if ruby_val != sql_val
            end
          end

          expect(mismatches).to be_empty
        end
      end
    end

    it 'R6 P2-3b: matches PG16 AT TIME ZONE on ambiguous DST fall-back local timestamps' do
      operator = create(:user, account: account, role: :agent)
      Time.use_zone('America/New_York') do
        travel_to(Time.utc(2026, 11, 1, 6, 40, 0)) do
          fold_conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
          fold_echo = create(:message, account: account, inbox: inbox, conversation: fold_conv, message_type: :outgoing,
                                       sender: nil, content: 'DST fold', created_at: 1.minute.ago, skip_runtime_events: true,
                                       skip_send_reply: true,
                                       content_attributes: { external_echo: true, external_created_at: '2026-11-01 01:30:00',
                                                             whatsapp_ingested_at: '2026-11-01T06:40:00Z' })
          fold_probe = fold_conv.messages.build(account: account, inbox: inbox, message_type: :outgoing, sender: operator)
          expect(fold_echo.send(:first_reply_eligible_message?)).to eq(fold_probe.send(:prior_eligible_first_reply_exists?))
        end
      end
    end

    it 'R7 P2-1 & P2-3: enforces microsecond truncation parity on 1..9 digit fractions and sub-usec fallback now' do
      operator = create(:user, account: account, role: :agent)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      base_now = Time.utc(2026, 11, 25, 12, 0, 0)
      cases = [
        [base_now, '2026-11-25T11:50:00.0001255Z', '2026-11-25T12:00:00.000126Z', false],
        [base_now, '2026-11-25T11:50:00.0001269Z', '2026-11-25T12:00:00.000126Z', true],
        [base_now, '2026-11-25T11:50:00.9999995Z', '2026-11-25T12:00:00.999999Z', true],
        [base_now + 1.second, '2026-11-25T11:50:00.9999999Z', '2026-11-25T12:00:01.000000Z', false],
        [base_now + Rational(1, 10_000_000), '2026-11-25T11:50:00Z', nil, true],
        [base_now + Rational(9_999_996, 10_000_000), '2026-11-25T11:50:00.999999Z', nil, true],
        *(1..9).map { |len| [base_now, "2026-11-25T11:50:00.#{'123456789'[0, len]}Z", '2026-11-25T12:00:00.123456Z', len >= 6] }
      ]

      results = Time.use_zone('UTC') do
        cases.filter_map do |now_val, ext_ts, ing_ts, expected|
          travel_to(now_val) do
            described_class.where(conversation_id: conv.id).delete_all
            attrs = { external_echo: true, external_created_at: ext_ts }.tap { |h| h[:whatsapp_ingested_at] = ing_ts if ing_ts }
            prior = create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing, sender: nil,
                                     content: 'R7 frac', content_attributes: attrs, created_at: now_val - 1.minute,
                                     skip_runtime_events: true, skip_send_reply: true)
            probe = conv.messages.build(account: account, inbox: inbox, message_type: :outgoing, sender: operator, created_at: now_val)
            rb = prior.send(:first_reply_eligible_message?)
            sq = probe.send(:prior_eligible_first_reply_exists?)
            [ext_ts, ing_ts, rb, sq, expected] unless rb == expected && sq == expected
          end
        end
      end

      expect(results).to be_empty
    end

    it 'R7 P2-2 & P2-5: matches PG16 on vertical tab vs literal v trimming and proleptic Gregorian calendar dates' do
      operator = create(:user, account: account, role: :agent)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      now = Time.utc(2026, 11, 25, 12, 0, 0)
      ingested = '2026-11-25T12:00:00Z'
      cases = [
        ["\v2026-11-24T12:00:00Z", false],
        ["2026-11-24T12:00:00Z\v", false],
        ['v2026-11-24T12:00:00Z', true],
        ['2026-11-24T12:00:00Zv', true],
        [" \t\r\n\f\v2026-11-25T11:55:00Z \t\r\n\f\v", true],
        ['1582-10-10T12:00:00Z', false],
        ['1500-02-29T12:00:00Z', true],
        ['1600-02-29T12:00:00Z', false],
        ['1900-02-29T12:00:00Z', true],
        ['0001-01-01T00:00:00Z', false]
      ]

      results = Time.use_zone('UTC') do
        travel_to(now) do
          cases.filter_map do |ext_ts, expected|
            described_class.where(conversation_id: conv.id).delete_all
            attrs = { external_echo: true, external_created_at: ext_ts, whatsapp_ingested_at: ingested }
            prior = create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing, sender: nil,
                                     content: 'R7 trim/cal', content_attributes: attrs, created_at: now - 1.minute,
                                     skip_runtime_events: true, skip_send_reply: true)
            probe = conv.messages.build(account: account, inbox: inbox, message_type: :outgoing, sender: operator, created_at: now)
            rb = prior.send(:first_reply_eligible_message?)
            sq = probe.send(:prior_eligible_first_reply_exists?)
            [ext_ts, rb, sq, expected] unless rb == expected && sq == expected
          end
        end
      end

      expect(results).to be_empty
    end

    it 'R7 P2-4: matches PG16 AT TIME ZONE across 30-min and 60-min DST spring-forward gaps, folds, and normal times' do
      operator = create(:user, account: account, role: :agent)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      cases = [
        ['Australia/Lord_Howe', '2026-10-04T02:15:00', '2026-10-03T16:05:00Z', false],
        ['Australia/Lord_Howe', '2026-10-04T02:15:00', '2026-10-03T15:50:00Z', true],
        ['Australia/Lord_Howe', '2026-04-05T01:45:00', '2026-04-04T15:20:00Z', true],
        ['America/New_York', '2026-03-08T02:30:00', '2026-03-08T07:45:00Z', false],
        ['America/New_York', '2026-03-08T02:30:00', '2026-03-08T07:35:00Z', true],
        ['Europe/Berlin', '2026-03-29T02:30:00', '2026-03-29T01:45:00Z', false],
        ['Europe/Berlin', '2026-10-25T02:30:00', '2026-10-25T01:35:00Z', true],
        ['Europe/Berlin', '2026-06-15T12:00:00', '2026-06-15T10:05:00Z', true]
      ]

      results = cases.filter_map do |zone_name, ext_ts, ing_ts, expected|
        now_val = Time.iso8601(ing_ts)
        Time.use_zone(zone_name) do
          travel_to(now_val) do
            described_class.where(conversation_id: conv.id).delete_all
            attrs = { external_echo: true, external_created_at: ext_ts, whatsapp_ingested_at: ing_ts }
            prior = create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing, sender: nil,
                                     content: 'R7 dst', content_attributes: attrs, created_at: now_val - 1.minute,
                                     skip_runtime_events: true, skip_send_reply: true)
            probe = conv.messages.build(account: account, inbox: inbox, message_type: :outgoing, sender: operator, created_at: now_val)
            rb = prior.send(:first_reply_eligible_message?)
            sq = probe.send(:prior_eligible_first_reply_exists?)
            [zone_name, ext_ts, ing_ts, rb, sq, expected] unless rb == expected && sq == expected
          end
        end
      end

      expect(results).to be_empty
    end

    it 'R8 P2-1: matches PG16 across Unicode whitespace and non-whitespace codepoints for all eligible_first_reply attributes' do
      operator = create(:user, account: account, role: :agent)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      ws_samples = ["\u00A0", "\u202F", "\u3000", "\u2007", "\u1680", "\u2028", "\u2029", "\u205F", "\u0085", " \t\n\r\v\f"]
      non_ws_samples = ["\u200B", "\uFEFF"]
      cases = ws_samples.map { |s| [{ external_echo: s }, {}, false] } +
              non_ws_samples.map { |s| [{ external_echo: s }, {}, true] } +
              ws_samples.map { |s| [{ external_echo: true, automation_rule_id: s }, {}, true] } +
              non_ws_samples.map { |s| [{ external_echo: true, automation_rule_id: s }, {}, false] } +
              [["\u00A0", true], ["\u202F", true], ["\u200B", false]].flat_map do |s, ok|
                [
                  [{ external_echo: true }, { campaign_id: s }, ok],
                  [{ external_echo: true, touch_id: s }, {}, ok],
                  [{ external_echo: true }, { touch_id: s }, ok]
                ]
              end + [[{ external_echo: true, imported_history: "\u00A0" }, {}, false]]

      mismatches = cases.filter_map do |c_attrs, a_attrs, expected|
        described_class.where(conversation_id: conv.id).delete_all
        prior = conv.messages.create!(account: account, inbox: inbox, message_type: :outgoing, sender: nil,
                                      content: 'R8 ws', content_attributes: c_attrs, additional_attributes: a_attrs,
                                      created_at: 2.minutes.ago, skip_runtime_events: true, skip_send_reply: true)
        probe = conv.messages.build(account: account, inbox: inbox, message_type: :outgoing, sender: operator, created_at: Time.current)
        rb = prior.send(:first_reply_eligible_message?)
        sq = probe.send(:prior_eligible_first_reply_exists?)
        [c_attrs, a_attrs, rb, sq, expected] unless rb == expected && sq == expected
      end
      expect(mismatches).to be_empty
    end

    it 'R8 P2-1 end-to-end: claims first_reply_created_at consistently for U+00A0 external_echo and U+202F automation_rule_id' do
      operator = create(:user, account: account, role: :agent)
      conv_a = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox, first_reply_created_at: nil)
      conv_a.messages.create!(account: account, inbox: inbox, message_type: :outgoing, sender: nil,
                              content: 'nbsp echo', content_attributes: { external_echo: "\u00A0" },
                              created_at: 2.minutes.ago, skip_send_reply: true)
      expect(conv_a.reload.first_reply_created_at).to be_nil
      op_reply = create(:message, account: account, inbox: inbox, conversation: conv_a, message_type: :outgoing, sender: operator,
                                  content: 'operator reply', created_at: 1.minute.ago, skip_send_reply: true)
      expect(conv_a.reload.first_reply_created_at).to be_within(1.second).of(op_reply.created_at)

      conv_b = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox, first_reply_created_at: nil)
      echo_t = 3.minutes.ago.change(usec: 0)
      conv_b.messages.create!(account: account, inbox: inbox, message_type: :outgoing, sender: nil,
                              content: 'nnbsp rule', content_attributes: { external_echo: true, automation_rule_id: "\u202F" },
                              created_at: echo_t, skip_runtime_events: true, skip_send_reply: true)
      Conversation.where(id: conv_b.id).update_all(first_reply_created_at: nil) # rubocop:disable Rails/SkipsModelValidations
      create(:message, account: account, inbox: inbox, conversation: conv_b.reload, message_type: :outgoing, sender: operator,
                       content: 'later operator reply', created_at: 1.minute.ago, skip_send_reply: true)
      expect(conv_b.reload.first_reply_created_at).to be_nil
    end

    it 'R8 P2-2a: matches PG16 AT TIME ZONE across post-2038 POSIX zones, pre-1970 LMT offsets, and 0001..9999 calendar bounds' do
      operator = create(:user, account: account, role: :agent)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      cases = [
        ['America/New_York', '2090-07-15T12:00:00', '2090-07-15T16:30:00Z', '2090-07-15T16:30:00Z', false],
        ['America/New_York', '2090-07-15T12:00:00', '2090-07-15T16:05:00Z', '2090-07-15T16:05:00Z', true],
        ['Europe/Amsterdam', '1900-01-15T12:00:00', '1900-01-15T11:55:00Z', '1900-01-15T11:55:00Z', false],
        ['Europe/Amsterdam', '1900-01-15T12:00:00', '1900-01-15T11:45:00Z', '1900-01-15T11:45:00Z', true],
        ['Europe/Amsterdam', '0001-01-01T00:00:00', '2026-11-25T12:00:00Z', '2026-11-25T12:00:00Z', false],
        ['Europe/Amsterdam', '0001-01-01T00:00:00', '0001-01-01T00:05:00', '2026-11-25T12:00:00Z', true],
        ['America/New_York', '9999-12-31T23:59:59', '9999-12-31T23:59:59', '2026-11-25T12:00:00Z', true],
        ['Australia/Lord_Howe', '2026-10-04T02:15:00', '2026-10-03T16:05:00Z', '2026-10-03T16:05:00Z', false]
      ]

      results = cases.filter_map do |zone_name, ext_ts, ing_ts, now_iso, expected|
        now_val = Time.iso8601(now_iso)
        Time.use_zone(zone_name) do
          travel_to(now_val) do
            described_class.where(conversation_id: conv.id).delete_all
            attrs = { external_echo: true, external_created_at: ext_ts, whatsapp_ingested_at: ing_ts }
            prior = conv.messages.create!(account: account, inbox: inbox, message_type: :outgoing, sender: nil,
                                          content: 'R8 tz', content_attributes: attrs, created_at: 1.minute.ago,
                                          skip_runtime_events: true, skip_send_reply: true)
            probe = conv.messages.build(account: account, inbox: inbox, message_type: :outgoing, sender: operator, created_at: Time.current)
            rb = prior.send(:first_reply_eligible_message?)
            sq = probe.send(:prior_eligible_first_reply_exists?)
            [zone_name, ext_ts, ing_ts, rb, sq, expected] unless rb == expected && sq == expected
          end
        end
      end
      expect(results).to be_empty
    end

    it 'R8 P2-2b: runs zero AT TIME ZONE queries for timezone-qualified or epoch timestamps and falls back when DB is unavailable' do
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      tz_queries = []
      sub = lambda do |_name, _start, _finish, _id, payload|
        tz_queries << payload[:sql] if payload[:sql].to_s.include?('AT TIME ZONE')
      end
      normal_samples = [
        1_764_071_900, '1764071900000', { 'low' => 1_764_071_900, 'high' => 0 },
        '2026-11-25T11:58:00Z', '2026-11-25T16:58:00+05:00', '2026-11-25 11:58:00 UTC'
      ]

      ActiveSupport::Notifications.subscribed(sub, 'sql.active_record') do
        normal_samples.each do |sample|
          msg = conv.messages.build(account: account, inbox: inbox, message_type: :outgoing,
                                    content_attributes: { external_echo: true, external_created_at: sample,
                                                          whatsapp_ingested_at: '2026-11-25T12:00:00Z' })
          msg.send(:first_reply_eligible_message?)
        end
      end
      expect(tz_queries).to be_empty

      fallback_msg = conv.messages.build(account: account, inbox: inbox, message_type: :outgoing)
      allow(described_class).to receive(:connection).and_raise(ActiveRecord::ConnectionNotEstablished)
      parsed = Time.use_zone('Australia/Lord_Howe') { fallback_msg.send(:parse_message_attribute_time, '2026-10-04T02:15:00') }
      expect(parsed.utc).to eq(Time.utc(2026, 10, 3, 15, 45, 0))
    end
  end

  context 'with real 2-connection PG16 commits for waiting_since concurrency' do
    self.use_transactional_tests = false

    it 'R5 P2-1a: preserves concurrent Session 2 waiting_since=T+10s when Session 1 starts from non-nil waiting_since=T-10s' do
      acc = create(:account)
      inb = create(:inbox, account: acc)
      con = create(:contact, account: acc)
      ci = create(:contact_inbox, contact: con, inbox: inb)
      agent = create(:user, account: acc, role: :agent)
      reply_time = Time.current.change(usec: 0)
      earlier_wait = reply_time - 10.seconds
      later_wait = reply_time + 10.seconds
      conv = create(:conversation, account: acc, inbox: inb, contact: con, contact_inbox: ci)
      Conversation.where(id: conv.id).update_all(first_reply_created_at: nil, waiting_since: earlier_wait) # rubocop:disable Rails/SkipsModelValidations

      session1_conv = Conversation.find(conv.id)
      cached_inbox = session1_conv.inbox
      allow(session1_conv).to receive(:reload).and_call_original
      reply = create(:message, account: acc, inbox: inb, conversation: session1_conv, created_at: reply_time,
                               message_type: :outgoing, sender: agent, content: 'Session 1 reply',
                               skip_runtime_events: true, skip_send_reply: true)
      session1_pid = Conversation.connection.select_value('SELECT pg_backend_pid()')
      session2_pid = nil

      allow(reply).to receive(:execute_atomic_first_reply_update).and_wrap_original do |orig, *args|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |conn|
            session2_pid = conn.select_value('SELECT pg_backend_pid()')
            Conversation.where(id: conv.id).update_all(waiting_since: later_wait) # rubocop:disable Rails/SkipsModelValidations
          end
        end.value
        orig.call(*args)
      end

      expect(Conversation.cache { reply.send(:claim_first_reply!) }).to be(true)
      expect(session2_pid).not_to eq(session1_pid)
      expect(session1_conv).not_to have_received(:reload)
      expect(session1_conv.inbox).to be(cached_inbox)
      expect(session1_conv.waiting_since).to eq(later_wait)
      expect(Conversation.uncached { Conversation.find(conv.id) }).to have_attributes(
        first_reply_created_at: reply_time, waiting_since: later_wait
      )
    ensure
      acc&.destroy!
    end
  end

  describe 'content_attributes JsonStoreCoder' do
    it 'reads raw PostgreSQL json objects (sanitizing 1e131072 to nil) and JSON-encoded strings without TypeError' do
      msg = create(:message, content: 'Raw json check')
      conn = ActiveRecord::Base.connection

      conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"weird": 1e131072}')}::json WHERE id = #{msg.id}")
      reloaded_huge = described_class.find(msg.id)
      expect(reloaded_huge.content_attributes).to include('weird' => nil)
      expect(reloaded_huge.in_reply_to).to be_nil
      expect(described_class.where(id: msg.id).pick(:content_attributes)).to include('weird' => nil)

      conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"weird": 42, "in_reply_to": 77}')}::json WHERE id = #{msg.id}")
      reloaded_int = described_class.find(msg.id)
      expect(reloaded_int.content_attributes['weird']).to eq(42)
      expect(reloaded_int.in_reply_to).to eq(77)

      conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"weird": 1e131072}'.to_json)}::json WHERE id = #{msg.id}")
      reloaded_str = described_class.find(msg.id)
      expect(reloaded_str.content_attributes).to include('weird' => nil)
    end

    it 'preserves whatsapp_delivery marketing metadata on webhook update when content_attributes holds 1e131072' do
      acc = create(:account)
      wa_channel = create(:channel_whatsapp, account: acc, provider: 'whatsapp_cloud',
                                             validate_provider_config: false, sync_templates: false, message_templates: [])
      other_inbox = create(:inbox, account: acc)
      contact = create(:contact, account: acc)
      wa_conv = create(:conversation, account: acc, inbox: wa_channel.inbox, contact: contact)
      other_conv = create(:conversation, account: acc, inbox: other_inbox, contact: contact)
      msg = create(:message, account: acc, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                             content: 'Promo', source_id: 'wamid.nonfinite.1',
                             additional_attributes: { 'template_params' => { 'name' => 'removed_promo', 'language' => 'ru' } })
      conn = ActiveRecord::Base.connection
      conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"metric": 1e131072}')}::json WHERE id = #{msg.id}")

      webhook_params = {
        entry: [{ changes: [{ 'value' => { statuses: [{
          id: 'wamid.nonfinite.1', status: 'delivered', timestamp: '1700000000',
          pricing: { billable: true, category: 'marketing', pricing_model: 'CBP' }
        }] } }] }]
      }.with_indifferent_access
      Whatsapp::IncomingMessageWhatsappCloudService.new(inbox: wa_channel.inbox, params: webhook_params).perform

      raw_sql = conn.select_value("SELECT content_attributes::text FROM messages WHERE id = #{msg.id}")
      reloaded = described_class.find(msg.id)
      expect(raw_sql).to be_present
      expect(reloaded.status).to eq('delivered')
      expect(reloaded.content_attributes).to include('metric' => nil)
      expect(reloaded.content_attributes.dig('whatsapp_delivery', 'pricing', 'category')).to eq('marketing')
      expect(Captain::Conversation::CrossInboxCampaignFilter.call(described_class.where(id: msg.id), conversation: other_conv)).to be_empty
    end

    it 'normalizes non-Hash PostgreSQL jsonb additional_attributes safely without raising' do
      msg = create(:message, content: 'Non-hash additional attrs')
      conn = ActiveRecord::Base.connection
      ['42', '"plain"', '"{\"metric\": 1e131072}"', '["a"]'].each do |raw_jsonb|
        conn.execute("UPDATE messages SET additional_attributes = #{conn.quote(raw_jsonb)}::jsonb WHERE id = #{msg.id}")
        reloaded = described_class.find(msg.id)
        expect(described_class.attributes_hash(reloaded.additional_attributes)).to be_a(Hash)
        expect(reloaded.public_additional_attributes).to be_a(Hash)
        expect(reloaded.external_additional_attributes).to be_a(Hash)
      end
    end

    it 'saves delivered marketing webhook without JSON::NestingError when content_attributes has 112 nesting levels' do
      acc = create(:account)
      wa_channel = create(:channel_whatsapp, account: acc, provider: 'whatsapp_cloud',
                                             validate_provider_config: false, sync_templates: false, message_templates: [])
      contact = create(:contact, account: acc)
      wa_conv = create(:conversation, account: acc, inbox: wa_channel.inbox, contact: contact)
      nested_tree = (1..112).reduce('leaf') { |inner, _| { 'lvl' => inner } }
      nested_json = JSON.generate({ 'deep' => nested_tree }, max_nesting: false)
      conn = ActiveRecord::Base.connection

      wamid = 'wamid.nested.112'
      msg = create(:message, account: acc, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                             content: 'Nested 112', source_id: wamid)
      conn.execute("UPDATE messages SET content_attributes = #{conn.quote(nested_json.to_json)}::json WHERE id = #{msg.id}")

      webhook_params = {
        entry: [{ changes: [{ 'value' => { statuses: [{
          id: wamid, status: 'delivered', timestamp: '1700000100',
          pricing: { billable: true, category: 'marketing', pricing_model: 'CBP' }
        }] } }] }]
      }.with_indifferent_access
      Whatsapp::IncomingMessageWhatsappCloudService.new(inbox: wa_channel.inbox, params: webhook_params).perform

      reloaded = described_class.find(msg.id)
      expect(reloaded.status).to eq('delivered')
      expect(reloaded.content_attributes.dig('whatsapp_delivery', 'pricing', 'category')).to eq('marketing')
      expect(reloaded.content_attributes['deep']).to eq(nested_tree)
      expect(described_class::JsonStoreCoder.load(described_class::JsonStoreCoder.dump({ 'deep' => nested_tree }))).to eq(
        'deep' => nested_tree
      )
    end
  end
end
