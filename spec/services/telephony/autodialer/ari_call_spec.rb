require 'rails_helper'

RSpec.describe Telephony::Autodialer::AriCall do
  let(:account) { create(:account) }
  let(:conversation) { create(:conversation, account: account) }
  let(:appointment) do
    create(:scheduling_appointment, account: account, contact: conversation.contact, conversation: conversation,
                                    starts_at: 2.hours.from_now, ends_at: 150.minutes.from_now)
  end
  let(:setting) { create(:telephony_autodialer_setting, account: account, enabled: true) }
  let(:attempt) do
    create(:telephony_autodialer_attempt, appointment: appointment, status: 'dialing', started_at: Time.current, line_reserved: true)
  end
  let(:client) { instance_double(Telephony::Autodialer::AriClient, subscribe_endpoint: nil, subscribe_channel: nil, dial: nil, play: nil) }
  let(:stream) { instance_double(Telephony::Autodialer::AriEventStream, close: nil) }
  let(:call) { described_class.new(attempt, client: client) }
  let(:events) { [stasis_start] }
  let(:local_ids) { [attempt.ari_channel_id, attempt.other_channel_id] }
  let(:sip_id) { '1234.3' }
  let(:sip_name) { 'PJSIP/synthetic-00000001' }
  let(:media_url) { 'https://media.example.test/test.wav' }

  before do
    allow(client).to receive_messages(
      events: stream, create: nil, channels_in_application: local_ids, reconcile: local_snapshots, terminate: true
    )
    allow(client).to receive(:sip_peer?).with(sip_name).and_return(true)
    allow(stream).to receive(:next_event) do
      events.shift || (sleep(0.01) && nil)
    end
  end

  it 'binds Local and matching upstream SIP legs before playing and accepting DTMF' do
    events.push(
      dial_event('RINGING'), digit_event(sip_id, '2', 'Ring'), dial_event('ANSWER'),
      channel_event('ChannelStateChange', attempt.ari_channel_id), digit_event(attempt.other_channel_id, '2'), digit_event(sip_id, '1')
    )

    expect(run_call).to include(status: 'confirmed')
    expect(client).to have_received(:subscribe_channel).with(attempt.other_channel_id).ordered
    expect(client).to have_received(:dial).with(attempt).once.ordered
    expect(client).to have_received(:play).with(attempt, "#{attempt.idempotency_key}-menu", media_url).ordered
    expect(attempt.reload).to have_attributes(status: 'confirmed', sip_channel_id: sip_id, dtmf_digit: '1')
    expect(call.release_line).to be true
    expect(client).to have_received(:terminate).with([*local_ids, sip_id])
  end

  it 'never dials if ARI did not register the other Local leg' do
    allow(client).to receive(:channels_in_application).and_return([attempt.ari_channel_id])
    expect(run_call).to include(status: 'network_error')
    expect(client).not_to have_received(:dial)
  end

  it 'recognizes busy only with SIP 486 for the matching peer' do
    events.push(
      dial_event('RINGING'), channel_event('ChannelDestroyed', sip_id, cause: 17, tech_cause: 486),
      result_event('BUSY', 'SIP 486 Busy Here')
    )
    expect(run_call).to eq(status: 'busy', sip_hangup_cause: 17, sip_reason: 'SIP 486 Busy Here')
    expect(client).not_to have_received(:play)
  end

  it 'recognizes a timeout after ringing and preserves the lab SIP reason' do
    events.push(dial_event('RINGING'), result_event('NOANSWER', 'SIP 180 Ringing', q850: '0'))
    expect(run_call).to eq(status: 'no_answer', sip_hangup_cause: 0, sip_reason: 'SIP 180 Ringing')
  end

  it 'does not promote a generic transport failure into a retryable result' do
    events.push(dial_event(''), result_event('CONGESTION', 'SIP 503 Service Unavailable', q850: '34'))
    expect(run_call).to eq(status: 'network_error', sip_hangup_cause: 34, sip_reason: 'SIP 503 Service Unavailable')
  end

  it 'understands the dialplan capacity rejection before any SIP leg is allocated' do
    events.push(result_event('CAPACITY', nil, peer_name: nil))
    expect(run_call).to include(status: 'capacity_rejected')
    expect(attempt.reload.sip_channel_id).to be_nil
  end

  it 'ends an answered call after the menu and the two-second DTMF window' do
    events.push(
      dial_event('ANSWER'), channel_event('ChannelStateChange', attempt.ari_channel_id),
      { 'type' => 'PlaybackFinished', 'playback' => { 'id' => "#{attempt.idempotency_key}-menu" } }
    )
    expect(run_call).to include(status: 'answered_no_dtmf')
    expect(attempt.reload.dtmf_digit).to be_nil
  end

  it 'records playback failure as technical without looking for a key or marking no answer' do
    events.push(
      dial_event('ANSWER'), channel_event('ChannelStateChange', attempt.ari_channel_id),
      { 'type' => 'PlaybackFinished', 'playback' => { 'id' => "#{attempt.idempotency_key}-menu", 'state' => 'failed' } }
    )
    expect(run_call).to include(status: 'network_error')
    expect(attempt.reload.dtmf_digit).to be_nil
  end

  it 'recovers a lost create response from both snapshots before making one dial' do
    allow(client).to receive(:create).and_raise(Telephony::Autodialer::AriClient::TransportError, 'interrupted')
    events.push(dial_event('RINGING'), result_event('NOANSWER', 'SIP 180 Ringing'))

    expect(run_call).to include(status: 'no_answer')
    expect(client).to have_received(:create).once
    expect(client).to have_received(:reconcile).with(local_ids).twice
    expect(client).to have_received(:dial).once
  end

  it 'does not redial when HTTP loses the accepted dial response' do
    allow(client).to receive(:dial).and_raise(Telephony::Autodialer::AriClient::TransportError, 'interrupted')
    events.push(dial_event('RINGING'), result_event('NOANSWER', 'SIP 180 Ringing'))

    expect(run_call).to include(status: 'no_answer')
    expect(client).to have_received(:reconcile).with(local_ids).twice
    expect(client).to have_received(:dial).once
  end

  it 'reconciles and hangs up all known legs after a WebSocket gap without retrying dial' do
    events.push(dial_event('ANSWER'))
    allow(stream).to receive(:next_event) do
      events.shift || raise(Telephony::Autodialer::AriClient::TransportError, 'interrupted')
    end

    expect(run_call).to eq(status: 'dispatch_unknown')
    expect(client).to have_received(:reconcile).with([*local_ids, sip_id])
    expect(call.release_line).to be true
    expect(client).to have_received(:terminate).with([*local_ids, sip_id])
    expect(client).to have_received(:dial).once
  end

  def run_call
    call.perform(number: '+12025550101', setting: setting, media_url: media_url) do |&dial|
      dial.call
      true
    end
  end

  def stasis_start
    channel_event('StasisStart', attempt.ari_channel_id, args: [attempt.idempotency_key])
  end

  def dial_event(status)
    {
      'type' => 'Dial', 'caller' => { 'id' => attempt.other_channel_id },
      'peer' => { 'id' => sip_id, 'name' => sip_name }, 'dialstatus' => status
    }
  end

  def result_event(status, tech, q850: nil, peer_name: sip_name)
    body = { 'Status' => status, 'Tech' => tech, 'SipName' => peer_name, 'Q850' => q850 }
    channel_event('ChannelUserevent', attempt.other_channel_id, eventname: 'LabDialResult', userevent: body)
  end

  def digit_event(id, digit, state = 'Up')
    channel_event('ChannelDtmfReceived', id, state, digit: digit)
  end

  def channel_event(type, id, state = 'Up', **data)
    { 'type' => type, 'channel' => { 'id' => id, 'state' => state } }.merge(data.stringify_keys)
  end

  def local_snapshots
    {
      attempt.ari_channel_id => { 'id' => attempt.ari_channel_id, 'state' => 'Down', 'name' => 'Local/fixture;1' },
      attempt.other_channel_id => { 'id' => attempt.other_channel_id, 'state' => 'Ring', 'name' => 'Local/fixture;2' }
    }
  end
end
