require 'rails_helper'

describe Whatsapp::Providers::WhatsappCloudService do
  subject(:service) { described_class.new(whatsapp_channel: whatsapp_channel) }

  let(:api_version) { 'v25.0' }
  let(:conversation) { create(:conversation, inbox: whatsapp_channel.inbox) }
  let(:whatsapp_channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false) }

  let(:message) do
    create(:message, conversation: conversation, message_type: :outgoing, content: 'test', inbox: whatsapp_channel.inbox, source_id: 'external_id')
  end

  let(:message_with_reply) do
    create(:message, conversation: conversation, message_type: :outgoing, content: 'reply', inbox: whatsapp_channel.inbox,
                     content_attributes: { in_reply_to: message.id })
  end

  let(:response_headers) { { 'Content-Type' => 'application/json' } }
  let(:whatsapp_response) { { messages: [{ id: 'message_id' }] } }

  before do
    allow(GlobalConfigService).to receive(:load).with('WHATSAPP_API_VERSION', 'v25.0').and_return(api_version)
    allow(GlobalConfigService).to receive(:load).with('WHATSAPP_APP_SECRET', '').and_return('')
    stub_request(:get, "https://graph.facebook.com/#{api_version}/123456789/message_templates")
  end

  [131_016, 130_429].each do |code|
    it "does not retry a pre-visit message after the visit starts (provider error #{code})" do
      starts_at = 10.minutes.from_now.change(usec: 0)
      appointment = create(:scheduling_appointment, account: conversation.account, starts_at: starts_at, ends_at: starts_at + 30.minutes)
      rule = build(:automation_rule, account: conversation.account, event_name: 'appointment_created')
      rule.save!(validate: false)
      touch = create(:reminder, account: conversation.account, touch_conversation: conversation, remindable: appointment,
                                status: :completed, scheduled_at: Time.current)
      touch.mark_automation_provenance!(rule)
      conversation.contact_inbox.update!(source_id: '77015550101')
      create(:message, conversation: conversation, inbox: whatsapp_channel.inbox, message_type: :incoming, sender: conversation.contact)
      message.update!(source_id: nil, additional_attributes: { 'touch_id' => touch.id })
      touch.mark_delivery_materialized!(message.id)
      provider_request = stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
                         .to_return(status: 503, headers: response_headers, body: { error: { code: code, message: 'Try again' } }.to_json)

      travel_to(starts_at - 1.second) do
        expect { SendReplyJob.perform_now(message.id) }.to have_enqueued_job(SendReplyJob).with(message.id)
      end
      touch.mark_delivery_dispatched!(message.id, stage: 'retry_scheduled')
      retry_at = Time.zone.parse(message.reload.content_attributes.fetch('whatsapp_cloud_send_retry_next_at'))

      travel_to(retry_at) { SendReplyJob.perform_now(message.id) }

      expect(provider_request).to have_been_requested.once
      expect(message.reload).to have_attributes(status: 'failed', external_error: Reminders::StaleAppointmentNoticePolicy::STARTED_REASON)
      expect(touch.reload).to be_cancelled
    end
  end

  describe '#send_message' do
    context 'when called' do
      it 'calls message endpoints for normal messages' do
        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .with(
            body: {
              messaging_product: 'whatsapp',
              recipient_type: 'individual',
              to: '+123456789',
              text: { body: message.content },
              type: 'text'
            }.to_json
          )
          .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)
        expect(service.send_message('+123456789', message)).to eq 'message_id'
      end

      it 'sends a structured location message instead of falling back to text' do
        message.update!(
          content_attributes: {
            whatsapp_payload: {
              type: 'location',
              location: { latitude: 51.1694, longitude: 71.4491, name: 'OneLink HQ', address: 'Astana' }
            }
          }
        )
        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .with(
            body: {
              messaging_product: 'whatsapp',
              recipient_type: 'individual',
              to: '+123456789',
              location: {
                latitude: 51.1694,
                longitude: 71.4491,
                name: 'OneLink HQ',
                address: 'Astana'
              },
              type: 'location'
            }.to_json
          )
          .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

        expect(service.send_message('+123456789', message)).to eq 'message_id'
      end

      it 'sends a structured contacts message' do
        recipient = '+15550001111'
        message.update!(
          content_attributes: {
            whatsapp_payload: {
              type: 'contacts',
              contacts: [{
                name: { formatted_name: 'Ada Lovelace', first_name: 'Ada' },
                phones: [{ phone: recipient, type: 'mobile', wa_id: '15550001111' }]
              }]
            }
          }
        )
        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .with(
            body: {
              messaging_product: 'whatsapp',
              recipient_type: 'individual',
              to: recipient,
              contacts: [{
                name: { formatted_name: 'Ada Lovelace', first_name: 'Ada' },
                phones: [{ phone: recipient, type: 'mobile', wa_id: '15550001111' }]
              }],
              type: 'contacts'
            }.to_json
          )
          .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

        expect(service.send_message(recipient, message)).to eq 'message_id'
      end

      it 'sends a reaction only for a target in the same conversation' do
        recipient = '+15550001111'
        target = create(
          :message,
          conversation: conversation,
          inbox: whatsapp_channel.inbox,
          account: conversation.account,
          message_type: 'incoming',
          source_id: 'wamid.REACTION_TARGET'
        )
        message.update!(
          content_attributes: {
            whatsapp_payload: {
              type: 'reaction',
              reaction: { message_id: target.source_id, emoji: '👍' }
            }
          }
        )
        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .with(
            body: {
              messaging_product: 'whatsapp',
              recipient_type: 'individual',
              to: recipient,
              reaction: { message_id: 'wamid.REACTION_TARGET', emoji: '👍' },
              type: 'reaction'
            }.to_json
          )
          .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

        expect(service.send_message(recipient, message)).to eq 'message_id'
      end

      it 'sends an interactive CTA URL message' do
        recipient = '+15550001111'
        message.update!(
          content_attributes: {
            whatsapp_payload: {
              type: 'cta_url',
              cta_url: {
                body: 'Tap the button below.',
                display_text: 'Open',
                url: 'https://example.com/action'
              }
            }
          }
        )
        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .with(
            body: {
              messaging_product: 'whatsapp',
              recipient_type: 'individual',
              to: recipient,
              interactive: {
                type: 'cta_url',
                body: { text: 'Tap the button below.' },
                action: {
                  name: 'cta_url',
                  parameters: { display_text: 'Open', url: 'https://example.com/action' }
                }
              },
              type: 'interactive'
            }.to_json
          )
          .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

        expect(service.send_message(recipient, message)).to eq 'message_id'
      end

      it 'uses recipient without to when the destination is a BSUID' do
        bsuid = 'US.13491208655302741918'
        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .with(
            body: {
              messaging_product: 'whatsapp',
              recipient_type: 'individual',
              recipient: bsuid,
              text: { body: message.content },
              type: 'text'
            }.to_json
          )
          .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

        expect(service.send_message(bsuid, message)).to eq 'message_id'
      end

      it 'calls message endpoints for a reply to messages' do
        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .with(
            body: {
              messaging_product: 'whatsapp',
              recipient_type: 'individual',
              context: {
                message_id: message.source_id
              },
              to: '+123****6789',
              text: { body: message_with_reply.content },
              type: 'text'
            }.to_json
          )
          .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)
        expect(service.send_message('+123****6789', message_with_reply)).to eq 'message_id'
      end

      it 'marks the channel for reauthorization when Meta returns an invalid token error' do
        allow(Meta::AuthorizationHealthCheckService).to receive(:new)
          .with(whatsapp_channel)
          .and_return(instance_double(Meta::AuthorizationHealthCheckService, healthy?: false))

        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .to_return(
            status: 401,
            body: {
              error: {
                message: 'Error validating access token: Session has expired',
                type: 'OAuthException',
                code: 190,
                fbtrace_id: 'trace-190'
              }
            }.to_json,
            headers: response_headers
          )

        expect(service.send_message('+123****6789', message)).to be_nil

        expect(message.reload.status).to eq('failed')
        expect(message.external_error).to include('Error validating access token')
        expect(whatsapp_channel.reload.reauthorization_required?).to be(true)
        expect(whatsapp_channel.provider_config).to include(
          'authorization_status' => 'reauthorization_required',
          'authorization_error' => hash_including(
            'code' => 190,
            'type' => 'OAuthException',
            'message' => include('Error validating access token')
          )
        )
      end

      it 'schedules a retry and keeps the message pending when Meta returns API unknown' do
        message.update!(source_id: nil)

        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .to_return(
            status: 500,
            body: {
              error: {
                message: 'An unknown error has occurred',
                type: 'OAuthException',
                code: 1,
                fbtrace_id: 'trace-1'
              }
            }.to_json,
            headers: response_headers
          )

        freeze_time do
          expect do
            expect(service.send_message('+123****6789', message)).to be_nil
          end.to have_enqueued_job(SendReplyJob).with(message.id).on_queue('outbound_messages').at(15.seconds.from_now)

          expect(Time.zone.parse(message.reload.content_attributes['whatsapp_cloud_send_retry_next_at'])).to eq(15.seconds.from_now)
        end

        expect(message.status).to eq('sent')
        expect(message.external_error).to be_nil
        expect(message.content_attributes).to include(
          'whatsapp_cloud_send_retry_count' => 1,
          'whatsapp_cloud_send_retry_error_code' => 1,
          'whatsapp_cloud_send_retry_error_message' => 'An unknown error has occurred'
        )
      end

      it 'defers the 21st Coexistence message without calling Meta' do
        whatsapp_channel.update!(
          provider_config: whatsapp_channel.provider_config.merge('embedded_signup_flow' => 'coexistence')
        )
        message.update!(source_id: nil)
        allow(Redis::Alfred).to receive(:incr).and_return(21)
        request = stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")

        freeze_time do
          expect do
            expect(service.send_message('+123****6789', message)).to be_nil
          end.to have_enqueued_job(SendReplyJob).with(message.id).on_queue('outbound_messages').at(1.second.from_now)

          expect(Time.zone.parse(message.reload.content_attributes['whatsapp_cloud_send_retry_next_at'])).to eq(1.second.from_now)
        end

        expect(request).not_to have_been_requested
        expect(message.content_attributes['whatsapp_cloud_coexistence_throttled']).to be(true)
      end

      it 'suppresses automatic retries when the provider delivery outcome is unknown' do
        message.update!(source_id: nil)
        request = stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages").to_timeout

        expect do
          expect(service.send_message('+123****6789', message)).to be_nil
        end.not_to have_enqueued_job(SendReplyJob)

        expect(request).to have_been_requested.once
        expect(message.reload).to be_sent
        expect(message.source_id).to be_nil
        expect(message.content_attributes).to include(
          'whatsapp_cloud_delivery_outcome_unknown' => true,
          'whatsapp_cloud_delivery_outcome_error_class' => 'Net::OpenTimeout'
        )

        service.send_message('+123****6789', message)
        expect(request).to have_been_requested.once
      end

      it 'suppresses automatic retries when a successful response has no message acknowledgement' do
        message.update!(source_id: nil)
        request = stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
                  .to_return(status: 200, body: { messages: [] }.to_json, headers: response_headers)

        expect do
          expect(service.send_message('+123****6789', message)).to be_nil
        end.not_to have_enqueued_job(SendReplyJob)

        expect(request).to have_been_requested.once
        expect(message.reload).to be_sent
        expect(message.content_attributes).to include(
          'whatsapp_cloud_delivery_outcome_unknown' => true,
          'whatsapp_cloud_delivery_outcome_error_class' => 'Whatsapp::Providers::BaseService::DeliveryAcknowledgementMissingError'
        )

        service.send_message('+123****6789', message)
        expect(request).to have_been_requested.once
      end

      it 'suppresses a later template send while the delivery outcome remains unknown' do
        message.update!(
          source_id: nil,
          content_attributes: {
            'whatsapp_cloud_delivery_outcome_unknown' => true,
            'whatsapp_cloud_delivery_outcome_unknown_at' => 1.minute.ago.iso8601,
            'whatsapp_cloud_delivery_outcome_error_class' => 'Net::ReadTimeout'
          }
        )
        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

        expect(service.send_template('+123****6789', {}, message)).to be_nil
        expect(a_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")).not_to have_been_made
      end

      it 'uses the bounded transient backoff sequence for official WhatsApp Cloud temporary service errors' do
        retry_cases = [
          [1, 'An unknown error has occurred', 0, 15.seconds],
          [2, 'Service temporarily unavailable', 0, 15.seconds],
          [131_000, 'Message failed to send due to an unknown error.', 0, 15.seconds],
          [131_016, 'A service is temporarily unavailable.', 1, 1.minute],
          [133_004, 'Server is temporarily unavailable.', 2, 3.minutes]
        ]

        freeze_time do
          retry_cases.each_with_index do |(code, error_message, retry_count, expected_delay), index|
            retry_message = create(:message, conversation: conversation, message_type: :outgoing, content: "retry #{index}",
                                             inbox: whatsapp_channel.inbox, source_id: nil,
                                             content_attributes: { 'whatsapp_cloud_send_retry_count' => retry_count })
            stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
              .to_return(
                status: 500,
                body: { error: { message: error_message, type: 'OAuthException', code: code, fbtrace_id: "trace-#{code}" } }.to_json,
                headers: response_headers
              )

            expect do
              expect(service.send_message('+123****6789', retry_message)).to be_nil
            end.to have_enqueued_job(SendReplyJob).with(retry_message.id).on_queue('outbound_messages').at(expected_delay.from_now)

            expect(Time.zone.parse(retry_message.reload.content_attributes['whatsapp_cloud_send_retry_next_at']))
              .to eq(expected_delay.from_now)
            expect(retry_message.content_attributes['whatsapp_cloud_send_retry_count']).to eq(retry_count + 1)
            expect(retry_message.content_attributes['whatsapp_cloud_send_retry_error_code']).to eq(code)
          end
        end
      end

      it 'uses a slower bounded backoff sequence for official WhatsApp Cloud rate-limit errors' do
        rate_limit_cases = [
          [4, 0, 1.minute],
          [17, 1, 3.minutes],
          [341, 2, 10.minutes],
          [80_007, 3, 30.minutes],
          [130_429, 0, 1.minute],
          [131_056, 1, 3.minutes]
        ]

        freeze_time do
          rate_limit_cases.each_with_index do |(code, retry_count, expected_delay), index|
            retry_message = create(:message, conversation: conversation, message_type: :outgoing, content: "throttle #{index}",
                                             inbox: whatsapp_channel.inbox, source_id: nil,
                                             content_attributes: { 'whatsapp_cloud_send_retry_count' => retry_count })
            stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
              .to_return(
                status: 429,
                body: { error: { message: 'Rate limit reached', type: 'OAuthException', code: code, fbtrace_id: "trace-#{code}" } }.to_json,
                headers: response_headers
              )

            expect do
              expect(service.send_message('+123****6789', retry_message)).to be_nil
            end.to have_enqueued_job(SendReplyJob).with(retry_message.id).on_queue('outbound_messages').at(expected_delay.from_now)

            expect(Time.zone.parse(retry_message.reload.content_attributes['whatsapp_cloud_send_retry_next_at']))
              .to eq(expected_delay.from_now)
          end
        end
      end

      it 'marks the message failed after WhatsApp Cloud throttled retries are exhausted' do
        message.update!(
          source_id: nil,
          content_attributes: { 'whatsapp_cloud_send_retry_count' => 4 }
        )

        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .to_return(
            status: 429,
            body: {
              error: {
                message: 'Cloud API message throughput has been reached.',
                type: 'OAuthException',
                code: 130_429,
                fbtrace_id: 'trace-130429'
              }
            }.to_json,
            headers: response_headers
          )

        expect do
          expect(service.send_message('+123****6789', message)).to be_nil
        end.not_to have_enqueued_job(SendReplyJob)

        expect(message.reload.status).to eq('failed')
        expect(message.external_error).to include('Cloud API message throughput has been reached')
      end

      it 'does not retry permanent recipient delivery errors' do
        message.update!(source_id: nil)

        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .to_return(
            status: 400,
            body: {
              error: {
                message: 'Unable to deliver message.',
                type: 'OAuthException',
                code: 131_026,
                fbtrace_id: 'trace-131026'
              }
            }.to_json,
            headers: response_headers
          )

        expect do
          expect(service.send_message('+123****6789', message)).to be_nil
        end.not_to have_enqueued_job(SendReplyJob)

        expect(message.reload.status).to eq('failed')
        expect(message.external_error).to include('Unable to deliver message')
        expect(message.content_attributes).not_to include('whatsapp_cloud_send_retry_count')
      end

      it 'does not retry a transient response when the provider message id is already present' do
        message.update!(source_id: 'wamid.already-sent')

        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .to_return(
            status: 500,
            body: {
              error: {
                message: 'Service temporarily unavailable',
                type: 'OAuthException',
                code: 2,
                fbtrace_id: 'trace-2'
              }
            }.to_json,
            headers: response_headers
          )

        expect do
          expect(service.send_message('+123****6789', message)).to be_nil
        end.not_to have_enqueued_job(SendReplyJob)

        expect(message.reload.status).to eq('failed')
        expect(message.external_error).to include('Service temporarily unavailable')
      end

      it 'marks the message failed after WhatsApp Cloud transient retries are exhausted' do
        message.update!(
          source_id: nil,
          content_attributes: { 'whatsapp_cloud_send_retry_count' => 3 }
        )

        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .to_return(
            status: 500,
            body: {
              error: {
                message: 'Message failed to send due to an unknown error.',
                type: 'OAuthException',
                code: 131_000,
                fbtrace_id: 'trace-131000'
              }
            }.to_json,
            headers: response_headers
          )

        expect do
          expect(service.send_message('+123****6789', message)).to be_nil
        end.not_to have_enqueued_job(SendReplyJob)

        expect(message.reload.status).to eq('failed')
        expect(message.external_error).to include('Message failed to send due to an unknown error')
      end

      it 'clears WhatsApp Cloud transient retry metadata after a successful retry' do
        message.update!(
          source_id: nil,
          content_attributes: {
            'whatsapp_cloud_send_retry_count' => 1,
            'whatsapp_cloud_send_retry_error_code' => 1,
            'whatsapp_cloud_send_retry_error_message' => 'An unknown error has occurred',
            'whatsapp_cloud_send_retry_next_at' => 1.minute.from_now.iso8601,
            'external_error' => 'An unknown error has occurred'
          }
        )

        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

        expect(service.send_message('+123****6789', message)).to eq('message_id')

        expect(message.reload.external_error).to be_nil
        expect(message.content_attributes.keys).not_to include(
          'whatsapp_cloud_send_retry_count',
          'whatsapp_cloud_send_retry_error_code',
          'whatsapp_cloud_send_retry_error_message',
          'whatsapp_cloud_send_retry_next_at'
        )
      end

      it 'calls message endpoints for image attachment message messages' do
        attachment = message.attachments.new(account_id: message.account_id, file_type: :image)
        attachment.file.attach(io: Rails.root.join('spec/assets/avatar.png').open, filename: 'avatar.png', content_type: 'image/png')

        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .with(
            body: hash_including({
                                   messaging_product: 'whatsapp',
                                   recipient_type: 'individual',
                                   to: '+123456789',
                                   type: 'image',
                                   image: WebMock::API.hash_including({ caption: message.content, link: anything })
                                 })
          )
          .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)
        expect(service.send_message('+123456789', message)).to eq 'message_id'
      end

      it 'calls message endpoints for document attachment message messages' do
        attachment = message.attachments.new(account_id: message.account_id, file_type: :file)
        attachment.file.attach(io: Rails.root.join('spec/assets/sample.pdf').open, filename: 'sample.pdf', content_type: 'application/pdf')

        # ref: https://github.com/bblimke/webmock/issues/900
        # reason for Webmock::API.hash_including
        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .with(
            body: hash_including({
                                   messaging_product: 'whatsapp',
                                   recipient_type: 'individual',
                                   to: '+123456789',
                                   type: 'document',
                                   document: WebMock::API.hash_including({ filename: 'sample.pdf', caption: message.content, link: anything })
                                 })
          )
          .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)
        expect(service.send_message('+123456789', message)).to eq 'message_id'
      end
    end
  end

  describe '#mark_message_read' do
    it 'marks an incoming provider message as read through the Messages API' do
      stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
        .with(body: {
          messaging_product: 'whatsapp',
          status: 'read',
          message_id: 'wamid.incoming.1'
        }.to_json)
        .to_return(status: 200, body: { success: true }.to_json, headers: response_headers)

      expect(service.mark_message_read('wamid.incoming.1')).to be(true)
    end
  end

  describe '#send_typing_indicator' do
    it 'marks the latest incoming message read and enables the text typing indicator' do
      stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
        .with(body: {
          messaging_product: 'whatsapp',
          status: 'read',
          message_id: 'wamid.incoming.2',
          typing_indicator: { type: 'text' }
        }.to_json)
        .to_return(status: 200, body: { success: true }.to_json, headers: response_headers)

      expect(service.send_typing_indicator('wamid.incoming.2')).to be(true)
    end

    it 'does not call Meta without an incoming message id' do
      expect(HTTParty).not_to receive(:post)

      expect(service.send_typing_indicator(nil)).to be(false)
    end
  end

  describe 'call action methods' do
    let(:calls_url) { "https://graph.facebook.com/#{api_version}/123456789/calls" }
    let(:messages_url) { "https://graph.facebook.com/#{api_version}/123456789/messages" }

    it 'POSTs pre_accept with an SDP answer' do
      stub_request(:post, calls_url)
        .with(body: {
          messaging_product: 'whatsapp',
          call_id: 'WACALL',
          action: 'pre_accept',
          session: { sdp: 'sdp_answer', sdp_type: 'answer' }
        }.to_json)
        .to_return(status: 200, body: '{}', headers: response_headers)

      expect(service.pre_accept_call('WACALL', 'sdp_answer')).to be true
    end

    it 'POSTs accept with an SDP answer' do
      stub_request(:post, calls_url)
        .with(body: {
          messaging_product: 'whatsapp',
          call_id: 'WACALL',
          action: 'accept',
          session: { sdp: 'sdp_answer', sdp_type: 'answer' }
        }.to_json)
        .to_return(status: 200, body: '{}', headers: response_headers)

      expect(service.accept_call('WACALL', 'sdp_answer')).to be true
    end

    it 'POSTs reject and returns false on Meta failure' do
      stub_request(:post, calls_url)
        .with(body: { messaging_product: 'whatsapp', call_id: 'WACALL', action: 'reject' }.to_json)
        .to_return(status: 400, body: '{}', headers: response_headers)

      expect(service.reject_call('WACALL')).to be false
    end

    it 'POSTs terminate' do
      stub_request(:post, calls_url)
        .with(body: { messaging_product: 'whatsapp', call_id: 'WACALL', action: 'terminate' }.to_json)
        .to_return(status: 200, body: '{}', headers: response_headers)

      expect(service.terminate_call('WACALL')).to be true
    end

    it 'sends a call permission request interactive message' do
      stub_request(:post, messages_url)
        .with(body: hash_including(messaging_product: 'whatsapp', to: '15551234567', type: 'interactive'))
        .to_return(status: 200, body: { messages: [{ id: 'wamid.permission' }] }.to_json, headers: response_headers)

      expect(service.send_call_permission_request('15551234567')).to eq('messages' => [{ 'id' => 'wamid.permission' }])
    end

    it 'initiates outbound calls with connect action and SDP offer' do
      stub_request(:post, calls_url)
        .with(body: {
          messaging_product: 'whatsapp',
          to: '15551234567',
          action: 'connect',
          session: { sdp: 'sdp_offer', sdp_type: 'offer' }
        }.to_json)
        .to_return(status: 200, body: { calls: [{ id: 'wacall_1' }] }.to_json, headers: response_headers)

      expect(service.initiate_call('15551234567', 'sdp_offer')).to eq('calls' => [{ 'id' => 'wacall_1' }])
    end

    it 'maps Meta error 138006 to NoCallPermission' do
      stub_request(:post, calls_url)
        .to_return(status: 400, body: { error: { code: '138006', error_user_msg: 'No call permission' } }.to_json, headers: response_headers)

      expect { service.initiate_call('15551234567', 'sdp_offer') }
        .to raise_error(Whatsapp::CallErrors::NoCallPermission, 'No call permission')
    end

    it 'maps non-permission errors with malformed bodies to CallFailed' do
      stub_request(:post, calls_url)
        .to_return(status: 502, body: '<html>502 Bad Gateway</html>', headers: { 'Content-Type' => 'text/html' })

      expect { service.initiate_call('15551234567', 'sdp_offer') }
        .to raise_error(Whatsapp::CallErrors::CallFailed, 'Failed to initiate call')
    end

    it 'redacts channel credentials from call errors and logs' do
      secret = whatsapp_channel.provider_config['api_key']
      allow(Rails.logger).to receive(:error)
      stub_request(:post, calls_url).to_return(
        status: 400,
        body: { error: { code: '138006', error_user_msg: "access_token=#{secret}" } }.to_json,
        headers: response_headers
      )

      expect { service.initiate_call('15551234567', 'sdp_offer') }
        .to raise_error(Whatsapp::CallErrors::NoCallPermission) { |error|
          expect(error.message).to include('[FILTERED]')
          expect(error.message).not_to include(secret)
        }
      expect(Rails.logger).to have_received(:error).with(a_string_including('[FILTERED]'))
    end
  end

  describe '#send_interactive message' do
    context 'when called' do
      it 'calls message endpoints with button payload when number of items is less than or equal to 3' do
        message = create(:message, message_type: :outgoing, content: 'test',
                                   inbox: whatsapp_channel.inbox, content_type: 'input_select',
                                   content_attributes: {
                                     items: [
                                       { title: 'Burito', value: 'Burito' },
                                       { title: 'Pasta', value: 'Pasta' },
                                       { title: 'Sushi', value: 'Sushi' }
                                     ]
                                   })
        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .with(
            body: {
              messaging_product: 'whatsapp', recipient_type: 'individual', to: '+123456789',
              interactive: {
                type: 'button',
                body: {
                  text: 'test'
                },
                action: {
                  buttons: [
                    { type: 'reply', reply: { id: 'Burito', title: 'Burito' } },
                    { type: 'reply', reply: { id: 'Pasta', title: 'Pasta' } },
                    { type: 'reply', reply: { id: 'Sushi', title: 'Sushi' } }
                  ]
                }
              }, type: 'interactive'
            }.to_json
          ).to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)
        expect(service.send_message('+123456789', message)).to eq 'message_id'
      end

      it 'calls message endpoints with list payload when number of items is greater than 3' do
        items = %w[Burito Pasta Sushi Salad].map { |i| { title: i, value: i } }
        message = create(:message, message_type: :outgoing, content: 'test', inbox: whatsapp_channel.inbox,
                                   content_type: 'input_select', content_attributes: { items: items })

        expected_action = {
          button: I18n.t('conversations.messages.whatsapp.list_button_label'),
          sections: [{ rows: %w[Burito Pasta Sushi Salad].map { |i| { id: i, title: i } } }]
        }

        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .with(
            body: {
              messaging_product: 'whatsapp', recipient_type: 'individual', to: '+123456789',
              interactive: {
                type: 'list',
                body: {
                  text: 'test'
                },
                action: expected_action
              },
              type: 'interactive'
            }.to_json
          ).to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)
        expect(service.send_message('+123456789', message)).to eq 'message_id'
      end
    end
  end

  describe '#send_template' do
    let(:template_info) do
      {
        name: 'test_template',
        namespace: 'test_namespace',
        lang_code: 'en_US',
        parameters: [{ type: 'text', text: 'test' }]
      }
    end

    let(:template_body) do
      {
        messaging_product: 'whatsapp',
        recipient_type: 'individual', # Added recipient_type field
        to: '+123456789',
        type: 'template',
        template: {
          name: template_info[:name],
          language: {
            policy: 'deterministic',
            code: template_info[:lang_code]
          },
          components: template_info[:parameters] # Changed to use parameters directly (enhanced format)
        }
      }
    end

    context 'when called' do
      it 'calls message endpoints with template params for template messages' do
        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .with(
            body: template_body.to_json
          )
          .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

        expect(service.send_template('+123456789', template_info, message)).to eq('message_id')
      end

      it 'uses recipient without to for a BSUID template destination' do
        bsuid = 'US.13491208655302741918'
        stub_request(:post, "https://graph.facebook.com/#{api_version}/123456789/messages")
          .with(body: {
            messaging_product: 'whatsapp', recipient_type: 'individual', recipient: bsuid,
            type: 'template', template: template_body[:template]
          }.to_json)
          .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

        expect(service.send_template(bsuid, template_info, message)).to eq('message_id')
      end
    end
  end

  describe '#sync_templates' do
    context 'when called' do
      it 'updated the message templates' do
        stub_request(:get, "https://graph.facebook.com/#{api_version}/123456789/message_templates")
          .to_return(
            { status: 200, headers: response_headers,
              body: { data: [
                { id: '123456789', name: 'test_template' }
              ], paging: { next: "https://graph.facebook.com/#{api_version}/123456789/message_templates" } }.to_json },
            { status: 200, headers: response_headers,
              body: { data: [
                { id: '123456789', name: 'next_template' }
              ], paging: { next: "https://graph.facebook.com/#{api_version}/123456789/message_templates" } }.to_json },
            { status: 200, headers: response_headers,
              body: { data: [
                { id: '123456789', name: 'last_template' }
              ], paging: { prev: "https://graph.facebook.com/#{api_version}/123456789/message_templates" } }.to_json }
          )

        timstamp = whatsapp_channel.reload.message_templates_last_updated
        expect(subject.sync_templates).to be(true)
        expect(whatsapp_channel.reload.message_templates.first).to eq({ id: '123456789', name: 'test_template' }.stringify_keys)
        expect(whatsapp_channel.reload.message_templates.second).to eq({ id: '123456789', name: 'next_template' }.stringify_keys)
        expect(whatsapp_channel.reload.message_templates.last).to eq({ id: '123456789', name: 'last_template' }.stringify_keys)
        expect(whatsapp_channel.reload.message_templates_last_updated).not_to eq(timstamp)
      end

      it 'clears stale templates when provider returns an empty successful response' do
        whatsapp_channel.update!(message_templates: [{ id: 'stale-template', name: 'stale_template' }])

        stub_request(:get, "https://graph.facebook.com/#{api_version}/123456789/message_templates")
          .to_return(status: 200, headers: response_headers, body: { data: [] }.to_json)

        subject.sync_templates

        expect(whatsapp_channel.reload.message_templates).to eq([])
      end

      it 'updates message_templates_last_updated even when template request fails' do
        stub_request(:get, "https://graph.facebook.com/#{api_version}/123456789/message_templates")
          .to_return(status: 401)

        timstamp = whatsapp_channel.reload.message_templates_last_updated
        subject.sync_templates
        expect(whatsapp_channel.reload.message_templates_last_updated).not_to eq(timstamp)
      end
    end
  end

  describe '#validate_provider_config' do
    context 'when called' do
      it 'returns true if valid' do
        stub_request(:get, "https://graph.facebook.com/#{api_version}/123456789/message_templates")
        expect(subject.validate_provider_config?).to be(true)
        expect(whatsapp_channel.errors.present?).to be(false)
      end

      it 'returns false if invalid' do
        stub_request(:get, "https://graph.facebook.com/#{api_version}/123456789/message_templates").to_return(status: 401)
        expect(subject.validate_provider_config?).to be(false)
      end
    end
  end

  describe 'Ability to configure Base URL' do
    context 'when environment variable WHATSAPP_CLOUD_BASE_URL is not set' do
      it 'uses the default base url' do
        expect(subject.send(:api_base_path)).to eq('https://graph.facebook.com')
      end
    end

    context 'when environment variable WHATSAPP_CLOUD_BASE_URL is set' do
      it 'uses the base url from the environment variable' do
        with_modified_env WHATSAPP_CLOUD_BASE_URL: 'http://test.com' do
          expect(subject.send(:api_base_path)).to eq('http://test.com')
        end
      end
    end
  end

  describe '#handle_error' do
    let(:error_message) { 'Invalid message format' }
    let(:error_response) do
      {
        'error' => {
          'message' => error_message,
          'code' => 100
        }
      }
    end

    let(:error_response_object) do
      instance_double(
        HTTParty::Response,
        body: error_response.to_json,
        parsed_response: error_response
      )
    end

    before do
      allow(Rails.logger).to receive(:error)
    end

    context 'when there is a message' do
      it 'logs error and updates message status' do
        service.instance_variable_set(:@message, message)
        service.send(:handle_error, error_response_object, message)

        expect(message.reload.status).to eq('failed')
        expect(message.reload.external_error).to eq(error_message)
      end
    end

    context 'when error message is blank' do
      let(:error_response_object) do
        instance_double(
          HTTParty::Response,
          body: '{}',
          parsed_response: {}
        )
      end

      it 'logs error but does not update message' do
        service.instance_variable_set(:@message, message)
        service.send(:handle_error, error_response_object, message)

        expect(message.reload.status).not_to eq('failed')
        expect(message.reload.external_error).to be_nil
      end
    end
  end

  describe 'CSAT template methods' do
    let(:mock_csat_template_service) { instance_double(Whatsapp::CsatTemplateService) }
    let(:expected_template_name) { "customer_satisfaction_survey_#{whatsapp_channel.inbox.id}" }
    let(:template_config) do
      {
        name: expected_template_name,
        language: 'en',
        category: 'UTILITY'
      }
    end

    before do
      allow(Whatsapp::CsatTemplateService).to receive(:new)
        .with(whatsapp_channel)
        .and_return(mock_csat_template_service)
    end

    describe '#create_csat_template' do
      it 'delegates to csat_template_service with correct config' do
        allow(mock_csat_template_service).to receive(:create_template)
          .with(template_config)
          .and_return({ success: true, template_id: '123' })

        result = service.create_csat_template(template_config)

        expect(mock_csat_template_service).to have_received(:create_template).with(template_config)
        expect(result).to eq({ success: true, template_id: '123' })
      end
    end

    describe '#delete_csat_template' do
      it 'delegates to csat_template_service with default template name' do
        allow(mock_csat_template_service).to receive(:delete_template)
          .with(expected_template_name)
          .and_return({ success: true })

        result = service.delete_csat_template

        expect(mock_csat_template_service).to have_received(:delete_template).with(expected_template_name)
        expect(result).to eq({ success: true })
      end

      it 'delegates to csat_template_service with custom template name' do
        custom_template_name = 'custom_csat_template'
        allow(mock_csat_template_service).to receive(:delete_template)
          .with(custom_template_name)
          .and_return({ success: true })

        result = service.delete_csat_template(custom_template_name)

        expect(mock_csat_template_service).to have_received(:delete_template).with(custom_template_name)
        expect(result).to eq({ success: true })
      end
    end

    describe '#get_template_status' do
      it 'delegates to csat_template_service with template name' do
        template_name = 'customer_survey_template'
        expected_response = { success: true, template: { status: 'APPROVED' } }
        allow(mock_csat_template_service).to receive(:get_template_status)
          .with(template_name)
          .and_return(expected_response)

        result = service.get_template_status(template_name)

        expect(mock_csat_template_service).to have_received(:get_template_status).with(template_name)
        expect(result).to eq(expected_response)
      end
    end

    describe 'csat_template_service memoization' do
      it 'creates and memoizes the csat_template_service instance' do
        allow(Whatsapp::CsatTemplateService).to receive(:new)
          .with(whatsapp_channel)
          .and_return(mock_csat_template_service)
        allow(mock_csat_template_service).to receive(:get_template_status)
          .and_return({ success: true })

        # Call multiple methods that use the service
        service.get_template_status('test1')
        service.get_template_status('test2')

        # Verify the service was only instantiated once
        expect(Whatsapp::CsatTemplateService).to have_received(:new).once
      end
    end
  end
end
