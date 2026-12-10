# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Confirmations::AttachmentTextExtractor do
  let(:account) { create(:account) }
  let(:conversation) { create(:conversation, account: account) }
  let(:message) { create(:message, account: account, conversation: conversation, content: nil, message_type: :incoming) }

  before do
    message.attachments.create!(
      account: account,
      file_type: :image,
      external_url: 'https://example.com/lab-result.jpg',
      meta: { 'image_recognition_description' => 'Cached lab result OCR' }
    )
    allow(Captain::ImageRecognitionService).to receive(:new)
  end

  it 'does not use cached OCR or call Captain::ImageRecognitionService when understanding.images is disabled' do
    Captain::AccountSettings.new(account).update!('understanding' => { 'images' => false })

    expect(described_class.extract(message)).to be_nil
    expect(Captain::ImageRecognitionService).not_to have_received(:new)
  end

  it 'does not use cached OCR or call Captain::ImageRecognitionService when ExplicitAiConsentGate blocks the conversation' do
    allow(Compliance::ExplicitAiConsentGate).to receive(:blocked?).with(conversation).and_return(true)

    expect(described_class.extract(message)).to be_nil
    expect(Captain::ImageRecognitionService).not_to have_received(:new)
  end
end
