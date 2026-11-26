require 'rails_helper'

RSpec.describe 'Captain rollout API', type: :request do
  let(:account) { create(:account) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:assistant) { create(:captain_assistant, :legacy, account: account) }
  let(:url) { "/api/v1/accounts/#{account.id}/captain/rollout" }
  let(:headers) { agent.create_new_auth_token }

  it 'forbids an agent without inbox membership from pausing AI globally' do
    post "#{url}/pause", params: { assistant_id: assistant.id }, headers: headers
    expect(response).to have_http_status(:unauthorized)
  end

  it 'lets an inbox-member agent or administrator pause AI globally, with an audit record' do
    create(:inbox_member, inbox: create(:inbox, account: account), user: agent)
    post "#{url}/pause", params: { assistant_id: assistant.id }, headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['pause']).to include('user_id' => agent.id, 'reason' => 'manager_pause')
  end

  it 'forbids an ordinary agent to advance' do
    post "#{url}/advance", params: { assistant_id: assistant.id }, headers: headers
    expect(response).to have_http_status(:unauthorized)
  end

  it 'cannot pause a different account agent' do
    other = create(:captain_assistant, :legacy)
    post "#{url}/pause", params: { assistant_id: other.id }, headers: headers
    expect(response).to have_http_status(:not_found)
  end

  it 'requires authentication' do
    post "#{url}/pause", params: { assistant_id: assistant.id }
    expect(response).to have_http_status(:unauthorized)
  end

  it 'keeps message feedback restricted to inbox staff and never accepts a customer message as AI feedback' do
    conversation = create(:conversation, account: account)
    create(:inbox_member, inbox: conversation.inbox, user: agent)
    message = create(:message, conversation: conversation, account: account, inbox: conversation.inbox,
                               sender: conversation.contact, message_type: :incoming)
    post "#{url}/feedback", params: { assistant_id: assistant.id, conversation_id: conversation.display_id,
                                      message_id: message.id, kind: 'critical' }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(Captain::RolloutEvidence.count).to eq(0)
  end

  it 'allows staff to rate an AI reply and pause that agent with a separate emergency action' do
    conversation = create(:conversation, account: account)
    create(:inbox_member, inbox: conversation.inbox, user: agent)
    message = create(:message, conversation: conversation, account: account, inbox: conversation.inbox,
                               sender: assistant, message_type: :outgoing, private: true)
    post "#{url}/feedback", params: { assistant_id: assistant.id, conversation_id: conversation.display_id,
                                      message_id: message.id, kind: 'critical', category: 'critical' }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['open_critical']).to eq(1)
    post "#{url}/pause", params: { assistant_id: assistant.id, conversation_id: conversation.display_id }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['pause']['reason']).to eq('critical_feedback')
  end

  it 'allows only an administrator to close a reviewed critical error' do
    evidence = Captain::RolloutEvidence.create!(account_id: account.id, assistant_id: assistant.id,
                                                conversation_id: 1, source_key: 'review-test', kind: 'critical', user_id: agent.id)
    post "#{url}/resolve", params: { assistant_id: assistant.id, evidence_id: evidence.id }, headers: headers, as: :json
    expect(response).to have_http_status(:unauthorized)
    admin = create(:user, account: account, role: :administrator)
    admin_headers = admin.create_new_auth_token
    post "#{url}/resolve", params: { assistant_id: assistant.id, evidence_id: evidence.id },
                           headers: admin_headers, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(evidence.reload.resolved_at).to be_nil
    post "#{url}/resolve", params: { assistant_id: assistant.id, evidence_id: evidence.id, reason: 'Reviewed source facts' },
                           headers: admin_headers, as: :json
    post "#{url}/resolve", params: { assistant_id: assistant.id, evidence_id: evidence.id },
                           headers: admin_headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(evidence.reload).to have_attributes(user_id: agent.id, resolved_by_id: admin.id, resolution_reason: 'Reviewed source facts')
    resolved_at = evidence.resolved_at
    other_admin = create(:user, account: account, role: :administrator)
    post "#{url}/resolve", params: { assistant_id: assistant.id, evidence_id: evidence.id, reason: 'Changed' },
                           headers: other_admin.create_new_auth_token, as: :json
    expect(response).to have_http_status(:ok)
    expect(evidence.reload).to have_attributes(resolved_at: resolved_at, resolved_by_id: admin.id,
                                               resolution_reason: 'Reviewed source facts')
  end

  it 'returns fair shadow accuracy breakdown excluding uncertain runs in GET /rollout' do
    conv_a = create(:conversation, account: account)
    conv_b = create(:conversation, account: account)
    [
      [conv_a, { 'verdict' => 'equivalent', 'category' => 'equivalent' }],
      [conv_b, { 'verdict' => 'uncertain', 'category' => 'uncertain' }]
    ].each do |conv, comparison|
      inbound = create(:message, conversation: conv, sender: conv.contact, content: 'Сколько стоит?')
      human = create(:message, conversation: conv, sender: agent, message_type: :outgoing, content: '10 000 тг')
      Captain::ShadowTraining::Run.create!(
        account: account, conversation: conv, user: agent, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: '10 000 тг', status: 'completed', completed_at: Time.current,
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [] },
        comparison: comparison
      )
    end

    get url, params: { assistant_id: assistant.id }, headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include(
      'shadow_accuracy' => 1.0,
      'shadow_accuracy_percent' => 100.0,
      'verifiable_count' => 1,
      'evaluated_count' => 1,
      'equivalent_count' => 1,
      'discrepancy_count' => 0,
      'uncertain_count' => 1
    )
    expect(response.parsed_body['counters']).to include('shadow' => 2, 'uncertain' => 1)
  end

  it 'returns exact 0.3333 shadow_accuracy, 33.33 percent, and factual_errors in GET /rollout for 1/3' do
    [
      %w[equivalent equivalent],
      %w[discrepancy price],
      %w[discrepancy specialist]
    ].each do |verdict, category|
      conv = create(:conversation, account: account)
      inbound = create(:message, conversation: conv, sender: conv.contact, content: 'Цена?')
      human = create(:message, conversation: conv, sender: agent, message_type: :outgoing, content: '10 000 тг')
      Captain::ShadowTraining::Run.create!(
        account: account, conversation: conv, user: agent, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: '12 000 тг', status: 'completed', completed_at: Time.current,
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [] },
        comparison: { 'verdict' => verdict, 'category' => category }
      )
    end

    get url, params: { assistant_id: assistant.id }, headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include(
      'shadow_accuracy' => 0.3333,
      'shadow_accuracy_percent' => 33.33,
      'verifiable_count' => 3,
      'equivalent_count' => 1,
      'discrepancy_count' => 2,
      'factual_errors' => { 'price' => 1, 'specialist' => 1, 'rules' => 0, 'availability' => 0 }
    )
  end
end
