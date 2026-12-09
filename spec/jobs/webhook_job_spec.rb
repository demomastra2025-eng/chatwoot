require 'rails_helper'

RSpec.describe WebhookJob do
  include ActiveJob::TestHelper

  subject(:job) { described_class.perform_later(url, payload, webhook_type) }

  let(:url) { 'https://one-link.kz' }
  let(:payload) { { name: 'test' } }
  let(:webhook_type) { :account_webhook }

  it 'queues the job' do
    expect { job }.to have_enqueued_job(described_class)
      .with(url, payload, webhook_type)
      .on_queue('medium')
  end

  it 'executes perform with default webhook type' do
    expect(Webhooks::Trigger).to receive(:execute).with(url, payload, webhook_type, secret: nil, delivery_id: nil)
    perform_enqueued_jobs { job }
  end

  context 'with account webhook deliveries' do
    let!(:account) { create(:account) }
    let!(:inbox) { create(:inbox, account: account) }
    let!(:conversation) { create(:conversation, inbox: inbox) }
    let!(:message) { create(:message, account: account, inbox: inbox, conversation: conversation) }
    let(:handoff_payload) { { event: 'conversation_bot_handoff', account_id: account.id, conversation: { id: conversation.id } } }

    it 'retries a handoff up to 5 times and does not mutate message status on exhaustion' do
      expect(SafeFetch).to receive(:fetch).exactly(5).times.and_raise(SafeFetch::FetchError.new('Net::ReadTimeout'))
      expect(Rails.logger).to receive(:warn).with(/"outcome":"retries_exhausted".*"error_class":"SafeFetch::FetchError"/).once

      perform_enqueued_jobs do
        described_class.perform_later(url, handoff_payload.merge(id: message.id), :account_webhook, delivery_id: 'd-exhaust')
      end

      expect(message.reload.status).to eq('sent')
    end

    it 'retries a handoff and uses the original delivery id on both attempts' do
      webhook = create(:webhook, account: account, url: url, subscriptions: ['conversation_bot_handoff'])
      deliveries = []
      expect(SafeFetch).to receive(:fetch).twice do |_url, **options|
        deliveries << options[:headers]['X-OneLink-Delivery']
        raise SafeFetch::HttpError, '429 Too Many Requests' if deliveries.one?
      end.and_yield(nil)
      expect(Rails.logger).not_to receive(:warn).with(/webhook_delivery_failed/)

      perform_enqueued_jobs do
        described_class.perform_later(url, handoff_payload, :account_webhook, delivery_id: 'handoff-retry', webhook_id: webhook.id)
      end

      expect(deliveries).to eq(%w[handoff-retry handoff-retry])
    end

    it 'succeeds on a retry attempt while preserving X-OneLink-Delivery and recomputing timestamp and signature' do
      webhook = create(:webhook, account: account, url: url, subscriptions: ['conversation_bot_handoff'])
      secret = webhook.secret
      attempts = 0
      captured_headers = []
      timestamps = [Time.zone.at(1_700_000_001), Time.zone.at(1_700_000_005), Time.zone.at(1_700_000_015)]

      allow(Time).to receive(:now).and_wrap_original do |original, *args|
        args.empty? && attempts < timestamps.length ? timestamps[attempts] : original.call(*args)
      end

      expect(SafeFetch).to receive(:fetch).exactly(3).times do |_target_url, **options|
        attempts += 1
        captured_headers << options[:headers]
        raise SafeFetch::HttpError, '503 Service Unavailable' if attempts == 1
        raise SafeFetch::FetchError, 'Net::ReadTimeout' if attempts == 2
      end.and_yield(nil)

      perform_enqueued_jobs do
        described_class.perform_later(url, handoff_payload, :account_webhook, webhook_id: webhook.id, delivery_id: 'delivery-retry-1')
      end

      expect(captured_headers.pluck('X-OneLink-Delivery')).to eq(['delivery-retry-1'] * 3)
      expect(captured_headers.pluck('X-OneLink-Timestamp')).to eq(%w[1700000001 1700000005 1700000015])
      body = handoff_payload.to_json
      expected_signatures = %w[1700000001 1700000005 1700000015].map do |ts|
        "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', secret, "#{ts}.#{body}")}"
      end
      expect(captured_headers.pluck('X-OneLink-Signature')).to eq(expected_signatures)
    end

    it 'resigns a serialized legacy account job and keeps ordinary message delivery to one attempt' do
      payload = { event: 'message_created', account_id: account.id }
      webhook = create(:webhook, account: account, url: url, subscriptions: ['message_created'])
      legacy_secret = 'synthetic-previous-signing-secret'
      serialized = described_class.new(url, payload, :account_webhook, secret: legacy_secret, delivery_id: 'legacy').serialize
      expect(serialized.to_json).not_to include(legacy_secret)
      serialized['arguments'].last['secret'] = legacy_secret
      allow(SafeFetch).to receive(:fetch) do |_url, **options|
        timestamp = options[:headers].fetch('X-OneLink-Timestamp')
        expected = OpenSSL::HMAC.hexdigest('SHA256', webhook.secret, "#{timestamp}.#{options[:body]}")
        expect(options[:headers]).to include('X-OneLink-Signature' => "sha256=#{expected}", 'X-OneLink-Delivery' => 'legacy')
        raise SafeFetch::HttpError, '503 Service Unavailable'
      end

      expect { ActiveJob::Base.execute(serialized) }.not_to have_enqueued_job(described_class)

      expect(serialized.to_json).not_to include(legacy_secret)
      expect(SafeFetch).to have_received(:fetch).once
    end

    it 'skips a signed job when its webhook no longer belongs to the payload account or URL' do
      other_webhook = create(:webhook, account: create(:account), url: url, subscriptions: ['message_created'])
      webhook = create(:webhook, account: account, url: 'https://example.com/changed', subscriptions: ['message_created'])
      payload = { event: 'message_created', account_id: account.id }
      expect(Webhooks::Trigger).not_to receive(:execute)

      [other_webhook.id, webhook.id].each do |webhook_id|
        described_class.perform_now(url, payload, :account_webhook, webhook_id: webhook_id)
      end
    end

    it 'does not sign CRM automation using a webhook from another account or fall back to unsigned delivery' do
      other_webhook = create(:webhook, account: create(:account), url: url, subscriptions: ['message_created'])
      payload = { event: 'automation_event.deal_stage_changed', account: { id: account.id } }
      allow(Webhooks::Trigger).to receive(:execute)

      described_class.perform_now(url, payload, :crm_automation_webhook, webhook_id: other_webhook.id)
      described_class.perform_now(url, payload, :crm_automation_webhook)

      expect(Webhooks::Trigger).not_to have_received(:execute)
    end

    it 'retries a signed CRM automation after 503 with the same delivery ID and a fresh signature' do
      webhook = create(:webhook, account: account, url: url, subscriptions: ['message_created'])
      crm_payload = { event: 'automation_event.deal_stage_changed', account: { id: account.id } }
      attempts = []
      allow(Resolv).to receive(:getaddresses).with(URI(url).host).and_return(['93.184.216.34'])
      stub_request(:post, url).to_return do |request|
        attempts << request
        { status: attempts.one? ? 503 : 200 }
      end

      first_attempt = Time.current.change(usec: 0)
      second_attempt = first_attempt + 10.seconds
      travel_to(first_attempt) do
        described_class.perform_later(url, crm_payload, :crm_automation_webhook, webhook_id: webhook.id, delivery_id: 'crm-delivery')
        perform_enqueued_jobs(only: described_class, at: Time.current)
        expect(described_class).to have_been_enqueued.exactly(:once)
      end
      travel_to(second_attempt) { perform_enqueued_jobs(only: described_class, at: Time.current) }

      expect(attempts.size).to eq(2)
      expect(attempts.map(&:body)).to eq([crm_payload.to_json] * 2)
      attempts.zip([first_attempt, second_attempt]).each do |request, time|
        timestamp = time.to_i.to_s
        signature = OpenSSL::HMAC.hexdigest('SHA256', webhook.secret, "#{timestamp}.#{request.body}")
        expect(request.headers.transform_keys(&:downcase)).to include(
          'x-onelink-delivery' => 'crm-delivery', 'x-onelink-timestamp' => timestamp, 'x-onelink-signature' => "sha256=#{signature}"
        )
      end
      expect(described_class).not_to have_been_enqueued
    end

    it 'defaults webhook_type to :account_webhook on exhaustion when positional webhook_type is omitted with kwargs' do
      retryable_error = Webhooks::Trigger::RetryableError.new(status: 503, message: '503 Service Unavailable')
      expect(Webhooks::Trigger).to receive(:execute).with(
        url,
        payload,
        :account_webhook,
        secret: nil,
        delivery_id: 'd-1'
      ).exactly(5).times.and_raise(retryable_error)

      trigger_instance = instance_double(Webhooks::Trigger, handle_failure: true)
      expect(Webhooks::Trigger).to receive(:new).with(
        url,
        payload,
        :account_webhook,
        delivery_id: 'd-1'
      ).and_return(trigger_instance)
      expect(trigger_instance).to receive(:handle_failure).with(instance_of(Webhooks::Trigger::RetryableError)).once

      perform_enqueued_jobs do
        described_class.perform_later(url, payload, delivery_id: 'd-1')
      end
    end

    it 'does not treat payload keys as kwargs when called with only url and payload' do
      payload_with_delivery_key = { event: 'automation_event.test', delivery_id: 'payload-only', secret: 'payload-secret' }
      retryable_error = Webhooks::Trigger::RetryableError.new(status: 502, message: '502 Bad Gateway')
      expect(Webhooks::Trigger).to receive(:execute).with(
        url,
        payload_with_delivery_key,
        :account_webhook,
        secret: nil,
        delivery_id: nil
      ).exactly(5).times.and_raise(retryable_error)

      trigger_instance = instance_double(Webhooks::Trigger, handle_failure: true)
      expect(Webhooks::Trigger).to receive(:new).with(
        url,
        payload_with_delivery_key,
        :account_webhook,
        delivery_id: nil
      ).and_return(trigger_instance)
      expect(trigger_instance).to receive(:handle_failure).with(instance_of(Webhooks::Trigger::RetryableError)).once

      perform_enqueued_jobs do
        described_class.perform_later(url, payload_with_delivery_key)
      end
    end

    it 'unpacks string-keyed kwargs safely on retry exhaustion' do
      extracted = described_class.send(
        :extract_trigger_arguments,
        [url, payload, { 'secret' => 'str-secret', 'delivery_id' => 'd-str' }]
      )

      expect(extracted).to eq([url, payload, :account_webhook, { delivery_id: 'd-str' }])
    end
  end

  it 'removes legacy ActiveJob and Sidekiq argument snapshots from Sentry events' do
    legacy_secret = 'synthetic-previous-signing-secret'
    sidekiq_context = { 'wrapped' => 'WebhookJob', 'args' => [legacy_secret], :jobstr => legacy_secret, 'jid' => 'test-job' }
    event = Struct.new(:contexts, :extra).new(
      { sidekiq: sidekiq_context },
      { active_job: 'WebhookJob', arguments: [legacy_secret] }
    )

    SentryWebhookJobPrivacy.redact_arguments!(event)

    expect(event.contexts[:sidekiq]).to eq('wrapped' => 'WebhookJob', 'jid' => 'test-job')
    expect(event.extra).to eq(active_job: 'WebhookJob')
  end

  context 'with custom webhook type' do
    let(:webhook_type) { :api_inbox_webhook }

    it 'executes perform with inbox webhook type' do
      expect(Webhooks::Trigger).to receive(:execute).with(url, payload, webhook_type, secret: nil, delivery_id: nil)
      perform_enqueued_jobs { job }
    end

    it 'does not serialize the old or the current signing secret when an existing inbox job retries' do
      channel = create(:channel_api, webhook_url: url)
      payload = { event: 'message_created', account_id: channel.account_id, inbox: { id: channel.inbox.id } }
      legacy_secret = 'synthetic-previous-signing-secret'
      serialized = described_class.new(url, payload, webhook_type, secret: legacy_secret, delivery_id: 'legacy-inbox').serialize
      serialized['arguments'].last['secret'] = legacy_secret
      allow(SafeFetch).to receive(:fetch).and_raise(SafeFetch::HttpError, '503 Service Unavailable')

      expect { ActiveJob::Base.execute(serialized) }.to have_enqueued_job(described_class).exactly(:once)

      expect(serialized.to_json).not_to include(legacy_secret)
      expect(enqueued_jobs.last.to_json).not_to include(legacy_secret, channel.secret)
      expect(SafeFetch).to have_received(:fetch).once
    end

    it 'retries transient failures and handles failure after retries are exhausted' do
      channel = create(:channel_api, webhook_url: url)
      payload = { event: 'message_created', account_id: channel.account_id, inbox: { id: channel.inbox.id } }
      retryable_error = Webhooks::Trigger::RetryableError.new(status: 500, message: '500 Internal Server Error')
      expect(Webhooks::Trigger).to receive(:execute).with(
        url,
        payload,
        webhook_type,
        secret: channel.secret,
        delivery_id: 'delivery-1'
      ).exactly(5).times.and_raise(retryable_error)
      trigger_instance = instance_double(Webhooks::Trigger, handle_failure: true)
      expect(Webhooks::Trigger).to receive(:new).with(
        url,
        payload,
        webhook_type,
        delivery_id: 'delivery-1'
      ).and_return(trigger_instance)

      expect(trigger_instance).to receive(:handle_failure).with(instance_of(Webhooks::Trigger::RetryableError)).once

      perform_enqueued_jobs do
        described_class.perform_later(
          url,
          payload,
          webhook_type,
          webhook_id: channel.id,
          delivery_id: 'delivery-1'
        )
      end
    end

    it 'marks api_inbox_webhook message failed only after retries are exhausted' do
      account = create(:account)
      inbox = create(:inbox, account: account)
      conversation = create(:conversation, inbox: inbox)
      message = create(:message, account: account, inbox: inbox, conversation: conversation)
      message_payload = { event: 'message_created', conversation: { id: conversation.id }, id: message.id }

      expect(SafeFetch).to receive(:fetch).exactly(5).times.and_raise(SafeFetch::HttpError.new('503 Service Unavailable'))

      perform_enqueued_jobs do
        described_class.perform_later(url, message_payload, :api_inbox_webhook, delivery_id: 'api-exhaust')
      end

      expect(message.reload.status).to eq('failed')
    end
  end
end
