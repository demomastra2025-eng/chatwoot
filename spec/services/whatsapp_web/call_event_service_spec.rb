require 'rails_helper'

RSpec.describe WhatsappWeb::CallEventService do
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

  def perform_call_event(id:, from:, status:, timestamp:, **attributes)
    described_class.new(
      channel: channel,
      payload: { id: id, from: from, status: status, timestamp: timestamp }.merge(attributes)
    ).perform
  end

  def expected_inbound_call_payload(call_id, remote_jid, status: 'completed', is_video: false)
    {
      'call_sid' => call_id,
      'status' => status,
      'call_direction' => 'inbound',
      'provider' => 'whatsapp_web',
      'inbox_id' => channel.inbox.id,
      'remote_jid' => remote_jid,
      'is_video' => is_video
    }
  end

  def sole_voice_call_data(conversation)
    conversation.reload.messages.voice_calls.sole.content_attributes['data']
  end

  def expect_ordered_timestamps(payload, *keys)
    values = payload.values_at(*keys)

    expect(values).to eq(values.sort)
  end

  describe '#perform' do
    it 'creates a voice_call message for inbound offer events' do
      conversation = described_class.new(
        channel: channel,
        payload: {
          id: 'call-1',
          from: '15551234567@s.whatsapp.net',
          status: 'offer',
          isVideo: true,
          timestamp: 1_717_171_717
        }
      ).perform

      voice_message = conversation.messages.voice_calls.last

      expect(voice_message).to be_present
      expect(voice_message.message_type).to eq('incoming')
      expect(voice_message.sender).to eq(conversation.contact)
      expect(voice_message.source_id).to eq('call-1')
      expect(conversation.additional_attributes['call_status']).to eq('ringing')
      expect(conversation.additional_attributes['call_direction']).to eq('inbound')
      expect(voice_message.content_attributes['data']).to include(
        'call_sid' => 'call-1',
        'status' => 'ringing',
        'call_direction' => 'inbound',
        'provider' => 'whatsapp_web',
        'inbox_id' => channel.inbox.id,
        'remote_jid' => '15551234567@s.whatsapp.net',
        'is_video' => true
      )
    end

    it 'updates the existing voice_call message for later call statuses' do
      described_class.new(
        channel: channel,
        payload: {
          id: 'call-2',
          from: '15559876543@s.whatsapp.net',
          status: 'offer',
          timestamp: 1_717_171_717
        }
      ).perform

      conversation = channel.inbox.conversations.last

      expect do
        described_class.new(
          channel: channel,
          payload: {
            id: 'call-2',
            from: '15559876543@s.whatsapp.net',
            status: 'completed',
            duration: 42,
            timestamp: 1_717_171_777
          }
        ).perform
      end.not_to(change { conversation.reload.messages.voice_calls.count })

      voice_message = conversation.reload.messages.voice_calls.last
      expect(conversation.additional_attributes['call_status']).to eq('completed')
      expect(conversation.additional_attributes['call_duration']).to eq(42)
      expect(voice_message.content_attributes.dig('data', 'status')).to eq('completed')
      expect(voice_message.content_attributes.dig('data', 'meta', 'duration')).to eq(42)
      expect(voice_message.content_attributes.dig('data', 'meta', 'ended_at')).to eq(1_717_171_777)
    end

    it 'records one answered inbound caller-hangup terminal event with ordered payload fields' do
      call_id = 'call-answered-drop'
      remote_jid = '15550001111@s.whatsapp.net'
      perform_call_event(id: call_id, from: remote_jid, status: 'offer', isVideo: false, timestamp: 1_717_171_700)
      conversation = channel.inbox.conversations.last
      perform_call_event(id: call_id, from: remote_jid, status: 'accept', timestamp: 1_717_171_710)

      expect do
        perform_call_event(id: call_id, from: remote_jid, status: 'terminated', durationSeconds: 20, timestamp: 1_717_171_730)
        perform_call_event(id: call_id, from: remote_jid, status: 'hangup', durationSeconds: 35, timestamp: 1_717_171_745)
      end.not_to(change { conversation.reload.messages.voice_calls.count })

      data = sole_voice_call_data(conversation)
      meta = data['meta']
      expect(data).to include(expected_inbound_call_payload(call_id, remote_jid))
      expect(meta).to include(
        'created_at' => 1_717_171_700,
        'ringing_at' => 1_717_171_700,
        'started_at' => 1_717_171_710,
        'ended_at' => 1_717_171_730,
        'duration' => 20
      )
      expect_ordered_timestamps(meta, 'created_at', 'ringing_at', 'started_at', 'ended_at')
      expect(conversation.reload.additional_attributes).to include(
        'call_status' => 'completed',
        'call_direction' => 'inbound',
        'call_provider' => 'whatsapp_web',
        'call_source_id' => call_id,
        'call_started_at' => 1_717_171_710,
        'call_ended_at' => 1_717_171_730,
        'call_duration' => 20
      )
    end

    it 'records one unanswered inbound caller-hangup terminal event without inventing an answer timestamp' do
      call_id = 'call-unanswered-drop'
      remote_jid = '15550002222@s.whatsapp.net'
      perform_call_event(id: call_id, from: remote_jid, status: 'offer', isVideo: false, timestamp: 1_717_171_800)
      conversation = channel.inbox.conversations.last

      expect do
        perform_call_event(id: call_id, from: remote_jid, status: 'terminate', durationSeconds: 0, timestamp: 1_717_171_812)
        perform_call_event(id: call_id, from: remote_jid, status: 'terminated', durationSeconds: 4, timestamp: 1_717_171_820)
      end.not_to(change { conversation.reload.messages.voice_calls.count })

      data = sole_voice_call_data(conversation)
      meta = data['meta']
      expect(data).to include(expected_inbound_call_payload(call_id, remote_jid))
      expect(meta).to include(
        'created_at' => 1_717_171_800,
        'ringing_at' => 1_717_171_800,
        'ended_at' => 1_717_171_812,
        'duration' => 0
      )
      expect(meta).not_to have_key('started_at')
      expect_ordered_timestamps(meta, 'created_at', 'ringing_at', 'ended_at')
      expect(conversation.reload.additional_attributes).to include(
        'call_status' => 'completed',
        'call_direction' => 'inbound',
        'call_provider' => 'whatsapp_web',
        'call_source_id' => call_id,
        'call_ended_at' => 1_717_171_812,
        'call_duration' => 0
      )
      expect(conversation.additional_attributes).not_to have_key('call_started_at')
    end

    it 'does not trust outbound call display names for contact naming' do
      conversation = described_class.new(
        channel: channel,
        payload: {
          id: 'call-out-1',
          from: '15557654321@s.whatsapp.net',
          status: 'offer',
          fromMe: true,
          name: 'Akhan',
          timestamp: 1_717_171_717
        }
      ).perform

      expect(conversation).to be_present
      expect(conversation.contact.reload.name).to eq('+15557654321')
      expect(conversation.contact.additional_attributes['last_provider_display_name']).to be_nil
      expect(conversation.messages.voice_calls.last.message_type).to eq('outgoing')
    end

    it 'ignores unsupported raw transport callback payloads' do
      expect do
        described_class.new(
          channel: channel,
          payload: {
            event: 'CB:call',
            packet: {
              attrs: { id: 'raw-1' }
            }
          }
        ).perform
      end.not_to(change { channel.inbox.messages.count })
    end

    it 'ignores @call chatId in favor of @lid caller JID and schedules ringing TTL cleanup' do
      contact = create(:contact, account: channel.account, additional_attributes: { 'whatsapp_web_lid' => '9988776655@lid' })
      create(:contact_inbox, contact: contact, inbox: channel.inbox, source_id: '9988776655@lid')
      expect(Channels::WhatsappWeb::CallCleanupJob).to receive(:set).with(wait: 150.seconds).and_call_original

      conversation = perform_call_event(
        id: '001ACALLID99', from: '9988776655@lid', status: 'offer', timestamp: 1_717_172_000
      )
      perform_call_event(
        id: '001ACALLID99', from: '9988776655@lid', chatId: '001ACALLID99@call', status: 'timeout', timestamp: 1_717_172_060
      )

      expect(conversation.reload.additional_attributes['call_status']).to eq('no-answer')
      expect(sole_voice_call_data(conversation)['status']).to eq('no-answer')
    end

    it 'applies terminal events with isGroup=true for an already-open 1:1 call while ignoring brand-new group calls' do
      perform_call_event(id: 'call-1to1-group-end', from: '15550003333@s.whatsapp.net', status: 'offer', timestamp: 1_717_172_100)
      conversation = channel.inbox.conversations.last

      perform_call_event(
        id: 'call-1to1-group-end', from: '120363000000@g.us', chatId: 'call-1to1-group-end@call',
        isGroup: true, status: 'terminate', reason: 'timeout', timestamp: 1_717_172_145
      )
      brand_new_group = perform_call_event(
        id: 'call-new-group-only', from: '120363000000@g.us', isGroup: true, status: 'offer', timestamp: 1_717_172_150
      )

      expect(brand_new_group).to be_nil
      expect(conversation.reload.additional_attributes['call_status']).to eq('no-answer')
      expect(sole_voice_call_data(conversation)).to include('status' => 'no-answer', 'remote_jid' => '15550003333@s.whatsapp.net')
    end

    it 'does not regress in-progress or terminal calls when trailing Baileys ringing stanzas arrive' do
      call_id = 'call-no-regress'
      jid = '15550004444@s.whatsapp.net'
      perform_call_event(id: call_id, from: jid, status: 'offer', timestamp: 1_717_172_200)
      conversation = channel.inbox.conversations.last

      perform_call_event(id: call_id, from: jid, status: 'accept', timestamp: 1_717_172_205)
      perform_call_event(id: call_id, from: jid, status: 'ringing', timestamp: 1_717_172_206)
      expect(conversation.reload.additional_attributes['call_status']).to eq('in-progress')

      perform_call_event(id: call_id, from: jid, status: 'terminated', timestamp: 1_717_172_235)
      perform_call_event(id: call_id, from: jid, status: 'ringing', timestamp: 1_717_172_236)

      expect(conversation.reload.additional_attributes['call_status']).to eq('completed')
      expect(sole_voice_call_data(conversation)['status']).to eq('completed')
    end

    it 'rotates call_source_id and resets per-call timestamps on subsequent calls in the same conversation' do
      jid = '15550005555@s.whatsapp.net'
      perform_call_event(id: 'call-seq-1', from: jid, status: 'offer', timestamp: 1_717_170_000)
      perform_call_event(id: 'call-seq-1', from: jid, status: 'accept', timestamp: 1_717_170_010)
      perform_call_event(id: 'call-seq-1', from: jid, status: 'terminated', timestamp: 1_717_170_040)

      conversation = perform_call_event(id: 'call-seq-2', from: jid, status: 'offer', timestamp: 1_717_175_000)
      attrs = conversation.reload.additional_attributes

      expect(attrs['call_source_id']).to eq('call-seq-2')
      expect(attrs['call_status']).to eq('ringing')
      expect(attrs).not_to have_key('call_started_at')
      expect(attrs).not_to have_key('call_ended_at')
      expect(attrs).not_to have_key('call_duration')
    end

    it 'maps extended Baileys/Evolution terminal statuses and safely ignores unknown statuses' do
      jid = '15550006666@s.whatsapp.net'
      ignored = perform_call_event(id: 'call-unknown', from: jid, status: 'preaccept_vendor_probe', timestamp: 1_717_176_000)
      expect(ignored).to be_nil

      perform_call_event(id: 'call-declined', from: jid, status: 'offer_notice', timestamp: 1_717_176_010)
      conversation = perform_call_event(id: 'call-declined', from: jid, status: 'declined', timestamp: 1_717_176_020)

      expect(conversation.reload.additional_attributes['call_status']).to eq('no-answer')
    end

    it 'normalizes every legacy and extended call status mapping without dropping supported values' do
      expected_mappings = {
        'ringing' => %w[offer offer_notice ringing],
        'in-progress' => %w[accept accepted connected active ongoing in-progress in_progress],
        'no-answer' => %w[reject rejected decline declined timeout timed_out timedout missed no-answer no_answer unanswered busy],
        'completed' => %w[terminate terminated completed complete ended end hangup hungup close closed leave left],
        'failed' => %w[failed fail error cancelled canceled cancel aborted abort dropped unreachable unavailable]
      }

      expected_mappings.each do |normalized, raw_statuses|
        raw_statuses.each do |raw_status|
          expect(WhatsappWeb::CallStatusNormalizer.normalize(status: raw_status)).to eq(normalized), "failed for #{raw_status}"
        end
      end
      expect(WhatsappWeb::CallStatusNormalizer.normalize(status: 'complete', terminationReason: 'decline')).to eq('no-answer')
      expect(WhatsappWeb::CallStatusNormalizer.normalize(status: 'ended', callEndReason: 'cancelled')).to eq('failed')
    end

    it 'transitions offer -> active to in-progress without regressing or timing out as ringing' do
      now_ts = Time.current.to_i
      jid = '15550007777@s.whatsapp.net'
      perform_call_event(id: 'active-probe', from: jid, status: 'offer', timestamp: now_ts)
      conversation = perform_call_event(id: 'active-probe', from: jid, status: 'active', timestamp: now_ts + 2)
      perform_call_event(id: 'active-probe', from: jid, status: 'offer', timestamp: now_ts + 3)

      WhatsappWeb::CallCleanupService.new(apply: true, now: Time.zone.at(now_ts + 300)).perform

      attrs = conversation.reload.additional_attributes
      expect(attrs).to include('call_source_id' => 'active-probe', 'call_status' => 'in-progress', 'call_started_at' => now_ts + 2)
      expect(sole_voice_call_data(conversation)['status']).to eq('in-progress')
    end

    it 'keeps newer active call as conversation owner when an older unseen call arrives late and cleanup runs' do
      now_ts = Time.current.to_i
      jid = '15550008888@s.whatsapp.net'
      perform_call_event(id: 'current-call', from: jid, status: 'offer', timestamp: now_ts)
      conversation = perform_call_event(id: 'current-call', from: jid, status: 'accept', timestamp: now_ts + 1)
      perform_call_event(id: 'older-unseen-call', from: jid, status: 'terminate', timestamp: now_ts - 600)

      WhatsappWeb::CallCleanupService.new(apply: true, now: Time.zone.at(now_ts + 5)).perform

      attrs = conversation.reload.additional_attributes
      expect(attrs).to include('call_source_id' => 'current-call', 'call_status' => 'in-progress', 'call_started_at' => now_ts + 1)
      older_msg = conversation.messages.voice_calls.find_by!(source_id: 'older-unseen-call')
      expect(older_msg.content_attributes.dig('data', 'status')).to eq('completed')
    end
  end
end
