require 'rails_helper'
require 'timeout'

RSpec.describe 'Sipuni broadcast claims', type: :request do
  include_context 'with three Beeline operator browsers'

  let(:leg_provider) { 'sipuni' }
  let(:operators) { Array.new(4) { create(:user, account: account, role: :agent) } }
  let(:claim_path) { "/api/v1/accounts/#{account.id}/telephony/webphone/claim" }
  let(:root) { leg_session(profiles[0], 'first') }
  let(:local) { leg_session(profiles[1], 'second') }

  before do
    report_leg(profiles[0], 'first')
    report_leg(profiles[1], 'second')
  end

  def claim_root(user)
    post claim_path, params: { call_ref: root.external_call_ref }, headers: auth_headers(user), as: :json
  end

  it 'lets the secondary operator answer the canonical card using her own SIP leg' do
    report_leg(profiles[2], 'third')
    report_leg(profiles[3], 'fourth')
    expect(root.logical_group_sessions.size).to eq(4)

    claim_root(operators[1])

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload']).to include(
      'call_ref' => local.external_call_ref, 'sip_profile_id' => profiles[1].id,
      'janus_call_ref' => "sipuni:janus:#{profiles[1].id}:second@sbc.example.test"
    )
    expect(local.reload).to have_attributes(status: 'connecting', answered_by: "user:#{operators[1].id}")
    post "/api/v1/accounts/#{account.id}/telephony/webphone/answered",
         params: { call_ref: local.external_call_ref }, headers: auth_headers(operators[1]), as: :json
    expect(response).to have_http_status(:ok)
    expect(local.reload.status).to eq('in_progress')
    [root, leg_session(profiles[2], 'third'), leg_session(profiles[3], 'fourth')].each do |loser|
      expect(loser.reload).to have_attributes(status: 'no_answer', end_reason: 'answered_by_other_operator')
    end
  end

  it 'does not claim another profile when the local INVITE has not been reported' do
    claim_root(operators[2])
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include('code' => 'OPERATOR_NOT_CANDIDATE',
                                            'details' => { 'reason' => 'sipuni_operator_leg_not_ready' })
    expect(root.reload.status).to eq('ringing')
  end

  it 'keeps every registered sibling candidate available while the same group rings' do
    busy_users = Telephony::OperatorBusyService.busy_user_ids(
      account: account, user_ids: operators.map(&:id), excluding_telephony_call_ref: root.external_call_ref
    )
    expect(busy_users).to be_empty
    report_leg(profiles[1], 'second')
    expect(local.reload.metadata.dig('metadata', 'route_action')).to eq('operator')
  end

  it 'rejects the next claimant with a claim conflict rather than self-busy' do
    claim_root(operators[1])
    expect(response).to have_http_status(:ok)
    claim_root(operators[0])
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body['code']).to eq('CALL_ALREADY_CLAIMED')
  end

  it 'preserves a real busy conflict when the operator has another call' do
    create(:telephony_call_session, account: account, inbox: channel.inbox, provider: 'sipuni',
                                    direction: 'outbound', status: 'in_progress', number_binding: root.number_binding,
                                    metadata: { 'operator_claim' => { 'user_id' => operators[1].id } })
    claim_root(operators[1])
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body['code']).to eq('OPERATOR_BUSY')
    expect(local.reload.status).to eq('ringing')
  end

  it 'keeps simultaneous callers separate and closes a confirmed late sibling without a missed call' do
    root.update!(metadata: root.metadata.deep_merge('metadata' => { 'physical_call_id' => 'sipuni-phys-1' }))
    report_leg(profiles[2], 'other-caller', from: '+70000000002')
    other = leg_session(profiles[2], 'other-caller')
    expect(logical_key(other)).not_to eq(logical_key(root))
    claim_root(operators[1])
    expect(response).to have_http_status(:ok)
    report_leg(profiles[3], 'late', physical_call_id: 'sipuni-phys-1')
    expect(leg_session(profiles[3], 'late')).to have_attributes(status: 'no_answer', end_reason: 'answered_by_other_operator')
    expect(other.reload.status).to eq('ringing')
  end

  context 'with concurrent claims on separate database connections' do
    self.use_transactional_tests = false

    it 'commits exactly one winner on the logical group fence' do
      ready = Queue.new
      start = Queue.new
      results = Queue.new
      requested_ref = root.external_call_ref
      claimants = operators.first(2)
      workers = claimants.map do |operator|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            service = Telephony::OperatorCallClaimService.new(account: account, user: operator, call_ref: requested_ref)
            ready << true
            start.pop
            results << service.perform
          rescue Telephony::Error => e
            results << e.code
          end
        end
      end
      Timeout.timeout(10) { 2.times { ready.pop } }
      2.times { start << true }
      Timeout.timeout(20) { workers.each(&:value) }
      outcomes = Array.new(2) { results.pop }
      expect(outcomes.count { |result| result.is_a?(Hash) && result[:claimed] }).to eq(1)
      expect(outcomes.grep(String)).to eq(['CALL_ALREADY_CLAIMED'])
    ensure
      2.times { start << true } if start
      workers&.each do |worker|
        worker.join(2)
        worker.kill if worker.alive?
      end
    end
  end
end
