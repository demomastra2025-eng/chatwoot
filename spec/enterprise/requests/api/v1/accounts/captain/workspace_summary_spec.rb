require 'rails_helper'

RSpec.describe 'Captain workspace summary API', type: :request do
  let(:account) { create(:account) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:super_admin) { create(:super_admin).tap { |user| create(:account_user, account: account, user: user, role: :administrator) } }
  let(:url) { "/api/v1/accounts/#{account.id}/captain/rollout/workspace_summary" }
  let!(:booking_agent) { create(:captain_assistant, account: account, name: 'Запись') }
  let!(:price_agent) { create(:captain_assistant, account: account, name: 'Цены', active: false) }

  def record(assistant, conversation_id, kind)
    Captain::RolloutEvidence.create!(account_id: account.id, assistant_id: assistant.id, conversation_id: conversation_id,
                                     source_key: "#{assistant.id}:#{conversation_id}:#{kind}", kind: kind)
  end

  it 'requires authentication' do
    get url, as: :json
    expect(response).to have_http_status(:unauthorized)
  end

  it 'gives any account member the one summary of the workspace in one request' do
    record(booking_agent, 1, 'success')
    record(booking_agent, 2, 'error')
    record(price_agent, 3, 'success')
    record(price_agent, 4, 'booking')
    record(price_agent, 5, 'takeover')

    get url, headers: agent.create_new_auth_token, as: :json

    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    # Evaluated dialogs: 1 (clean), 2 (error), 3 (clean), 5 (takeover); a booking alone is not an evaluation.
    expect(body).to include('active' => true, 'agents_count' => 2, 'accuracy' => 50, 'evaluated' => 4, 'pause' => nil)
    expect(body['counters']).to eq('success' => 2, 'booking' => 1, 'takeover' => 1)
    expect(body['profile']).to include('display_name' => 'Запись', 'custom_name' => false)
    expect(body).not_to have_key('rollouts')
  end

  it 'reports zero evaluated dialogs so the screen says it is collecting statistics' do
    get url, headers: admin.create_new_auth_token, as: :json

    expect(response.parsed_body).to include('accuracy' => 0, 'evaluated' => 0)
  end

  it 'carries one safety pause banner for the whole workspace' do
    Captain::RolloutService.new(booking_agent).pause!(reason: 'critical_errors')
    Captain::RolloutService.new(price_agent).pause!(reason: 'critical_errors')

    get url, headers: agent.create_new_auth_token, as: :json

    expect(response.parsed_body['pause']).to include('reason' => 'critical_errors', 'roles_count' => 2)
  end

  it 'adds the per-role rollout rows for a super admin only' do
    get url, headers: super_admin.create_new_auth_token, as: :json

    rows = response.parsed_body['rollouts']
    expect(rows.pluck('assistant_id')).to contain_exactly(booking_agent.id, price_agent.id)
    expect(rows.first).to include('percentage' => 0, 'accuracy' => 0, 'open_critical' => 0)
  end

  it 'never mixes in another account' do
    other = create(:captain_assistant)
    Captain::RolloutEvidence.create!(account_id: other.account_id, assistant_id: other.id, conversation_id: 1,
                                     source_key: 'other', kind: 'success')

    get url, headers: agent.create_new_auth_token, as: :json

    expect(response.parsed_body).to include('agents_count' => 2, 'evaluated' => 0)
    expect(response.parsed_body['counters']).to eq('success' => 0, 'booking' => 0, 'takeover' => 0)
  end

  it 'keeps the per-role rollout read working with an assistant id' do
    get "/api/v1/accounts/#{account.id}/captain/rollout", params: { assistant_id: booking_agent.id },
                                                          headers: agent.create_new_auth_token, as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['assistant_id']).to eq(booking_agent.id)
  end
end
