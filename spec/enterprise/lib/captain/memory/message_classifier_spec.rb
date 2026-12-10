require 'rails_helper'

RSpec.describe Captain::Memory::MessageClassifier do
  let(:account) { create(:account) }
  let(:wa_channel) { create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false) }
  let(:wa_inbox) { create(:inbox, account: account, channel: wa_channel) }
  let(:conversation) { create(:conversation, account: account, inbox: wa_inbox) }

  describe '.background_broadcast?' do
    it 'detects marketing campaigns, WhatsApp marketing templates, touches, and system templates' do
      campaign_msg = build(:message, account: account, inbox: wa_inbox, conversation: conversation,
                                     message_type: :outgoing, additional_attributes: { 'campaign_id' => 42 })
      wa_marketing = build(:message, account: account, inbox: wa_inbox, conversation: conversation,
                                     message_type: :outgoing,
                                     additional_attributes: { 'template_params' => { 'category' => 'MARKETING' } })
      touch_msg = build(:message, account: account, inbox: wa_inbox, conversation: conversation,
                                  message_type: :outgoing, additional_attributes: { 'touch_id' => 7 })
      template_msg = build(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :template)

      expect(described_class.background_broadcast?(campaign_msg)).to be(true)
      expect(described_class.background_broadcast?(wa_marketing)).to be(true)
      expect(described_class.background_broadcast?(touch_msg)).to be(true)
      expect(described_class.background_broadcast?(template_msg)).to be(true)
    end

    it 'returns false for regular customer and agent messages' do
      incoming = build(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :incoming, content: 'Привет')
      outgoing = build(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :outgoing, content: 'Добрый день')

      expect(described_class.background_broadcast?(incoming)).to be(false)
      expect(described_class.background_broadcast?(outgoing)).to be(false)
    end

    it 'stays safe without TypeError when nested metadata fields are corrupt non-Hash values (M12)' do
      corrupt_msg = build(
        :message,
        account: account, inbox: wa_inbox, conversation: conversation,
        message_type: :outgoing, content: 'Обычный ответ',
        content_attributes: { 'whatsapp_delivery' => { 'pricing' => 'bad' }, 'template_params' => 'bad' },
        additional_attributes: { 'template_params' => 'bad' }
      )
      corrupt_call = Telephony::CallSession.new(
        direction: 'inbound', status: 'completed', metadata: { 'ai_voice' => 'bad' }
      )
      corrupt_call_nested = Telephony::CallSession.new(
        direction: 'outbound', status: 'completed', metadata: { 'ai_voice' => { 'transcript' => 'bad' } }
      )

      expect { described_class.background_broadcast?(corrupt_msg) }.not_to raise_error
      expect(described_class.background_broadcast?(corrupt_msg)).to be(false)
      expect { described_class.call_text(corrupt_call) }.not_to raise_error
      expect { described_class.call_text(corrupt_call_nested) }.not_to raise_error
    end
  end

  describe '.call_text (M10)' do
    it 'maps incoming/inbound and outgoing/outbound directions accurately for both Call and Telephony::CallSession' do
      incoming_call = Call.new(direction: :incoming, status: 'completed', duration_seconds: 95, transcript: 'Запись на осмотр')
      outgoing_call = Call.new(direction: :outgoing, status: 'completed', duration_seconds: 40, transcript: 'Напоминание')
      inbound_session = Telephony::CallSession.new(direction: 'inbound', status: 'completed', duration_seconds: 60, summary: 'Звонок клиента')

      expect(described_class.call_text(incoming_call)).to start_with('входящий, completed, 95с — Запись на осмотр')
      expect(described_class.call_text(outgoing_call)).to start_with('исходящий, completed, 40с — Напоминание')
      expect(described_class.call_text(inbound_session)).to start_with('входящий, completed, 60с — Звонок клиента')
    end
  end

  describe '.soft_deleted? (L14)' do
    it 'detects soft-deleted messages via content_attributes deleted flag' do
      deleted = build(:message, account: account, inbox: wa_inbox, conversation: conversation,
                                content: 'Это сообщение было удалено', content_attributes: { 'deleted' => true })
      normal = build(:message, account: account, inbox: wa_inbox, conversation: conversation, content: 'Привет')

      expect(described_class.soft_deleted?(deleted)).to be(true)
      expect(described_class.soft_deleted?(normal)).to be(false)
    end
  end

  describe '.channel_badge' do
    it 'maps inbox channel types to explicit Russian/platform badges' do
      expect(described_class.channel_badge(wa_inbox)).to eq('[WhatsApp]')
      expect(described_class.channel_badge(nil)).to eq('[Чат]')
    end
  end

  describe 'call searchable text and centered transcript excerpt when summary is short (M9)' do
    it 'finds keywords in full final_items transcript even when short summary is present' do
      long_prefix = 'Обычный разговор про расписание клиники. ' * 12
      call = Telephony::CallSession.new(
        summary: 'Короткий итог звонка',
        direction: 'inbound',
        status: 'completed',
        duration_seconds: 95,
        metadata: {
          'ai_voice' => {
            'transcript' => {
              'final_items' => [
                { 'speaker' => 'caller', 'text' => "#{long_prefix}Интересует элайнер-квант на верхнюю челюсть." }
              ]
            }
          }
        }
      )

      expect(described_class.call_searchable_text(call)).to include('элайнер-квант')
      excerpt = described_class.call_text(call, highlight: 'элайнер-квант', max_chars: 240)
      expect(excerpt).to include('элайнер-квант')
      expect(excerpt.length).to be <= 240
    end
  end
end
