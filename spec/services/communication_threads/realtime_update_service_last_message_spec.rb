require 'rails_helper'

RSpec.describe CommunicationThreads::RealtimeUpdateService do
  describe '#perform last_non_activity_message synchronization' do
    def thread_events_for(thread, conversation = nil, source_event: 'conversation.updated', message_id: nil)
      broadcasts = []
      allow(ActionCableBroadcastJob).to receive(:perform_later) do |members, event, payload|
        broadcasts << [members, event, payload]
      end
      described_class.new(
        communication_thread_id: thread.id,
        source_conversation_id: conversation&.id,
        source_event: source_event,
        message_id: message_id
      ).perform
      broadcasts.select { |_members, event, _payload| event == 'communication_thread.updated' }
    end

    def last_thread_payload(thread, conversation, message)
      thread_events_for(thread, conversation, source_event: 'message.created', message_id: message.id).last.last
    end

    it 'updates last_non_activity_message on incoming, outgoing, and template messages while ignoring private notes and activity',
       :aggregate_failures do
      account = create(:account).tap { |record| record.enable_features!('communication_threads') }
      agent = create(:user, account: account, role: :agent)
      inbox = create(:inbox, account: account, greeting_enabled: false)
      conversation = create(:conversation, account: account, inbox: inbox)
      create(:inbox_member, inbox: inbox, user: agent)
      base_time = Time.zone.parse('2026-11-21 09:56:00 UTC')

      incoming = create(:message, account: account, conversation: conversation, message_type: :incoming, created_at: base_time)
      thread = conversation.reload.communication_thread
      expect(last_thread_payload(thread, conversation, incoming).dig(:last_non_activity_message, :id)).to eq(incoming.id)

      outgoing = create(:message, account: account, conversation: conversation, message_type: :outgoing, created_at: base_time + 10.minutes)
      expect(last_thread_payload(thread, conversation, outgoing).dig(:last_non_activity_message, :id)).to eq(outgoing.id)

      template_msg = create(:message, account: account, conversation: conversation, message_type: :template, created_at: base_time + 20.minutes)
      expect(last_thread_payload(thread, conversation, template_msg).dig(:last_non_activity_message, :id)).to eq(template_msg.id)

      note = create(:message, account: account, conversation: conversation, message_type: :outgoing, private: true,
                              created_at: base_time + 30.minutes)
      activity = create(:message, account: account, conversation: conversation, message_type: :activity, created_at: base_time + 40.minutes)

      expect(last_thread_payload(thread, conversation, note).dig(:last_non_activity_message, :id)).to eq(template_msg.id)
      expect(last_thread_payload(thread, conversation, activity).dig(:last_non_activity_message, :id)).to eq(template_msg.id)
    end

    it 'scopes last_non_activity_message to each recipient group accessible inboxes and respects session_started_at', :aggregate_failures do
      account = create(:account).tap { |record| record.enable_features!('communication_threads') }
      contact = create(:contact, :with_email, account: account)
      agent = create(:user, account: account, role: :agent)
      admin = create(:user, account: account, role: :administrator)
      visible_inbox, hidden_inbox = create_list(:inbox, 2, account: account, greeting_enabled: false)
      create(:inbox_member, inbox: visible_inbox, user: agent)
      InboxMember.where(user: agent, inbox: hidden_inbox).delete_all

      visible_conv = create(:conversation, account: account, contact: contact, inbox: visible_inbox,
                                           contact_inbox: create(:contact_inbox, contact: contact, inbox: visible_inbox))
      hidden_conv = create(:conversation, account: account, contact: contact, inbox: hidden_inbox,
                                          contact_inbox: create(:contact_inbox, contact: contact, inbox: hidden_inbox))
      create(:message, account: account, conversation: visible_conv, message_type: :incoming, created_at: 3.days.ago)
      visible_msg = create(:message, account: account, conversation: visible_conv, message_type: :incoming, created_at: 2.hours.ago)
      hidden_msg = create(:message, account: account, conversation: hidden_conv, message_type: :incoming, created_at: 5.minutes.ago)
      thread = visible_conv.reload.communication_thread
      thread.update!(session_started_at: 1.day.ago)

      events = thread_events_for(thread, visible_conv)
      agent_payload = events.find { |members, _event, _payload| members.include?(agent.pubsub_token) }.last
      admin_payload = events.find { |members, _event, _payload| members.include?(admin.pubsub_token) }.last

      expect(agent_payload.dig(:last_non_activity_message, :id)).to eq(visible_msg.id)
      expect(admin_payload.dig(:last_non_activity_message, :id)).to eq(hidden_msg.id)
      expect(agent_payload[:session_started_at]).to eq(thread.session_started_at.to_i)

      reset_at = 1.minute.ago.change(usec: 0)
      thread.update!(session_started_at: reset_at)
      post_reset_events = thread_events_for(thread, visible_conv)
      expect(post_reset_events.last.last[:last_non_activity_message]).to be_nil
      expect(post_reset_events.last.last[:session_started_at]).to eq(reset_at.to_i)
    end

    it 'serializes nil session_started_at before reset, reflects soft-deleted messages, and avoids N+1 account queries',
       :aggregate_failures do
      account = create(:account).tap { |record| record.enable_features!('communication_threads') }
      contact = create(:contact, :with_email, account: account)
      agent = create(:user, account: account, role: :agent)
      conversations = create_list(:inbox, 3, account: account, greeting_enabled: false).map do |inbox|
        create(:inbox_member, inbox: inbox, user: agent)
        create(:conversation, account: account, contact: contact, inbox: inbox,
                              contact_inbox: create(:contact_inbox, contact: contact, inbox: inbox))
      end

      latest_msg = nil
      conversations.each_with_index do |conv, idx|
        latest_msg = create(:message, account: account, conversation: conv, message_type: :outgoing,
                                      content: "Message #{idx}", created_at: (10 - idx).minutes.ago)
      end
      thread = conversations.first.reload.communication_thread

      account_queries = []
      callback = lambda do |_name, _start, _finish, _id, payload|
        next if payload[:cached] || payload[:name] == 'SCHEMA'

        account_queries << payload[:sql] if payload[:sql].include?('FROM "accounts"')
      end

      events = ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
        thread_events_for(thread, conversations.last, source_event: 'message.updated', message_id: latest_msg.id)
      end

      payload = events.last.last
      expect(payload[:session_started_at]).to be_nil
      expect(payload.dig(:last_non_activity_message, :id)).to eq(latest_msg.id)
      expect(account_queries.size).to eq(1)

      latest_msg.update!(content: 'This message was deleted', content_attributes: { deleted: true })
      deleted_payload = thread_events_for(thread, conversations.last, source_event: 'message.updated').last.last
      expect(deleted_payload.dig(:last_non_activity_message, :content)).to eq('This message was deleted')
      expect(deleted_payload.dig(:last_non_activity_message, :content_attributes, 'deleted')).to be(true)
    end

    it 'advances broadcast updated_at when an outgoing message transitions to read without touching communication_threads',
       :aggregate_failures do
      account = create(:account).tap { |record| record.enable_features!('communication_threads') }
      agent = create(:user, account: account, role: :agent)
      inbox = create(:inbox, account: account, greeting_enabled: false)
      create(:inbox_member, inbox: inbox, user: agent)
      created_time = Time.zone.parse('2026-11-25 18:09:04 UTC')
      read_time = Time.zone.parse('2026-11-25 18:49:56 UTC')

      conversation = travel_to(created_time) do
        create(:conversation, account: account, inbox: inbox)
      end
      outgoing = travel_to(created_time) do
        create(
          :message,
          account: account,
          conversation: conversation,
          message_type: :outgoing,
          status: :sent,
          source_id: 'wamid.read-test'
        )
      end
      thread = conversation.reload.communication_thread
      thread_updated_before = thread.updated_at

      travel_to(read_time) do
        outgoing.update!(status: :read)
      end

      expect(thread.reload.updated_at).to eq(thread_updated_before)

      read_payload = thread_events_for(
        thread,
        conversation,
        source_event: 'message.updated',
        message_id: outgoing.id
      ).last.last

      expect(read_payload[:updated_at]).to eq(outgoing.reload.updated_at.to_f)
      expect(read_payload[:updated_at]).to be > thread.updated_at.to_f
      expect(read_payload.dig(:last_non_activity_message, :status)).to eq('read')
      expect(read_payload.dig(:message, :status)).to eq('read')

      follow_up_payload = thread_events_for(
        thread,
        conversation,
        source_event: 'conversation.read'
      ).last.last

      expect(follow_up_payload[:updated_at]).to be >= outgoing.updated_at.to_f
    end

    def render_thread_http_json(account, thread, latest_msg)
      reloaded = thread.reload
      links = reloaded.communication_thread_conversations.includes(:conversation).to_a
      builder = Scheduling::AppointmentDialogStatusContextBuilder.new(account: account)
      statuses = builder.for_communication_threads([reloaded])
      JSON.parse(
        ApplicationController.render(
          partial: 'api/v1/accounts/communication_threads/partials/communication_thread',
          formats: [:json],
          locals: {
            communication_thread: reloaded,
            links: links,
            channels: [],
            last_public_message: latest_msg.reload,
            last_non_activity_message: latest_msg,
            scheduling_appointment_statuses_by_communication_thread_id: statuses,
            scheduling_appointment_updated_at_by_communication_thread_id: builder.max_updated_at_by_record_id
          }
        )
      )
    end

    it 'keeps thread updated_at monotonic across older-message read receipts, booking confirmation events, and HTTP serialization',
       :aggregate_failures do
      account = create(:account).tap { |record| record.enable_features!('communication_threads', 'scheduling') }
      inbox = create(:inbox, account: account, greeting_enabled: false)
      create(:inbox_member, inbox: inbox, user: create(:user, account: account, role: :agent))
      times = [1, 2, 5, 6].map { |m| Time.zone.parse("2026-11-25 18:0#{m}:00 UTC") }

      conversation = travel_to(times[0]) { create(:conversation, account: account, inbox: inbox) }
      older_msg = travel_to(times[0]) do
        create(:message, account: account, conversation: conversation, message_type: :outgoing, status: :sent, source_id: 'wamid.older')
      end
      appointment = travel_to(times[0]) do
        create(:scheduling_appointment, account: account, contact: conversation.contact, conversation: conversation, status: 'scheduled')
      end
      latest_msg = travel_to(times[1]) { create(:message, account: account, conversation: conversation, message_type: :incoming) }

      thread = conversation.reload.communication_thread
      travel_to(times[2]) { older_msg.update!(status: :read) }
      older_receipt_payload = thread_events_for(
        thread.reload, conversation, source_event: 'message.updated', message_id: older_msg.id
      ).last.last

      expect(older_receipt_payload.dig(:message, :status)).to eq('read')
      expect(older_receipt_payload.dig(:last_non_activity_message, :id)).to eq(latest_msg.id)
      expect(older_receipt_payload[:updated_at]).to be < older_msg.reload.updated_at.to_f

      read_payload = thread_events_for(thread.reload, conversation, source_event: 'conversation.read').last.last
      expect(read_payload[:updated_at]).to be >= older_receipt_payload[:updated_at]

      travel_to(times[3]) { appointment.update!(status: 'confirmed') }
      booking_payload = thread_events_for(thread.reload, nil, source_event: Events::Types::APPOINTMENT_UPDATED).last.last

      expect(booking_payload[:scheduling_appointment_statuses]).to eq([{ status: 'confirmed', count: 1 }])
      expect(booking_payload[:updated_at]).to eq(times[3].to_f)
      expect(booking_payload[:updated_at]).to be > older_receipt_payload[:updated_at]

      rendered_json = render_thread_http_json(account, thread, latest_msg)
      expect(rendered_json['updated_at']).to eq(booking_payload[:updated_at])
      expect(rendered_json['scheduling_appointment_statuses']).to eq([{ 'status' => 'confirmed', 'count' => 1 }])
    end
  end
end
