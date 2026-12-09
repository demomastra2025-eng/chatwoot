require 'rails_helper'

RSpec.describe Instagram::BaseSendService do
  let(:account) { create(:account) }
  let(:conversation) { create(:conversation, inbox: inbox, account: account) }
  let(:rating_items) { 5.downto(1).map { |rating| { title: "#{rating} ⭐", value: "#{rating} ⭐" } } }
  let(:message) do
    create(:message, conversation: conversation, inbox: inbox, account: account, message_type: :outgoing,
                     content: 'Как Вы оцените размещение?', content_type: :input_select,
                     content_attributes: { items: rating_items })
  end

  shared_examples 'Instagram quick replies' do
    before do
      allow(GlobalConfig).to receive(:get).and_call_original
      allow(GlobalConfig).to receive(:get).with(flag).and_return(flag => true)
      allow(GlobalConfigService).to receive(:load).and_call_original
      allow(GlobalConfigService).to receive(:load).with(flag, nil).and_return(true)
    end

    it 'posts all five survey ratings as JSON with the original title and payload' do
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

    it 'accepts 13 replies including a 20-character emoji title and 1000-character payload' do
      create(:message, inbox: inbox, account: account, conversation: conversation, message_type: :incoming, created_at: 23.hours.ago)
      title = "#{'a' * 17}5 ⭐"
      value = 'a' * 1000
      items = [{ title: title, value: value }] + Array.new(12) { |index| { title: "Option #{index + 1}" } }
      message.update!(content_attributes: { items: items })
      request = stub_request(:post, endpoint).with do |req|
        replies = JSON.parse(req.body).dig('message', 'quick_replies')
        expect(replies.size).to eq(13)
        expect(replies.first).to eq('content_type' => 'text', 'title' => title, 'payload' => value)
        expect(replies.last).to include('title' => 'Option 12', 'payload' => 'Option 12')
      end.to_return_json(body: { message_id: 'rating-message-id' })

      sender.new(message: message).perform

      expect(request).to have_been_requested.once
    end

    first_option = { title: 'First option' }.freeze
    {
      '14 replies' => Array.new(13) { |index| { title: "Extra #{index + 1}" } },
      'a 21-character emoji title' => [{ title: "#{'a' * 18}5 ⭐" }],
      'a 1001-character payload' => [{ title: 'Long value', value: 'a' * 1001 }],
      'a blank title' => [{ title: ' ', value: 'hidden' }],
      'a blank payload' => [{ title: 'Valid title', value: '' }]
    }.each do |violation, invalid_items|
      it "sends the visible options as plain text with #{violation}" do
        create(:message, inbox: inbox, account: account, conversation: conversation, message_type: :incoming, created_at: 23.hours.ago)
        items = [first_option, *invalid_items]
        message.update!(content_attributes: { items: items })
        option_lines = items.filter_map { |item| "- #{item[:title]}" if item[:title].present? }
        request = stub_request(:post, endpoint).with do |req|
          payload = Rack::Utils.parse_nested_query(req.body)
          expect(payload.fetch('message')).to eq('text' => "#{message.content}\n\n#{option_lines.join("\n")}")
        end.to_return_json(body: { message_id: 'rating-message-id' })

        sender.new(message: message).perform

        expect(request).to have_been_requested.once
        expect(message.reload.source_id).to eq('rating-message-id')
      end
    end

    it 'sends a long fallback in UTF-8 parts that fit the text message limit' do
      create(:message, inbox: inbox, account: account, conversation: conversation, message_type: :incoming, created_at: 23.hours.ago)
      title = '⭐' * 334
      message.update!(content_attributes: { items: [{ title: 'First option' }, { title: title }] })
      sent_parts = []
      request = stub_request(:post, endpoint).to_return do |req|
        payload = Rack::Utils.parse_nested_query(req.body).fetch('message')
        expect(payload.keys).to eq(['text'])
        sent_parts << payload.fetch('text')
        {
          status: 200,
          headers: { 'Content-Type' => 'application/json' },
          body: { message_id: "part-#{sent_parts.size}" }.to_json
        }
      end

      sender.new(message: message).perform

      expect(request).to have_been_requested.twice
      expect(sent_parts).to all(satisfy { |part| part.valid_encoding? && part.bytesize <= 1000 })
      expect(sent_parts.join).to eq("#{message.content}\n\n- First option\n- #{title}")
      expect(message.reload.source_id).to eq('part-2')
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
