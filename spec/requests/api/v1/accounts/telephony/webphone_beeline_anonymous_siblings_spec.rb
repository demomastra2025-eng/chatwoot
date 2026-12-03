require 'rails_helper'

RSpec.describe 'Anonymous Beeline browser call legs', type: :request do
  include_context 'with three Beeline operator browsers'

  let(:operators) { Array.new(5) { create(:user, account: account, role: :agent) } }
  let(:started_at) { Time.utc(2026, 12, 3, 7, 39, 3, 78_096) }
  let(:caller_number) { 'anonymous' }

  def invite(index, token: '0000000101', host: 'sbc.example.test', from: caller_number, physical_id: nil)
    profile = profiles.fetch(index)
    call_id = format('%<leg>08d-%<token>s-%<leg>010d', leg: index + 1, token: token)
    params = leg_params(profile, call_id, from: from, physical_call_id: physical_id)
    params[:call_ref] = "beeline:janus:#{profile.id}:#{call_id}@#{host}"
    params.delete(:from) if from.nil?
    perform_enqueued_jobs(only: Telephony::InboundRouteLifecycleJob) do
      post incoming_path, params: params, headers: auth_headers(profile.user), as: :json
      expect(response).to have_http_status(:ok)
    end
    account.telephony_call_sessions.find_by!(external_call_ref: params[:call_ref])
  end

  def answer(leg, index)
    user = operators.fetch(index)
    Telephony::OperatorCallClaimService.new(account: account, user: user, call_ref: leg.external_call_ref).perform
    Telephony::OperatorCallAnsweredService.new(account: account, user: user, call_ref: leg.external_call_ref).perform
  end

  def release(leg, index, status: 'no_answer')
    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: { call_ref: leg.external_call_ref, status: status, reason: 'remote_hangup' },
         headers: auth_headers(operators.fetch(index)), as: :json
    expect(response).to have_http_status(:ok)
  end

  def call_history(status: nil)
    get "/api/v1/accounts/#{account.id}/telephony/calls",
        params: { inbox_id: channel.inbox.id, status: status }.compact, headers: auth_headers(operators.first)
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch('payload')
  end

  def voice_cards
    account.messages.voice_calls.map { |message| message.content_attributes.fetch('data') }
  end

  def callback_count
    get "/api/v1/accounts/#{account.id}/conversations",
        params: { inbox_id: channel.inbox.id, status: 'all', waiting_for_callback: true }, headers: auth_headers(operators.first)
    expect(response).to have_http_status(:ok)
    response.parsed_body.dig('data', 'meta', 'all_count')
  end

  it 'shows one completed call when one of the five legs from case #977 answers', :aggregate_failures do
    legs = [0, 0.165, 0.271, 0.416, 0.603].each_with_index.map do |offset, index|
      travel_to(started_at + offset, with_usec: true) { invite(index) }
    end
    travel_to(started_at + 6.427, with_usec: true) { answer(legs.first, 0) }
    travel_to(started_at + 6.642, with_usec: true) do
      [3, 2, 1, 4].each { |index| release(legs[index], index) }
    end
    travel_to(started_at + 198.617, with_usec: true) { release(legs.first, 0, status: 'completed') }

    expect(legs.map { |leg| logical_key(leg) }.uniq).to contain_exactly(legs.first.logical_call_key)
    expect(legs.drop(1)).to all(have_attributes(end_reason: 'answered_by_other_operator', answered_at: nil))
    expect(legs.first).to have_attributes(status: 'completed', duration_seconds: 192)
    expect(account.contacts.count).to eq(1)
    expect(account.conversations.count).to eq(1)
    expect(call_history.pluck('status')).to eq(['completed'])
    expect(call_history(status: 'no_answer')).to be_empty
    expect(voice_cards.pluck('status')).to eq(['completed'])
    expect(voice_cards.none? { |card| card['waiting_for_callback'] == true }).to be true
    expect(Telephony::MissedCallCallbackTracker.waiting_for_callback?(account.conversations.first)).to be false
    expect(callback_count).to eq(0)
  end

  it 'keeps parallel anonymous calls with different PBX tokens separate, even with the same explicit ID', :aggregate_failures do
    first = invite(0, physical_id: 'shared-explicit-id')
    other = invite(1, token: '0000000102', physical_id: 'shared-explicit-id')
    sibling = invite(2, physical_id: 'shared-explicit-id')
    answer(first, 0)

    expect(logical_key(sibling)).to eq(logical_key(first))
    expect(logical_key(other)).not_to eq(logical_key(first))
    expect(sibling).to have_attributes(end_reason: 'answered_by_other_operator')
    expect(other).to have_attributes(status: 'ringing')
    expect(other.conversation_id).not_to eq(first.conversation_id)
    expect(other.contact_id).not_to eq(first.contact_id)
    release(other, 1)
    expect(call_history.pluck('status')).to contain_exactly('in_progress', 'no_answer')
  end

  it 'keeps the SIP host in the identity when PBX tokens coincide', :aggregate_failures do
    first = invite(0)
    other = invite(1, host: 'other-sbc.example.test')
    sibling = invite(2, host: 'SBC.example.test')

    expect(logical_key(other)).not_to eq(logical_key(first))
    expect(logical_key(sibling)).to eq(logical_key(first))
    expect(account.contacts.count).to eq(2)
    expect(account.conversations.count).to eq(2)
  end

  it 'hides old false misses with direct PBX evidence in call history while retaining genuine misses', :aggregate_failures do
    binding = channel.inbox.telephony_number_binding
    attrs = { account: account, inbox: channel.inbox, number_binding: binding, contact: nil, conversation: nil,
              provider: 'beeline', direction: 'inbound', from_number: 'anonymous', to_number: binding.phone_number,
              started_at: started_at, created_at: started_at }
    create(:telephony_call_session, **attrs, status: 'completed', answered_at: started_at + 6.seconds, ended_at: started_at + 3.minutes,
                                             external_call_ref: 'beeline:janus:1:00000001-0000000101-0000000001@sbc.example.test')
    create(:telephony_call_session, **attrs, status: 'no_answer', ended_at: started_at + 5.seconds,
                                             external_call_ref: 'beeline:janus:2:00000002-0000000101-0000000002@sbc.example.test')
    missed = create(:telephony_call_session, **attrs, status: 'no_answer', ended_at: started_at + 5.seconds,
                                                      external_call_ref: 'beeline:janus:3:00000003-0000000102-0000000003@sbc.example.test')

    expect(call_history.pluck('status')).to contain_exactly('completed', 'no_answer')
    expect(call_history(status: 'no_answer').pluck('call_ref')).to eq([missed.external_call_ref])
  end

  it 'shows a genuinely missed anonymous call without putting it in the callback queue', :aggregate_failures do
    first = invite(0)
    second = invite(1, from: nil)
    release(first, 0)
    expect(call_history.pluck('status')).to eq(['ringing'])
    release(second, 1)
    release(second, 1)

    expect(second.reload.status).to eq('no_answer')
    expect(call_history.pluck('status')).to eq(['no_answer'])
    expect(voice_cards).to contain_exactly(hash_including('status' => 'no_answer', 'waiting_for_callback' => false))
    expect(account.contacts.count).to eq(1)
    expect(account.conversations.count).to eq(1)
    expect(Telephony::MissedCallCallbackTracker.waiting_for_callback?(second.conversation)).to be false
    expect(callback_count).to eq(0)
  end

  it 'retains a terminal leg and its group when the browser retries outside the grouping window', :aggregate_failures do
    first = invite(0)
    second = invite(1)
    answer(first, 0)
    release(first, 0, status: 'completed')
    group_key = logical_key(second)

    travel(3.minutes) { expect(invite(1, from: nil)).to eq(second) }

    expect(second.reload).to have_attributes(logical_call_key: group_key, logical_call_group_ref: first.external_call_ref,
                                             end_reason: 'answered_by_other_operator')
    expect(account.telephony_call_sessions.count).to eq(2)
    expect(call_history.pluck('status')).to eq(['completed'])
    expect(voice_cards.pluck('status')).to eq(['completed'])
  end

  it 'groups a late leg during the call even when its caller ID is missing', :aggregate_failures do
    owner = travel_to(started_at) { invite(0) }
    travel_to(started_at + 5.seconds) { answer(owner, 0) }

    late = travel_to(started_at + 30.seconds) do
      expect(ActionCable.server).not_to receive(:broadcast).with(anything, hash_including(event: 'voice_call.incoming'))
      invite(1, from: nil)
    end

    expect(late).to have_attributes(status: 'no_answer', end_reason: 'answered_by_other_operator')
    expect(logical_key(late)).to eq(logical_key(owner))
    expect(account.contacts.count).to eq(1)
    expect(account.conversations.count).to eq(1)
    expect(call_history.pluck('status')).to eq(['in_progress'])
  end

  it 'lets the remaining operator answer after the first leg ends', :aggregate_failures do
    first = invite(0, from: 'unknown')
    second = invite(1)
    release(first, 0)
    answer(second, 1)
    release(second, 1, status: 'completed')

    expect(call_history.pluck('status')).to eq(['completed'])
    expect(voice_cards.pluck('status')).to eq(['completed'])
    expect(account.contacts.count).to eq(1)
    expect(account.conversations.count).to eq(1)
  end

  it 'marks a missed call with a real phone number and still groups known caller legs without a PBX token', :aggregate_failures do
    phone_number = '+77015556677'
    legs = perform_enqueued_jobs(only: Telephony::InboundRouteLifecycleJob) do
      profiles.take(2).each_with_index.map do |profile, index|
        call_id = "opaque-sip-id-#{index}"
        report_leg(profile, call_id, from: phone_number)
        leg_session(profile, call_id)
      end
    end
    legs.each_with_index { |leg, index| release(leg, index) }

    expect(call_history.pluck('status')).to eq(['no_answer'])
    expect(voice_cards).to contain_exactly(hash_including('status' => 'no_answer', 'waiting_for_callback' => true))
    expect(account.contacts.pluck(:phone_number)).to eq([phone_number])
    expect(Telephony::MissedCallCallbackTracker.waiting_for_callback?(account.conversations.sole)).to be true
    expect(callback_count).to eq(1)
  end
end
