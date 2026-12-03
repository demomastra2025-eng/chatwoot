require 'rails_helper'

RSpec.describe Channels::WhatsappWeb::OutgoingEchoJob do
  around do |example|
    with_modified_env(
      'EVOLUTION_API_URL' => 'https://evolution.example.com',
      'EVOLUTION_API_KEY' => 'test-api-key',
      'FRONTEND_URL' => 'https://app.example.com'
    ) do
      example.run
    end
  end

  it 'runs on the whatsappweb_echo queue' do
    expect(described_class.queue_name).to eq('whatsappweb_echo')
  end

  it 'drops encrypted edit stubs from a legacy outgoing echo queue' do
    channel = create(:channel_whatsapp_web)
    stub = {
      'key' => { 'id' => 'raw-edit-stub', 'remoteJid' => '15551234567@s.whatsapp.net', 'fromMe' => true },
      'messageTimestamp' => Time.current.to_i, 'messageType' => 'secretEncryptedMessage', 'message' => {}
    }

    expect { described_class.perform_now(channel.id, stub) }.not_to(change { channel.inbox.messages.count })
  end

  it 'enqueues a normalized edit with string keys' do
    channel = create(:channel_whatsapp_web)
    edit = {
      'key' => { 'id' => 'original-id', 'remoteJid' => '15551234567@s.whatsapp.net', 'fromMe' => true },
      'type' => 14, 'editedMessage' => { 'conversation' => 'Edited text' }, 'editId' => 'edit-id'
    }

    expect do
      described_class.perform_now(channel.id, edit)
    end.to have_enqueued_job(Channels::WhatsappWeb::ProcessWebhookEventJob).with(channel.id, { 'event' => 'messages.edited', 'data' => edit })
  end

  it 're-checks freshness on execution and routes an echo that crossed 10m in queue to HistoryImportService as resolved' do
    channel = create(:channel_whatsapp_web)
    channel.update!(created_at: 2.days.ago)
    create(:captain_assistant, account: channel.account)
    create(:captain_inbox, inbox: channel.inbox)
    channel.inbox.reload

    base_time = Time.current.change(usec: 0)
    echo_ts = (base_time - 9.minutes - 59.seconds).to_i

    travel_to(base_time + 5.seconds) do
      described_class.perform_now(
        channel.id,
        {
          'key' => { 'id' => 'queue-crossed-10m-echo', 'remoteJid' => '15559998888@s.whatsapp.net', 'fromMe' => true },
          'messageTimestamp' => echo_ts,
          'message' => { 'conversation' => 'Echo delayed across 10m boundary' }
        }
      )
    end

    persisted = channel.inbox.messages.find_by!(source_id: 'queue-crossed-10m-echo')
    conversation = persisted.conversation.reload
    expect(persisted.content_attributes['imported_history']).to be(true)
    expect(conversation).to be_resolved
    expect(conversation.waiting_since).to be_nil
  end

  it 'keeps newly created conversations resolved if IncomingMessageService receives a stale outgoing_echo directly' do
    channel = create(:channel_whatsapp_web)
    channel.update!(created_at: 2.days.ago)
    create(:captain_assistant, account: channel.account)
    create(:captain_inbox, inbox: channel.inbox)
    channel.inbox.reload

    WhatsappWeb::IncomingMessageService.new(
      inbox: channel.inbox,
      outgoing_echo: true,
      params: {
        key: { id: 'direct-stale-echo-conv', remoteJid: '15557776666@s.whatsapp.net', fromMe: true },
        messageTimestamp: 15.minutes.ago.to_i,
        message: { conversation: 'Direct stale echo' }
      }
    ).perform

    msg = channel.inbox.messages.find_by!(source_id: 'direct-stale-echo-conv')
    conv = msg.conversation.reload
    expect(conv).to be_resolved
    expect(conv.waiting_since).to be_nil
  end

  it 'rejects unpersisted echoes with supplied invalid messageTimestamp ({}, false, empty string) instead of running live IncomingMessageService' do
    channel = create(:channel_whatsapp_web)
    expect(WhatsappWeb::IncomingMessageService).not_to receive(:new)

    [{}, false, ''].each_with_index do |bad_ts, idx|
      described_class.perform_now(
        channel.id,
        {
          'key' => { 'id' => "job-bad-ts-#{idx}", 'remoteJid' => '15556667777@s.whatsapp.net', 'fromMe' => true },
          'messageTimestamp' => bad_ts,
          'message' => { 'conversation' => "Invalid job ts #{idx}" }
        }
      )
    end

    expect(channel.inbox.messages.where("source_id LIKE 'job-bad-ts-%'")).to be_empty
  end

  it 'R3 P2-5: preserves nested messageTimestamp across routing, OutgoingEchoJob, IncomingMessageService, and waiting_since check' do
    channel = create(:channel_whatsapp_web, conversation_pending: false)
    channel.update!(created_at: 2.days.ago)
    now = Time.current.change(usec: 0)
    echo_ts = (now - 90.seconds).to_i
    customer_ts = (now - 30.seconds).to_i

    travel_to(now) do
      WhatsappWeb::IncomingMessageService.new(
        inbox: channel.inbox,
        params: {
          key: { id: 'r3-p2-5-in', remoteJid: '15553334444@s.whatsapp.net', fromMe: false },
          messageTimestamp: customer_ts,
          message: { conversation: 'Newer customer message' }
        }
      ).perform

      mixed_data = {
        'key' => { 'id' => 'r3-p2-5-mixed-echo', 'remoteJid' => '15553334444@s.whatsapp.net', 'fromMe' => true },
        'messageTimestamp' => {},
        'message' => { 'messageTimestamp' => echo_ts, 'conversation' => 'Earlier phone echo with empty top ts' }
      }
      event_service = WhatsappWeb::IncomingEventService.new(
        channel: channel,
        payload: { 'event' => 'messages.upsert', 'data' => mixed_data }
      )
      expect(event_service.send(:upsert_message_time).to_i).to eq(echo_ts)

      perform_enqueued_jobs { event_service.perform }

      echo_msg = channel.inbox.messages.find_by!(source_id: 'r3-p2-5-mixed-echo')
      conv = Conversation.find(echo_msg.conversation_id)
      expect(echo_msg.created_at.to_i).to eq(echo_ts)
      expect(echo_msg.content_attributes['external_created_at']).to eq(Time.zone.at(echo_ts).iso8601)
      expect(conv.waiting_since.to_i).to eq(customer_ts)
      expect(conv.first_reply_created_at).to be_nil
    end
  end
end
