# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Integrations::MetaCapi::PayloadBuilder do
  let(:account) { create(:account) }
  let(:hook) do
    account.hooks.create!(
      app_id: 'meta_capi',
      hook_type: :account,
      status: :enabled,
      access_token: { 'access_token' => 'EAAG_test_token' }.to_json,
      settings: { 'dataset_id' => '123456789012345', 'default_currency' => 'KZT' }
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

  def sha256(value)
    Digest::SHA256.hexdigest(value.to_s)
  end

  describe '#build_deal_event' do
    let(:sensitive_title) { 'МРТ головного мозга с контрастом — жалобы на мигрень' }
    let(:sensitive_description) { 'Пациентка жалуется на головокружение и давление' }
    let(:deal) do
      created = create(
        :crm_deal,
        account: account,
        pipeline: pipeline,
        stage: open_stage,
        title: sensitive_title,
        description: sensitive_description,
        amount_minor: 4_500_000,
        currency: 'KZT',
        originating_conversation: conversation
      )
      create(:crm_deal_contact, account: account, deal: created, contact: contact, primary: true)
      created.reload
    end

    it 'builds Lead payload without content_name or medical deal title/PII in plaintext' do
      payload = described_class.new(account: account, hook: hook, record: deal)
                               .build_deal_event(event_name: 'Lead', event_id: "onelink_deal_lead_#{deal.id}")

      expect(payload[:event_name]).to eq('Lead')
      expect(payload[:event_id]).to eq("onelink_deal_lead_#{deal.id}")
      expect(payload[:action_source]).to eq('system_generated')
      expect(payload).not_to have_key(:messaging_channel)
      expect(payload[:custom_data]).to eq(
        currency: 'KZT',
        value: 45_000.0,
        order_id: "deal_#{deal.id}",
        event_source: 'crm',
        lead_event_source: 'OneLink CRM'
      )
      expect(payload[:custom_data]).not_to have_key(:content_name)
      expect(payload.to_json).not_to include('МРТ', 'мигрень', 'головокружение', 'Айгуль', 'Нурланова', '77012345678', 'aigul@example.com')
    end

    it 'hashes contact identifiers in user_data without plaintext PII' do
      payload = described_class.new(account: account, hook: hook, record: deal)
                               .build_deal_event(event_name: 'Lead', event_id: "onelink_deal_lead_#{deal.id}")

      expect(payload[:user_data]).to eq(
        ph: [sha256('77012345678')],
        em: [sha256('aigul@example.com')],
        fn: [sha256('айгуль')],
        external_id: [sha256("contact_#{contact.id}")]
      )
    end

    it 'builds Purchase payload for a won deal without content_name' do
      deal.update!(stage: won_stage, amount_minor: 12_500_050, currency: 'USD')

      payload = described_class.new(account: account, hook: hook, record: deal)
                               .build_deal_event(event_name: 'Purchase', event_id: "onelink_deal_purchase_#{deal.id}")

      expect(payload[:event_name]).to eq('Purchase')
      expect(payload[:action_source]).to eq('system_generated')
      expect(payload[:custom_data]).to eq(
        currency: 'USD',
        value: 125_000.5,
        order_id: "deal_#{deal.id}",
        event_source: 'crm',
        lead_event_source: 'OneLink CRM'
      )
      expect(payload[:custom_data]).not_to have_key(:content_name)
      expect(payload.to_json).not_to include('МРТ', 'мигрень', 'content_name')
    end

    context 'when CTWA WhatsApp referral is present' do
      let(:whatsapp_channel) do
        create(
          :channel_whatsapp,
          account: account,
          provider: 'whatsapp_cloud',
          provider_config: {
            'api_key' => 'test_key',
            'phone_number_id' => '111222333',
            'business_account_id' => '123456789',
            'source' => 'embedded_signup'
          },
          sync_templates: false,
          validate_provider_config: false
        )
      end
      let(:wa_conversation) { create(:conversation, account: account, inbox: whatsapp_channel.inbox, contact: contact) }
      let(:ctwa_deal) do
        created = create(
          :crm_deal,
          account: account,
          pipeline: pipeline,
          stage: open_stage,
          title: sensitive_title,
          amount_minor: 3_000_000,
          currency: 'KZT',
          originating_conversation: wa_conversation
        )
        create(:crm_deal_contact, account: account, deal: created, contact: contact, primary: true)
        created.reload
      end

      before do
        create(
          :meta_ad_referral,
          account: account,
          inbox: whatsapp_channel.inbox,
          contact: contact,
          conversation: wa_conversation,
          ctwa_clid: 'ctwa_wa_clid_123'
        )
      end

      it 'uses business_messaging + whatsapp without crm source keys or content_name' do
        payload = described_class.new(account: account, hook: hook, record: ctwa_deal)
                                 .build_deal_event(event_name: 'Lead', event_id: "onelink_deal_lead_#{ctwa_deal.id}")

        expect(payload[:action_source]).to eq('business_messaging')
        expect(payload[:messaging_channel]).to eq('whatsapp')
        expect(payload[:user_data][:ctwa_clid]).to eq('ctwa_wa_clid_123')
        expect(payload[:user_data][:whatsapp_business_account_id]).to eq('123456789')
        expect(payload[:custom_data]).to eq(
          currency: 'KZT',
          value: 30_000.0,
          order_id: "deal_#{ctwa_deal.id}"
        )
        expect(payload[:custom_data]).not_to have_key(:content_name)
        expect(payload.to_json).not_to include('МРТ', 'мигрень')
      end
    end

    context 'when CTWA Instagram referral with page_id is present' do
      let(:ig_hook) do
        account.hooks.create!(
          app_id: 'meta_capi',
          hook_type: :account,
          status: :enabled,
          access_token: { 'access_token' => 'EAAG_test_token' }.to_json,
          settings: {
            'dataset_id' => '123456789012345',
            'default_currency' => 'KZT',
            'page_id' => '554433221100'
          }
        )
      end

      before do
        create(
          :meta_ad_referral,
          account: account,
          inbox: inbox,
          contact: contact,
          conversation: conversation,
          provider: 'instagram',
          ctwa_clid: 'ctwa_ig_clid_456'
        )
      end

      it 'uses business_messaging + instagram without crm source keys or content_name' do
        payload = described_class.new(account: account, hook: ig_hook, record: deal)
                                 .build_deal_event(event_name: 'Purchase', event_id: "onelink_deal_purchase_#{deal.id}")

        expect(payload[:action_source]).to eq('business_messaging')
        expect(payload[:messaging_channel]).to eq('instagram')
        expect(payload[:user_data][:ctwa_clid]).to eq('ctwa_ig_clid_456')
        expect(payload[:user_data][:page_id]).to eq('554433221100')
        expect(payload[:custom_data]).to eq(
          currency: 'KZT',
          value: 45_000.0,
          order_id: "deal_#{deal.id}"
        )
        expect(payload[:custom_data]).not_to have_key(:content_name)
      end
    end
  end

  describe '#build_appointment_event' do
    let(:medical_service) do
      create(
        :scheduling_service,
        account: account,
        name: 'Консультация гинеколога первичная (УЗИ органов малого таза)',
        base_price: 25_000
      )
    end
    let(:appointment) do
      create(
        :scheduling_appointment,
        account: account,
        contact: contact,
        conversation: conversation,
        service: medical_service,
        service_amount: 25_000,
        prepaid_amount: 0,
        settlement_amount: 0
      )
    end

    it 'builds Schedule payload without content_name or medical service name anywhere' do
      payload = described_class.new(account: account, hook: hook, record: appointment)
                               .build_appointment_event(event_name: 'Schedule', event_id: "onelink_appointment_schedule_#{appointment.id}")

      expect(payload[:event_name]).to eq('Schedule')
      expect(payload[:event_id]).to eq("onelink_appointment_schedule_#{appointment.id}")
      expect(payload[:action_source]).to eq('system_generated')
      expect(payload[:custom_data]).to eq(
        currency: 'KZT',
        value: 25_000.0,
        order_id: "appointment_#{appointment.id}",
        event_source: 'crm',
        lead_event_source: 'OneLink CRM'
      )
      expect(payload[:custom_data]).not_to have_key(:content_name)
      expect(payload.to_json).not_to include('Консультация', 'гинеколог', 'УЗИ', 'Айгуль', 'Нурланова', 'content_name')
    end

    it 'uses paid_total over service_amount for Purchase payload without content_name' do
      appointment.update!(prepaid_amount: 10_000, settlement_amount: 12_000, payment_status: 'paid', status: 'completed')

      payload = described_class.new(account: account, hook: hook, record: appointment)
                               .build_appointment_event(event_name: 'Purchase', event_id: "onelink_appointment_purchase_#{appointment.id}")

      expect(payload[:event_name]).to eq('Purchase')
      expect(payload[:custom_data]).to eq(
        currency: 'KZT',
        value: 22_000.0,
        order_id: "appointment_#{appointment.id}",
        event_source: 'crm',
        lead_event_source: 'OneLink CRM'
      )
      expect(payload[:custom_data]).not_to have_key(:content_name)
      expect(payload.to_json).not_to include('Консультация', 'гинеколог', 'УЗИ')
    end

    it 'falls back to service_amount when paid_total is zero' do
      appointment.update!(status: 'completed', prepaid_amount: 0, settlement_amount: 0, service_amount: 25_000)

      payload = described_class.new(account: account, hook: hook, record: appointment)
                               .build_appointment_event(event_name: 'Purchase', event_id: "onelink_appointment_purchase_#{appointment.id}")

      expect(payload[:custom_data][:value]).to eq(25_000.0)
      expect(payload[:custom_data][:order_id]).to eq("appointment_#{appointment.id}")
      expect(payload[:custom_data]).not_to have_key(:content_name)
    end

    it 'uses business_messaging + whatsapp without crm source keys or content_name for CTWA appointment' do
      hook.update!(settings: hook.settings.merge('whatsapp_business_account_id' => '998877665544'))
      create(
        :meta_ad_referral,
        account: account,
        inbox: inbox,
        contact: contact,
        conversation: conversation,
        ctwa_clid: 'ctwa_appt_clid_789'
      )

      payload = described_class.new(account: account, hook: hook, record: appointment)
                               .build_appointment_event(event_name: 'Schedule', event_id: "onelink_appointment_schedule_#{appointment.id}")

      expect(payload[:action_source]).to eq('business_messaging')
      expect(payload[:messaging_channel]).to eq('whatsapp')
      expect(payload[:user_data][:ctwa_clid]).to eq('ctwa_appt_clid_789')
      expect(payload[:user_data][:whatsapp_business_account_id]).to eq('998877665544')
      expect(payload[:custom_data]).to eq(
        currency: 'KZT',
        value: 25_000.0,
        order_id: "appointment_#{appointment.id}"
      )
      expect(payload[:custom_data]).not_to have_key(:content_name)
      expect(payload.to_json).not_to include('Консультация', 'гинеколог', 'УЗИ')
    end
  end

  describe '#build_test_event' do
    it 'builds test Lead event without content_name and only hashed identifiers' do
      payload = described_class.new(account: account, hook: hook).build_test_event

      expect(payload[:event_name]).to eq('Lead')
      expect(payload[:action_source]).to eq('system_generated')
      expect(payload[:user_data]).to eq(
        external_id: [sha256("account_#{account.id}")],
        ph: [sha256('77000000000')]
      )
      expect(payload[:custom_data]).to eq(
        currency: 'KZT',
        value: 0.0,
        event_source: 'crm',
        lead_event_source: 'OneLink CRM'
      )
      expect(payload[:custom_data]).not_to have_key(:content_name)
    end
  end
end
