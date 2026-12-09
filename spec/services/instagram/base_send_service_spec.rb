require 'rails_helper'

RSpec.describe Instagram::BaseSendService do
  let(:account) { create(:account) }
  let(:conversation) { create(:conversation, inbox: inbox, account: account) }
  let(:message) do
    create(:message, conversation: conversation, inbox: inbox, account: account, message_type: :outgoing,
                     content: 'Как Вы оцените размещение?', content_type: :input_select,
                     content_attributes: { items: 5.downto(1).map { |rating| { title: "#{rating} ⭐" } } })
  end

  shared_examples 'Instagram quick replies' do
    before do
      allow(GlobalConfig).to receive(:get).and_call_original
      allow(GlobalConfig).to receive(:get).with(flag).and_return(flag => true)
      allow(GlobalConfigService).to receive(:load).and_call_original
      allow(GlobalConfigService).to receive(:load).with(flag, nil).and_return(true)
    end

    it 'posts the choices as JSON with the original title and payload' do
      create(:message, inbox: inbox, account: account, conversation: conversation, message_type: :incoming, created_at: 23.hours.ago)
      request = stub_request(:post, endpoint).with do |req|
        payload = JSON.parse(req.body)
        replies = 5.downto(1).map { |rating| { 'content_type' => 'text', 'title' => "#{rating} ⭐", 'payload' => "#{rating} ⭐" } }
        expect(payload).to eq(
          'recipient' => { 'id' => conversation.contact_inbox.source_id },
          'message' => { 'text' => message.content, 'quick_replies' => replies }
        )
      end.to_return_json(body: { message_id: 'rating-message-id' })

      sender.new(message: message).perform

      expect(request).to have_been_requested.once
      expect(message.reload.source_id).to eq('rating-message-id')
    end

    it 'does not send after 24 hours even if the human agent flag opens the longer window' do
      create(:message, inbox: inbox, account: account, conversation: conversation, message_type: :incoming, created_at: 24.hours.ago)
      request = stub_request(:post, endpoint)

      sender.new(message: message).perform

      expect(request).not_to have_been_requested
      expect(message.reload).to be_failed
      expect(message.external_error).to include('24-hour')
    end
  end

  context 'with Instagram Login' do
    let(:inbox) { create(:channel_instagram, account: account).inbox }
    let(:sender) { Instagram::SendOnInstagramService }
    let(:endpoint) { %r{https://graph\.instagram\.com/.+/messages} }
    let(:flag) { 'ENABLE_INSTAGRAM_CHANNEL_HUMAN_AGENT' }

    it_behaves_like 'Instagram quick replies'
  end

  context 'with Instagram through Facebook Login' do
    let(:channel) { create(:channel_instagram_fb_page, account: account, instagram_id: 'linked-ig-business') }
    let(:inbox) { create(:inbox, channel: channel, account: account) }
    let(:sender) { Instagram::Messenger::SendOnInstagramService }
    let(:endpoint) { %r{https://graph\.facebook\.com/.+/messages} }
    let(:flag) { 'ENABLE_MESSENGER_CHANNEL_HUMAN_AGENT' }

    before do
      allow(Facebook::Messenger::Configuration::AppSecretProofCalculator).to receive(:call).and_return('synthetic-app-secret-proof')
    end

    it_behaves_like 'Instagram quick replies'
  end
end
