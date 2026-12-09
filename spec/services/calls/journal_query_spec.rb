require 'rails_helper'

describe Calls::JournalQuery do
  let(:account) { create(:account) }
  let(:admin) { create(:user, :administrator, account: account) }
  let(:agent) { create(:user, role: :agent, account: account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:restricted_inbox) { create(:inbox, account: account) }
  let(:contact_a) { create(:contact, account: account, name: 'Amina Nur', phone_number: '+77071112233') }
  let(:contact_b) { create(:contact, account: account, name: 'Timur Bek', phone_number: '+77019998877') }

  let(:conv_a) { create(:conversation, account: account, inbox: inbox, contact: contact_a) }
  let(:conv_b) { create(:conversation, account: account, inbox: inbox, contact: contact_b) }
  let(:restricted_conv) { create(:conversation, account: account, inbox: restricted_inbox, contact: contact_b) }

  before do
    create(:inbox_member, inbox: inbox, user: agent)
    restricted_inbox.inbox_members.where(user: agent).delete_all
    account.enable_features!(:communication_threads)
  end

  def create_voice_message(conversation:, created_at:, **call_attrs)
    direction = call_attrs.fetch(:direction)
    resolved_type = call_attrs[:message_type] || (direction == 'inbound' ? :incoming : :outgoing)
    data = {
      call_direction: direction,
      status: call_attrs.fetch(:status),
      duration: call_attrs.fetch(:duration, 0),
      from_number: conversation.contact.phone_number,
      to_number: '+77717787878',
      provider: 'beeline'
    }
    create(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                     message_type: resolved_type, content_type: :voice_call, content: 'Voice Call',
                     created_at: created_at, content_attributes: { data: data })
  end

  it 'returns individual calls sorted strictly by call timestamp independent of newer text messages' do
    thread_a = conv_a.reload.communication_thread || create(:communication_thread, account: account, contact: contact_a).tap do |thread|
      create(:communication_thread_conversation, account: account, communication_thread: thread, conversation: conv_a)
    end

    oldest_call = create_voice_message(conversation: conv_a, created_at: 3.hours.ago, direction: 'outbound', status: 'completed', duration: 45)
    middle_call = create_voice_message(conversation: conv_b, created_at: 2.hours.ago, direction: 'inbound', status: 'no_answer', duration: 0)
    newest_call = create_voice_message(conversation: conv_a, created_at: 1.hour.ago, direction: 'outbound', status: 'cancelled', duration: 12)

    # Newer text message in conv_b must NOT reorder middle_call above newest_call
    create(:message, account: account, inbox: inbox, conversation: conv_b, content: 'Later text message', created_at: 5.minutes.ago)

    result = described_class.new(user: admin, account: account).perform

    expect(result[:calls].map { |entry| entry[:message_id] }).to eq([newest_call.id, middle_call.id, oldest_call.id])
    expect(result[:meta][:count]).to eq(3)
    expect(result[:meta][:missed_count]).to eq(1)
    expect(result[:calls].first[:communication_thread_id]).to eq(thread_a.display_id)
    expect(result[:calls].first[:duration_seconds]).to eq(12)
  end

  it 'filters missed calls, supports search by contact name/phone, and enforces inbox permissions' do
    answered_call = create_voice_message(conversation: conv_a, created_at: 2.hours.ago, direction: 'outbound', status: 'completed', duration: 60)
    missed_call = create_voice_message(conversation: conv_b, created_at: 1.hour.ago, direction: 'inbound', status: 'missed', duration: 0)
    create_voice_message(conversation: restricted_conv, created_at: 30.minutes.ago, direction: 'inbound', status: 'missed', duration: 0)

    agent_all = described_class.new(user: agent, account: account).perform
    expect(agent_all[:calls].map { |entry| entry[:message_id] }).to eq([missed_call.id, answered_call.id])

    agent_missed = described_class.new(user: agent, account: account, params: { missed_only: 'true' }).perform
    expect(agent_missed[:calls].map { |entry| entry[:message_id] }).to eq([missed_call.id])
    expect(agent_missed[:calls].first[:missed]).to be(true)

    search_phone = described_class.new(user: agent, account: account, params: { q: '707 111 2233' }).perform
    expect(search_phone[:calls].map { |entry| entry[:message_id] }).to eq([answered_call.id])

    search_name = described_class.new(user: agent, account: account, params: { q: 'Timur' }).perform
    expect(search_name[:calls].map { |entry| entry[:message_id] }).to eq([missed_call.id])
  end

  it 'paginates and supports ascending sort order' do
    call_one = create_voice_message(conversation: conv_a, created_at: 3.hours.ago, direction: 'outbound', status: 'completed', duration: 10)
    call_two = create_voice_message(conversation: conv_a, created_at: 2.hours.ago, direction: 'outbound', status: 'completed', duration: 20)
    call_three = create_voice_message(conversation: conv_a, created_at: 1.hour.ago, direction: 'outbound', status: 'completed', duration: 30)

    page_one = described_class.new(user: admin, account: account, params: { page: 1, per_page: 2, sort_by: 'last_activity_at_asc' }).perform
    expect(page_one[:calls].map { |entry| entry[:message_id] }).to eq([call_one.id, call_two.id])
    expect(page_one[:meta][:has_more]).to be(true)

    page_two = described_class.new(user: admin, account: account, params: { page: 2, per_page: 2, sort_by: 'last_activity_at_asc' }).perform
    expect(page_two[:calls].map { |entry| entry[:message_id] }).to eq([call_three.id])
    expect(page_two[:meta][:has_more]).to be(false)
  end
end
