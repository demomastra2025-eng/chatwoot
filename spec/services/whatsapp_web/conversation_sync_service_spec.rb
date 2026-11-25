require 'rails_helper'

RSpec.describe WhatsappWeb::ConversationSyncService do
  let(:channel) { create(:channel_whatsapp_web) }
  let(:contact) { create(:contact, account: channel.account) }
  let(:contact_inbox) do
    create(
      :contact_inbox,
      contact: contact,
      inbox: channel.inbox,
      source_id: '15551234567'
    )
  end

  it 'creates non-historical synced conversations as open and read even when activity_at is older than 10 minutes' do
    activity_at = 2.hours.ago.change(usec: 0)

    conversation = described_class.new(
      channel: channel,
      contact_inbox: contact_inbox,
      activity_at: activity_at
    ).perform.reload

    expect(conversation).to be_open
    expect(conversation.agent_last_seen_at).to be_within(1.second).of(activity_at)
    expect(conversation.assignee_last_seen_at).to be_within(1.second).of(activity_at)
    expect(conversation.last_activity_at).to be_within(1.second).of(activity_at)
  end

  it 'keeps historical outgoing/imported conversations resolved with nil waiting_since even when Captain is active' do
    create(:captain_assistant, account: channel.account)
    create(:captain_inbox, inbox: channel.inbox)
    channel.inbox.reload
    expect(channel.inbox.captain_active?).to be(true)
    expect(channel.inbox.active_bot?).to be(true)

    outgoing_conv = described_class.new(
      channel: channel,
      contact_inbox: contact_inbox,
      activity_at: 1.hour.ago,
      historical_outgoing: true
    ).perform.reload

    expect(outgoing_conv).to be_resolved
    expect(outgoing_conv.waiting_since).to be_nil

    other_contact = create(:contact, account: channel.account)
    other_ci = create(:contact_inbox, contact: other_contact, inbox: channel.inbox, source_id: '15557654321')
    live_conv = create(
      :conversation,
      account: channel.account,
      inbox: channel.inbox,
      contact: other_contact,
      contact_inbox: other_ci
    ).reload
    expect(live_conv).to be_pending
    expect(live_conv.waiting_since).to be_present
  end

  it 'does not rewind last_activity_at when a concurrent live update wrote a newer timestamp' do
    initial_time = 2.hours.ago.change(usec: 0)
    concurrent_live_time = 5.minutes.ago.change(usec: 0)
    imported_time = 1.hour.ago.change(usec: 0)

    conversation = create(
      :conversation,
      account: channel.account,
      inbox: channel.inbox,
      contact: contact,
      contact_inbox: contact_inbox,
      last_activity_at: initial_time
    )

    allow(contact_inbox.conversations).to receive(:order).and_return([conversation])
    allow(channel.inbox.conversations).to receive(:where).with(contact_id: contact.id).and_return(
      instance_double(ActiveRecord::Relation, order: [conversation])
    )
    Conversation.where(id: conversation.id).update_all(last_activity_at: concurrent_live_time) # rubocop:disable Rails/SkipsModelValidations

    synced = described_class.new(
      channel: channel,
      contact_inbox: contact_inbox,
      activity_at: imported_time,
      historical_import: true
    ).perform

    expect(conversation.reload.last_activity_at).to be_within(1.second).of(concurrent_live_time)
    expect(synced.last_activity_at).to be_within(1.second).of(concurrent_live_time)
  end
end
