require 'rails_helper'

RSpec.describe Channels::WhatsappWeb::MessageUpdateBackfillJob do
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
  let(:provider_service) { instance_double(WhatsappWeb::Providers::EvolutionService) }
  let(:contact) { create(:contact, account: channel.account, phone_number: '+15551234567') }
  let(:contact_inbox) { create(:contact_inbox, contact: contact, inbox: channel.inbox, source_id: '15551234567') }
  let(:conversation) do
    create(:conversation, account: channel.account, inbox: channel.inbox, contact: contact, contact_inbox: contact_inbox)
  end

  before do
    conversation
    allow(Channel::WhatsappWeb).to receive(:find_by).and_call_original
    allow(Channel::WhatsappWeb).to receive(:find_by).with(id: channel.id).and_return(channel)
    allow(channel).to receive(:provider_service).and_return(provider_service)
  end

  it 'runs on the whatsappweb_echo queue' do
    expect(described_class.queue_name).to eq('whatsappweb_echo')
  end

  it 'backfills a missing outbound message from the provider and applies the status' do
    expect(provider_service).to receive(:fetch_message_by_source_id).with(
      source_id: 'WA_BACKFILL_1',
      remote_jid: nil,
      from_me: true
    ).and_return(
      {
        key: {
          id: 'WA_BACKFILL_1',
          remoteJid: '15551234567@s.whatsapp.net',
          fromMe: true
        },
        messageTimestamp: Time.current.to_i,
        message: {
          conversation: 'Sent from the phone'
        }
      }
    )

    described_class.perform_now(
      channel.id,
      {
        'keyId' => 'WA_BACKFILL_1',
        'remoteJid' => '219399998935287@lid',
        'fromMe' => true,
        'status' => 'READ'
      }
    )

    message = channel.inbox.messages.find_by(source_id: 'WA_BACKFILL_1')
    expect(message).to be_present
    expect(message.message_type).to eq('outgoing')
    expect(message.status).to eq('read')
  end

  it 'discards a fetched encrypted edit without creating an outgoing stub or retrying' do
    encrypted_record = {
      key: { id: 'legacy-edit-event', remoteJid: '15551234567@s.whatsapp.net', fromMe: true },
      messageTimestamp: Time.current.to_i,
      message: { secretEncryptedMessage: { secretEncType: 2, targetMessageKey: { id: 'original' }, encPayload: 'synthetic' } }
    }
    expect(provider_service).to receive(:fetch_message_by_source_id).and_return(encrypted_record)

    expect do
      described_class.perform_now(channel.id, { 'keyId' => 'legacy-edit-event', 'fromMe' => true, 'status' => 'DELIVERY_ACK' })
    end.not_to have_enqueued_job(described_class)
    expect(channel.inbox.messages).to be_empty
  end

  it 'ignores an edit record already carried by an old queued update' do
    expect(provider_service).not_to receive(:fetch_message_by_source_id)
    update = {
      'keyId' => 'original', 'fromMe' => true, 'status' => 'SERVER_ACK',
      'message' => { 'editedMessage' => { 'message' => { 'conversation' => 'New text' } } }
    }

    described_class.perform_now(channel.id, update)

    expect(channel.inbox.messages).to be_empty
  end

  it 'retries a bounded number of times when the provider record is still unavailable' do
    allow(provider_service).to receive(:fetch_message_by_source_id).and_return(nil)

    expect do
      described_class.perform_now(
        channel.id,
        {
          'keyId' => 'WA_BACKFILL_2',
          'remoteJid' => '219399998935287@lid',
          'fromMe' => true,
          'status' => 'DELIVERY_ACK'
        },
        1
      )
    end.to have_enqueued_job(described_class).with(
      channel.id,
      hash_including('key' => hash_including('id' => 'WA_BACKFILL_2')),
      2
    )
  end

  it 'retries transient Evolution lookup failures without sending them to dead immediately' do
    provider_error = WhatsappWeb::Providers::EvolutionService::RequestError.new(
      'Evolution request failed with status 503',
      status: 503,
      body: { 'message' => 'temporary outage' }
    )
    allow(provider_service).to receive(:fetch_message_by_source_id).and_raise(provider_error)

    expect do
      described_class.perform_now(
        channel.id,
        {
          'keyId' => 'WA_PROVIDER_TRANSIENT_1',
          'remoteJid' => '219399998935287@lid',
          'fromMe' => true,
          'status' => 'DELIVERY_ACK'
        },
        1
      )
    end.to have_enqueued_job(described_class).with(
      channel.id,
      hash_including('key' => hash_including('id' => 'WA_PROVIDER_TRANSIENT_1')),
      2
    )
  end

  it 'stops cleanly when Evolution rejects the lookup with a provider validation error' do
    provider_error = WhatsappWeb::Providers::EvolutionService::RequestError.new(
      'PrismaClientValidationError: invalid `Message.findMany()` invocation',
      status: 500,
      body: { 'message' => 'PrismaClientValidationError: invalid `Message.findMany()` invocation' }
    )
    allow(provider_service).to receive(:fetch_message_by_source_id).and_raise(provider_error)
    allow(Rails.logger).to receive(:warn)

    expect do
      described_class.perform_now(
        channel.id,
        {
          'keyId' => 'WA_PROVIDER_VALIDATION_1',
          'remoteJid' => '219399998935287@lid',
          'fromMe' => true,
          'status' => 'READ'
        },
        described_class::MAX_ATTEMPTS
      )
    end.not_to have_enqueued_job(described_class)

    expect(Rails.logger).to have_received(:warn).with(/messages.update backfill stopped.*provider validation/i)
  end

  it 'rejects stale provider messages older than LIVE_BACKFILL_MAX_AGE without importing or retrying' do
    channel.update!(created_at: 30.days.ago)
    expect(provider_service).to receive(:fetch_message_by_source_id).and_return(
      {
        'key' => { 'id' => 'WA_BACKFILL_STALE_10D', 'remoteJid' => '15559990000@s.whatsapp.net', 'fromMe' => true },
        'messageTimestamp' => 10.days.ago.to_i,
        'message' => { 'conversation' => 'Migrated 10 days ago' }
      }
    )

    expect do
      described_class.perform_now(
        channel.id,
        { 'keyId' => 'WA_BACKFILL_STALE_10D', 'remoteJid' => '15559990000@s.whatsapp.net', 'fromMe' => true, 'status' => 'SERVER_ACK' },
        1
      )
    end.not_to have_enqueued_job(described_class)

    expect(channel.inbox.messages.find_by(source_id: 'WA_BACKFILL_STALE_10D')).to be_nil
    expect(channel.inbox.conversations.count).to eq(1)
  end

  it 'rejects provider messages with missing messageTimestamp without importing or retrying' do
    expect(provider_service).to receive(:fetch_message_by_source_id).and_return(
      {
        'key' => { 'id' => 'WA_BACKFILL_NO_TS', 'remoteJid' => '15559990001@s.whatsapp.net', 'fromMe' => true },
        'message' => { 'conversation' => 'No timestamp' }
      }
    )

    expect do
      described_class.perform_now(
        channel.id,
        { 'keyId' => 'WA_BACKFILL_NO_TS', 'remoteJid' => '15559990001@s.whatsapp.net', 'fromMe' => true, 'status' => 'SERVER_ACK' },
        1
      )
    end.not_to have_enqueued_job(described_class)

    expect(channel.inbox.messages.find_by(source_id: 'WA_BACKFILL_NO_TS')).to be_nil
  end

  it 'rejects provider messages predating channel.created_at while allowing fresh echoes when channel.created_at is nil' do
    channel.update!(created_at: 2.minutes.ago)
    expect(provider_service).to receive(:fetch_message_by_source_id).and_return(
      {
        'key' => { 'id' => 'WA_BACKFILL_PRE_CHANNEL', 'remoteJid' => '15559990002@s.whatsapp.net', 'fromMe' => true },
        'messageTimestamp' => 5.minutes.ago.to_i,
        'message' => { 'conversation' => 'Before channel existed' }
      }
    )

    described_class.perform_now(
      channel.id,
      { 'keyId' => 'WA_BACKFILL_PRE_CHANNEL', 'remoteJid' => '15559990002@s.whatsapp.net', 'fromMe' => true, 'status' => 'READ' }
    )
    expect(channel.inbox.messages.find_by(source_id: 'WA_BACKFILL_PRE_CHANNEL')).to be_nil

    allow(channel).to receive(:created_at).and_return(nil)
    fresh_ts = 2.minutes.ago.to_i
    expect(provider_service).to receive(:fetch_message_by_source_id).and_return(
      {
        'key' => { 'id' => 'WA_BACKFILL_NIL_CHANNEL_TS', 'remoteJid' => '15551234567@s.whatsapp.net', 'fromMe' => true },
        'messageTimestamp' => fresh_ts,
        'message' => { 'conversation' => 'Fresh phone echo' }
      }
    )

    described_class.perform_now(
      channel.id,
      { 'keyId' => 'WA_BACKFILL_NIL_CHANNEL_TS', 'remoteJid' => '15551234567@s.whatsapp.net', 'fromMe' => true, 'status' => 'READ' }
    )
    persisted = channel.inbox.messages.find_by!(source_id: 'WA_BACKFILL_NIL_CHANNEL_TS')
    expect(persisted.created_at.to_i).to eq(fresh_ts)
    expect(persisted.content_attributes['external_created_at']).to eq(Time.zone.at(fresh_ts).iso8601)
  end
end
