require 'rails_helper'

RSpec.describe WhatsappWeb::CallCleanupService do
  around do |example|
    with_modified_env(
      'EVOLUTION_API_URL' => 'https://evolution.example.com',
      'EVOLUTION_API_KEY' => 'test-api-key',
      'FRONTEND_URL' => 'https://app.example.com'
    ) do
      example.run
    end
  end

  let(:channel) { create(:channel_whatsapp_web) }
  let(:now) { Time.zone.parse('2026-11-23 12:00:00 UTC') }

  def build_call_conversation(call_id:, status:, created_at:, started_at: nil, ended_at: nil)
    meta = { 'initiated_at' => created_at.to_i, 'started_at' => started_at&.to_i, 'ended_at' => ended_at&.to_i }.compact
    conv_attrs = { 'call_provider' => 'whatsapp_web', 'call_status' => status, 'call_direction' => 'inbound',
                   'call_source_id' => call_id, 'call_started_at' => started_at&.to_i,
                   'call_ended_at' => ended_at&.to_i, 'meta' => meta }.compact
    conversation = create(:conversation, account: channel.account, inbox: channel.inbox, additional_attributes: conv_attrs)
    create_voice_call_message(conversation, call_id: call_id, status: status, created_at: created_at,
                                            timings: { started_at: started_at, ended_at: ended_at })
    conversation
  end

  def create_voice_call_message(conversation, call_id:, status:, created_at:, timings: {})
    started_at = timings[:started_at]
    ended_at = timings[:ended_at]
    msg_meta = { 'created_at' => created_at.to_i, 'ringing_at' => created_at.to_i,
                 'started_at' => started_at&.to_i, 'ended_at' => ended_at&.to_i }.compact
    create(:message, account: channel.account, inbox: channel.inbox, conversation: conversation,
                     message_type: :incoming, content: 'WhatsApp Call', content_type: :voice_call, source_id: call_id,
                     created_at: created_at, updated_at: started_at || created_at,
                     content_attributes: { data: { 'call_sid' => call_id, 'status' => status, 'call_direction' => 'inbound',
                                                   'provider' => 'whatsapp_web', 'meta' => msg_meta } })
  end

  it 'auto-closes stale ringing calls after timeout while leaving fresh ringing calls untouched' do
    stale_conv = build_call_conversation(call_id: 'ring-stale', status: 'ringing', created_at: now - 10.minutes)
    fresh_conv = build_call_conversation(call_id: 'ring-fresh', status: 'ringing', created_at: now - 45.seconds)

    summary = described_class.new(apply: true, now: now).perform

    expect(summary[:conversations_transitioned]).to eq(1)
    expect(stale_conv.reload.additional_attributes['call_status']).to eq('no-answer')
    expect(stale_conv.messages.voice_calls.sole.content_attributes.dig('data', 'status')).to eq('no-answer')
    expect(fresh_conv.reload.additional_attributes['call_status']).to eq('ringing')
  end

  it 'auto-closes stale in-progress calls without fabricating duration and leaves active calls untouched' do
    stale_ip = build_call_conversation(
      call_id: 'ip-stale', status: 'in-progress', created_at: now - 4.hours, started_at: now - 4.hours
    )
    fresh_ip = build_call_conversation(
      call_id: 'ip-fresh', status: 'in-progress', created_at: now - 20.minutes, started_at: now - 19.minutes
    )

    described_class.new(apply: true, now: now).perform

    expect(stale_ip.reload.additional_attributes['call_status']).to eq('failed')
    expect(stale_ip.additional_attributes['call_duration']).to be_nil
    expect(stale_ip.messages.voice_calls.sole.content_attributes.dig('data', 'status')).to eq('failed')
    expect(fresh_ip.reload.additional_attributes['call_status']).to eq('in-progress')
  end

  it 'reconciles regressed calls that already have ended_at recorded' do
    answered_regressed = build_call_conversation(
      call_id: 'regressed-answered', status: 'ringing',
      created_at: now - 3.hours, started_at: now - 3.hours + 10.seconds, ended_at: now - 3.hours + 55.seconds
    )
    missed_regressed = build_call_conversation(
      call_id: 'regressed-missed', status: 'ringing',
      created_at: now - 1.hour, ended_at: now - 1.hour + 15.seconds
    )

    described_class.new(apply: true, now: now).perform

    expect(answered_regressed.reload.additional_attributes).to include('call_status' => 'completed', 'call_duration' => 45)
    expect(missed_regressed.reload.additional_attributes['call_status']).to eq('no-answer')
  end

  it 'supports side-effect-free dry-run and idempotent apply execution' do
    conv = build_call_conversation(call_id: 'dry-apply-1', status: 'ringing', created_at: now - 92.minutes)

    dry = described_class.new(apply: false, include_historical_messages: true, now: now).perform
    expect(dry).to include(mode: 'dry_run', conversations_transitioned: 1, messages_transitioned: 1)
    expect(conv.reload.additional_attributes['call_status']).to eq('ringing')

    applied = described_class.new(apply: true, include_historical_messages: true, now: now).perform
    second = described_class.new(apply: true, include_historical_messages: true, now: now).perform
    expect(applied[:conversations_transitioned]).to eq(1)
    expect(second).to include(conversations_transitioned: 0, messages_transitioned: 0)
  end

  it 'orders header ownership by call timestamps rather than local message insertion id' do
    conv = build_call_conversation(call_id: 'newer-active', status: 'in-progress', created_at: now - 30.seconds, started_at: now - 25.seconds)
    late_old_msg = create_voice_call_message(
      conv, call_id: 'older-late-insert', status: 'completed',
            created_at: now - 15.minutes, timings: { ended_at: now - 14.minutes }
    )
    expect(late_old_msg.id).to be > conv.messages.voice_calls.find_by!(source_id: 'newer-active').id

    summary = described_class.new(apply: true, now: now).perform

    expect(summary[:conversations_transitioned]).to eq(0)
    expect(conv.reload.additional_attributes).to include('call_source_id' => 'newer-active', 'call_status' => 'in-progress')
  end

  it 'filters whatsapp_web active voice calls in SQL without touching non-whatsapp_web providers' do
    wazo_conv = create(
      :conversation, account: channel.account, inbox: channel.inbox,
                     additional_attributes: { 'call_provider' => 'wazo', 'call_status' => 'ringing', 'call_source_id' => 'wazo-1' }
    )
    wazo_msg = create(
      :message, account: channel.account, inbox: channel.inbox, conversation: wazo_conv,
                message_type: :incoming, content: 'Wazo Call', content_type: :voice_call, source_id: 'wazo-1',
                created_at: now - 20.minutes,
                content_attributes: { data: { 'call_sid' => 'wazo-1', 'status' => 'ringing', 'provider' => 'wazo' } }
    )

    summary = described_class.new(apply: true, now: now).perform

    expect(summary).to include(conversations_scanned: 0, conversations_transitioned: 0, messages_transitioned: 0)
    expect(wazo_conv.reload.additional_attributes['call_status']).to eq('ringing')
    expect(wazo_msg.reload.content_attributes.dig('data', 'status')).to eq('ringing')
  end
end
