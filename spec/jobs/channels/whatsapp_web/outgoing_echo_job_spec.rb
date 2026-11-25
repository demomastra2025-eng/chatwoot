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
end
