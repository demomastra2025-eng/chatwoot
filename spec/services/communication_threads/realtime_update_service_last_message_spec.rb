require 'rails_helper'

RSpec.describe CommunicationThreads::RealtimeUpdateService do
  describe '#perform last_non_activity_message synchronization' do
    def thread_events_for(thread, conversation, source_event: 'conversation.updated', message_id: nil)
      broadcasts = []
      allow(ActionCableBroadcastJob).to receive(:perform_later) do |members, event, payload|
        broadcasts << [members, event, payload]
      end
      described_class.new(
        communication_thread_id: thread.id,
        source_conversation_id: conversation.id,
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

      thread.update!(session_started_at: 1.minute.ago)
      post_reset_events = thread_events_for(thread, visible_conv)
      expect(post_reset_events.last.last[:last_non_activity_message]).to be_nil
    end
  end
end
