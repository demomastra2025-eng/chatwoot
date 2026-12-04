# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::Conversation::ContextMemory do
  let(:account) do
    create(:account).tap do |acc|
      acc.update!(captain_clinic_context: 'Филиалы: Бостандык, Абая, Достык, Разрешённый, Bostandyk branch.')
    end
  end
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

    it 'excludes unauthorized past conversations when ConversationPolicy#show? is false for the current operator' do
      restricted_inbox = create(:inbox, account: account)
      allowed_inbox = create(:inbox, account: account)
      agent = create(:user, account: account, role: :agent)
      account_user = account.account_users.find_by!(user_id: agent.id)
      InboxMember.where(user: agent, inbox: restricted_inbox).delete_all
      InboxMember.find_or_create_by!(inbox: inbox, user: agent)
      InboxMember.find_or_create_by!(inbox: allowed_inbox, user: agent)

      restricted_conv = create(:conversation, account: account, inbox: restricted_inbox, contact: contact)
      create(:message, account: account, conversation: restricted_conv, sender: contact, message_type: :incoming,
                       content: 'Секретная запись к неврологу в филиале Секретный.')
      allowed_conv = create(:conversation, account: account, inbox: allowed_inbox, contact: contact)
      create(:message, account: account, conversation: allowed_conv, sender: contact, message_type: :incoming,
                       content: 'Прошлый визит к офтальмологу в филиале Разрешённый.')

      policy_context = { user: agent, account: account, account_user: account_user }
      expect(ConversationPolicy.new(policy_context, restricted_conv).show?).to be(false)
      expect(ConversationPolicy.new(policy_context, allowed_conv).show?).to be(true)

      result = described_class.new(
        conversation: conversation,
        history: [{ role: 'user', content: 'Здравствуйте, напомните прошлую запись.' }],
        user: agent,
        account_user: account_user
      ).assemble

      [result.fact_card, result.rolling_summary, result.prompt_text].each do |blob|
        expect(blob.to_s).not_to include('неврологу', 'Секретный')
      end
      expect(result.fact_card).to include('офтальмологу', 'Разрешённый')
    end

    it 'restricts cross-conversation lookup to the same inbox when no user context is passed, and fails closed when required' do
      other_inbox = create(:inbox, account: account)
      other_conv = create(:conversation, account: account, inbox: other_inbox, contact: contact)
      create(:message, account: account, conversation: other_conv, sender: contact, message_type: :incoming,
                       content: 'Хочу к урологу в филиале ДругойКанал.')

      no_user_result = described_class.new(
        conversation: conversation,
        history: [{ role: 'user', content: 'Добрый день' }]
      ).assemble
      expect(no_user_result.prompt_text.to_s).not_to include('урологу', 'ДругойКанал')

      fail_closed_result = described_class.new(
        conversation: conversation,
        history: [{ role: 'user', content: 'Добрый день' }],
        require_user_authorization: true
      ).assemble
      expect(fail_closed_result.prompt_text.to_s).not_to include('урологу', 'ДругойКанал')
    end

    it 'scrubs raw patient FIO (nominative and oblique cases) before persisting memory cache in Redis' do
      history = [
        { role: 'user', content: 'Запишите Иванова Ивана Ивановича к кардиологу в филиале Бостандык.' },
        { role: 'assistant', content: 'Хорошо, оформим запись для Петровой Анны Сергеевны к кардиологу.' }
      ]
      5.times do |idx|
        history << { role: 'user', content: "Уточнение #{idx + 1}" }
        history << { role: 'assistant', content: "Ответ #{idx + 1}" }
      end

      result = described_class.new(conversation: conversation, history: history, recent_limit: 6).assemble
      cached_raw = Redis::Alfred.get("#{described_class::CACHE_KEY_PREFIX}:#{account.id}:#{conversation.id}")

      expect(cached_raw).to be_present
      pii_parts = %w[Иванова Ивана Ивановича Петровой Анны Сергеевны]
      [result.prompt_text, result.fact_card, result.rolling_summary, cached_raw].each do |blob|
        pii_parts.each { |pii_part| expect(blob.to_s).not_to include(pii_part) }
      end
      expect(result.fact_card).to include('кардиологу', 'Бостандык')
    end

    it 'stores only allowlisted structured clinical facts in Redis and strips all 5 synthetic PII variants' do
      contact.update!(name: 'Профильный Пациент', phone_number: '+77010001122')
      history = [
        { role: 'user', content: 'Book John Smith for cardiologist at Bostandyk branch, consultation please.' },
        { role: 'user', content: 'ИВАНОВ ИВАН ИВАНОВИЧ, запишите на УЗИ к врачу Петровой в филиале Абая.' },
        { role: 'user', content: 'Нұрланды кардиологқа жазыңызшы, Достык филиалына, тексеру керек.' },
        { role: 'user', content: 'Перезвоните на 8-705-987-65-43 или 7071234567 или +1 (415) 555-0199 по поводу МРТ.' },
        { role: 'user', content: 'Мой ИИН 900101-300123 и запасной 900101 300 123, нужна консультация невролога.' },
        { role: 'assistant', content: 'Приняли обращение.' }
      ]
      6.times do |idx|
        history << { role: 'user', content: "Уточняющий вопрос #{idx + 1}" }
        history << { role: 'assistant', content: "Ответ клиники #{idx + 1}" }
      end

      result = described_class.new(conversation: conversation, history: history, recent_limit: 6).assemble
      cached_raw = Redis::Alfred.get("#{described_class::CACHE_KEY_PREFIX}:#{account.id}:#{conversation.id}")
      expect(cached_raw).to be_present

      parsed = JSON.parse(cached_raw)
      expect(parsed.keys).to contain_exactly('older_count', 'prefix_digest', 'facts')
      expect(parsed).not_to have_key('summary_lines')
      expect(parsed['facts'].keys - Captain::Conversation::FactCardExtractor::ALLOWED_FACT_KEYS).to be_empty

      forbidden_pii = [
        'John', 'Smith',
        'ИВАНОВ', 'ИВАН', 'ИВАНОВИЧ',
        'Нұрланды', 'Нұрлан',
        '705-987-65-43', '7071234567', '415', '555-0199',
        '900101-300123', '900101 300 123', '900101', '300123'
      ]
      [cached_raw, result.fact_card, result.rolling_summary, result.prompt_text].each do |blob|
        forbidden_pii.each { |pii| expect(blob.to_s).not_to include(pii) }
      end

      expect(cached_raw).to include('Bostandyk branch', 'врачу Петровой', 'кардиолог', 'УЗИ', 'МРТ')
      expect(result.fact_card).to include('врачу Петровой', 'УЗИ')
    end

    it 'retains quoted 16:45 verbatim across a multi-message patient burst followed by unquoted confirmation in both builders' do
      long_prefix = 'Подробные условия подготовки к обследованию и правила посещения клиники перед приёмом специалиста. ' * 2
      quoted = create(:message, account: account, inbox: inbox, conversation: conversation,
                                message_type: :outgoing, content: "#{long_prefix}Свободный слот на завтра подтверждён на 16:45.")
      8.times do |idx|
        create(:message, account: account, inbox: inbox, conversation: conversation,
                         message_type: idx.even? ? :incoming : :outgoing, content: "Сообщение #{idx + 1}")
      end
      create(:message, account: account, inbox: inbox, conversation: conversation,
                       message_type: :incoming, content: 'Вот этот слот подходит',
                       content_attributes: { 'in_reply_to' => quoted.id })
      latest = create(:message, account: account, inbox: inbox, conversation: conversation,
                                message_type: :incoming, content: 'Подтверждаю')

      job = Captain::Conversation::ResponseBuilderJob.new
      job.instance_variable_set(:@conversation, conversation)
      job.instance_variable_set(:@input_assistant, create(:captain_assistant, account: account))
      collected = job.send(:collect_previous_messages)

      expect(collected.find { |entry| entry[:content].to_s.include?('16:45') }&.fetch(:protected, nil)).to be(true)

      prior_history = collected.reject { |entry| entry[:content] == latest.content }
      rb_result = described_class.new(conversation: conversation, history: prior_history, recent_limit: 7).assemble
      expect(rb_result.recent_messages.map { |e| e[:content].to_s }.any? { |t| t.include?('16:45') }).to be(true)

      suggestion_history = Captain::ReplySuggestion::HistoryBuilder.new(account: account, conversation: conversation).perform
      expect(suggestion_history.find { |entry| entry[:content].to_s.include?('16:45') }&.fetch(:protected, nil)).to be(true)
      sg_result = described_class.new(conversation: conversation, history: suggestion_history, recent_limit: 7).assemble
      expect(sg_result.recent_messages.map { |e| e[:content].to_s }.any? { |t| t.include?('16:45') }).to be(true)
    end

    it 'retains protected quoted messages verbatim past the recent-message cutoff without losing visit time' do
      long_prefix = 'Подробные условия подготовки к обследованию и правила посещения клиники перед приёмом специалиста. ' * 2
      quoted_content = "#{long_prefix}Свободный слот на завтра подтверждён на 16:45."
      quoted = create(:message, account: account, inbox: inbox, conversation: conversation,
                                message_type: :outgoing, content: quoted_content)
      8.times do |idx|
        create(:message, account: account, inbox: inbox, conversation: conversation,
                         message_type: idx.even? ? :incoming : :outgoing, content: "Короткое сообщение #{idx + 1}")
      end
      latest = create(:message, account: account, inbox: inbox, conversation: conversation,
                                message_type: :incoming, content: 'Подтверждаю это время',
                                content_attributes: { 'in_reply_to' => quoted.id })

      job = Captain::Conversation::ResponseBuilderJob.new
      job.instance_variable_set(:@conversation, conversation)
      job.instance_variable_set(:@input_assistant, create(:captain_assistant, account: account))
      collected = job.send(:collect_previous_messages)

      expect(collected.find { |entry| entry[:content].to_s.include?('16:45') }&.fetch(:protected, nil)).to be(true)

      prior_history = collected.reject { |entry| entry[:content] == latest.content }
      result = described_class.new(conversation: conversation, history: prior_history, recent_limit: 7).assemble
      recent_texts = result.recent_messages.map { |entry| entry[:content].to_s }

      expect(recent_texts.any? { |text| text.include?('16:45') }).to be(true)

      suggestion_history = Captain::ReplySuggestion::HistoryBuilder.new(account: account, conversation: conversation).perform
      expect(suggestion_history.find { |entry| entry[:content].to_s.include?('16:45') }&.fetch(:protected, nil)).to be(true)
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

    it 'never persists patient home addresses into branch facts or Redis and only stores verified clinic directory branches' do
      history = [
        { role: 'user', content: 'Я живу на ул. Сатпаева 12, кв 45, мой адрес проспект Назарбаева 120, дом 3, кв 8.' },
        { role: 'user', content: 'Нужен кардиолог в филиале Бостандык, также смотрел ул. Толе би 99 и мкр Орбита 5.' },
        { role: 'assistant', content: 'Хорошо, оформим запись.' }
      ]
      5.times do |idx|
        history << { role: 'user', content: "Уточнение #{idx + 1}" }
        history << { role: 'assistant', content: "Ответ #{idx + 1}" }
      end

      result = described_class.new(conversation: conversation, history: history, recent_limit: 6).assemble
      cached_raw = Redis::Alfred.get("#{described_class::CACHE_KEY_PREFIX}:#{account.id}:#{conversation.id}")
      parsed = JSON.parse(cached_raw)

      expect(parsed.dig('facts', 'branch')).to eq(['Бостандык'])
      %w[Сатпаева Назарбаева Толе Орбита].each do |home_token|
        [cached_raw, result.fact_card, result.rolling_summary, result.prompt_text].each do |blob|
          expect(blob.to_s).not_to include(home_token)
        end
      end
    end

    it 'omits branch facts completely when the account has no configured clinic branch directory' do
      bare_account = create(:account)
      bare_inbox = create(:inbox, account: bare_account)
      bare_contact = create(:contact, account: bare_account)
      bare_conv = create(:conversation, account: bare_account, inbox: bare_inbox, contact: bare_contact)
      history = [
        { role: 'user', content: 'Живу на ул. Сатпаева 12, нужен кардиолог в филиале Бостандык.' },
        { role: 'assistant', content: 'Приняли.' }
      ]
      5.times do |idx|
        history << { role: 'user', content: "Вопрос #{idx + 1}" }
        history << { role: 'assistant', content: "Ответ #{idx + 1}" }
      end

      result = described_class.new(conversation: bare_conv, history: history, recent_limit: 6).assemble
      cached_raw = Redis::Alfred.get("#{described_class::CACHE_KEY_PREFIX}:#{bare_account.id}:#{bare_conv.id}")
      parsed = JSON.parse(cached_raw)

      expect(parsed['facts']).not_to have_key('branch')
      expect(cached_raw).not_to include('Сатпаева', 'Бостандык')
      expect(result.fact_card).to include('кардиолог')
      expect(result.fact_card).not_to include('Сатпаева', 'Бостандык')
    end

    it 'retains the first quoted message across a 51-message incoming burst in both builders' do
      quoted = create(:message, account: account, inbox: inbox, conversation: conversation,
                                message_type: :outgoing, content: 'Подтверждённый слот на 16:45 в кабинете 105.')
      create(:message, account: account, inbox: inbox, conversation: conversation,
                       message_type: :outgoing, content: 'Напишите, если есть уточнения.')
      create(:message, account: account, inbox: inbox, conversation: conversation,
                       message_type: :incoming, content: 'Вот этот слот подходит',
                       content_attributes: { 'in_reply_to' => quoted.id })
      50.times do |idx|
        create(:message, account: account, inbox: inbox, conversation: conversation,
                         message_type: :incoming, content: "Дополнение #{idx + 1}")
      end

      job = Captain::Conversation::ResponseBuilderJob.new
      job.instance_variable_set(:@conversation, conversation)
      job.instance_variable_set(:@input_assistant, create(:captain_assistant, account: account))
      rb_history = job.send(:collect_previous_messages)
      rb_assembled = described_class.new(conversation: conversation, history: rb_history, recent_limit: 6).assemble

      hb_history = Captain::ReplySuggestion::HistoryBuilder.new(account: account, conversation: conversation).perform
      hb_assembled = described_class.new(conversation: conversation, history: hb_history, recent_limit: 6).assemble

      [rb_assembled, hb_assembled].each do |assembled|
        expect(assembled.recent_messages.map { |entry| entry[:content] }.join("\n")).to include('16:45')
      end
    end

    it 'strips patient home addresses before all fact extraction so doctor-named and branch-named streets never leak into Redis' do
      history = [
        { role: 'user', content: 'Я живу на ул. Доктора Пирогова, д. 15, кв. 4, нужен кардиолог.' },
        { role: 'user', content: 'Мой адрес: пр. Абая, 42, подъезд 2, кв. 10. Подскажите цену УЗИ.' },
        { role: 'user', content: 'Мен Доктор Асанов көшесі 15, пәтер 4-те тұрамын, консультация керек.' },
        { role: 'assistant', content: 'Хорошо, подскажу по УЗИ и кардиологу.' }
      ]
      5.times do |idx|
        history << { role: 'user', content: "Уточнение #{idx + 1}" }
        history << { role: 'assistant', content: "Ответ #{idx + 1}" }
      end

      result = described_class.new(conversation: conversation, history: history, recent_limit: 6).assemble
      cached_raw = Redis::Alfred.get("#{described_class::CACHE_KEY_PREFIX}:#{account.id}:#{conversation.id}")
      parsed = JSON.parse(cached_raw)

      expect(parsed['facts']).not_to have_key('doctor')
      expect(parsed['facts']).not_to have_key('branch')
      %w[Пирогова Асанов Абая].each do |leaked|
        [cached_raw, result.fact_card, result.rolling_summary, result.prompt_text].each do |blob|
          expect(blob.to_s).not_to include(leaked)
        end
      end
      expect(result.fact_card).to include('кардиолог', 'УЗИ')
    end

    it 'still extracts explicit clinic branch and doctor requests alongside a stripped patient home address' do
      history = [
        { role: 'user', content: 'Живу на ул. Абая 15, кв. 4, запишите в филиал Достык к врачу Петровой.' },
        { role: 'assistant', content: 'Запишем в филиал Достык к врачу Петровой.' }
      ]
      5.times do |idx|
        history << { role: 'user', content: "Вопрос #{idx + 1}" }
        history << { role: 'assistant', content: "Ответ #{idx + 1}" }
      end

      result = described_class.new(conversation: conversation, history: history, recent_limit: 6).assemble
      cached_raw = Redis::Alfred.get("#{described_class::CACHE_KEY_PREFIX}:#{account.id}:#{conversation.id}")
      parsed = JSON.parse(cached_raw)

      expect(parsed.dig('facts', 'branch')).to eq(['Достык'])
      expect(parsed.dig('facts', 'doctor')).to eq(['врачу Петровой'])
      expect(cached_raw).not_to include('Абая')
      expect(result.fact_card).to include('Достык', 'врачу Петровой')
    end

    it 'preserves a verified canonical clinic branch with full street and house address in Redis cache when chosen by alias' do
      branch_account = create(:account)
      branch_account.update!(
        settings: { 'clinic_branches' => [{ 'canonical' => 'ул. Абая, д. 150', 'aliases' => ['Центральный'] }] }
      )
      branch_inbox = create(:inbox, account: branch_account)
      branch_contact = create(:contact, account: branch_account)
      branch_conv = create(:conversation, account: branch_account, inbox: branch_inbox, contact: branch_contact)
      history = [
        { role: 'user', content: 'Запишите в Центральный филиал к кардиологу.' },
        { role: 'assistant', content: 'Хорошо, оформим запись.' }
      ]
      5.times do |idx|
        history << { role: 'user', content: "Уточнение #{idx + 1}" }
        history << { role: 'assistant', content: "Ответ #{idx + 1}" }
      end

      result = described_class.new(conversation: branch_conv, history: history, recent_limit: 6).assemble
      cached_raw = Redis::Alfred.get("#{described_class::CACHE_KEY_PREFIX}:#{branch_account.id}:#{branch_conv.id}")
      parsed = JSON.parse(cached_raw)

      expect(parsed.dig('facts', 'branch')).to eq(['ул. Абая, д. 150'])
      expect(result.fact_card).to include('ул. Абая, д. 150')
    end

    it 'strips all five QA R5 home-address forms so doctor and branch stay empty in Redis, fact_card, and summary' do
      branch_account = create(:account)
      branch_account.update!(
        settings: { 'clinic_branches' => [{ 'canonical' => 'ул. Абая, д. 150', 'aliases' => ['Центральный'] }] }
      )
      branch_inbox = create(:inbox, account: branch_account)
      branch_contact = create(:contact, account: branch_account)
      cases = [
        [{ role: 'user', content: 'Я живу на ул. им. Доктора Пирогова, д. 15, кв. 4' }],
        [{ role: 'user', content: 'ул. «Доктора Пирогова», д. 15, кв. 4' }],
        [{ role: 'user', content: 'ул. «Абая», д. 15, кв. 4' }],
        [
          { role: 'user', content: 'Вот мой домашний адрес' },
          { role: 'user', content: 'Доктора Пирогова, д. 15, кв. 4' }
        ],
        [{ role: 'user', content: 'Прописка: ул. им. «Доктора Пирогова», дом 15, кв. 4' }]
      ]

      leaked_tokens = %w[Пирогова Доктора Абая]

      cases.each do |lead_messages|
        conv = create(:conversation, account: branch_account, inbox: branch_inbox, contact: branch_contact)
        history = lead_messages + [{ role: 'user', content: 'Нужен кардиолог.' }, { role: 'assistant', content: 'Хорошо.' }]
        5.times do |idx|
          history << { role: 'user', content: "Уточнение #{idx + 1}" }
          history << { role: 'assistant', content: "Ответ #{idx + 1}" }
        end

        result = described_class.new(conversation: conv, history: history, recent_limit: 6).assemble
        cached_raw = Redis::Alfred.get("#{described_class::CACHE_KEY_PREFIX}:#{branch_account.id}:#{conv.id}")
        parsed = JSON.parse(cached_raw)

        expect(parsed['facts']).not_to have_key('doctor')
        expect(parsed['facts']).not_to have_key('branch')
        leaked_tokens.each do |leaked|
          [cached_raw, result.fact_card, result.rolling_summary, result.prompt_text].each do |blob|
            expect(blob.to_s).not_to include(leaked)
          end
        end
        expect(result.fact_card).to include('кардиолог')
      end
    end

    it 'treats a follow-up message after a home-address intro as residential across incremental Redis cache boundaries' do
      branch_account = create(:account)
      branch_account.update!(
        settings: { 'clinic_branches' => [{ 'canonical' => 'ул. Абая, д. 150', 'aliases' => ['Центральный'] }] }
      )
      conv = create(:conversation, account: branch_account, inbox: create(:inbox, account: branch_account),
                                   contact: create(:contact, account: branch_account))
      base_history = [
        { role: 'user', content: 'Нужен кардиолог.' },
        { role: 'user', content: 'Вот мой домашний адрес' },
        { role: 'user', content: 'Доктора Пирогова 15' },
        { role: 'assistant', content: 'Хорошо.' }
      ]
      4.times do |idx|
        base_history << { role: 'user', content: "Вопрос #{idx + 1}" }
        base_history << { role: 'assistant', content: "Ответ #{idx + 1}" }
      end

      described_class.new(conversation: conv, history: base_history.first(8), recent_limit: 6).assemble
      result = described_class.new(conversation: conv, history: base_history, recent_limit: 6).assemble
      cached_raw = Redis::Alfred.get("#{described_class::CACHE_KEY_PREFIX}:#{branch_account.id}:#{conv.id}")
      parsed = JSON.parse(cached_raw)

      expect(parsed['facts']).not_to have_key('doctor')
      expect(parsed['facts']).not_to have_key('branch')
      expect(cached_raw).not_to include('Пирогова', 'Доктора', 'Абая')
      expect(result.fact_card).to include('кардиолог')
      expect(result.rolling_summary).not_to include('Пирогова', 'Доктора')
    end

    it 'strips quoted, abbreviated, and bare RU/KK/EN home-address variants without leaking doctor or branch' do
      branch_account = create(:account)
      branch_account.update!(
        settings: { 'clinic_branches' => [{ 'canonical' => 'ул. Абая, д. 150', 'aliases' => ['Центральный'] }] }
      )
      branch_inbox = create(:inbox, account: branch_account)
      branch_contact = create(:contact, account: branch_account)

      residential_variants = [
        [{ role: 'user', content: 'ул. "Доктора Пирогова", корп. 2, подъезд 1, кв. 4' }],
        [{ role: 'user', content: 'пр. “Абая”, д. 15, эт. 3, кв. 4' }],
        [{ role: 'user', content: 'Доктора Пирогова, дом 15, кв. 4' }],
        [{ role: 'user', content: 'Абая 15, пәтер 4' }],
        [{ role: 'user', content: 'Dr. Pirogov, house 15, ap. 4' }],
        [{ role: 'user', content: 'Abay, bldg 15, flat 4' }],
        [{ role: 'user', content: 'Here is my home address' }, { role: 'user', content: 'Dr. Pirogov 15' }],
        [{ role: 'user', content: 'Менің мекенжайым:' }, { role: 'user', content: 'Абая 15' }]
      ]

      residential_variants.each do |lead_messages|
        conv = create(:conversation, account: branch_account, inbox: branch_inbox, contact: branch_contact)
        history = lead_messages + [{ role: 'user', content: 'Нужно УЗИ.' }, { role: 'assistant', content: 'Принято.' }]
        5.times do |idx|
          history << { role: 'user', content: "Уточнение #{idx + 1}" }
          history << { role: 'assistant', content: "Ответ #{idx + 1}" }
        end

        result = described_class.new(conversation: conv, history: history, recent_limit: 6).assemble
        parsed = JSON.parse(Redis::Alfred.get("#{described_class::CACHE_KEY_PREFIX}:#{branch_account.id}:#{conv.id}"))

        expect(parsed['facts']).not_to have_key('doctor')
        expect(parsed['facts']).not_to have_key('branch')
        expect(result.fact_card).to include('УЗИ')
      end
    end

    it 'preserves explicit clinic branch addresses and explicit doctor preferences in Redis, fact_card, and summary' do
      branch_account = create(:account)
      branch_account.update!(
        settings: { 'clinic_branches' => [{ 'canonical' => 'ул. Абая, д. 150', 'aliases' => ['Центральный'] }] }
      )
      positive_conv = create(:conversation, account: branch_account, inbox: create(:inbox, account: branch_account),
                                            contact: create(:contact, account: branch_account))
      positive_history = [
        { role: 'user', content: 'Хочу записаться в филиал на Абая, 150 к доктору Пирогову.' },
        { role: 'user', content: 'Также подходит филиал на ул. Абая, д. 150 к врачу Смирнову.' },
        { role: 'assistant', content: 'Запишем вас.' }
      ]
      5.times do |idx|
        positive_history << { role: 'user', content: "Вопрос #{idx + 1}" }
        positive_history << { role: 'assistant', content: "Ответ #{idx + 1}" }
      end

      positive_result = described_class.new(conversation: positive_conv, history: positive_history, recent_limit: 6).assemble
      positive_cached = JSON.parse(Redis::Alfred.get("#{described_class::CACHE_KEY_PREFIX}:#{branch_account.id}:#{positive_conv.id}"))

      expect(positive_cached.dig('facts', 'branch')).to eq(['ул. Абая, д. 150'])
      expect(positive_cached.dig('facts', 'doctor')).to eq(['доктору Пирогову', 'врачу Смирнову'])
      expect(positive_result.fact_card).to include('ул. Абая, д. 150', 'доктору Пирогову', 'врачу Смирнову')
      expect(positive_result.rolling_summary).to include('ул. Абая, д. 150', 'доктору Пирогову', 'врачу Смирнову')
    end

    it 'strips stamped residential address variants in full assembly while keeping timestamps in recent messages' do
      branch_account = create(:account)
      branch_account.update!(
        settings: { 'clinic_branches' => [{ 'canonical' => 'ул. Абая, д. 150', 'aliases' => ['Центральный'] }] }
      )
      branch_inbox = create(:inbox, account: branch_account)
      branch_contact = create(:contact, account: branch_account)

      stamped_cases = [
        [
          { role: 'user', content: '[Thu 26.11 15:15] Вот мой домашний адрес' },
          { role: 'user', content: '[Thu 26.11 15:16] Доктора Пирогова, д. 15, кв. 4' }
        ],
        [
          { role: 'user', content: '[Thu 26.11 15:15] Вот мой домашний адрес' },
          { role: 'user', content: '[Thu 26.11 15:16] Доктора Пирогова 15' }
        ],
        [{ role: 'user', content: '[Thu 26.11 15:15] Я живу на ул. им. Доктора Пирогова, д. 15, кв. 4' }],
        [{ role: 'user', content: '[Fri 27.11 09:05] ул. «Доктора Пирогова», д. 15, кв. 4' }],
        [{ role: 'user', content: '[Sat 28.11 18:40] ул. «Абая», д. 15, кв. 4' }],
        [{ role: 'user', content: '[Mon 30.11 08:00] Прописка: ул. им. «Доктора Пирогова», дом 15, кв. 4' }],
        [{ role: 'user', content: "  [Sun 29.11 00:05]\nДоктора Пирогова, д. 15, кв. 4" }]
      ]

      stamped_cases.each do |lead_messages|
        conv = create(:conversation, account: branch_account, inbox: branch_inbox, contact: branch_contact)
        history = lead_messages + [
          { role: 'user', content: '[Thu 26.11 15:17] Нужен кардиолог.' },
          { role: 'assistant', content: '[Thu 26.11 15:18] Хорошо.' }
        ]
        4.times do |idx|
          history << { role: 'user', content: "[Thu 26.11 15:#{20 + (idx * 2)}] Уточнение #{idx + 1}" }
          history << { role: 'assistant', content: "[Thu 26.11 15:#{21 + (idx * 2)}] Ответ #{idx + 1}" }
        end

        result = described_class.new(conversation: conv, history: history, recent_limit: 6).assemble
        cached_raw = Redis::Alfred.get("#{described_class::CACHE_KEY_PREFIX}:#{branch_account.id}:#{conv.id}")
        parsed = JSON.parse(cached_raw)

        expect(parsed['facts'].slice('doctor', 'branch')).to be_empty
        expect([cached_raw, result.fact_card, result.rolling_summary, result.prompt_text].join("\n"))
          .not_to match(/Пирогова|Доктора|Абая/)
        expect(result.fact_card).to include('кардиолог')
        expect(result.recent_messages.map { |m| m[:content] }).to all(start_with('[Thu 26.11 15:'))
      end
    end

    it 'blocks stamped home-address follow-ups across incremental 1 -> 2 Redis cache transitions' do
      branch_account = create(:account)
      branch_account.update!(
        settings: { 'clinic_branches' => [{ 'canonical' => 'ул. Абая, д. 150', 'aliases' => ['Центральный'] }] }
      )
      branch_inbox = create(:inbox, account: branch_account)
      branch_contact = create(:contact, account: branch_account)

      ['[Thu 26.11 15:16] Доктора Пирогова, д. 15, кв. 4', '[Thu 26.11 15:16] Доктора Пирогова 15'].each do |follow_up|
        conv = create(:conversation, account: branch_account, inbox: branch_inbox, contact: branch_contact)
        history = [
          { role: 'user', content: '[Thu 26.11 15:15] Вот мой домашний адрес' },
          { role: 'user', content: follow_up },
          { role: 'user', content: '[Thu 26.11 15:17] Нужен кардиолог.' },
          { role: 'assistant', content: '[Thu 26.11 15:18] Принято.' },
          { role: 'user', content: '[Thu 26.11 15:19] Вопрос 1' },
          { role: 'assistant', content: '[Thu 26.11 15:20] Ответ 1' },
          { role: 'user', content: '[Thu 26.11 15:21] Вопрос 2' },
          { role: 'assistant', content: '[Thu 26.11 15:22] Ответ 2' }
        ]

        cache_key = "#{described_class::CACHE_KEY_PREFIX}:#{branch_account.id}:#{conv.id}"
        described_class.new(conversation: conv, history: history.first(7), recent_limit: 6).assemble
        expect(JSON.parse(Redis::Alfred.get(cache_key))['older_count']).to eq(1)

        result = described_class.new(conversation: conv, history: history, recent_limit: 6).assemble
        cached_raw = Redis::Alfred.get(cache_key)
        parsed = JSON.parse(cached_raw)

        expect(parsed['older_count']).to eq(2)
        expect(parsed['facts'].slice('doctor', 'branch')).to be_empty
        expect([cached_raw, result.fact_card, result.rolling_summary, result.prompt_text].join("\n"))
          .not_to match(/Пирогова|Доктора|Абая/)
        expect(result.recent_messages.map { |m| m[:content] }).to all(start_with('[Thu 26.11 15:'))
      end
    end

    it 'preserves stamped explicit doctor and clinic branch preferences after a residential address' do
      branch_account = create(:account)
      branch_account.update!(
        settings: {
          'clinic_branches' => [
            { 'canonical' => 'ул. Абая, д. 150', 'aliases' => ['Центральный'] },
            { 'canonical' => 'Достык', 'aliases' => ['филиал Достык'] }
          ]
        }
      )
      conv = create(:conversation, account: branch_account, inbox: create(:inbox, account: branch_account),
                                   contact: create(:contact, account: branch_account))
      history = [
        { role: 'user', content: '[Thu 26.11 15:15] Вот мой домашний адрес' },
        { role: 'user', content: '[Thu 26.11 15:16] Доктора Пирогова, д. 15, кв. 4' },
        { role: 'user', content: '[Fri 27.11 09:05] Хочу записаться в филиал Достык к врачу Петровой.' },
        { role: 'user', content: '[Sat 28.11 18:40] Или в филиал Центральный к доктору Пирогову и к врачу Смирнову.' },
        { role: 'user', content: '[Sun 29.11 10:00] Подойдёт и филиал на Абая, 150.' },
        { role: 'assistant', content: '[Sun 29.11 10:01] Хорошо, записала предпочтения.' }
      ]
      3.times do |idx|
        history << { role: 'user', content: "[Sun 29.11 10:#{10 + (idx * 2)}] Уточнение #{idx + 1}" }
        history << { role: 'assistant', content: "[Sun 29.11 10:#{11 + (idx * 2)}] Ответ #{idx + 1}" }
      end

      result = described_class.new(conversation: conv, history: history, recent_limit: 6).assemble
      parsed = JSON.parse(Redis::Alfred.get("#{described_class::CACHE_KEY_PREFIX}:#{branch_account.id}:#{conv.id}"))

      expect(parsed.dig('facts', 'branch')).to contain_exactly('Достык', 'ул. Абая, д. 150')
      expect(parsed.dig('facts', 'doctor')).to eq(['врачу Петровой', 'доктору Пирогову', 'врачу Смирнову'])
      expect(result.fact_card).to include('Достык', 'ул. Абая, д. 150', 'врачу Петровой', 'доктору Пирогову', 'врачу Смирнову')
      expect(result.recent_messages.map { |m| m[:content] }).to all(start_with('[Sun 29.11 10:'))
    end

    it 'strips prompt clock stamps during AgentRunnerService#run_payload across 1 -> 2 incremental transitions while preserving LLM timestamps' do
      branch_account = create(:account)
      branch_account.update!(
        settings: { 'clinic_branches' => [{ 'canonical' => 'ул. Абая, д. 150', 'aliases' => ['Центральный'] }] }
      )
      branch_inbox = create(:inbox, account: branch_account, timezone: 'Asia/Almaty')
      branch_contact = create(:contact, account: branch_account)
      assistant = create(:captain_assistant, :legacy, account: branch_account)
      base_time = Time.utc(2026, 11, 26, 10, 15)

      ['Доктора Пирогова, д. 15, кв. 4', 'Доктора Пирогова 15'].each do |follow_up|
        conv = create(:conversation, account: branch_account, inbox: branch_inbox, contact: branch_contact)
        service = Captain::Assistant::AgentRunnerService.new(assistant: assistant, conversation: conv)
        history = [
          { role: 'user', content: 'Вот мой домашний адрес', sent_at: base_time },
          { role: 'user', content: follow_up, sent_at: base_time + 1.minute },
          { role: 'user', content: 'Нужен кардиолог.', sent_at: base_time + 2.minutes },
          { role: 'assistant', content: 'Хорошо.', sent_at: base_time + 3.minutes },
          { role: 'user', content: 'Вопрос 1', sent_at: base_time + 4.minutes },
          { role: 'assistant', content: 'Ответ 1', sent_at: base_time + 5.minutes },
          { role: 'user', content: 'Вопрос 2', sent_at: base_time + 6.minutes },
          { role: 'assistant', content: 'Ответ 2', sent_at: base_time + 7.minutes },
          { role: 'user', content: 'Вопрос 3', sent_at: base_time + 8.minutes },
          { role: 'assistant', content: 'Ответ 3', sent_at: base_time + 9.minutes }
        ]

        cache_key = "#{described_class::CACHE_KEY_PREFIX}:#{branch_account.id}:#{conv.id}"
        service.send(:run_payload, history.first(8) + [{ role: 'user', content: 'Есть время?', sent_at: base_time + 10.minutes }])
        expect(JSON.parse(Redis::Alfred.get(cache_key))['older_count']).to eq(1)

        _, context = service.send(:run_payload, history.first(9) + [{ role: 'user', content: 'А завтра?', sent_at: base_time + 11.minutes }])
        cached_raw = Redis::Alfred.get(cache_key)
        parsed = JSON.parse(cached_raw)

        expect(parsed['older_count']).to eq(2)
        expect(parsed['facts'].slice('doctor', 'branch')).to be_empty
        expect([cached_raw, context[:patient_context_memory]].join("\n")).not_to match(/Пирогова|Доктора|Абая/)
        expect(context[:conversation_history].map { |m| m[:content] }).to all(start_with('[Thu 26.11 15:'))
      end
    end

    it 'strips prompt clock stamps during full AgentRunnerService#run_payload assembly while preserving LLM timestamps' do
      branch_account = create(:account)
      branch_account.update!(
        settings: { 'clinic_branches' => [{ 'canonical' => 'ул. Абая, д. 150', 'aliases' => ['Центральный'] }] }
      )
      branch_inbox = create(:inbox, account: branch_account, timezone: 'Asia/Almaty')
      branch_contact = create(:contact, account: branch_account)
      assistant = create(:captain_assistant, :legacy, account: branch_account)
      base_time = Time.utc(2026, 11, 26, 10, 15)

      ['Доктора Пирогова, д. 15, кв. 4', 'Доктора Пирогова 15'].each do |follow_up|
        conv = create(:conversation, account: branch_account, inbox: branch_inbox, contact: branch_contact)
        service = Captain::Assistant::AgentRunnerService.new(assistant: assistant, conversation: conv)
        history = [
          { role: 'user', content: 'Вот мой домашний адрес', sent_at: base_time },
          { role: 'user', content: follow_up, sent_at: base_time + 1.minute },
          { role: 'user', content: 'Нужен кардиолог.', sent_at: base_time + 2.minutes },
          { role: 'assistant', content: 'Хорошо.', sent_at: base_time + 3.minutes },
          { role: 'user', content: 'Вопрос 1', sent_at: base_time + 4.minutes },
          { role: 'assistant', content: 'Ответ 1', sent_at: base_time + 5.minutes },
          { role: 'user', content: 'Вопрос 2', sent_at: base_time + 6.minutes },
          { role: 'assistant', content: 'Ответ 2', sent_at: base_time + 7.minutes },
          { role: 'user', content: 'Вопрос 3', sent_at: base_time + 8.minutes },
          { role: 'assistant', content: 'Ответ 3', sent_at: base_time + 9.minutes },
          { role: 'user', content: 'Подскажите свободное время?', sent_at: base_time + 10.minutes }
        ]

        _, context = service.send(:run_payload, history)
        cache_key = "#{described_class::CACHE_KEY_PREFIX}:#{branch_account.id}:#{conv.id}"
        cached_raw = Redis::Alfred.get(cache_key)
        parsed = JSON.parse(cached_raw)

        expect(parsed['older_count']).to eq(3)
        expect(parsed['facts'].slice('doctor', 'branch')).to be_empty
        expect([cached_raw, context[:patient_context_memory]].join("\n")).not_to match(/Пирогова|Доктора|Абая/)
        expect(context[:patient_context_memory]).to include('кардиолог')
        expect(context[:conversation_history].map { |m| m[:content] }).to all(start_with('[Thu 26.11 15:'))
      end
    end
  end

  describe 'cross-inbox campaign and marketing broadcast filtering in prior_conversation_entries' do
    let(:mem_account) { create(:account) }
    let(:branch_inbox) { create(:inbox, account: mem_account, name: 'Талғар') }
    let(:promo_inbox) { create(:inbox, account: mem_account, name: 'Интермедикал') }
    let(:patient) { create(:contact, account: mem_account) }
    let(:admin) { create(:user, account: mem_account, role: :administrator) }
    let(:admin_au) { mem_account.account_users.find_by!(user_id: admin.id) }
    let(:current_conv) { create(:conversation, account: mem_account, inbox: branch_inbox, contact: patient) }
    let(:other_inbox_prior) { create(:conversation, account: mem_account, inbox: promo_inbox, contact: patient) }
    let(:same_inbox_prior) { create(:conversation, account: mem_account, inbox: branch_inbox, contact: patient) }

    it 'excludes cross-inbox marketing/campaign broadcasts from FactCardExtractor while keeping same-inbox broadcasts and normal prior replies' do
      create(:message, account: mem_account, inbox: promo_inbox, conversation: other_inbox_prior, message_type: :outgoing,
                       content: 'Специальная акция: приём врача маммолога Ивановой в филиале Алматы!',
                       additional_attributes: { 'campaign_id' => 25, 'campaign_run_id' => 22,
                                                'template_params' => { 'name' => 'promo_mammologist', 'category' => 'MARKETING' } })
      create(:message, account: mem_account, inbox: promo_inbox, conversation: other_inbox_prior, message_type: :outgoing,
                       content: 'Скидка на УЗИ у доктора Петрова',
                       additional_attributes: { 'template_params' => { 'name' => 'promo_uzi', 'category' => 'marketing' } })
      create(:message, account: mem_account, inbox: promo_inbox, conversation: other_inbox_prior, message_type: :outgoing,
                       content: 'Уточните, к терапевту Сидорову запись актуальна?',
                       additional_attributes: { 'template_params' => { 'name' => 'appt_utility', 'category' => 'UTILITY' } })
      null_prior = create(:message, account: mem_account, inbox: promo_inbox, conversation: other_inbox_prior,
                                    message_type: :outgoing, content: 'Нормальный ответ из другого инбокса с NULL')
      null_prior.update_columns(additional_attributes: nil, content_attributes: nil) # rubocop:disable Rails/SkipsModelValidations
      create(:message, account: mem_account, inbox: branch_inbox, conversation: same_inbox_prior, message_type: :outgoing,
                       content: 'Акция в текущем инбоксе: консультация кардиолога',
                       additional_attributes: { 'campaign_id' => 88, 'template_params' => { 'name' => 'local_cardio', 'category' => 'MARKETING' } })

      memory = described_class.new(
        history: [{ role: 'user', content: 'Нужен невролог' }],
        conversation: current_conv,
        use_cache: false,
        user: admin,
        account_user: admin_au,
        require_user_authorization: true
      )

      entries = memory.send(:prior_conversation_entries)
      contents = entries.pluck(:content)

      expect(contents).not_to include(
        'Специальная акция: приём врача маммолога Ивановой в филиале Алматы!',
        'Скидка на УЗИ у доктора Петрова'
      )
      expect(contents).to include(
        'Уточните, к терапевту Сидорову запись актуальна?',
        'Нормальный ответ из другого инбокса с NULL',
        'Акция в текущем инбоксе: консультация кардиолога'
      )

      result = memory.assemble
      expect(result.prompt_text.to_s).not_to include('маммолог', 'Ивановой', 'Петрова')
    end

    it 'handles NULL JSON columns, blank campaign attributes, content_attributes signals, and whitespace safely in SQL' do
      null_attrs = create(:message, account: mem_account, inbox: promo_inbox, conversation: other_inbox_prior,
                                    message_type: :outgoing, content: 'NULL json columns')
      null_attrs.update_columns(additional_attributes: nil, content_attributes: nil) # rubocop:disable Rails/SkipsModelValidations
      blank_campaign = create(:message, account: mem_account, inbox: promo_inbox, conversation: other_inbox_prior,
                                        message_type: :outgoing, content: 'Blank campaign keys',
                                        additional_attributes: { 'campaign_id' => '   ', 'campaign_run_id' => nil,
                                                                 'template_params' => { 'name' => 'tpl', 'category' => '' } })
      content_run = create(:message, account: mem_account, inbox: promo_inbox, conversation: other_inbox_prior,
                                     message_type: :outgoing, content: 'Content campaign_run_id',
                                     content_attributes: { 'campaign_run_id' => 55 })
      content_marketing = create(:message, account: mem_account, inbox: promo_inbox, conversation: other_inbox_prior,
                                           message_type: :outgoing, content: 'Content template marketing',
                                           content_attributes: { 'template_params' => { 'category' => '  Marketing  ' } })
      incoming_promo_inbox = create(:message, account: mem_account, inbox: promo_inbox, conversation: other_inbox_prior,
                                              message_type: :incoming, content: 'Patient reply in promo inbox',
                                              additional_attributes: { 'campaign_id' => 999 })

      expect(Message.where(id: null_attrs.id).where('additional_attributes IS NULL AND content_attributes IS NULL')).to exist

      scope = Message.where(id: [null_attrs.id, blank_campaign.id, content_run.id, content_marketing.id, incoming_promo_inbox.id])
      filtered_ids = described_class.exclude_cross_inbox_campaign_broadcasts(scope, conversation: current_conv).pluck(:id)

      expect(filtered_ids).to contain_exactly(null_attrs.id, blank_campaign.id, incoming_promo_inbox.id)
    end

    context 'when WhatsApp template category lives only in channel message_templates catalog' do
      def build_wa_conv(templates)
        channel = create(
          :channel_whatsapp,
          account: mem_account, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false,
          message_templates: templates
        )
        create(:conversation, account: mem_account, inbox: channel.inbox, contact: patient)
      end

      def create_tpl_msg(conv, text, template_params)
        create(:message, account: mem_account, inbox: conv.inbox, conversation: conv, message_type: :outgoing,
                         content: text, additional_attributes: { 'template_params' => template_params })
      end

      it 'excludes cross-inbox catalog MARKETING while preserving UTILITY, AUTHENTICATION, explicit overrides, and same-inbox' do
        wa_conv = build_wa_conv([
                                  { 'name' => 'promo_checkup', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' },
                                  { 'name' => 'promo_checkup', 'language' => 'kk', 'category' => 'UTILITY', 'status' => 'APPROVED' },
                                  { 'name' => 'appt_reminder', 'language' => 'ru', 'category' => 'UTILITY', 'status' => 'APPROVED' },
                                  { 'name' => 'otp_verify', 'language' => 'ru', 'category' => 'AUTHENTICATION', 'status' => 'APPROVED' },
                                  { 'name' => 'status_priority', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'REJECTED' },
                                  { 'name' => 'status_priority', 'language' => 'ru', 'category' => 'UTILITY', 'status' => 'APPROVED' },
                                  { 'name' => 'promo_no_lang', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' }
                                ])
        same_wa_conv = build_wa_conv([{ 'name' => 'promo_checkup', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' }])
        excluded = [
          create_tpl_msg(wa_conv, 'Catalog marketing RU', { 'name' => 'promo_checkup', 'language' => 'ru' }),
          create_tpl_msg(wa_conv, 'Catalog marketing without language', { 'name' => 'promo_no_lang' })
        ]
        kept = [
          create_tpl_msg(wa_conv, 'Catalog utility KK', { 'name' => 'promo_checkup', 'language' => 'kk' }),
          create_tpl_msg(wa_conv, 'Catalog utility reminder', { 'name' => 'appt_reminder', 'language' => 'ru' }),
          create_tpl_msg(wa_conv, 'Catalog auth OTP', { 'name' => 'otp_verify', 'language' => 'ru' }),
          create_tpl_msg(wa_conv, 'Approved utility beats rejected', { 'name' => 'status_priority', 'language' => 'ru' }),
          create_tpl_msg(wa_conv, 'Explicit utility overrides catalog', { 'name' => 'promo_checkup', 'language' => 'ru', 'category' => 'UTILITY' }),
          create_tpl_msg(same_wa_conv, 'Same inbox catalog marketing', { 'name' => 'promo_checkup', 'language' => 'ru' })
        ]

        filtered_ids = described_class.exclude_cross_inbox_campaign_broadcasts(
          Message.where(id: (excluded + kept).map(&:id)), inbox_id: same_wa_conv.inbox_id
        ).pluck(:id)

        expect(filtered_ids).to match_array(kept.map(&:id))

        memory = described_class.new(
          history: [], conversation: same_wa_conv, use_cache: false,
          user: admin, account_user: admin_au, require_user_authorization: true
        )
        entries = memory.send(:prior_conversation_entries)
        expect(entries.pluck(:content)).not_to include('Catalog marketing RU', 'Catalog marketing without language')
        expect(entries.pluck(:content)).to include('Catalog utility reminder', 'Catalog auth OTP')
      end
    end

    it 'safely handles huge JSON numbers like 1e131072 in content_attributes without PostgreSQL numeric overflow' do
      huge_json_string = create(:message, account: mem_account, inbox: promo_inbox, conversation: other_inbox_prior,
                                          message_type: :outgoing, content: 'Reply with huge JSON string number')
      huge_json_object = create(:message, account: mem_account, inbox: promo_inbox, conversation: other_inbox_prior,
                                          message_type: :outgoing, content: 'Reply with huge JSON object number')
      huge_campaign_string = create(:message, account: mem_account, inbox: promo_inbox, conversation: other_inbox_prior,
                                              message_type: :outgoing, content: 'Campaign with huge JSON string number')
      huge_additional_string = create(:message, account: mem_account, inbox: promo_inbox, conversation: other_inbox_prior,
                                                message_type: :outgoing, content: 'Reply with huge additional JSON string')

      conn = ActiveRecord::Base.connection
      conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"metric": 1e131072}'.to_json)}::json WHERE id = #{huge_json_string.id}")
      conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"metric": 1e131072}')}::json WHERE id = #{huge_json_object.id}")
      campaign_json_str = '{"campaign_id": 99, "metric": 1e131072}'.to_json
      conn.execute("UPDATE messages SET content_attributes = #{conn.quote(campaign_json_str)}::json WHERE id = #{huge_campaign_string.id}")
      conn.execute(
        "UPDATE messages SET additional_attributes = #{conn.quote('{"metric": 1e131072}'.to_json)}::jsonb WHERE id = #{huge_additional_string.id}"
      )

      scope = Message.where(id: [huge_json_string.id, huge_json_object.id, huge_campaign_string.id, huge_additional_string.id])
      filtered_ids = described_class.exclude_cross_inbox_campaign_broadcasts(scope, conversation: current_conv).pluck(:id)

      expect(filtered_ids).to contain_exactly(huge_json_string.id, huge_json_object.id, huge_additional_string.id)
      reloaded_obj = Message.find(huge_json_object.id)
      expect(reloaded_obj.content_attributes['metric']).to be_nil
      expect(described_class.quoted_reply_messages(scope, recent_messages: [reloaded_obj])).to eq([])
    end

    it 'retains confirmed whatsapp_delivery marketing exclusion after catalog removal, empty catalog, or utility change' do
      wa_channel = create(
        :channel_whatsapp,
        account: mem_account, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false,
        message_templates: [
          { 'name' => 'promo_delivered', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' },
          { 'name' => 'promo_delivered', 'language' => 'en', 'category' => 'UTILITY', 'status' => 'APPROVED' }
        ]
      )
      wa_conv = create(:conversation, account: mem_account, inbox: wa_channel.inbox, contact: patient)
      delivered_mkt = create(:message, account: mem_account, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                                       content: 'Delivered marketing RU',
                                       additional_attributes: { 'template_params' => { 'name' => 'promo_delivered', 'language' => 'ru' } },
                                       content_attributes: { 'whatsapp_delivery' => { 'pricing' => { 'category' => 'marketing' } } })
      delivered_util = create(:message, account: mem_account, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                                        content: 'Delivered utility EN',
                                        additional_attributes: { 'template_params' => { 'name' => 'promo_delivered', 'language' => 'en' } },
                                        content_attributes: { 'whatsapp_delivery' => { 'pricing' => { 'category' => 'utility' } } })
      same_inbox_mkt = create(:message, account: mem_account, inbox: current_conv.inbox, conversation: current_conv, message_type: :outgoing,
                                        content: 'Same inbox delivered marketing',
                                        content_attributes: { 'whatsapp_delivery' => { 'pricing' => { 'category' => 'marketing' } } })
      scope = Message.where(id: [delivered_mkt.id, delivered_util.id, same_inbox_mkt.id])

      [
        [{ 'name' => 'promo_delivered', 'language' => 'en', 'category' => 'UTILITY', 'status' => 'APPROVED' }],
        [],
        [{ 'name' => 'promo_delivered', 'language' => 'ru', 'category' => 'UTILITY', 'status' => 'APPROVED' },
         { 'name' => 'promo_delivered', 'language' => 'en', 'category' => 'MARKETING', 'status' => 'APPROVED' }]
      ].each do |updated_catalog|
        wa_channel.update_column(:message_templates, updated_catalog) # rubocop:disable Rails/SkipsModelValidations
        expect(described_class.exclude_cross_inbox_campaign_broadcasts(scope, conversation: current_conv).pluck(:id))
          .to contain_exactly(delivered_util.id, same_inbox_mkt.id)
      end
    end

    it 'resolves a 250-template catalog over 1,000 cross-inbox template messages accurately without per-row catalog scans' do
      catalog = Array.new(250) do |i|
        { 'name' => "bulk_tpl_#{i}", 'language' => 'ru', 'category' => (i.even? ? 'MARKETING' : 'UTILITY'), 'status' => 'APPROVED' }
      end
      wa_channel = create(:channel_whatsapp, account: mem_account, provider: 'whatsapp_cloud',
                                             validate_provider_config: false, sync_templates: false, message_templates: catalog)
      wa_conv = create(:conversation, account: mem_account, inbox: wa_channel.inbox, contact: patient)
      now = Time.current
      rows = Array.new(1000) do |i|
        { account_id: mem_account.id, inbox_id: wa_channel.inbox.id, conversation_id: wa_conv.id,
          message_type: Message.message_types[:outgoing], content: "Bulk #{i}",
          additional_attributes: { 'template_params' => { 'name' => "bulk_tpl_#{i % 250}", 'language' => 'ru' } },
          content_attributes: '{}', created_at: now, updated_at: now }
      end
      Message.insert_all!(rows) # rubocop:disable Rails/SkipsModelValidations

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      kept_count = described_class.exclude_cross_inbox_campaign_broadcasts(wa_conv.messages, conversation: current_conv).count
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(kept_count).to eq(500)
      expect(elapsed).to be < 3.0
    end

    it 'resolves namespaced template precedence accurately via flat arrays with zero VALUES scan' do
      catalog = [
        { 'name' => 'shared  tpl', 'language' => 'ru', 'namespace' => 'ns_mkt', 'category' => 'MARKETING', 'status' => 'APPROVED' },
        { 'name' => 'shared  tpl', 'language' => 'ru', 'namespace' => 'ns_util', 'category' => 'UTILITY', 'status' => 'APPROVED' },
        { 'name' => 'mixed_tpl', 'language' => 'ru', 'namespace' => 'ns_override', 'category' => 'UTILITY', 'status' => 'APPROVED' },
        { 'name' => 'mixed_tpl', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' },
        { 'name' => 'prio_tpl', 'language' => 'ru', 'namespace' => 'ns_p', 'category' => 'MARKETING', 'status' => 'PENDING' },
        { 'name' => 'prio_tpl', 'language' => 'ru', 'namespace' => 'ns_p', 'category' => 'UTILITY', 'status' => 'APPROVED' }
      ]
      wa_channel = create(:channel_whatsapp, account: mem_account, provider: 'whatsapp_cloud',
                                             validate_provider_config: false, sync_templates: false, message_templates: catalog)
      wa_conv = create(:conversation, account: mem_account, inbox: wa_channel.inbox, contact: patient)

      mk_tpl = lambda do |content, params|
        create(:message, account: mem_account, inbox: wa_channel.inbox, conversation: wa_conv,
                         message_type: :outgoing, content: content, additional_attributes: { 'template_params' => params })
      end
      m_mkt = mk_tpl.call('Shared mkt', 'name' => 'shared  tpl', 'language' => 'ru', 'namespace' => 'ns_mkt')
      m_util = mk_tpl.call('Shared util', 'name' => 'shared  tpl', 'language' => 'ru', 'namespace' => 'ns_util')
      m_ov = mk_tpl.call('Mixed override utility', 'name' => 'mixed_tpl', 'language' => 'ru', 'namespace' => 'ns_override')
      m_wild = mk_tpl.call('Mixed unknown ns hits wildcard marketing', 'name' => 'mixed_tpl', 'language' => 'ru', 'namespace' => 'ns_other')
      m_prio = mk_tpl.call('Approved utility beats pending marketing', 'name' => 'prio_tpl', 'language' => 'ru', 'namespace' => 'ns_p')

      filtered = described_class.exclude_cross_inbox_campaign_broadcasts(wa_conv.messages, conversation: current_conv)
      expect(filtered.to_sql).not_to include('VALUES (')
      expect(filtered.pluck(:id)).to contain_exactly(m_util.id, m_ov.id, m_prio.id)
      expect(filtered.pluck(:id)).not_to include(m_mkt.id, m_wild.id)
    end
  end
end
