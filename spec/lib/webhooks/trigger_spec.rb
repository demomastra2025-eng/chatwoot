require 'rails_helper'

describe Webhooks::Trigger do
  include ActiveJob::TestHelper

  subject(:trigger) { described_class }

  let!(:account) { create(:account) }
  let!(:inbox) { create(:inbox, account: account) }
  let!(:conversation) { create(:conversation, inbox: inbox) }
  let!(:message) { create(:message, account: account, inbox: inbox, conversation: conversation) }

  let(:webhook_type) { :api_inbox_webhook }
  let(:url) { 'https://webhook.example.com/events' }
  let(:default_timeout) { 5 }
  let(:webhook_timeout) { default_timeout }

  before do
    ActiveJob::Base.queue_adapter = :test
    allow(GlobalConfig).to receive(:get_value).and_call_original
    allow(GlobalConfig).to receive(:get_value).with('WEBHOOK_TIMEOUT').and_return(webhook_timeout)
    allow(GlobalConfig).to receive(:get_value).with('DEPLOYMENT_ENV').and_return(nil)
  end

  after do
    clear_enqueued_jobs
    clear_performed_jobs
  end

  def expect_safe_fetch(payload:, headers:, error: nil, timeout: webhook_timeout.presence&.to_i&.positive? ? webhook_timeout.to_i : default_timeout)
    expectation = expect(SafeFetch).to receive(:fetch).with(
      url,
      method: :post,
      body: payload.to_json,
      headers: headers,
      open_timeout: timeout,
      read_timeout: timeout,
      validate_content_type: false
    )
    error ? expectation.and_raise(error) : expectation.and_yield(nil)
  end

  describe '#execute' do
    it 'triggers webhook through SafeFetch instead of raw RestClient' do
      payload = { hello: :hello }
      expect(RestClient::Request).not_to receive(:execute)
      expect_safe_fetch(payload: payload, headers: { 'Content-Type' => 'application/json', 'Accept' => 'application/json' })

      trigger.execute(url, payload, webhook_type)
    end

    it 'passes private-network allowlist only for API inbox webhooks' do
      payload = { hello: :hello }

      with_modified_env API_INBOX_WEBHOOK_PRIVATE_NETWORK_ALLOWED_HOSTS: 'internal-webhook.example.com, 10.0.0.5' do
        expect(SafeFetch).to receive(:fetch).with(
          url,
          method: :post,
          body: payload.to_json,
          headers: { 'Content-Type' => 'application/json', 'Accept' => 'application/json' },
          open_timeout: webhook_timeout,
          read_timeout: webhook_timeout,
          validate_content_type: false,
          private_network_allowed_hosts: ['internal-webhook.example.com', '10.0.0.5']
        ).and_yield(nil)

        trigger.execute(url, payload, :api_inbox_webhook)
      end
    end

    it 'normalizes string api_inbox_webhook type for allowlist and message failure handling' do
      payload = { event: 'message_created', conversation: { id: conversation.id }, id: message.id }
      error = SafeFetch::HttpError.new('400 Bad Request')

      with_modified_env API_INBOX_WEBHOOK_PRIVATE_NETWORK_ALLOWED_HOSTS: 'internal-webhook.example.com' do
        expect(SafeFetch).to receive(:fetch).with(
          url,
          method: :post,
          body: payload.to_json,
          headers: { 'Content-Type' => 'application/json', 'Accept' => 'application/json' },
          open_timeout: webhook_timeout,
          read_timeout: webhook_timeout,
          validate_content_type: false,
          private_network_allowed_hosts: ['internal-webhook.example.com']
        ).and_raise(error)

        expect { trigger.execute(url, payload, 'api_inbox_webhook') }.not_to raise_error
        expect(message.reload.status).to eq('failed')
      end
    end

    it 'does not pass private-network allowlist for account webhooks' do
      payload = { hello: :hello }

      with_modified_env API_INBOX_WEBHOOK_PRIVATE_NETWORK_ALLOWED_HOSTS: 'internal-webhook.example.com' do
        expect_safe_fetch(payload: payload, headers: { 'Content-Type' => 'application/json', 'Accept' => 'application/json' })

        trigger.execute(url, payload, :account_webhook)
      end
    end

    it 'raises retryable API inbox errors without failing a message immediately' do
      payload = { event: 'message_created', conversation: { id: conversation.id }, id: message.id }
      error = SafeFetch::HttpError.new('500 Internal Server Error')
      expect_safe_fetch(payload: payload, headers: { 'Content-Type' => 'application/json', 'Accept' => 'application/json' }, error: error)

      expect { trigger.execute(url, payload, webhook_type) }.to raise_error(Webhooks::Trigger::RetryableError) do |raised|
        expect(raised.status).to eq(500)
      end
      expect(message.reload.status).to eq('sent')
    end

    it 'retries API inbox network failures' do
      payload = { event: 'message_updated', conversation: { id: conversation.id }, id: message.id }
      error = SafeFetch::FetchError.new('network failure')
      expect_safe_fetch(payload: payload, headers: { 'Content-Type' => 'application/json', 'Accept' => 'application/json' }, error: error)

      expect { trigger.execute(url, payload, webhook_type) }.to raise_error(Webhooks::Trigger::RetryableError) do |raised|
        expect(raised.status).to be_nil
      end
      expect(message.reload.status).to eq('sent')
    end

    it 'retries CRM automation on a network timeout and treats an authorization error as permanent' do
      payload = { event: 'automation_event.deal_stage_changed' }
      headers = { 'Content-Type' => 'application/json', 'Accept' => 'application/json' }
      expect_safe_fetch(payload: payload, headers: headers, error: Net::ReadTimeout.new)
      expect_safe_fetch(payload: payload, headers: headers, error: SafeFetch::HttpError.new('403 Forbidden'))

      expect { trigger.execute(url, payload, :crm_automation_webhook) }.to raise_error(Webhooks::Trigger::RetryableError)
      expect(Rails.logger).to receive(:warn).with(/"outcome":"permanent_error".*"http_status":403/)
      trigger.execute(url, payload, :crm_automation_webhook)
    end

    context 'when webhook type is account webhook' do
      let(:webhook_type) { :account_webhook }
      let!(:pending_conversation) { create(:conversation, inbox: inbox, status: :pending, account: account) }
      let!(:pending_message) do
        create(:message, account: account, inbox: inbox, conversation: pending_conversation, skip_runtime_events: true)
      end
      let(:json_headers) { { 'Content-Type' => 'application/json', 'Accept' => 'application/json' } }

      it 'retries handoffs on SafeFetch::FetchError and direct Net timeout errors without changing message status' do
        payload = { event: 'conversation_bot_handoff', id: pending_message.id }
        network_errors = [
          SafeFetch::FetchError.new('Net::ReadTimeout with #<TCPSocket>'),
          Net::ReadTimeout.new('read timed out'),
          Net::OpenTimeout.new('open timed out')
        ]

        network_errors.each do |error|
          expect_safe_fetch(payload: payload, headers: json_headers, error: error)

          expect { trigger.execute(url, payload, webhook_type) }.to raise_error(Webhooks::Trigger::RetryableError) do |raised|
            expect(raised.status).to be_nil
          end
        end

        expect(pending_message.reload.status).to eq('sent')
        expect(pending_conversation.reload.status).to eq('pending')
      end

      it 'retries handoffs on transient HTTP 408, 425, 429, and 5xx statuses without changing message status' do
        payload = { event: 'conversation_bot_handoff', id: pending_message.id }
        retryable_statuses = [408, 425, 429, 500, 502, 503, 504]

        retryable_statuses.each do |status|
          error = SafeFetch::HttpError.new("#{status} Transient Error")
          expect_safe_fetch(payload: payload, headers: json_headers, error: error)

          expect { trigger.execute(url, payload, webhook_type) }.to raise_error(Webhooks::Trigger::RetryableError) do |raised|
            expect(raised.status).to eq(status)
          end
        end

        expect(pending_message.reload.status).to eq('sent')
      end

      it 'does not retry transient network or HTTP errors for ordinary account events' do
        payload = { event: 'message_created', id: pending_message.id }
        errors = [SafeFetch::FetchError.new('network failure'), SafeFetch::HttpError.new('503 Service Unavailable')]
        errors.each do |error|
          expect_safe_fetch(payload: payload, headers: json_headers, error: error)
          expect { trigger.execute(url, payload, webhook_type) }.not_to raise_error
        end

        expect(pending_message.reload.status).to eq('sent')
        expect(pending_conversation.reload.status).to eq('pending')
      end

      it 'fails fast on non-retryable HTTP 4xx errors without changing message or pending conversation' do
        payload = { event: 'message_created', id: pending_message.id }

        [400, 401, 403, 404, 422].each do |status|
          error = SafeFetch::HttpError.new("#{status} Client Error")
          expect_safe_fetch(payload: payload, headers: json_headers, error: error)
          expect(Rails.logger).to receive(:warn).with(/"outcome":"permanent_error".*"http_status":#{status}/)

          expect { trigger.execute(url, payload, webhook_type) }.not_to raise_error
        end

        expect(pending_message.reload.status).to eq('sent')
        expect(pending_conversation.reload.status).to eq('pending')
        expect(Conversations::ActivityMessageJob).not_to have_been_enqueued
      end

      it 'fails fast on invalid or unsafe URL errors and logs invalid webhook URL' do
        payload = { event: 'conversation_bot_handoff', id: pending_message.id }

        [
          SafeFetch::InvalidUrlError.new('invalid url'),
          SafeFetch::UnsafeUrlError.new('localhost is not allowed')
        ].each do |error|
          expect_safe_fetch(payload: payload, headers: json_headers, error: error)
          expect(Rails.logger).to receive(:warn).with(/"outcome":"invalid_url".*"error_class":"#{error.class.name}"/)

          expect { trigger.execute(url, payload, webhook_type) }.not_to raise_error
        end

        expect(pending_message.reload.status).to eq('sent')
      end

      it 'fails fast on other non-transient SafeFetch errors' do
        payload = { event: 'message_created', id: pending_message.id }

        [
          SafeFetch::UnsupportedMethodError.new('unsupported method'),
          SafeFetch::FileTooLargeError.new('response too large')
        ].each do |error|
          expect_safe_fetch(payload: payload, headers: json_headers, error: error)
          expect(Rails.logger).to receive(:warn).with(/"event":"webhook_delivery_failed".*"outcome":"permanent_error"/)

          expect { trigger.execute(url, payload, webhook_type) }.not_to raise_error
        end

        expect(pending_message.reload.status).to eq('sent')
      end

      it 'does not change the message or pending conversation when handle_failure runs after exhaustion' do
        payload = { event: 'message_created', id: pending_message.id }
        error = Webhooks::Trigger::RetryableError.new(status: 503, message: '503 Service Unavailable')

        expect do
          perform_enqueued_jobs { described_class.new(url, payload, 'account_webhook').handle_failure(error) }
        end.not_to(change { pending_message.reload.status })

        expect(pending_conversation.reload.status).to eq('pending')
        expect(Conversations::ActivityMessageJob).not_to have_been_enqueued
      end
    end

    it 'logs a permanent Captain handoff failure without the URL, request or provider detail' do
      secret = 'synthetic-signing-secret'
      payload = { event: 'conversation_bot_handoff', account_id: account.id, conversation: { id: conversation.id } }
      allow(SafeFetch).to receive(:fetch).and_raise(SafeFetch::HttpError, "403 Forbidden #{secret}")
      expected = {
        'event' => 'webhook_delivery_failed', 'webhook_event' => 'conversation_bot_handoff',
        'webhook_type' => 'account_webhook', 'delivery_id' => 'handoff-403', 'account_id' => account.id,
        'conversation_id' => conversation.id, 'outcome' => 'permanent_error', 'error_class' => 'SafeFetch::HttpError', 'http_status' => 403
      }
      expect(Rails.logger).to receive(:warn) { |line| expect(JSON.parse(line)).to eq(expected) }

      trigger.execute("#{url}?token=#{secret}", payload, :account_webhook, secret: secret, delivery_id: 'handoff-403')
      expect(message.reload.status).to eq('sent')
    end

    it 'fails fast for non-retryable API inbox errors' do
      payload = { event: 'message_created', conversation: { id: conversation.id }, id: message.id }
      error = SafeFetch::HttpError.new('400 Bad Request')
      expect_safe_fetch(payload: payload, headers: { 'Content-Type' => 'application/json', 'Accept' => 'application/json' }, error: error)

      expect { trigger.execute(url, payload, webhook_type) }.not_to raise_error
      expect(message.reload.status).to eq('failed')
    end

    it 'does not rewrite an already failed message after a message-updated webhook failure' do
      message.update!(status: :failed, external_error: 'original failure')
      original_updated_at = message.reload.updated_at
      payload = { event: 'message_updated', conversation: { id: conversation.id }, id: message.id }
      error = SafeFetch::HttpError.new('400 Bad Request')

      described_class.new(url, payload, webhook_type).handle_failure(error)

      expect(message.reload.updated_at).to eq(original_updated_at)
      expect(message.external_error).to eq('original failure')
    end

    it 'retries failures for other API inbox events without changing message status' do
      payload = { event: 'conversation_created', conversation: { id: conversation.id }, id: message.id }
      error = SafeFetch::FetchError.new('network failure')
      expect_safe_fetch(payload: payload, headers: { 'Content-Type' => 'application/json', 'Accept' => 'application/json' }, error: error)

      expect { trigger.execute(url, payload, webhook_type) }.to raise_error(Webhooks::Trigger::RetryableError)
      expect(message.reload.status).to eq('sent')
    end
  end

  describe 'request headers' do
    let(:payload) { { event: 'message_created' } }
    let(:body) { payload.to_json }

    it 'sends only JSON content negotiation headers without secret or delivery_id' do
      expect_safe_fetch(payload: payload, headers: { 'Content-Type' => 'application/json', 'Accept' => 'application/json' })

      trigger.execute(url, payload, webhook_type)
    end

    it 'adds canonical delivery and its compatible legacy alias' do
      expect_safe_fetch(
        payload: payload,
        headers: { 'Content-Type' => 'application/json', 'Accept' => 'application/json',
                   'X-OneLink-Delivery' => 'test-uuid', 'X-Chatwoot-Delivery' => 'test-uuid' }
      )

      trigger.execute(url, payload, webhook_type, delivery_id: 'test-uuid')
    end

    it 'adds X-Chatwoot-Timestamp and X-Chatwoot-Signature headers with timestamp.body HMAC' do
      secret = '[REDACTED]'
      expect(SafeFetch).to receive(:fetch) do |_url, options|
        headers = options[:headers]
        ts = headers['X-Chatwoot-Timestamp']
        expect(ts).to match(/\A\d+\z/)
        expected_sig = "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', secret, "#{ts}.#{body}")}"
        wrong_sig = "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', secret, body)}"
        expect(headers['X-Chatwoot-Signature']).to eq(expected_sig)
        expect(headers['X-Chatwoot-Signature']).not_to eq(wrong_sig)
        expect(headers['X-OneLink-Timestamp']).to eq(ts)
        expect(headers['X-OneLink-Signature']).to eq(expected_sig)
      end.and_yield(nil)

      trigger.execute(url, payload, webhook_type, secret: secret)
    end

    it 'includes delivery, timestamp, and signature together' do
      expect(SafeFetch).to receive(:fetch) do |_url, options|
        headers = options[:headers]
        expect(headers['X-Chatwoot-Delivery']).to eq('abc-123')
        expect(headers['X-OneLink-Delivery']).to eq('abc-123')
        expect(headers['X-Chatwoot-Timestamp']).to be_present
        expect(headers['X-Chatwoot-Signature']).to start_with('sha256=')
      end.and_yield(nil)

      trigger.execute(url, payload, webhook_type, secret: '[REDACTED]', delivery_id: 'abc-123')
    end

    it 'retires legacy headers without changing the signed body' do
      with_modified_env('ONELINK_LEGACY_EXTERNAL_HEADERS_ENABLED' => 'false') do
        expect(SafeFetch).to receive(:fetch) do |_url, options|
          headers = options[:headers]
          expect(options[:body]).to eq(body)
          expect(headers['X-OneLink-Delivery']).to eq('test-delivery')
          expect(headers['X-OneLink-Signature']).to eq(
            "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', 'test-secret', "#{headers['X-OneLink-Timestamp']}.#{body}")}"
          )
          expect(headers.keys.grep(/Chatwoot/i)).to be_empty
        end.and_yield(nil)
        trigger.execute(url, payload, webhook_type, secret: 'test-secret', delivery_id: 'test-delivery')
      end
    end
  end

  context 'when webhook timeout configuration is blank' do
    let(:webhook_timeout) { nil }

    it 'falls back to default timeout' do
      payload = { hello: :hello }
      expect_safe_fetch(payload: payload, headers: { 'Content-Type' => 'application/json', 'Accept' => 'application/json' }, timeout: default_timeout)

      trigger.execute(url, payload, webhook_type)
    end
  end

  context 'when webhook timeout configuration is invalid' do
    let(:webhook_timeout) { -1 }

    it 'falls back to default timeout' do
      payload = { hello: :hello }
      expect_safe_fetch(payload: payload, headers: { 'Content-Type' => 'application/json', 'Accept' => 'application/json' }, timeout: default_timeout)

      trigger.execute(url, payload, webhook_type)
    end
  end
end
