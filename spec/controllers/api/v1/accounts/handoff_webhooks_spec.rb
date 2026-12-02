require 'rails_helper'

RSpec.describe 'Handoff webhook API', type: :request do
  let(:account) { create(:account) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:headers) { { 'api_access_token' => admin.access_token.token } }
  let(:conversation) { create(:conversation, account: account, status: :pending) }
  let(:messages_path) { api_v1_account_conversation_messages_path(account_id: account.id, conversation_id: conversation.display_id) }

  def create_message(**)
    conversation.messages.create!(account: account, inbox: conversation.inbox, content: 'Synthetic message', skip_runtime_events: true, **)
  end

  def request_snapshot(generation, **params)
    get messages_path, params: { handoff_generation: generation, **params }, headers: headers
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end

  it 'accepts the new event in account webhook subscriptions' do
    subscriptions = %w[message_created conversation_bot_handoff]
    webhook = { name: 'Handoff test', url: 'https://example.com/handoff', subscriptions: subscriptions }

    post api_v1_account_webhooks_path(account_id: account.id), params: { webhook: webhook }, headers: headers, as: :json

    expect(response).to have_http_status(:success)
    expect(account.webhooks.sole.subscriptions).to eq(subscriptions)
  end

  it 'returns the same handoff contract and public inbound messages in cursor order' do
    stub_const('Conversations::BotHandoff::PAGE_SIZE', 1)
    anchor = create_message(message_type: :incoming, sender: conversation.contact, content: 'Anchor')
    conversation.bot_handoff!
    generation = conversation.status_transitions.maximum(:id)
    older = create_message(message_type: :incoming, sender: conversation.contact, content: 'Late import', created_at: 2.days.ago)
    first = create_message(message_type: :incoming, sender: conversation.contact, content: 'First')
    second = create_message(message_type: :incoming, sender: conversation.contact, content: 'Second')
    create_message(message_type: :incoming, sender: conversation.contact, private: true, content: 'Private')
    create_message(message_type: :incoming, sender: conversation.contact, content_attributes: { imported_history: true })

    snapshot = request_snapshot(generation)
    expected_payload = Conversations::BotHandoff.new(conversation.reload).webhook_payload(generation).deep_stringify_keys
    expect(snapshot).to include('active' => true, 'handoff' => expected_payload, 'has_more' => true)
    expect(snapshot.dig('handoff', 'anchor_inbound_message_id')).to eq(anchor.id)
    expect(snapshot['messages'].pluck('id')).to eq([first.id])
    expect(request_snapshot(generation, after: first.id)['messages'].pluck('id')).to eq([second.id])
    expect(request_snapshot(generation, handoff_message_id: older.id)['messages']).to be_empty
    expect(request_snapshot(generation, handoff_message_id: second.id)['messages'].pluck('id')).to eq([second.id])
  end

  it 'ignores notes, automated messages, backdated replies and unverified echoes until a staff reply' do
    create_message(message_type: :incoming, sender: conversation.contact)
    conversation.bot_handoff!
    generation = conversation.status_transitions.maximum(:id)
    create_message(message_type: :outgoing, sender: admin, private: true)
    create_message(message_type: :outgoing, sender: admin, content_attributes: { touch_id: 1 })
    create_message(message_type: :outgoing, sender: admin, created_at: 2.days.ago)
    create_message(message_type: :outgoing, sender: nil, status: :delivered, content_attributes: { external_echo: true })

    expect(request_snapshot(generation)).to include('active' => true)

    create_message(message_type: :outgoing, sender: admin, status: :delivered)

    expect(request_snapshot(generation)).to eq('active' => false)
  end

  it 'rechecks delivery before ending the handoff and resumes it after a late failure' do
    api_channel = create(:channel_api, account: account)
    conversation.update!(inbox: api_channel.inbox)
    create_message(message_type: :incoming, sender: conversation.contact)
    conversation.bot_handoff!
    generation = conversation.status_transitions.maximum(:id)
    reply = create_message(message_type: :outgoing, sender: admin, status: :sent)
    follow_up = create_message(message_type: :incoming, sender: conversation.contact)

    expect(request_snapshot(generation)['messages'].pluck('id')).to eq([follow_up.id])
    Messages::StatusUpdateService.new(reply, 'failed', 'Synthetic rejection').perform
    expect(request_snapshot(generation)).to include('active' => true)

    reply.update!(source_id: 'synthetic-acceptance', status: :sent)
    expect(request_snapshot(generation)).to eq('active' => false)

    Messages::StatusUpdateService.new(reply, 'failed', 'Synthetic late rejection').perform
    expect(request_snapshot(generation)['messages'].pluck('id')).to eq([follow_up.id])

    Messages::StatusUpdateService.new(reply, 'delivered').perform
    expect(request_snapshot(generation)).to eq('active' => false)
  end

  it 'closes the handoff when OneLink stores a confirmed channel echo with a provider ID' do
    create_message(message_type: :incoming, sender: conversation.contact)
    conversation.bot_handoff!
    generation = conversation.status_transitions.maximum(:id)
    create_message(message_type: :outgoing, sender: nil, status: :delivered, source_id: 'synthetic-provider-id',
                   content_attributes: { external_echo: true })

    expect(request_snapshot(generation)).to eq('active' => false)
  end

  it 'requires authorization for the same conversation endpoint' do
    create_message(message_type: :incoming, sender: conversation.contact)
    conversation.bot_handoff!

    get messages_path, params: { handoff_generation: conversation.status_transitions.maximum(:id) }

    expect(response).to have_http_status(:unauthorized)
  end
end
