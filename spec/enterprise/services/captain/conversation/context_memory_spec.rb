# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::Conversation::ContextMemory do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:contact) { create(:contact, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }

  describe '3-layer assembly and fact retention' do
    it 'retains durable patient facts from 20+ messages ago and prior call transcripts in Layer 1/2' do
      prior_conversation = create(:conversation, account: account, inbox: inbox, contact: contact)
      create(
        :message,
        account: account,
        conversation: prior_conversation,
        sender: contact,
        message_type: :incoming,
        content_type: :voice_call,
        content: 'Звонок',
        content_attributes: {
          'data' => {
            'transcript_summary' => 'Пациент звонил насчёт филиала на Достык и записи к врачу Ивановой после 18:00.'
          }
        }
      )

      history = [
        { role: 'user', content: 'Здравствуйте! Нужен детский стоматолог для ребёнка 6 лет, аллергия на лидокаин.' },
        { role: 'assistant', content: 'Хорошо, записала информацию по ребёнку 6 лет и аллергии на лидокаин.' }
      ]
      12.times do |idx|
        history << { role: 'user', content: "Уточняющий вопрос номер #{idx + 1} по расписанию и подготовке к визиту." }
        history << { role: 'assistant', content: "Ответ клиники номер #{idx + 1}: всё зависит от выбранного времени." }
      end
      history << { role: 'user', content: 'Можно записаться на эту субботу?' }

      result = described_class.new(conversation: conversation, history: history, recent_limit: 8).assemble

      expect(result.recent_messages.size).to eq(8)
      expect(result.compressed_count).to eq(history.size - 8)
      expect(result.recent_messages.last[:content]).to eq('Можно записаться на эту субботу?')
      expect(result.fact_card).to include('6 лет', 'аллергия на лидокаин', 'Достык', 'врачу Ивановой')
      expect(result.prompt_text).to include('Patient Fact Card', 'Earlier Conversation Summary')
    end

    it 'achieves a substantial measurable reduction in prompt chars and estimated tokens on a 30-turn conversation' do
      user_tail = 'подскажите пожалуйста свободные окна, стоимость обследования и нужна ли специальная подготовка перед приёмом?'
      clinic_tail = 'стоимость зависит от объёма обследования, специальная подготовка для УЗИ щитовидной железы не требуется.'
      history = []
      30.times do |idx|
        history << { role: 'user', content: "Обращение #{idx + 1}: интересует консультация и УЗИ в филиале Абая, #{user_tail}" }
        history << { role: 'assistant', content: "Ответ #{idx + 1}: консультация и УЗИ в филиале Абая с 09:00 до 19:00, #{clinic_tail}" }
      end

      raw_chars = history.sum { |entry| entry[:content].length }
      result = described_class.new(conversation: conversation, history: history, recent_limit: 8).assemble
      assembled_chars = result.prompt_text.to_s.length + result.recent_messages.sum { |entry| entry[:content].length }

      reduction_ratio = 1.0 - (assembled_chars.to_f / raw_chars)
      raw_tokens_est = (raw_chars / 3.5).ceil
      assembled_tokens_est = (assembled_chars / 3.5).ceil

      expect(result.recent_messages.size).to eq(8)
      expect(result.compressed_count).to eq(52)
      expect(assembled_chars).to be < (raw_chars * 0.45)
      expect(assembled_tokens_est).to be < (raw_tokens_est * 0.45)
      expect(reduction_ratio).to be >= 0.55
    end

    it 'redacts raw PII (IIN, phone, email, self-introduced name) before storing in memory or Redis cache' do
      pii_intro = 'Меня зовут Айгерим Сатова, мой ИИН 900101350123, телефон +7 701 555 44 33, почта test.user@example.com.'
      history = [
        { role: 'user', content: "#{pii_intro} Нужен кардиолог в филиале Бостандык." },
        { role: 'assistant', content: 'Приняли обращение.' }
      ]
      5.times do |idx|
        history << { role: 'user', content: "Дополнительный вопрос #{idx + 1}" }
        history << { role: 'assistant', content: "Ответ #{idx + 1}" }
      end

      result = described_class.new(conversation: conversation, history: history, recent_limit: 6).assemble
      cached_raw = Redis::Alfred.get("#{described_class::CACHE_KEY_PREFIX}:#{account.id}:#{conversation.id}")

      [result.prompt_text, result.fact_card, result.rolling_summary, cached_raw].each do |blob|
        expect(blob).not_to include('900101350123', '701 555 44 33', 'test.user@example.com', 'Айгерим Сатова')
      end
      expect(result.fact_card).to include('кардиолог', 'Бостандык')
    end

    it 'incrementally updates Redis cache instead of re-extracting unchanged older history prefix' do
      history = Array.new(12) do |idx|
        { role: idx.even? ? 'user' : 'assistant', content: "Сообщение #{idx + 1}: консультация терапевта в филиале Абая." }
      end

      described_class.new(conversation: conversation, history: history, recent_limit: 8).assemble

      extended = history + [
        { role: 'user', content: 'Хочу записаться после 18:00.' },
        { role: 'assistant', content: 'Хорошо, запишем после 18:00.' }
      ]

      expect(Captain::Conversation::FactCardExtractor).to receive(:extract_facts)
        .with(array_including(hash_including(content: history[4][:content])), hash_including(:existing_facts))
        .and_call_original
      expect(Captain::Conversation::FactCardExtractor).to receive(:extract_facts)
        .with([], hash_including(:existing_facts))
        .and_call_original

      result = described_class.new(conversation: conversation, history: extended, recent_limit: 8).assemble
      expect(result.compressed_count).to eq(6)
    end
  end

  describe 'prompt-cache static prefix stability in ChatFactory' do
    it 'places dynamic patient_context_memory strictly in volatile suffix, keeping stable system prompt byte-identical' do
      agent = Struct.new(:parts) { def get_system_prompt_parts(_wrapper) = parts }.new(
        Captain::PromptParts.new(stable: 'Static clinic system prompt', volatile: 'Now: 10:00')
      )
      wrapper_one = Struct.new(:context).new({ patient_context_memory: "## Patient Fact Card\n- Branch: Абая" })
      wrapper_two = Struct.new(:context).new({ patient_context_memory: "## Patient Fact Card\n- Branch: Достык\n- Doctor: Иванова" })

      parts_one = Captain::Runtime::ChatFactory.send(:system_prompt_parts, agent, wrapper_one)
      parts_two = Captain::Runtime::ChatFactory.send(:system_prompt_parts, agent, wrapper_two)

      expect(parts_one.stable).to eq(parts_two.stable)
      expect(parts_one.stable).not_to include('Patient Fact Card')
      expect(parts_one.volatile).to include('Branch: Абая')
      expect(parts_two.volatile).to include('Doctor: Иванова')
    end
  end
end
