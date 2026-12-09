require 'rails_helper'

RSpec.describe AutomationRules::DealRatingSurveyService do
  let(:account) { create(:account) }
  let(:conversation) { create(:conversation, inbox: inbox, account: account) }
  let(:deal) { create(:crm_deal, account: account, pipeline: stage.pipeline, stage: stage, originating_conversation: conversation) }
  let(:pipeline) { create(:crm_pipeline, account: account) }
  let(:stage) { create(:crm_stage, pipeline: pipeline, account: account, name: 'Report sent') }
  let(:question) { 'Спасибо за размещение рекламы. Насколько Вы готовы рекомендовать нас?' }
  let(:args) { [question, 'etozhez_ocenka_ru', 'etozhez_ocenka_kk'] }
  let(:ratings) { ['5 ⭐', '4 ⭐', '3 ⭐', '2 ⭐', '1 ⭐'] }
  let(:rule) do
    create(:automation_rule, account: account, event_name: 'deal_stage_changed',
                             conditions: [{ attribute_key: 'stage_id', filter_operator: 'equal_to', values: [stage.id.to_s] }],
                             actions: [{ action_name: 'send_rating_survey', action_params: args }])
  end

  before do
    account.enable_features!('crm_deals')
    rule
  end

  def dispatch_stage_event(performed_by: nil)
    event = Events::Base.new(
      'deal_stage_changed', Time.current, deal: deal, performed_by: performed_by,
                                          changed_attributes: { 'stage_id' => [nil, stage.id] },
                                          automation_matching_snapshot: AutomationRules::CrmMatchingSnapshot.build(deal)
    )
    CrmAutomationRuleListener.instance.deal_stage_changed(event)
  end

  context 'with an Instagram conversation' do
    let(:inbox) { create(:channel_instagram, account: account).inbox }

    it 'enqueues one survey when the stage event repeats, with exact button labels and values' do
      create(:message, conversation: conversation, inbox: inbox, account: account, message_type: :incoming)
      conversation.update!(status: :resolved)

      dispatch_stage_event(performed_by: rule)
      dispatch_stage_event

      expect(conversation.messages.outgoing.size).to eq(1)
      message = conversation.messages.outgoing.last
      expect(message).to have_attributes(content: question, content_type: 'input_select')
      expect(message.items.pluck('title')).to eq(ratings)
      expect(message.items.pluck('value')).to eq(ratings)
      expect(SendReplyJob).to have_been_enqueued.with(message.id).once
      expect(conversation.reload).to be_resolved
    end

    it 'skips Instagram when the customer messaging window is closed' do
      create(:message, conversation: conversation, inbox: inbox, account: account, message_type: :incoming, created_at: 24.hours.ago)

      expect { dispatch_stage_event }.not_to(change { conversation.messages.outgoing.count })
    end

    it 'skips a stage event that no longer matches the current deal' do
      create(:message, conversation: conversation, inbox: inbox, account: account, message_type: :incoming)
      snapshot = AutomationRules::CrmMatchingSnapshot.build(deal)
      new_stage = create(:crm_stage, account: account, pipeline: deal.pipeline, name: 'Reopened')
      deal.update!(stage: new_stage)

      service = AutomationRules::CrmActionService.new(rule, account, deal, entity_kind: 'deal', options: { source_snapshot: snapshot })
      expect { service.perform }.not_to(change { conversation.messages.outgoing.count })
    end
  end

  context 'with WhatsApp Business' do
    let(:templates) do
      %w[ru kk].map do |language|
        { name: "etozhez_ocenka_#{language}", language: language, status: 'APPROVED', category: 'UTILITY',
          components: [
            { type: 'BODY', text: "Survey in #{language}" },
            { type: 'BUTTONS', buttons: ratings.map { |title| { type: 'QUICK_REPLY', text: title } } }
          ] }
      end
    end
    let(:inbox) do
      create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud',
                                sync_templates: false, validate_provider_config: false, message_templates: templates).inbox
    end

    %w[ru kk].each do |language|
      it "selects and sends the approved #{language} survey outside the messaging window" do
        conversation.update!(additional_attributes: { conversation_language: language })
        conversation.contact_inbox.update!(source_id: '77010000000')
        request = stub_request(:post, %r{https://graph\.facebook\.com/.+/messages}).with do |req|
          template = JSON.parse(req.body).fetch('template')
          payloads = template['components'].pluck('parameters').flatten.pluck('payload')
          expect(payloads).to eq(ratings)
        end.to_return_json(body: { messages: [{ id: 'wamid.survey' }] })

        dispatch_stage_event
        message = conversation.messages.outgoing.last
        expect(message.additional_attributes['template_params']).to include('language' => language, 'name' => "etozhez_ocenka_#{language}")
        SendReplyJob.perform_now(message.id)

        expect(request).to have_been_requested.once
        expect(message.reload.source_id).to eq('wamid.survey')
      end
    end
  end
end
