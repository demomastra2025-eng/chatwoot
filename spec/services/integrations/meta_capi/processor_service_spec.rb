# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Integrations::MetaCapi::ProcessorService do
  let(:account) { create(:account) }
  let(:dataset_id) { '123456789012345' }
  let(:hook) do
    account.hooks.create!(
      app_id: 'meta_capi',
      hook_type: :account,
      status: :enabled,
      access_token: { 'access_token' => 'EAAG_live_token' }.to_json,
      settings: {
        'dataset_id' => dataset_id,
        'default_currency' => 'KZT',
        'send_lead_on_deal_created' => true,
        'send_schedule_on_appointment_created' => true,
        'send_purchase_on_deal_won' => true
      }
    )
  end
  let(:contact) do
    create(
      :contact,
      account: account,
      name: 'Айгуль Нурланова',
      phone_number: '+77012345678',
      email: 'aigul@example.com'
    )
  end
  let(:inbox) { create(:inbox, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }
  let(:pipeline) { create(:crm_pipeline, account: account) }
  let(:open_stage) { create(:crm_stage, account: account, pipeline: pipeline, outcome: 'open') }
  let(:won_stage) { create(:crm_stage, account: account, pipeline: pipeline, outcome: 'won') }
  let(:captured_requests) { [] }

  before do
    stub_request(:post, "https://graph.facebook.com/v21.0/#{dataset_id}/events")
      .to_return do |request|
        captured_requests << JSON.parse(request.body)
        {
          status: 200,
          headers: { 'Content-Type' => 'application/json' },
          body: { events_received: 1, fbtrace_id: 'fbtrace_ok_123' }.to_json
        }
      end
  end

  after do
    Redis::Alfred.scan_each(match: "meta_capi:sent:#{account.id}:*") { |key| Redis::Alfred.delete(key) }
  end

  describe 'crm.deal.created (Lead)' do
    let(:deal) do
      created = create(
        :crm_deal,
        account: account,
        pipeline: pipeline,
        stage: open_stage,
        title: 'МРТ головного мозга — жалоба на сильные головные боли',
        description: 'Подозрение на грыжу шейного отдела',
        amount_minor: 5_000_000,
        currency: 'KZT',
        originating_conversation: conversation
      )
      create(:crm_deal_contact, account: account, deal: created, contact: contact, primary: true)
      created.reload
    end

    it 'sends Lead event without content_name and deduplicates repeat delivery' do
      result = described_class.new(hook: hook, event_name: 'crm.deal.created', event_data: { deal: deal }).perform
      duplicate = described_class.new(hook: hook, event_name: 'crm.deal.created', event_data: { deal: deal }).perform

      expect(result[:last_event_name]).to eq('Lead')
      expect(result[:events_received]).to eq(1)
      expect(duplicate).to eq(skipped: true, reason: 'already_sent', event_id: "onelink_deal_lead_#{deal.id}")
      expect(captured_requests.size).to eq(1)

      event = captured_requests.first.dig('data', 0)
      expect(event['custom_data']).to eq(
        'currency' => 'KZT',
        'value' => 50_000.0,
        'order_id' => "deal_#{deal.id}",
        'event_source' => 'crm',
        'lead_event_source' => 'OneLink CRM'
      )
      expect(event['custom_data']).not_to have_key('content_name')
      expect(captured_requests.first.to_json).not_to include('МРТ', 'головные боли', 'грыжу', 'Айгуль')
    end
  end

  describe 'crm.deal.stage_changed (Purchase)' do
    let(:deal) do
      created = create(
        :crm_deal,
        account: account,
        pipeline: pipeline,
        stage: won_stage,
        title: 'Операция по удалению катаракты',
        amount_minor: 35_000_000,
        currency: 'KZT',
        originating_conversation: conversation
      )
      create(:crm_deal_contact, account: account, deal: created, contact: contact, primary: true)
      created.reload
    end

    it 'sends Purchase event for won deal without content_name' do
      result = described_class.new(hook: hook, event_name: 'crm.deal.stage_changed', event_data: { deal: deal }).perform

      expect(result[:last_event_name]).to eq('Purchase')
      expect(captured_requests.size).to eq(1)

      event = captured_requests.first.dig('data', 0)
      expect(event['event_id']).to eq("onelink_deal_purchase_#{deal.id}")
      expect(event['custom_data']).to eq(
        'currency' => 'KZT',
        'value' => 350_000.0,
        'order_id' => "deal_#{deal.id}",
        'event_source' => 'crm',
        'lead_event_source' => 'OneLink CRM'
      )
      expect(event['custom_data']).not_to have_key('content_name')
      expect(captured_requests.first.to_json).not_to include('катаракты', 'Операция', 'content_name')
    end

    it 'skips non-won stage changes' do
      deal.update!(stage: open_stage)

      result = described_class.new(hook: hook, event_name: 'crm.deal.stage_changed', event_data: { deal: deal }).perform

      expect(result).to eq(skipped: true, reason: 'stage_not_won')
      expect(captured_requests).to be_empty
    end
  end

  describe 'appointment events (Schedule and Purchase)' do
    let(:medical_service) do
      create(
        :scheduling_service,
        account: account,
        name: 'Консультация гинеколога первичная + кольпоскопия',
        base_price: 18_000
      )
    end
    let(:appointment) do
      create(
        :scheduling_appointment,
        account: account,
        contact: contact,
        conversation: conversation,
        service: medical_service,
        service_amount: 18_000,
        prepaid_amount: 0,
        settlement_amount: 0,
        status: 'scheduled',
        payment_status: 'awaiting_payment'
      )
    end

    it 'sends Schedule on appointment.created without content_name or medical service name' do
      result = described_class.new(hook: hook, event_name: 'appointment.created', event_data: { appointment: appointment }).perform

      expect(result[:last_event_name]).to eq('Schedule')
      expect(captured_requests.size).to eq(1)

      event = captured_requests.first.dig('data', 0)
      expect(event['event_id']).to eq("onelink_appointment_schedule_#{appointment.id}")
      expect(event['custom_data']).to eq(
        'currency' => 'KZT',
        'value' => 18_000.0,
        'order_id' => "appointment_#{appointment.id}",
        'event_source' => 'crm',
        'lead_event_source' => 'OneLink CRM'
      )
      expect(event['custom_data']).not_to have_key('content_name')
      expect(captured_requests.first.to_json).not_to include('Консультация', 'гинеколога', 'кольпоскопия', 'content_name')
    end

    it 'sends Purchase on prepaid appointment.updated with paid_total and deduplicates appointment.completed' do
      appointment.update!(payment_status: 'prepaid', prepaid_amount: 7_500, settlement_amount: 0)

      paid_result = described_class.new(hook: hook, event_name: 'appointment.updated', event_data: { appointment: appointment }).perform
      appointment.update!(status: 'completed', payment_status: 'paid', settlement_amount: 10_500)
      completed_result = described_class.new(hook: hook, event_name: 'appointment.completed', event_data: { appointment: appointment }).perform

      expect(paid_result[:last_event_name]).to eq('Purchase')
      expect(completed_result).to eq(skipped: true, reason: 'already_sent', event_id: "onelink_appointment_purchase_#{appointment.id}")
      expect(captured_requests.size).to eq(1)

      event = captured_requests.first.dig('data', 0)
      expect(event['custom_data']).to eq(
        'currency' => 'KZT',
        'value' => 7_500.0,
        'order_id' => "appointment_#{appointment.id}",
        'event_source' => 'crm',
        'lead_event_source' => 'OneLink CRM'
      )
      expect(event['custom_data']).not_to have_key('content_name')
      expect(captured_requests.first.to_json).not_to include('гинеколога', 'кольпоскопия')
    end

    it 'sends Purchase on appointment.completed falling back to service_amount when paid_total is zero' do
      appointment.update!(status: 'completed', prepaid_amount: 0, settlement_amount: 0)

      result = described_class.new(hook: hook, event_name: 'appointment.completed', event_data: { appointment: appointment }).perform

      expect(result[:last_event_name]).to eq('Purchase')
      event = captured_requests.first.dig('data', 0)
      expect(event['custom_data']['value']).to eq(18_000.0)
      expect(event['custom_data']['order_id']).to eq("appointment_#{appointment.id}")
      expect(event['custom_data']).not_to have_key('content_name')
    end

    it 'skips appointment.updated when appointment is neither completed nor paid/prepaid' do
      result = described_class.new(hook: hook, event_name: 'appointment.updated', event_data: { appointment: appointment }).perform

      expect(result).to eq(skipped: true, reason: 'not_paid_or_completed')
      expect(captured_requests).to be_empty
    end
  end

  describe '.process_hook_event' do
    it 'sends test event without content_name and persists sync summary' do
      result = described_class.process_hook_event(hook, 'test')

      expect(result[:message]).to eq('Meta Conversions API test event sent successfully')
      expect(result.dig(:sync_summary, :last_event_name)).to eq('Lead')
      expect(captured_requests.size).to eq(1)

      event = captured_requests.first.dig('data', 0)
      expect(event['custom_data']).to eq(
        'currency' => 'KZT',
        'value' => 0.0,
        'event_source' => 'crm',
        'lead_event_source' => 'OneLink CRM'
      )
      expect(event['custom_data']).not_to have_key('content_name')
      expect(hook.reload.settings.dig('last_sync_summary', 'total_sent')).to eq(1)
    end
  end
end
