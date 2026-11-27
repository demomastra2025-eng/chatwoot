require 'rails_helper'

RSpec.describe Captain::Instagram::NoiseFilter do
  let(:account) { create(:account) }
  let(:ig_channel) { create(:channel_instagram, account: account) }
  let(:ig_inbox) { ig_channel.inbox }
  let(:contact) { create(:contact, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: ig_inbox, contact: contact, status: :pending) }

  def configure_filter(patch)
    Captain::AccountSettings.new(account).update!('conversation' => { 'instagram_noise_filter' => patch })
  end

  def build_message(content: nil, content_attributes: {}, attachment_types: [], **options)
    message_type = options.fetch(:message_type, :incoming)
    message = build(
      :message,
      account: account,
      inbox: options.fetch(:inbox, ig_inbox),
      conversation: options.fetch(:conv, conversation),
      sender: message_type == :incoming ? contact : nil,
      message_type: message_type,
      private: options.fetch(:private_msg, false),
      content: content,
      content_attributes: content_attributes
    )
    attachment_types.each do |file_type|
      message.attachments.build(account_id: account.id, file_type: file_type, external_url: 'https://example.test/media/asset')
    end
    message
  end

  describe 'default-off invariance' do
    it 'returns nil for every Instagram noise shape when all flags are default/unset' do
      mention = build_message(
        content: 'sample_user упомянул Вас в истории: ',
        content_attributes: { image_type: 'story_mention', story_id: '10001', story_sender: 'sample_user' },
        attachment_types: [:video]
      )
      reel = build_message(content: nil, attachment_types: [:ig_reel])
      emoji_reply = build_message(
        content: '😡😡😡',
        content_attributes: { image_type: 'ig_story_reply', story_id: '10002', story_sender: '1784000000', story_url: 'https://example.test/story' },
        attachment_types: [:ig_story]
      )
      text_reply = build_message(
        content: 'Когда будет публикация?',
        content_attributes: { image_type: 'ig_story_reply', story_id: '10003', story_sender: '1784000000', story_url: 'https://example.test/story' },
        attachment_types: [:ig_story]
      )

      expect(described_class.skip_reason(mention)).to be_nil
      expect(described_class.skip_reason(reel)).to be_nil
      expect(described_class.skip_reason(emoji_reply)).to be_nil
      expect(described_class.skip_reason(text_reply)).to be_nil
    end
  end

  describe 'story_mention matching' do
    before { configure_filter('ignore_story_mentions' => true) }

    it 'matches real image story mention payload (#56 shape)' do
      message = build_message(
        content: 'user_alpha упомянул Вас в истории: ',
        content_attributes: { in_reply_to_external_id: nil, story_sender: 'user_alpha', story_id: '18100000001', image_type: 'story_mention' },
        attachment_types: [:image]
      )

      expect(described_class.skip_reason(message)).to eq(:story_mention)
    end

    it 'matches real video story mention payload (#57 shape)' do
      message = build_message(
        content: 'user_beta упомянул Вас в истории: ',
        content_attributes: { in_reply_to_external_id: nil, story_sender: 'user_beta', story_id: '18100000002', image_type: 'story_mention' },
        attachment_types: [:video]
      )

      expect(described_class.skip_reason(message)).to eq(:story_mention)
    end

    it 'matches story_mention attachment file_type even without image_type' do
      message = build_message(content: nil, attachment_types: [:story_mention])

      expect(described_class.skip_reason(message)).to eq(:story_mention)
    end

    it 'matches story mention metadata + media attachment + mention phrase when image_type is missing' do
      message = build_message(
        content: 'user_gamma mentioned you in their story:',
        content_attributes: { story_id: '18100000003', story_sender: 'user_gamma' },
        attachment_types: [:image]
      )

      expect(described_class.skip_reason(message)).to eq(:story_mention)
    end

    it 'does not false-positive on normal DM containing mention phrase without story metadata' do
      message = build_message(
        content: 'Привет, я упомянул Вас в истории сегодня',
        attachment_types: [:image]
      )

      expect(described_class.skip_reason(message)).to be_nil
    end

    it 'does not misclassify story_mention as story_reply when only ignore_all_story_replies is enabled' do
      configure_filter('ignore_story_mentions' => false, 'ignore_all_story_replies' => true)
      message = build_message(
        content: 'user_alpha упомянул Вас в истории: ',
        content_attributes: { story_sender: 'user_alpha', story_id: '18100000001', image_type: 'story_mention' },
        attachment_types: [:video]
      )

      expect(described_class.skip_reason(message)).to be_nil
    end
  end

  describe 'empty_reel matching' do
    before { configure_filter('ignore_empty_reels' => true) }

    it 'matches forwarded reel with nil or blank content (#59/#65 shape)' do
      nil_reel = build_message(content: nil, content_attributes: { in_reply_to_external_id: nil }, attachment_types: [:ig_reel])
      blank_reel = build_message(content: "  \n\t ", attachment_types: [:ig_reel])

      expect(described_class.skip_reason(nil_reel)).to eq(:empty_reel)
      expect(described_class.skip_reason(blank_reel)).to eq(:empty_reel)
    end

    it 'allows forwarded reel with meaningful text' do
      reel_with_text = build_message(content: 'Сколько стоит реклама в таком формате?', attachment_types: [:ig_reel])

      expect(described_class.skip_reason(reel_with_text)).to be_nil
    end

    it 'does not match shared ig_post or plain video/image/audio attachments' do
      ig_post = build_message(content: nil, content_attributes: { image_type: 'ig_post' }, attachment_types: [:ig_post])
      plain_video = build_message(content: nil, attachment_types: [:video])
      plain_image = build_message(content: nil, attachment_types: [:image])
      voice_note = build_message(content: nil, attachment_types: [:audio])

      expect(described_class.skip_reason(ig_post)).to be_nil
      expect(described_class.skip_reason(plain_video)).to be_nil
      expect(described_class.skip_reason(plain_image)).to be_nil
      expect(described_class.skip_reason(voice_note)).to be_nil
    end
  end

  describe 'emoji_story_reply and story_reply matching' do
    let(:story_reply_attrs) do
      {
        in_reply_to_external_id: nil,
        story_id: '18120000001',
        story_sender: '17840000000000001',
        story_url: 'https://example.test/ig_messaging_cdn/story'
      }
    end

    it 'matches emoji/symbol/empty story replies including keycap and ZWJ sequences (#52 shape)' do
      configure_filter('ignore_emoji_story_replies' => true)

      emoji_samples = [
        '😡😡😡', '🔥', '❤️', '👏🏻', '👍', '👨‍👩‍👧‍👦', '🇰🇿', '💯',
        '1️⃣', '2️⃣', '#️⃣', '*️⃣', "2\u20E3", '1️⃣0️⃣', '!!!', '   ', nil
      ]

      emoji_samples.each do |sample|
        message = build_message(
          content: sample,
          content_attributes: story_reply_attrs.merge(image_type: 'ig_story_reply'),
          attachment_types: [:ig_story]
        )

        expect(described_class.skip_reason(message)).to eq(:emoji_story_reply), "expected #{sample.inspect} to match :emoji_story_reply"
      end
    end

    it 'matches story reply with ig_story attachment even without image_type or with missing attachment' do
      configure_filter('ignore_emoji_story_replies' => true)

      attachment_only = build_message(content: '🔥', attachment_types: [:ig_story])
      metadata_only = build_message(content: '👍', content_attributes: story_reply_attrs.merge(image_type: 'ig_story_reply'))

      expect(described_class.skip_reason(attachment_only)).to eq(:emoji_story_reply)
      expect(described_class.skip_reason(metadata_only)).to eq(:emoji_story_reply)
    end

    it 'allows story replies with letters or digits when only ignore_emoji_story_replies is enabled (#58/#60/#62/#63 shapes)' do
      configure_filter('ignore_emoji_story_replies' => true)

      text_samples = [
        'Жарнама бағасы қанша тұрады?',
        'Надеюсь вопрос решат быстро',
        "Первая строка\nВторая строка",
        '100',
        '5000',
        '🔥 класс!',
        '👍 ok'
      ]

      text_samples.each do |sample|
        message = build_message(
          content: sample,
          content_attributes: story_reply_attrs.merge(image_type: 'ig_story_reply'),
          attachment_types: [:ig_story]
        )

        expect(described_class.skip_reason(message)).to be_nil, "expected #{sample.inspect} to be allowed"
      end
    end

    it 'matches all story replies including text when ignore_all_story_replies is enabled' do
      configure_filter('ignore_all_story_replies' => true)

      text_reply = build_message(
        content: 'Жарнама бағасы қанша тұрады?',
        content_attributes: story_reply_attrs.merge(image_type: 'ig_story_reply'),
        attachment_types: [:ig_story]
      )
      emoji_reply = build_message(
        content: '😡😡😡',
        content_attributes: story_reply_attrs.merge(image_type: 'ig_story_reply'),
        attachment_types: [:ig_story]
      )

      expect(described_class.skip_reason(text_reply)).to eq(:story_reply)
      expect(described_class.skip_reason(emoji_reply)).to eq(:story_reply)
    end

    it 'prefers :emoji_story_reply over :story_reply when both flags are enabled on an emoji reply' do
      configure_filter('ignore_emoji_story_replies' => true, 'ignore_all_story_replies' => true)

      emoji_reply = build_message(
        content: '😡😡😡',
        content_attributes: story_reply_attrs.merge(image_type: 'ig_story_reply'),
        attachment_types: [:ig_story]
      )
      text_reply = build_message(
        content: 'Комментарий к сторис',
        content_attributes: story_reply_attrs.merge(image_type: 'ig_story_reply'),
        attachment_types: [:ig_story]
      )

      expect(described_class.skip_reason(emoji_reply)).to eq(:emoji_story_reply)
      expect(described_class.skip_reason(text_reply)).to eq(:story_reply)
    end
  end

  describe 'channel, message type, and per-inbox override boundaries' do
    before do
      configure_filter(
        'ignore_story_mentions' => true,
        'ignore_empty_reels' => true,
        'ignore_emoji_story_replies' => true,
        'ignore_all_story_replies' => true
      )
    end

    it 'ignores non-Instagram channels such as web widget and plain Facebook page' do
      web_inbox = create(:inbox, account: account)
      web_conv = create(:conversation, account: account, inbox: web_inbox, contact: contact, status: :pending)
      web_msg = build_message(content: '😡😡😡', content_attributes: { image_type: 'ig_story_reply' },
                              attachment_types: [:ig_story], inbox: web_inbox, conv: web_conv)

      fb_channel = create(:channel_instagram_fb_page, account: account, instagram_id: nil)
      fb_inbox = create(:inbox, account: account, channel: fb_channel)
      fb_conv = create(:conversation, account: account, inbox: fb_inbox, contact: contact, status: :pending)
      fb_msg = build_message(content: nil, attachment_types: [:ig_reel], inbox: fb_inbox, conv: fb_conv)

      expect(described_class.skip_reason(web_msg)).to be_nil
      expect(described_class.skip_reason(fb_msg)).to be_nil
    end

    it 'matches Instagram via FacebookPage channel when instagram_id is present' do
      ig_fb_channel = create(:channel_instagram_fb_page, account: account, instagram_id: 'ig-fb-999')
      ig_fb_inbox = create(:inbox, account: account, channel: ig_fb_channel)
      ig_fb_conv = create(:conversation, account: account, inbox: ig_fb_inbox, contact: contact, status: :pending,
                                         additional_attributes: { type: 'instagram_direct_message' })
      msg = build_message(content: nil, attachment_types: [:ig_reel], inbox: ig_fb_inbox, conv: ig_fb_conv)

      expect(described_class.skip_reason(msg)).to eq(:empty_reel)
    end

    it 'returns nil for outgoing and private messages and normal text/photo DMs' do
      outgoing_reel = build_message(content: nil, attachment_types: [:ig_reel], message_type: :outgoing)
      private_reel = build_message(content: nil, attachment_types: [:ig_reel], private_msg: true)
      normal_dm = build_message(content: 'Сколько стоит реклама?')
      photo_complaint = build_message(content: 'На улице прорвало трубу', attachment_types: [:image])

      expect(described_class.skip_reason(outgoing_reel)).to be_nil
      expect(described_class.skip_reason(private_reel)).to be_nil
      expect(described_class.skip_reason(normal_dm)).to be_nil
      expect(described_class.skip_reason(photo_complaint)).to be_nil
    end

    it 'honors per-inbox overrides to enable or disable rules independently of account defaults' do
      other_ig_inbox = create(:channel_instagram, account: account).inbox
      other_conv = create(:conversation, account: account, inbox: other_ig_inbox, contact: contact, status: :pending)

      configure_filter(
        'ignore_story_mentions' => false,
        'ignore_empty_reels' => true,
        'ignore_emoji_story_replies' => false,
        'ignore_all_story_replies' => false,
        'inbox_overrides' => {
          ig_inbox.id.to_s => { 'ignore_story_mentions' => true, 'ignore_empty_reels' => false }
        }
      )

      mention_on_overridden = build_message(content_attributes: { image_type: 'story_mention' }, attachment_types: [:image])
      reel_on_overridden = build_message(content: nil, attachment_types: [:ig_reel])
      mention_on_other = build_message(content_attributes: { image_type: 'story_mention' }, attachment_types: [:image],
                                       inbox: other_ig_inbox, conv: other_conv)
      reel_on_other = build_message(content: nil, attachment_types: [:ig_reel], inbox: other_ig_inbox, conv: other_conv)

      expect(described_class.skip_reason(mention_on_overridden)).to eq(:story_mention)
      expect(described_class.skip_reason(reel_on_overridden)).to be_nil
      expect(described_class.skip_reason(mention_on_other)).to be_nil
      expect(described_class.skip_reason(reel_on_other)).to eq(:empty_reel)
    end

    it 'guards dual Channel::FacebookPage inboxes so Facebook Messenger conversations are allowed while linked Instagram Direct is filtered' do
      fb_channel = create(:channel_facebook_page, account: account, instagram_id: 'ig_dual_999', skip_auto_subscribe: true)
      fb_inbox = fb_channel.inbox
      fb_messenger_conv = create(
        :conversation,
        account: account, inbox: fb_inbox, contact: contact,
        status: :pending, additional_attributes: { 'type' => 'facebook' }
      )
      fb_plain_conv = create(
        :conversation,
        account: account, inbox: fb_inbox, contact: contact,
        status: :pending, additional_attributes: {}
      )
      ig_direct_conv = create(
        :conversation,
        account: account, inbox: fb_inbox, contact: contact,
        status: :pending, additional_attributes: { 'type' => 'instagram_direct_message' }
      )

      configure_filter('ignore_empty_reels' => true)

      messenger_reel = build_message(content: nil, attachment_types: [:ig_reel], inbox: fb_inbox, conv: fb_messenger_conv)
      plain_fb_reel = build_message(content: nil, attachment_types: [:ig_reel], inbox: fb_inbox, conv: fb_plain_conv)
      ig_direct_reel = build_message(content: nil, attachment_types: [:ig_reel], inbox: fb_inbox, conv: ig_direct_conv)

      expect(fb_inbox).to be_facebook
      expect(fb_inbox).to be_instagram
      expect(described_class.skip_reason(messenger_reel)).to be_nil
      expect(described_class.skip_reason(plain_fb_reel)).to be_nil
      expect(described_class.skip_reason(ig_direct_reel)).to eq(:empty_reel)
    end
  end

  describe '.skip_with_log?' do
    it 'persists captain_noise_filtered callback-free on persisted messages and preserves existing attributes' do
      message = create(
        :message,
        account: account, inbox: ig_inbox, conversation: conversation,
        sender: contact, message_type: :incoming, content: nil,
        additional_attributes: { 'existing_key' => 'keep' }
      )
      message.attachments.create!(account_id: account.id, file_type: :ig_reel, external_url: 'https://example.test/media/reel')
      message.reload
      original_updated_at = message.updated_at

      configure_filter('ignore_empty_reels' => true)
      expect(ActionCable.server).not_to receive(:broadcast)

      expect(described_class.skip_with_log?(message)).to be(true)
      expect(message.additional_attributes).to eq('existing_key' => 'keep', 'captain_noise_filtered' => 'empty_reel')
      expect(message.reload.additional_attributes).to eq('existing_key' => 'keep', 'captain_noise_filtered' => 'empty_reel')
      expect(message.updated_at).to eq(original_updated_at)
    end

    it 'safely marks persisted messages whose additional_attributes is nil' do
      message = create(
        :message,
        account: account, inbox: ig_inbox, conversation: conversation,
        sender: contact, message_type: :incoming, content: nil
      )
      message.attachments.create!(account_id: account.id, file_type: :ig_reel, external_url: 'https://example.test/media/reel')
      message.update_column(:additional_attributes, nil) # rubocop:disable Rails/SkipsModelValidations
      message.reload

      configure_filter('ignore_empty_reels' => true)

      expect(described_class.skip_with_log?(message)).to be(true)
      expect(message.additional_attributes).to eq('captain_noise_filtered' => 'empty_reel')
      expect(message.reload.additional_attributes).to eq('captain_noise_filtered' => 'empty_reel')
    end

    it 'sets captain_noise_filtered in memory on unsaved messages without saving and leaves it unset when filter is off' do
      unsaved_reel = build_message(content: nil, attachment_types: [:ig_reel])
      expect(described_class.skip_with_log?(unsaved_reel)).to be(false)
      expect(unsaved_reel.additional_attributes).not_to have_key('captain_noise_filtered')

      configure_filter('ignore_empty_reels' => true)
      expect(described_class.skip_with_log?(unsaved_reel)).to be(true)
      expect(unsaved_reel).not_to be_persisted
      expect(unsaved_reel.additional_attributes['captain_noise_filtered']).to eq('empty_reel')
    end
  end
end
