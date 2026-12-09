require 'rails_helper'

RSpec.describe Whatsapp::TemplateManagementService do
  include ActiveJob::TestHelper

  let(:whatsapp_channel) do
    create(
      :channel_whatsapp,
      provider: 'whatsapp_cloud',
      sync_templates: false,
      validate_provider_config: false
    )
  end
  let(:provider_service) { instance_double(Whatsapp::Providers::WhatsappCloudService) }
  let(:request_builder) { instance_double(Whatsapp::TemplateRequestBuilderService) }
  let(:request_body) do
    {
      name: 'order_update',
      language: 'en',
      category: 'UTILITY',
      components: [
        { type: 'BODY', text: 'Order {{1}} updated', example: { body_text: [['123']] } }
      ]
    }
  end

  before do
    allow(whatsapp_channel).to receive(:provider_service).and_return(provider_service)
    allow(Whatsapp::TemplateRequestBuilderService).to receive(:new).and_return(request_builder)
    allow(request_builder).to receive(:call).and_return(request_body)
  end

  describe '#create_template' do
    it 'updates the local cache and schedules a sync after success' do
      response = instance_double(
        HTTParty::Response,
        success?: true,
        parsed_response: { 'id' => 'template-id', 'status' => 'PENDING' }
      )

      allow(provider_service).to receive(:create_template).with(request_body).and_return(response)

      result = nil
      expect do
        result = described_class.new(whatsapp_channel: whatsapp_channel).create_template({})
      end.to have_enqueued_job(Channels::Whatsapp::TemplatesSyncJob).with(whatsapp_channel)

      expect(result[:success]).to be(true)
      expect(result[:template]['name']).to eq('order_update')
      expect(whatsapp_channel.reload.message_templates.first['status']).to eq('PENDING')
      expect(whatsapp_channel.message_templates.first['components'].first['text']).to eq('Order {{1}} updated')
    end

    it 'retains carousel media sources after Meta accepts the template' do
      response = instance_double(
        HTTParty::Response,
        success?: true,
        parsed_response: { 'id' => 'template-id', 'status' => 'PENDING' }
      )
      template_config = {
        name: 'order_update',
        language: 'en',
        carousel_cards: [{ header_type: 'image', sample_media_blob_id: 'signed-blob' }]
      }
      source_store = instance_double(Whatsapp::TemplateMediaSourceStore)
      allow(provider_service).to receive(:create_template).with(request_body).and_return(response)
      allow(Whatsapp::TemplateMediaSourceStore).to receive(:new)
        .with(whatsapp_channel: whatsapp_channel)
        .and_return(source_store)
      expect(source_store).to receive(:replace!).with(
        template_config,
        template: hash_including('name' => 'order_update', 'language' => 'en')
      )

      result = described_class.new(whatsapp_channel: whatsapp_channel).create_template(template_config)

      expect(result[:success]).to be(true)
    end

    it 'recovers the local cache when provider reports that the template already exists' do
      provider_error = {
        'error' => {
          'message' => 'Template name already exists for this language',
          'code' => 100
        }
      }
      response = instance_double(
        HTTParty::Response,
        success?: false,
        body: provider_error.to_json
      )
      remote_template = {
        'id' => 'remote-template-id',
        'name' => 'order_update',
        'language' => 'en',
        'status' => 'APPROVED',
        'category' => 'UTILITY',
        'components' => [{ 'type' => 'BODY', 'text' => 'Order {{1}} updated' }]
      }

      allow(provider_service).to receive(:create_template).with(request_body).and_return(response)
      allow(provider_service).to receive(:fetch_templates).and_return([remote_template])

      result = nil
      expect do
        result = described_class.new(whatsapp_channel: whatsapp_channel).create_template({})
      end.to have_enqueued_job(Channels::Whatsapp::TemplatesSyncJob).with(whatsapp_channel)

      expect(result[:success]).to be(true)
      expect(result[:recovered]).to be(true)
      expect(result[:template]['id']).to eq('remote-template-id')
      expect(whatsapp_channel.reload.message_templates.first['name']).to eq('order_update')
      expect(whatsapp_channel.message_templates.first['status']).to eq('APPROVED')
    end

    it 'recovers the local cache when provider times out after creating the template' do
      remote_template = {
        'id' => 'remote-template-id',
        'name' => 'order_update',
        'language' => 'en',
        'status' => 'PENDING',
        'category' => 'UTILITY',
        'components' => [{ 'type' => 'BODY', 'text' => 'Order {{1}} updated' }]
      }

      allow(provider_service).to receive(:create_template).with(request_body).and_raise(Net::ReadTimeout)
      allow(provider_service).to receive(:fetch_templates).and_return([remote_template])

      result = described_class.new(whatsapp_channel: whatsapp_channel).create_template({})

      expect(result[:success]).to be(true)
      expect(result[:recovered]).to be(true)
      expect(whatsapp_channel.reload.message_templates.first['id']).to eq('remote-template-id')
    end

    it 'sanitizes provider failure payloads before returning them' do
      secret = 'template-provider-secret'
      whatsapp_channel.update!(provider_config: whatsapp_channel.provider_config.merge('api_key' => secret))
      response = instance_double(
        HTTParty::Response,
        success?: false,
        body: { error: { message: "access_token=#{secret}", code: 190, error_user_title: "Bearer #{secret}" } }.to_json
      )
      allow(provider_service).to receive(:create_template).with(request_body).and_return(response)

      result = described_class.new(whatsapp_channel: whatsapp_channel).create_template({})

      expect(result).to include(success: false)
      expect(result[:error]).to include('[FILTERED]')
      expect(result[:details]).to include(code: 190, title: 'Bearer [FILTERED]')
      expect(result[:response_body]).to include('[FILTERED]')
      expect(result.to_s).not_to include(secret)
    end

    it 'returns a generic account-facing error and sanitizes logs for provider exceptions' do
      secret = 'template-exception-secret'
      whatsapp_channel.update!(provider_config: whatsapp_channel.provider_config.merge('api_key' => secret))
      allow(Rails.logger).to receive(:error)
      allow(provider_service).to receive(:create_template)
        .with(request_body)
        .and_raise(StandardError, "request failed access_token=#{secret}")

      result = described_class.new(whatsapp_channel: whatsapp_channel).create_template({})

      expect(result).to include(success: false, error: 'Template operation failed. Please try again.')
      expect(result.to_s).not_to include(secret)
      expect(Rails.logger).to have_received(:error).with(a_string_including('[FILTERED]'))
      expect(Rails.logger).not_to have_received(:error).with(a_string_including(secret))
    end
  end

  describe '#delete_template' do
    it 'removes the template from local cache and schedules a sync after success' do
      response = instance_double(HTTParty::Response, success?: true, body: '', parsed_response: {})

      allow(provider_service).to receive(:delete_template).with('test_no_params_template').and_return(response)

      result = nil
      expect do
        result = described_class.new(whatsapp_channel: whatsapp_channel).delete_template('test_no_params_template')
      end.to have_enqueued_job(Channels::Whatsapp::TemplatesSyncJob).with(whatsapp_channel)

      expect(result[:success]).to be(true)
      expect(
        whatsapp_channel.reload.message_templates.map { |template| template['name'] }
      ).not_to include('test_no_params_template')
    end
  end

  describe '#update_template' do
    let(:approved_template) do
      {
        'id' => 'meta-tpl-123',
        'name' => 'appointment_reminder',
        'language' => 'ru',
        'status' => 'APPROVED',
        'category' => 'UTILITY',
        'components' => [{ 'type' => 'BODY', 'text' => 'Old reminder text' }]
      }
    end
    let(:rejected_template) do
      {
        'id' => 'meta-tpl-456',
        'name' => 'promo_offer',
        'language' => 'ru',
        'status' => 'REJECTED',
        'category' => 'UTILITY',
        'components' => [{ 'type' => 'BODY', 'text' => 'Old promo text' }]
      }
    end
    let(:pending_template) do
      {
        'id' => 'meta-tpl-789',
        'name' => 'under_review',
        'language' => 'ru',
        'status' => 'PENDING',
        'category' => 'UTILITY',
        'components' => [{ 'type' => 'BODY', 'text' => 'Reviewing text' }]
      }
    end

    before do
      allow(Whatsapp::TemplateRequestBuilderService).to receive(:new).and_call_original
      whatsapp_channel.update!(message_templates: [approved_template, rejected_template, pending_template])
    end

    it 'updates APPROVED template components without sending category and marks status PENDING' do
      response = instance_double(HTTParty::Response, success?: true, body: '{}', parsed_response: { 'success' => true })
      expect(provider_service).to receive(:update_template).with(
        'meta-tpl-123',
        hash_including(components: [{ type: 'BODY', text: 'Updated reminder text' }])
      ) do |_id, payload|
        expect(payload).not_to have_key(:category)
        response
      end

      result = nil
      expect do
        result = described_class.new(whatsapp_channel: whatsapp_channel).update_template(
          'appointment_reminder',
          {
            id: 'meta-tpl-123',
            language: 'ru',
            category: 'UTILITY',
            body_text: 'Updated reminder text',
            display_name: 'Напоминание о визите'
          }
        )
      end.to have_enqueued_job(Channels::Whatsapp::TemplatesSyncJob).with(whatsapp_channel)

      expect(result[:success]).to be(true)
      updated = whatsapp_channel.reload.message_templates.find { |tpl| tpl['name'] == 'appointment_reminder' }
      expect(updated['status']).to eq('PENDING')
      expect(updated['display_name']).to eq('Напоминание о визите')
      expect(updated['components'].first['text']).to eq('Updated reminder text')
    end

    it 'rejects changing category on an APPROVED template without calling Meta' do
      expect(provider_service).not_to receive(:update_template)

      result = described_class.new(whatsapp_channel: whatsapp_channel).update_template(
        'appointment_reminder',
        { id: 'meta-tpl-123', language: 'ru', category: 'MARKETING', body_text: 'Updated reminder text' }
      )

      expect(result[:success]).to be(false)
      expect(result[:error]).to include('Category cannot be changed')
    end

    it 'updates both category and components for REJECTED templates' do
      response = instance_double(HTTParty::Response, success?: true, body: '{}', parsed_response: { 'status' => 'PENDING' })
      expect(provider_service).to receive(:update_template).with(
        'meta-tpl-456',
        hash_including(category: 'MARKETING', components: [{ type: 'BODY', text: 'New promo text' }])
      ).and_return(response)

      result = described_class.new(whatsapp_channel: whatsapp_channel).update_template(
        'promo_offer',
        { id: 'meta-tpl-456', language: 'ru', category: 'MARKETING', body_text: 'New promo text' }
      )

      expect(result[:success]).to be(true)
      updated = whatsapp_channel.reload.message_templates.find { |tpl| tpl['name'] == 'promo_offer' }
      expect(updated['category']).to eq('MARKETING')
      expect(updated['status']).to eq('PENDING')
    end

    it 'blocks Meta edits for PENDING templates' do
      expect(provider_service).not_to receive(:update_template)

      result = described_class.new(whatsapp_channel: whatsapp_channel).update_template(
        'under_review',
        { id: 'meta-tpl-789', language: 'ru', category: 'UTILITY', body_text: 'Changed text' }
      )

      expect(result[:success]).to be(false)
      expect(result[:error]).to include('PENDING')
    end

    it 'updates display_name locally without calling Meta even on PENDING templates' do
      expect(provider_service).not_to receive(:update_template)

      result = described_class.new(whatsapp_channel: whatsapp_channel).update_template(
        'under_review',
        { display_name: 'На проверке', display_name_only: true }
      )

      expect(result[:success]).to be(true)
      expect(result[:local_only]).to be(true)
      updated = whatsapp_channel.reload.message_templates.find { |tpl| tpl['name'] == 'under_review' }
      expect(updated['display_name']).to eq('На проверке')
      expect(updated['status']).to eq('PENDING')
    end

    it 'surfaces Meta rate-limit errors clearly' do
      response = instance_double(
        HTTParty::Response,
        success?: false,
        body: {
          error: {
            code: 100,
            error_subcode: 2_388_072,
            error_user_msg: 'Template cannot be edited more than once in 24 hours.'
          }
        }.to_json
      )
      allow(provider_service).to receive(:update_template).and_return(response)

      result = described_class.new(whatsapp_channel: whatsapp_channel).update_template(
        'appointment_reminder',
        { id: 'meta-tpl-123', language: 'ru', category: 'UTILITY', body_text: 'Second edit today' }
      )

      expect(result[:success]).to be(false)
      expect(result[:error]).to include('24 hours')
      expect(result[:details]).to include(subcode: 2_388_072)
    end
  end
end
