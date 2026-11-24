require 'rails_helper'

RSpec.describe Conversations::LastReactionSyncService do
  include ActiveSupport::Testing::TimeHelpers
  include ActiveJob::TestHelper

  let(:account) { create(:account) }
  let(:user) { create(:user, account: account, role: :administrator) }

  describe 'WhatsApp incoming and outgoing reactions' do
    let(:channel) do
      create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud',
                                validate_provider_config: false, sync_templates: false)
    end
    let(:contact_inbox) { create(:contact_inbox, inbox: channel.inbox, source_id: '15551234567') }
    let(:conversation) do
      create(:conversation, account: account, inbox: channel.inbox,
                            contact: contact_inbox.contact, contact_inbox: contact_inbox)
    end
    let!(:target_message) do
      create(:message, account: account, inbox: channel.inbox, conversation: conversation,
                       message_type: :outgoing, source_id: 'wamid.target.1',
                       content: 'Договор отправлен', created_at: Time.zone.at(1_700_000_000))
    end

    before do
      stub_request(:post, %r{https://graph\.facebook\.com/.*/messages})
        .to_return(status: 200, body: { messages: [{ id: 'wamid.out.react' }] }.to_json,
                   headers: { 'Content-Type' => 'application/json' })
    end

    def apply_wa_reaction(emoji:, event_id:, timestamp:, from: '15551234567', outgoing_echo: false)
      Whatsapp::IncomingMessageMutationService.new(
        inbox: channel.inbox,
        message: {
          id: event_id,
          from: from,
          timestamp: timestamp.to_s,
          type: 'reaction',
          reaction: { message_id: target_message.source_id, emoji: emoji }
        },
        outgoing_echo: outgoing_echo
      ).perform
    end

    it 'stores incoming customer reaction, falls back to remaining reaction on unreact, and clears when all removed' do
      travel_to(Time.zone.at(1_700_000_050)) do
        Messages::ReactionService.new(message: target_message, user: user, emoji: '👍').perform
      end

      expect(conversation.reload.last_reaction_payload).to include(
        'emoji' => '👍',
        'is_outgoing' => true,
        'reacted_at' => 1_700_000_050,
        'message_id' => target_message.id,
        'target_preview' => 'Договор отправлен'
      )

      apply_wa_reaction(emoji: '❤️', event_id: 'wamid.react.1', timestamp: 1_700_000_120)
      expect(conversation.reload.last_reaction_payload).to include(
        'emoji' => '❤️',
        'is_outgoing' => false,
        'reacted_at' => 1_700_000_120,
        'target_preview' => 'Договор отправлен'
      )

      # Customer unreacts -> falls back to agent's still-active 👍 (which is >= target_message.created_at)
      apply_wa_reaction(emoji: '', event_id: 'wamid.react.2', timestamp: 1_700_000_180)
      expect(conversation.reload.last_reaction_payload).to include(
        'emoji' => '👍',
        'is_outgoing' => true,
        'reacted_at' => 1_700_000_050
      )

      # Agent toggles off 👍 -> no active reactions remain -> nil
      travel_to(Time.zone.at(1_700_000_200)) do
        Messages::ReactionService.new(message: target_message.reload, user: user, emoji: '👍').perform
      end
      expect(conversation.reload.last_reaction_payload).to be_nil
    end

    it 'clears reaction preview when a newer public message arrives afterwards (including same-second arrival)' do
      apply_wa_reaction(emoji: '🔥', event_id: 'wamid.react.same', timestamp: 1_700_000_100)
      expect(conversation.reload.last_reaction_payload['emoji']).to eq('🔥')

      # Activity message or private note does NOT hide the reaction preview
      create(:message, account: account, inbox: channel.inbox, conversation: conversation,
                       message_type: :activity, content: 'Assigned to agent', created_at: Time.zone.at(1_700_000_120))
      create(:message, account: account, inbox: channel.inbox, conversation: conversation,
                       message_type: :outgoing, private: true, content: 'Internal note', created_at: Time.zone.at(1_700_000_130))
      expect(conversation.reload.last_reaction_payload['emoji']).to eq('🔥')

      # Newer public message arriving even within the exact same second supersedes reaction
      newer = create(:message, account: account, inbox: channel.inbox, conversation: conversation,
                               message_type: :incoming, content: 'Спасибо!', created_at: Time.zone.at(1_700_000_100))
      expect(conversation.reload.last_reaction_payload).to be_nil
      expect(conversation.last_reaction_payload(last_message: newer)).to be_nil
    end

    it 'hides reaction preview when target message is revoked/deleted or private and truncates long text' do
      long_msg = create(:message, account: account, inbox: channel.inbox, conversation: conversation,
                                  message_type: :incoming, source_id: 'wamid.long',
                                  content: 'А' * 140, created_at: Time.zone.at(1_700_000_200))
      Whatsapp::IncomingMessageMutationService.new(
        inbox: channel.inbox,
        message: {
          id: 'wamid.react.long', from: 'business', timestamp: '1700000250',
          type: 'reaction', reaction: { message_id: long_msg.source_id, emoji: '❤️' }
        },
        outgoing_echo: true
      ).perform

      payload = conversation.reload.last_reaction_payload
      expect(payload['is_outgoing']).to be(true)
      expect(payload['target_preview'].length).to be <= 80
      expect(payload['target_preview']).to end_with('…')

      # Revoke the reacted message -> must NOT leak deleted text
      Whatsapp::IncomingMessageMutationService.new(
        inbox: channel.inbox,
        message: {
          id: 'wamid.revoke.long', from: '15551234567', timestamp: '1700000300',
          type: 'revoke', revoke: { original_message_id: long_msg.source_id }
        },
        outgoing_echo: false
      ).perform

      expect(conversation.reload.last_reaction_payload).to be_nil
    end
  end

  describe 'Telegram Bot, Telegram Personal, Instagram, and Facebook Messenger channels' do
    it 'handles Telegram Bot message_reaction and unreact' do
      tg_channel = create(:channel_telegram, account: account)
      ci = create(:contact_inbox, inbox: tg_channel.inbox, source_id: '998877')
      conv = create(:conversation, account: account, inbox: tg_channel.inbox, contact: ci.contact, contact_inbox: ci)
      create(:message, account: account, inbox: tg_channel.inbox, conversation: conv,
                       source_id: '55', content: 'Сәлем!', created_at: Time.zone.at(1_700_000_000))

      Telegram::UpdateMessageService.new(
        inbox: tg_channel.inbox,
        params: {
          message_reaction: {
            chat: { id: '998877' }, message_id: 55, date: 1_700_000_060,
            user: { id: 1234, is_bot: false },
            old_reaction: [], new_reaction: [{ type: 'emoji', emoji: '❤️' }]
          }
        }
      ).perform

      expect(conv.reload.last_reaction_payload).to include(
        'emoji' => '❤️', 'is_outgoing' => false, 'target_preview' => 'Сәлем!'
      )

      Telegram::UpdateMessageService.new(
        inbox: tg_channel.inbox,
        params: {
          message_reaction: {
            chat: { id: '998877' }, message_id: 55, date: 1_700_000_090,
            user: { id: 1234, is_bot: false },
            old_reaction: [{ type: 'emoji', emoji: '❤️' }], new_reaction: []
          }
        }
      ).perform

      expect(conv.reload.last_reaction_payload).to be_nil
    end

    it 'handles Telegram Personal reaction snapshots and snapshot clear' do
      tgp_channel = create(:channel_telegram_personal, account: account)
      ci = create(:contact_inbox, inbox: tgp_channel.inbox, source_id: '23')
      conv = create(:conversation, account: account, inbox: tgp_channel.inbox, contact: ci.contact, contact_inbox: ci)
      msg = create(:message, account: account, inbox: tgp_channel.inbox, conversation: conv,
                             source_id: '101', content: 'Проверка', created_at: Time.zone.at(1_700_000_000))

      TelegramPersonal::UpdateMessageService.new(
        inbox: tgp_channel.inbox,
        params: {
          chat_id: '23', message_id: '101', date: 1_700_000_050,
          reactions: { total_count: 1, results: [{ reaction: { type: 'emoji', emoji: '🔥' }, count: 1 }] }
        }
      ).perform

      expect(conv.reload.last_reaction_payload).to include('emoji' => '🔥', 'is_outgoing' => false)

      TelegramPersonal::UpdateMessageService.new(
        inbox: tgp_channel.inbox,
        params: { chat_id: '23', message_id: '101', reactions: { total_count: 0, results: [] } }
      ).perform

      expect(conv.reload.last_reaction_payload).to be_nil
      expect(msg.reload.content_attributes['edited']).to be_nil
    end

    it 'handles Instagram Direct webhook reactions and unreacts' do
      ig_channel = create(:channel_instagram, account: account, instagram_id: 'ig-biz-1')
      ci = create(:contact_inbox, inbox: ig_channel.inbox, source_id: 'ig-user-9')
      conv = create(:conversation, account: account, inbox: ig_channel.inbox, contact: ci.contact, contact_inbox: ci)
      msg = create(:message, account: account, inbox: ig_channel.inbox, conversation: conv,
                             source_id: 'mid.ig.1', content: 'Price list', created_at: Time.zone.at(1_700_000_000))

      react_entry = {
        id: 'ig-biz-1',
        messaging: [{
          sender: { id: 'ig-user-9' },
          recipient: { id: 'ig-biz-1' },
          timestamp: 1_700_000_040_000,
          reaction: { mid: msg.source_id, action: 'react', reaction: 'love' }
        }]
      }
      Webhooks::InstagramEventsJob.perform_now([react_entry])

      expect(conv.reload.last_reaction_payload).to include(
        'emoji' => '❤️', 'is_outgoing' => false, 'reacted_at' => 1_700_000_040, 'target_preview' => 'Price list'
      )

      unreact_entry = {
        id: 'ig-biz-1',
        messaging: [{
          sender: { id: 'ig-user-9' },
          recipient: { id: 'ig-biz-1' },
          timestamp: 1_700_000_080_000,
          reaction: { mid: msg.source_id, action: 'unreact' }
        }]
      }
      Webhooks::InstagramEventsJob.perform_now([unreact_entry])

      expect(conv.reload.last_reaction_payload).to be_nil
    end

    it 'handles Facebook Messenger reactions and echo reactions' do
      fb_channel = Channel::FacebookPage.create!(
        account: account, page_id: 'fb-page-1', page_access_token: 'tok',
        user_access_token: 'utok', skip_auto_subscribe: true
      )
      inbox = create(:inbox, account: account, channel: fb_channel, greeting_enabled: false)
      ci = create(:contact_inbox, inbox: inbox, source_id: 'fb-psid-1')
      conv = create(:conversation, account: account, inbox: inbox, contact: ci.contact, contact_inbox: ci)
      msg = create(:message, account: account, inbox: inbox, conversation: conv,
                             source_id: 'mid.fb.1', content: 'Hello FB', created_at: Time.zone.at(1_700_000_000))

      parser = Integrations::Facebook::MessageParser.new({
        messaging: {
          sender: { id: 'fb-page-1' },
          recipient: { id: 'fb-psid-1' },
          timestamp: 1_700_000_070_000,
          reaction: { mid: msg.source_id, action: 'react', emoji: '👍' }
        }
      }.to_json)
      Integrations::Facebook::MessageCreator.new(parser).perform

      expect(conv.reload.last_reaction_payload).to include(
        'emoji' => '👍', 'is_outgoing' => true, 'target_preview' => 'Hello FB'
      )
    end
  end

  describe 'media-only target classification' do
    let(:channel) do
      create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud',
                                validate_provider_config: false, sync_templates: false)
    end
    let(:ci) { create(:contact_inbox, inbox: channel.inbox, source_id: '15550009999') }
    let(:conv) { create(:conversation, account: account, inbox: channel.inbox, contact: ci.contact, contact_inbox: ci) }

    it 'classifies photo, voice, video, file, sticker, location, and contact without leaking sticker URLs' do
      cases = [
        { attrs: {}, content: nil, content_type: :text, att: :image, mime: 'image/png', expected: 'photo' },
        { attrs: { 'voice_note' => true }, content: nil, content_type: :text, att: :audio, mime: 'audio/ogg', expected: 'voice' },
        { attrs: {}, content: nil, content_type: :text, att: :video, mime: 'video/mp4', expected: 'video' },
        { attrs: {}, content: nil, content_type: :text, att: :file, mime: 'application/pdf', expected: 'file' },
        { attrs: {}, content: 'https://cdn.example/sticker.webp', content_type: :sticker, att: nil, mime: nil, expected: 'sticker' },
        { attrs: {}, content: nil, content_type: :text, att: :location, mime: nil, expected: 'location' },
        { attrs: {}, content: nil, content_type: :text, att: :contact, mime: nil, expected: 'contact' }
      ]

      cases.each_with_index do |item, idx|
        ts = 1_700_001_000 + (idx * 20)
        msg = conv.messages.new(
          account: account, inbox: channel.inbox, message_type: :incoming,
          source_id: "wamid.media.#{idx}", content: item[:content],
          content_type: item[:content_type], content_attributes: item[:attrs],
          created_at: Time.zone.at(ts)
        )
        if item[:att]
          attachment = msg.attachments.new(account_id: account.id, file_type: item[:att])
          if item[:mime]
            attachment.file.attach(
              io: File.open(Rails.root.join('spec/assets/avatar.png')),
              filename: "sample_#{idx}",
              content_type: item[:mime]
            )
          end
        end
        msg.save!

        Whatsapp::IncomingMessageMutationService.new(
          inbox: channel.inbox,
          message: {
            id: "wamid.react.media.#{idx}", from: '15550009999', timestamp: (ts + 5).to_s,
            type: 'reaction', reaction: { message_id: msg.source_id, emoji: '❤️' }
          },
          outgoing_echo: false
        ).perform

        payload = conv.reload.last_reaction_payload
        expect(payload['target_preview']).to be_nil
        expect(payload['target_media_type']).to eq(item[:expected])
      end
    end
  end

  describe 'safety invariants & serializers (no AI/webhook/hook triggers)' do
    let(:channel) do
      create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud',
                                validate_provider_config: false, sync_templates: false)
    end
    let(:ci) { create(:contact_inbox, inbox: channel.inbox, source_id: '15557778888') }
    let(:conv) do
      create(:conversation, account: account, inbox: channel.inbox, contact: ci.contact, contact_inbox: ci,
                            last_activity_at: Time.zone.at(1_700_000_000))
    end
    let!(:msg) do
      create(:message, account: account, inbox: channel.inbox, conversation: conv,
                       message_type: :outgoing, source_id: 'wamid.safe.1', content: 'Hello safe',
                       created_at: Time.zone.at(1_700_000_000))
    end

    before do
      create(:inbox_member, inbox: channel.inbox, user: user)
      create(:webhook, account: account, subscriptions: %w[message_updated conversation_updated])
      Integrations::Hook.create!(
        account: account, inbox: channel.inbox, app_id: 'dialogflow',
        status: :enabled, settings: { project_id: 'p', credentials: {} }
      )
    end

    it 'does not enqueue outbound webhooks, Dialogflow hooks, or mutate last_activity_at / unread_count', :aggregate_failures do
      original_activity = conv.reload.last_activity_at.to_i
      clear_enqueued_jobs

      Whatsapp::IncomingMessageMutationService.new(
        inbox: channel.inbox,
        message: {
          id: 'wamid.safe.react', from: '15557778888', timestamp: '1700000050',
          type: 'reaction', reaction: { message_id: msg.source_id, emoji: '👍' }
        },
        outgoing_echo: false
      ).perform

      event = Events::Base.new(
        'message.updated', Time.zone.now,
        message: msg.reload,
        previous_changes: {
          'content_attributes' => [{}, msg.content_attributes],
          'updated_at' => [1.minute.ago, Time.zone.now]
        }
      )
      WebhookListener.instance.message_updated(event)
      HookListener.instance.message_updated(event)

      expect(WebhookJob).not_to have_been_enqueued
      expect(HookJob).not_to have_been_enqueued
      expect(conv.reload.last_activity_at.to_i).to eq(original_activity)
      expect(conv.unread_incoming_messages_count).to eq(0)
      expect(conv.push_event_data[:last_reaction]).to include('emoji' => '👍', 'target_preview' => 'Hello safe')
      expect(msg.push_event_data.dig(:conversation, :last_reaction)).to include('emoji' => '👍')
    end

    it 'recursively strips last_reaction across all external and webhook message/conversation payloads', :aggregate_failures do
      Whatsapp::IncomingMessageMutationService.new(
        inbox: channel.inbox,
        message: {
          id: 'wamid.safe.ext', from: '15557778888', timestamp: '1700000050',
          type: 'reaction', reaction: { message_id: msg.source_id, emoji: '👍' }
        },
        outgoing_echo: false
      ).perform

      fresh_conv = conv.reload
      fresh_msg = msg.reload
      presenter = Conversations::EventDataPresenter.new(fresh_conv)

      has_last_reaction = lambda do |node|
        case node
        when Hash
          node.any? { |k, v| k.to_s == 'last_reaction' || has_last_reaction.call(v) }
        when Array
          node.any? { |item| has_last_reaction.call(item) }
        else
          false
        end
      end

      expect(has_last_reaction.call(fresh_msg.external_push_event_data)).to be(false)
      expect(has_last_reaction.call(fresh_msg.webhook_push_event_data)).to be(false)
      expect(has_last_reaction.call(presenter.webhook_data)).to be(false)
      expect(has_last_reaction.call(presenter.external_push_data)).to be(false)
    end
  end

  describe 'concurrency safety and unbounded active reaction fallback' do
    let(:conv) { create(:conversation, account: account, additional_attributes: { 'initial_key' => 'keep' }) }

    it 'preserves competing additional_attributes writes and newer reactions when called on a stale conversation', :aggregate_failures do
      m1 = create(:message, account: account, inbox: conv.inbox, conversation: conv, content: 'First', created_at: Time.zone.at(1_700_000_010))
      m2 = create(:message, account: account, inbox: conv.inbox, conversation: conv, content: 'Second', created_at: Time.zone.at(1_700_000_020))
      m1.update!(
        content_attributes: { 'reaction_actors' => { 'in:1' => { 'emoji' => '👍', 'is_outgoing' => false, 'reacted_at' => 1_700_000_050 } } }
      )

      stale_conv = Conversation.find(conv.id)
      competing_writer = Conversation.find(conv.id)
      competing_writer.update!(additional_attributes: competing_writer.additional_attributes.merge('concurrent_key' => 'must_survive'))
      m2.update!(
        content_attributes: { 'reaction_actors' => { 'in:1' => { 'emoji' => '🔥', 'is_outgoing' => false, 'reacted_at' => 1_700_000_090 } } }
      )

      described_class.new(stale_conv).perform

      reloaded = conv.reload
      expect(reloaded.additional_attributes).to include('initial_key' => 'keep', 'concurrent_key' => 'must_survive')
      expect(reloaded.last_reaction_payload).to include('emoji' => '🔥', 'message_id' => m2.id)
      expect(stale_conv.additional_attributes).to include('concurrent_key' => 'must_survive')
      expect(stale_conv.changed?).to be(false)
    end

    it 'resolves reactions and unreact fallbacks on old messages past >30 newer messages and empty snapshots', :aggregate_failures do
      oldest = create(:message, account: account, inbox: conv.inbox, conversation: conv, content: 'Oldest', created_at: 3.hours.ago)
      fallback = create(:message, account: account, inbox: conv.inbox, conversation: conv, content: 'Fallback', created_at: 2.hours.ago)
      fallback.update!(
        content_attributes: { 'reaction_actors' => { 'in:1' => { 'emoji' => '❤️', 'is_outgoing' => false, 'reacted_at' => 30.minutes.ago.to_i } } }
      )
      35.times do |idx|
        create(:message, account: account, inbox: conv.inbox, conversation: conv, content: "Msg #{idx}",
                         created_at: 1.hour.ago + idx.seconds,
                         content_attributes: { 'telegram_reactions' => { 'results' => [] } })
      end

      oldest.update!(
        content_attributes: { 'reaction_actors' => { 'in:1' => { 'emoji' => '👍', 'is_outgoing' => false, 'reacted_at' => Time.current.to_i } } }
      )
      expect(conv.reload.last_reaction_payload).to include('emoji' => '👍', 'target_preview' => 'Oldest')

      oldest.update!(content_attributes: {})
      expect(conv.reload.last_reaction_payload).to include('emoji' => '❤️', 'target_preview' => 'Fallback')
    end
  end
end
