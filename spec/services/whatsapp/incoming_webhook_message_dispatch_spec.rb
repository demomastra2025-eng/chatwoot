require 'rails_helper'

RSpec.describe Whatsapp::IncomingWebhookMessageDispatch do
  let(:inbox) { instance_double(Inbox) }
  let(:params) { { entry: [] } }

  it 'passes a prepared attachment to the Cloud incoming service' do
    attachment = instance_double(Whatsapp::CloudMediaDownload)
    channel = instance_double(Channel::Whatsapp, provider: 'whatsapp_cloud', inbox: inbox)
    service = instance_double(Whatsapp::IncomingMessageWhatsappCloudService, perform: :processed)

    expect(Whatsapp::IncomingMessageWhatsappCloudService).to receive(:new).with(
      inbox: inbox,
      params: params,
      require_prepared_attachment: true,
      prepared_attachment: attachment
    ).and_return(service)

    expect(described_class.new(channel: channel, params: params, prepared_attachment: attachment).perform).to eq(:processed)
  end

  it 'preserves the outgoing echo option for Cloud events' do
    channel = instance_double(Channel::Whatsapp, provider: 'whatsapp_cloud', inbox: inbox)
    service = instance_double(Whatsapp::IncomingMessageWhatsappCloudService, perform: :processed)

    expect(Whatsapp::IncomingMessageWhatsappCloudService).to receive(:new).with(
      inbox: inbox,
      params: params,
      require_prepared_attachment: true,
      outgoing_echo: true
    ).and_return(service)

    expect(described_class.new(channel: channel, params: params, outgoing_echo: true).perform).to eq(:processed)
  end

  it 'preserves the legacy provider path' do
    channel = instance_double(Channel::Whatsapp, provider: 'whatsapp', inbox: inbox)
    service = instance_double(Whatsapp::IncomingMessageService, perform: :processed)

    expect(Whatsapp::IncomingMessageService).to receive(:new).with(inbox: inbox, params: params).and_return(service)
    expect(described_class.new(channel: channel, params: params).perform).to eq(:processed)
  end

  context 'with 360dialog delivery callbacks' do
    let(:channel) { create(:channel_whatsapp, provider: 'default', sync_templates: false) }
    let(:contact) { create(:contact, :with_phone_number, account: channel.account) }
    let(:contact_inbox) { create(:contact_inbox, inbox: channel.inbox, contact: contact, source_id: contact.phone_number.delete('+')) }
    let(:conversation) { create(:conversation, inbox: channel.inbox, contact: contact, contact_inbox: contact_inbox) }
    let(:reminder) do
      create(
        :reminder,
        account: channel.account,
        touch_conversation: conversation,
        content_kind: :channel_template,
        body: nil,
        template_params: { name: 'customer_yes_no', language: 'ar' }
      )
    end
    let(:message) do
      create(:message, conversation: conversation, message_type: :outgoing, source_id: 'wamid.360dialog-reminder',
                       skip_send_reply: true, additional_attributes: { touch_id: reminder.id })
    end
    let(:failure) { { code: 131_026, title: 'Message undeliverable' } }

    before do
      stub_request(:post, 'https://waba.360dialog.io/v1/configs/webhook')
      reminder.mark_delivery_materialized!(message.id)
      reminder.complete!
      reminder.mark_delivery_dispatched!(message.id)
    end

    def receive_status(status, **details)
      params = { statuses: [{ id: message.source_id, status: status }.merge(details)] }.with_indifferent_access
      described_class.new(channel: channel, params: params).perform
    end

    it 'preserves the first failure when sent or another failure arrives late' do
      receive_status('failed', errors: [failure])
      receive_status('sent')
      receive_status('failed', errors: [{ code: 131_049, title: 'Delivery limit' }])

      expect(message.reload).to have_attributes(status: 'failed', external_error: '131026: Message undeliverable')
      expect(reminder.reload).to have_attributes(status: 'failed', delivery_stage: 'failed', last_error: message.external_error)
    end

    %w[delivered read].each do |status|
      it "keeps #{status} when sent and failed arrive late" do
        receive_status(status)
        receive_status('sent')
        receive_status('failed', errors: [failure])

        expect(message.reload).to have_attributes(status: status, external_error: nil)
        expect(reminder.reload).to have_attributes(status: 'completed', delivery_stage: status, last_error: nil)
      end
    end
  end
end
