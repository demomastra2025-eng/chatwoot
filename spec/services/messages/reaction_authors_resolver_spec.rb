# frozen_string_literal: true

require 'rails_helper'

describe Messages::ReactionAuthorsResolver do
  let(:account) { create(:account) }

  describe '.resolve_for_messages' do
    it 'resolves Telegram group reaction peer_id from conversation group_sender and contacts without mutating DB' do
      channel = create(:channel_telegram_personal, account: account)
      inbox = channel.inbox
      group_contact = create(:contact, account: account, name: 'Team Group')
      group_ci = create(:contact_inbox, inbox: inbox, contact: group_contact, source_id: '-100123456')
      conversation = create(:conversation, account: account, inbox: inbox, contact: group_contact, contact_inbox: group_ci)

      # Participant 1 exists in conversation group_sender history
      create(
        :message,
        account: account,
        inbox: inbox,
        conversation: conversation,
        content: 'Hello from group',
        content_attributes: {
          'group_sender' => {
            'id' => '148055071',
            'name' => 'Taylor Gray',
            'username' => 'taylor_test'
          }
        }
      )

      # Participant 2 exists as a Contact with social_telegram_user_id
      create(
        :contact,
        account: account,
        name: 'Robin Smith',
        additional_attributes: { 'social_telegram_user_id' => '24999111' }
      )

      reacted_message = create(
        :message,
        account: account,
        inbox: inbox,
        conversation: conversation,
        content: 'Target message',
        content_attributes: {
          'telegram_reactions' => {
            'total_count' => 2,
            'results' => [{ 'count' => 2, 'reaction' => { 'type' => 'emoji', 'emoji' => '👍' } }],
            'recent_reactions' => [
              { 'peer_id' => { 'type' => 'user', 'id' => '148055071' }, 'reaction' => { 'type' => 'emoji', 'emoji' => '👍' } },
              { 'peer_id' => { 'type' => 'user', 'id' => '24999111' }, 'reaction' => { 'type' => 'emoji', 'emoji' => '👍' } }
            ]
          }
        }
      )

      resolved = described_class.resolve_for_messages([reacted_message])
      recent = resolved[reacted_message.id].dig('telegram_reactions', 'recent_reactions')

      expect(recent.map { |r| r['user_name'] }).to eq(['Taylor Gray', 'Robin Smith'])
      # Must NOT mutate DB on read
      expect(reacted_message.reload.content_attributes.dig('telegram_reactions', 'recent_reactions', 0, 'user_name')).to be_nil
    end

    it 'resolves WhatsApp group reaction actor JIDs from group_sender and Contact phone_number' do
      channel = create(:channel_whatsapp_web, account: account)
      inbox = channel.inbox
      group_contact = create(:contact, account: account, name: 'Clinic Chat')
      group_ci = create(:contact_inbox, inbox: inbox, contact: group_contact, source_id: '120363001@g.us')
      conversation = create(:conversation, account: account, inbox: inbox, contact: group_contact, contact_inbox: group_ci)

      create(
        :message,
        account: account,
        inbox: inbox,
        conversation: conversation,
        content: 'Hi',
        content_attributes: {
          'group_sender' => {
            'id' => '24536829@lid',
            'name' => 'Динара С.'
          }
        }
      )
      create(:contact, account: account, name: 'Бауржан', phone_number: '+77015554433')

      reacted_message = create(
        :message,
        account: account,
        inbox: inbox,
        conversation: conversation,
        content: 'Target',
        content_attributes: {
          'whatsapp_reactions' => {
            '24536829@lid' => { 'emoji' => '❤️', 'timestamp' => '1700000001' },
            '77015554433@s.whatsapp.net' => { 'emoji' => '🔥', 'timestamp' => '1700000002' },
            'business' => { 'emoji' => '🔥', 'user_name' => 'Оператор' }
          }
        }
      )

      resolved = described_class.resolve_for_messages([reacted_message])
      wa = resolved[reacted_message.id]['whatsapp_reactions']

      expect(wa.dig('24536829@lid', 'user_name')).to eq('Динара С.')
      expect(wa.dig('77015554433@s.whatsapp.net', 'user_name')).to eq('Бауржан')
      expect(wa.dig('business', 'user_name')).to eq('Оператор')
    end

    it 'resolves a staff reaction only for members of the message account' do
      staff = create(:user, account: account, name: 'Local agent')
      foreign_staff = create(:user, account: create(:account), name: 'Other agent')
      message = build(
        :message,
        account: account,
        content_attributes: {
          'telegram_reactions' => {
            'recent_reactions' => [
              { 'user_id' => staff.id, 'chosen' => true },
              { 'user_id' => foreign_staff.id, 'chosen' => true }
            ]
          }
        }
      )

      resolved = described_class.call(message.content_attributes, message: message)
      expect(resolved.dig('telegram_reactions', 'recent_reactions').pluck('user_name')).to eq(['Local agent', nil])
    end

    it 'returns empty hash immediately when messages have no unresolved reaction actors' do
      message = create(:message, account: account, content: 'Plain text')
      expect(described_class.resolve_for_messages([message])).to eq({})
    end
  end
end
