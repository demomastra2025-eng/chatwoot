# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Messages::InChatSearchService do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }

  describe '#perform' do
    it 'returns empty payload for blank query' do
      create(:message, account: account, inbox: inbox, conversation: conversation, content: 'Hello')

      result = described_class.new(messages_scope: conversation.messages, query: '   ').perform

      expect(result).to eq(
        payload: [],
        meta: { total_count: 0, truncated: false, query: '' }
      )
    end

    it 'matches text content, voice note transcribed_text, and parsed_text while excluding deleted and activity messages' do
      text_msg = create(:message, account: account, inbox: inbox, conversation: conversation,
                                  content: 'Контрольный код 47 отправлен', created_at: 4.hours.ago)
      audio_msg = create(:message, account: account, inbox: inbox, conversation: conversation,
                                   content: nil, created_at: 3.hours.ago)
      audio_msg.attachments.create!(
        account: account,
        file_type: :audio,
        meta: { 'transcribed_text' => 'Голосовое сообщение: контрольный номер 47' }
      )
      doc_msg = create(:message, account: account, inbox: inbox, conversation: conversation,
                                 content: nil, created_at: 2.hours.ago)
      doc_msg.attachments.create!(
        account: account,
        file_type: :file,
        meta: { 'parsed_text' => 'CSV Контрольный список' }
      )
      deleted_msg = create(:message, account: account, inbox: inbox, conversation: conversation,
                                     content: 'Контрольный удалённый', content_attributes: { deleted: true })
      activity_msg = create(:message, account: account, inbox: inbox, conversation: conversation,
                                      message_type: :activity, content: 'Контрольный системный лог')

      result = described_class.new(messages_scope: conversation.messages, query: 'контрольный').perform

      expect(result[:meta]).to eq(total_count: 3, truncated: false, query: 'контрольный')
      expect(result[:payload].pluck(:id)).to eq([text_msg.id, audio_msg.id, doc_msg.id])
      expect(result[:payload].pluck(:match_source)).to eq(%w[content audio_transcript attachment])
      expect(result[:payload].pluck(:id)).not_to include(deleted_msg.id, activity_msg.id)
    end

    it 'matches voice call transcripts stored as double-encoded JSON strings' do
      call_msg = create(:message, account: account, inbox: inbox, conversation: conversation,
                                  content: 'Voice Call', content_type: :voice_call, created_at: 1.hour.ago)
      double_encoded = {
        data: {
          status: 'completed',
          call_direction: 'outbound',
          recording: {
            transcription: {
              summary: 'Обсудили контрольный визит на вторник',
              text: ''
            }
          }
        }
      }.to_json
      ActiveRecord::Base.connection.execute(
        ActiveRecord::Base.sanitize_sql_array(
          ['UPDATE messages SET content_attributes = to_json(?::text) WHERE id = ?', double_encoded, call_msg.id]
        )
      )

      result = described_class.new(messages_scope: conversation.messages, query: 'контрольный').perform

      expect(result[:meta]).to eq(total_count: 1, truncated: false, query: 'контрольный')
      expect(result[:payload].pluck(:id)).to eq([call_msg.id])
      expect(result[:payload].pluck(:match_source)).to eq(%w[call_transcript])
    end

    it 'does not match Voice Call placeholder content or JSON metadata keys in transcript_items' do
      call_msg = create(
        :message,
        account: account,
        inbox: inbox,
        conversation: conversation,
        content: 'Voice Call',
        content_type: :voice_call,
        content_attributes: {
          data: {
            status: 'completed',
            transcript_items: [
              { speaker: 'client', timestamp: '00:05', text: 'Нужна доставка завтра' }
            ]
          }
        }
      )

      expect(described_class.new(messages_scope: conversation.messages, query: 'Voice Call').perform[:payload]).to be_empty
      expect(described_class.new(messages_scope: conversation.messages, query: 'speaker').perform[:payload]).to be_empty
      expect(described_class.new(messages_scope: conversation.messages, query: 'доставка').perform[:payload].pluck(:id)).to eq([call_msg.id])
    end

    it 'falls back to default limit for non-scalar limit params' do
      msg = create(:message, account: account, inbox: inbox, conversation: conversation, content: 'hello world')

      result = described_class.new(messages_scope: conversation.messages, query: 'hello', limit: ['10']).perform

      expect(result[:payload].pluck(:id)).to eq([msg.id])
    end

    it 'safely escapes SQL LIKE wildcards' do
      exact = create(:message, account: account, inbox: inbox, conversation: conversation, content: 'Скидка 50% сегодня')
      create(:message, account: account, inbox: inbox, conversation: conversation, content: 'Скидка 500 сегодня')

      result = described_class.new(messages_scope: conversation.messages, query: '50%').perform

      expect(result[:payload].pluck(:id)).to eq([exact.id])
    end

    it 'truncates to the newest N matches while preserving chronological order and reporting total_count' do
      m1 = create(:message, account: account, inbox: inbox, conversation: conversation, content: 'match one', created_at: 3.hours.ago)
      m2 = create(:message, account: account, inbox: inbox, conversation: conversation, content: 'match two', created_at: 2.hours.ago)
      m3 = create(:message, account: account, inbox: inbox, conversation: conversation, content: 'match three', created_at: 1.hour.ago)

      result = described_class.new(messages_scope: conversation.messages, query: 'match', limit: 2).perform

      expect(result[:meta]).to eq(total_count: 3, truncated: true, query: 'match')
      expect(result[:payload].pluck(:id)).to eq([m2.id, m3.id])
      expect(result[:payload].pluck(:id)).not_to include(m1.id)
    end
  end
end
