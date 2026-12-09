# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Llm::PiiSessionPseudonymizer do
  let(:account) { create(:account, name: 'Клиника Достар Мед') }
  let(:other_account) { create(:account, name: 'Другая Клиника') }
  let(:contact) do
    create(
      :contact,
      account: account,
      name: 'Айгерим',
      last_name: 'Ахметова',
      middle_name: 'Сериковна',
      phone_number: '+77015556677',
      email: 'aigerim.akhmetova@mail.kz'
    )
  end
  let(:inbox) { create(:inbox, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }

  before do
    create(:scheduling_resource, account: account, name: 'Иванов Петр Сергеевич')
    create(:scheduling_service, account: account, name: 'УЗИ брюшной полости')
    described_class.clear_whitelist_cache!
  end

  describe '.redact_birth_dates' do
    [
      '12.01.1990', '12/01/1990', '1990-01-12', '12 января 1990', '12 қаңтар 1990', '1990 жылғы 12 қаңтар',
      'Дата рождения: 2025-01-12', 'Туған күні 12/01/2025', '12.01.2025 г.р.', '1990 г. р.',
      'год рождения 2019', '"dateOfBirth": "2025-01-12T00:00:00Z"',
      'Дата рождения 15.03.1985г.', '15.03.1985г.р.', '1985г.р.', 'Дата рождения: 15.03.85',
      'дата рождения ребёнка 15.03.2021', 'ДР: 15.03.2019', 'др 15.03.2019', 'Д/р 14.02.2020',
      'Дата рождения моего младшего ребёнка: 15/03/21', '15.03.2021г. р.', '2021ж.т.'
    ].each do |birth_text|
      it "redacts the birth date in #{birth_text.inspect} and retains the appointment" do
        appointment = 'Приём 12.01.2027 в 14:30, цена 1990 тенге.'
        result = described_class.redact_birth_dates("#{birth_text}. #{appointment}")

        expect(result).to include(described_class::REDACTED_BIRTH_DATE, appointment)
        expect(result.delete_suffix(appointment)).not_to match(/\d/)
      end
    end

    %w[г г. гг гг. ж ж.].product(['', ' ']).each do |marker, separator|
      it "redacts a labelled year followed by #{(separator + marker).inspect}" do
        text = "Дата рождения 15.03.2021#{separator}#{marker}"
        expect(described_class.redact_birth_dates(text)).to eq("Дата рождения #{described_class::REDACTED_BIRTH_DATE}")
      end
    end

    it 'keeps current and future booking dates in numeric and written forms' do
      dates = 'Приём 2026-12-09 в 15:30; 10/12/2026 в 16:00; 12 января 2027 в 14:00; ' \
              '16.12.2026 в 10:00; 2027-01-12; 2026-12-10T09:30:00+05:00; 16.12.26; 16/12/26.'
      expect(described_class.redact_birth_dates(dates)).to eq(dates)
    end
  end

  # rubocop:disable RSpec/ExampleLength, RSpec/MultipleExpectations
  it 'masks contact card FIO, email, free-text phones and IINs reversibly while keeping clinic doctors and services' do
    intro_text = [
      'Здравствуйте! Я Ахметова Айгерим Сериковна, мой номер 8 (701) 555-66-77, почта aigerim.akhmetova@mail.kz,',
      'ИИН 950412400123. Запишите меня на УЗИ брюшной полости к Иванову Петру Сергеевичу в Алматы.'
    ].join(' ')
    payload = {
      model: 'openai/gpt-6-luna',
      messages: [
        { role: 'user', content: intro_text },
        { role: 'user', content: 'Дополнительный номер мужа +7 707 888 99 00 и запасной 701 222 33 44.' }
      ],
      tools: [
        {
          type: 'function',
          function: {
            name: 'create_appointment',
            description: 'Создать запись пациента Иванова Петра в MedElement'
          }
        }
      ]
    }

    redacted = nil
    described_class.with_session_scope(account_id: account.id, scope_id: "conv:#{conversation.id}", conversation: conversation) do
      redacted = Llm::OutboundIinRedactor.redact_payload(payload)
      msg1 = redacted[:messages][0][:content]
      msg2 = redacted[:messages][1][:content]

      expect(msg1).not_to include('Ахметова', 'Айгерим', '555-66-77', '950412400123', 'aigerim.akhmetova@mail.kz')
      expect(msg1).to match(/\[PII_NAME_[0-9A-F]{8}\]/)
      expect(msg1).to match(/\[PII_PHONE_[0-9A-F]{8}\]/)
      expect(msg1).to match(/\[PII_EMAIL_[0-9A-F]{8}\]/)
      expect(msg1).to match(/\[IIN_TOKEN_[0-9A-F]{10}\]/)

      expect(msg1).to include('УЗИ брюшной полости', 'Иванову Петру Сергеевичу', 'Алматы')

      expect(msg2).not_to include('888 99 00', '222 33 44')
      expect(msg2.scan(/\[PII_PHONE_[0-9A-F]{8}\]/).size).to eq(2)
      expect(redacted[:tools][0][:function][:name]).to eq('create_appointment')

      name_token = msg1.scan(/\[PII_NAME_[0-9A-F]{8}\]/).join(' ')
      phone_token = msg1[/\[PII_PHONE_[0-9A-F]{8}\]/]
      email_token = msg1[/\[PII_EMAIL_[0-9A-F]{8}\]/]
      iin_token = msg1[/\[IIN_TOKEN_[0-9A-F]{10}\]/]

      raw_tool_args = { client_name: name_token, client_phone: phone_token, email: email_token, iin: iin_token }
      detokenized_tool_args = described_class.unmask_deep(Llm::IinTokenVault.detokenize_deep(raw_tool_args))
      expect(detokenized_tool_args[:client_name]).to include('Ахметова Айгерим Сериковна')
      expect(detokenized_tool_args[:client_phone]).to eq('+77015556677')
      expect(detokenized_tool_args[:email]).to eq('aigerim.akhmetova@mail.kz')
      expect(detokenized_tool_args[:iin]).to eq('950412400123')

      customer_out = Scheduling::IinValidator.redact_customer_text(
        "Готово, #{name_token}! Номер #{phone_token}, email #{email_token}, ИИН #{iin_token}, чужой [PII_NAME_DEADBEEF], {{PII_PHONE_1}}."
      )
      expect(customer_out).to include('Ахметова Айгерим Сериковна', '+77015556677', 'aigerim.akhmetova@mail.kz', '950412400123')
      expect(customer_out).not_to include('DEADBEEF', '{{PII_PHONE_1}}')
      expect(customer_out).to include('[СКРЫТО]')
    end

    token_from_msg = redacted[:messages][0][:content][/\[PII_NAME_[0-9A-F]{8}\]/]
    described_class.with_scope(account_id: other_account.id, scope_id: "conv:#{conversation.id}") do
      expect(described_class.unmask_text(token_from_msg)).to eq(token_from_msg)
      expect(described_class.unmask_customer_text(token_from_msg)).to eq('[СКРЫТО]')
    end
  end

  it 'masks contact card names including inflections without heuristically corrupting unseeded free-text names or clinic doctors' do
    described_class.with_session_scope(account_id: account.id, scope_id: "conv:#{conversation.id}", conversation: conversation) do
      expect(Llm::OutboundIinRedactor.redact_text('Запишите Айгерим Ахметову на завтра')).not_to include('Ахметову')
      expect(Llm::OutboundIinRedactor.redact_text('ИИН ребенка 190825 501 234')).not_to include('190825')
      expect(Llm::OutboundIinRedactor.redact_text('Дәрігер Сейітова қашан қабылдайды?')).to include('Сейітова')

      # Unseeded arbitrary free-text names and product names MUST NOT be heuristically corrupted (DPA Spec #3)
      expect(Llm::OutboundIinRedactor.redact_text('Хочу записать Серика Оспанова к доктору Иванову Петру Сергеевичу'))
        .to eq('Хочу записать Серика Оспанова к доктору Иванову Петру Сергеевичу')
      expect(Llm::OutboundIinRedactor.redact_text('У меня Samsung Galaxy и цена 15 000 тг на 26.11.2026 в 14:30'))
        .to eq('У меня Samsung Galaxy и цена 15 000 тг на 26.11.2026 в 14:30')
    end

    cache = described_class.instance_variable_get(:@seeded_pattern_cache)
    expect(cache).to be_empty
  end

  it 'protects clinic doctor names even when sharing surname or first name with the patient' do
    create(:scheduling_resource, account: account, name: 'Ахметова Динара Сериковна')
    described_class.clear_whitelist_cache!

    described_class.with_session_scope(account_id: account.id, scope_id: "conv:#{conversation.id}", conversation: conversation) do
      text = 'Я Айгерим Ахметова, запишите меня к врачу Ахметовой Динаре Сериковне на 14:30.'
      masked = Llm::OutboundIinRedactor.redact_text(text)

      expect(masked).not_to include('Айгерим')
      expect(masked).to match(/\[PII_NAME_[0-9A-F]{8}\]/)
      expect(masked).to include('Ахметовой Динаре Сериковне')
      expect(masked).to include('14:30')
    end
  end

  it 'enforces shadow audit kill-switch, deduplication, ZDR provider routing, hostile-decider quarantine, and tenant/key isolation' do
    Llm::PiiShadowAuditor.reset_stats!
    Llm::PiiNameLexicon.clear_cache!

    # 1. Kill-switch OFF blocks already-enqueued job execution
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with('PII_SHADOW_AUDIT_ENABLED').and_return('false')
    expect(Llm::OpenRouterDecisionClient).not_to receive(:choose)
    res_off = Llm::PiiShadowAuditJob.new.perform('Алгоритмическая проверка', account_id: account.id)
    expect(res_off[:status]).to eq(:disabled)

    # 2. Provider request compilation for standard / sensitive / zdr_required without HTTP
    %w[standard sensitive zdr_required].each do |prof|
      opts = Llm::PiiShadowAuditor.compile_decision_request_options(
        account_id: account.id, account: account, privacy_profile: prof
      )
      expect(opts[:provider][:data_collection]).to eq('deny')
      expect(opts[:provider][:zdr]).to be(true)
      expect(opts[:provider][:allow_fallbacks]).to eq(prof != 'zdr_required')
      expect(opts[:privacy_profile]).to eq(prof)
    end

    # 3. Hostile decider answer (overall=clean or unverified) is quarantined and never poisons active lexicon or other tenants
    allow(ENV).to receive(:[]).with('PII_SHADOW_AUDIT_ENABLED').and_return('true')
    contradictory_client = Class.new do
      def self.choose(questions:, **)
        ans = questions.to_h do |k, _|
          [k, OpenStruct.new(choice: k == 'overall' ? 'clean' : 'patient_last_name', confidence: 0.99)]
        end
        OpenStruct.new(answers: ans)
      end
    end
    audit_contradictory = Llm::PiiShadowAuditor.audit_masked_message!(
      'Лексемопроба', account_id: account.id, decision_client: contradictory_client
    )
    expect(audit_contradictory[:quarantined]).to be_empty
    expect(Llm::PiiNameLexicon.unambiguous_single_name?('Лексемопроба', account_id: account.id)).to be(false)

    Llm::PiiShadowAuditor.reset_stats!
    flagged_client = Class.new do
      def self.choose(questions:, **)
        ans = questions.to_h do |k, _|
          [k, OpenStruct.new(choice: k == 'overall' ? 'missed_patient_name' : 'patient_last_name', confidence: 0.95)]
        end
        OpenStruct.new(answers: ans)
      end
    end
    audit_flagged = Llm::PiiShadowAuditor.audit_masked_message!(
      'Редкофамилия', account_id: account.id, decision_client: flagged_client
    )
    expect(audit_flagged[:quarantined].map { |x| x[:word] }).to include('Редкофамилия')
    expect(Llm::PiiNameLexicon.unambiguous_single_name?('Редкофамилия', account_id: account.id)).to be(false)
    expect(Llm::PiiNameLexicon.unambiguous_single_name?('Редкофамилия', account_id: other_account.id)).to be(false)

    # 4. Routing profile `only` + `Llm::Config.api_key(:openrouter, account:)` + transient retry & cross-worker Redis dedup
    routed_opts = Llm::PiiShadowAuditor.compile_decision_request_options(
      account_id: account.id, account: account, privacy_profile: 'zdr_required',
      runtime_preferences: { openrouter_provider_only: ['synthetic-approved-provider'] }
    )
    expect(routed_opts[:provider][:only]).to eq(['synthetic-approved-provider'])
    allow(Llm::Config).to receive(:api_key).with(:openrouter, account: account).and_return('acct-scoped-key')
    expect(Llm::PiiShadowAuditor.send(:resolve_api_key, account, account.id)).to eq('acct-scoped-key')

    RSpec::Mocks.space.proxy_for(Llm::OpenRouterDecisionClient).reset
    attempts = 0
    allow(Llm::OpenRouterDecisionClient).to receive(:choose) do |**_opts|
      attempts += 1
      raise Llm::OpenRouterDecisionClient::Error, 'transient' if attempts == 1

      OpenStruct.new(answers: { 'overall' => OpenStruct.new(choice: 'clean', confidence: 0.99) })
    end
    expect { Llm::PiiShadowAuditJob.new.perform('Повторпроверка', account_id: account.id) }
      .to raise_error(Llm::OpenRouterDecisionClient::Error)
    retry_res = Llm::PiiShadowAuditJob.new.perform('Повторпроверка', account_id: account.id)
    expect(retry_res[:status]).to eq(:completed)
    expect(attempts).to eq(2)

    # 5. Atomic lease ownership on inflight/complete/release & fail-closed on Redis error
    expect(Llm::PiiShadowAuditor.acquire_inflight_audit!('lease-digest-1', lease_token: 'owner-1')).to be(true)
    expect(Llm::PiiShadowAuditor.acquire_inflight_audit!('lease-digest-1', lease_token: 'owner-2')).to be(false)
    expect(Llm::PiiShadowAuditor.release_inflight_audit!('lease-digest-1', lease_token: 'owner-2')).to be(false)
    expect(Llm::PiiShadowAuditor.mark_audited_digest!('lease-digest-1', lease_token: 'owner-2')).to be(false)
    expect(Llm::PiiShadowAuditor.release_inflight_audit!('lease-digest-1', lease_token: 'owner-1')).to be(true)
    expect(Llm::PiiShadowAuditor.acquire_inflight_audit!('lease-digest-1', lease_token: 'owner-2')).to be(true)
    expect(Llm::PiiShadowAuditor.mark_audited_digest!('lease-digest-1', lease_token: 'owner-2')).to be(true)
    expect(Llm::PiiShadowAuditor.acquire_inflight_audit!('lease-digest-1', lease_token: 'owner-3')).to be(false)

    # 6. Enqueue failure compensation when perform_later returns false (ActiveJob::EnqueueError) or crosses a minute boundary
    allow(Llm::PiiShadowAuditJob).to receive(:perform_later).and_return(false)
    expect(Llm::PiiShadowAuditor.enqueue_shadow_audit!('Адаптеротказфраза', account_id: account.id)).to be(false)
    allow(Llm::PiiShadowAuditJob).to receive(:perform_later).and_return(OpenStruct.new(successfully_enqueued?: true))
    expect(Llm::PiiShadowAuditor.enqueue_shadow_audit!('Адаптеротказфраза', account_id: account.id)).to be(true)

    old_min = 2_000_000
    allow(Llm::PiiShadowAuditor).to receive(:current_minute_bucket).and_return(old_min)
    allow(Llm::PiiShadowAuditJob).to receive(:perform_later) do |*_args, **_kwargs|
      allow(Llm::PiiShadowAuditor).to receive(:current_minute_bucket).and_return(old_min + 1)
      raise StandardError, 'enqueue boom across minute boundary'
    end
    expect(Llm::PiiShadowAuditor.enqueue_shadow_audit!('Границаминутыфраза', account_id: account.id)).to be(false)
    rate_windows = Llm::PiiShadowAuditor.instance_variable_get(:@rate_windows)
    expect(rate_windows["#{account.id}:#{old_min}"].to_i).to eq(0)
    expect(rate_windows["#{account.id}:#{old_min + 1}"].to_i).to eq(0)

    # Promoting quarantine activates only for `account.id`, never for `other_account.id`
    expect(Llm::PiiNameLexicon.promote_quarantined_word!('Редкофамилия', category: :last_name, account_id: account.id, verified: true)).to be(true)
    expect(Llm::PiiNameLexicon.unambiguous_single_name?('Редкофамилия', account_id: account.id)).to be(true)
    expect(Llm::PiiNameLexicon.unambiguous_single_name?('Редкофамилия', account_id: other_account.id)).to be(false)
  end

  # rubocop:enable RSpec/ExampleLength, RSpec/MultipleExpectations
  it 'masks contextual bare 10-digit RF/KZ geo phones without corrupting non-phone numbers, dates, prices, or IINs' do
    described_class.with_session_scope(account_id: account.id, scope_id: "geo-bare:#{conversation.id}") do
      masked = Llm::OutboundIinRedactor.redact_text(
        'Перезвоните на 4951234567 или по телефону 7272501234. Заказ 4951234567 от 26.11.2026 в 14:30, цена 150000 тг, ИИН 950412400123.'
      )

      expect(masked).not_to include('на 4951234567', 'телефону 7272501234', '950412400123')
      expect(masked.scan(/\[PII_PHONE_[0-9A-F]{8}\]/).size).to eq(2)
      expect(masked).to include('Заказ 4951234567', '26.11.2026', '14:30', '150000 тг', '[IIN_TOKEN_')
      expect(described_class.unmask_text(masked)).to include('+74951234567', '+77272501234')
    end
  end

  it 'masks Russian and Kazakh oblique declensions of seeded names to the same canonical token while keeping medical exclusions' do
    seeded_contact = create(:contact, account: account, name: 'Дмитрий', middle_name: 'Игоревич', last_name: 'Петровский')
    extra_contacts = [
      create(:contact, account: account, name: 'Игорь', last_name: 'Иванов'),
      create(:contact, account: account, name: 'Алексей', last_name: 'Сергеев'),
      create(:contact, account: account, name: 'Наиль', last_name: 'Николаев'),
      create(:contact, account: account, name: 'Иван', last_name: 'Александров'),
      create(:contact, account: account, name: 'Анна', last_name: 'Иванова'),
      create(:contact, account: account, name: 'Мария', last_name: 'Петровская'),
      create(:contact, account: account, name: 'Алия', last_name: 'Смагулова'),
      create(:contact, account: account, name: 'Лев', last_name: 'Орлов')
    ]

    described_class.with_session_scope(account_id: account.id, scope_id: "r3-decl:#{conversation.id}", contact: seeded_contact) do
      described_class.seed_contacts!(extra_contacts)

      {
        'Дмитрий' => %w[Дмитрия Дмитрию Дмитрием Дмитрии Дмитрийге Дмитрийдің],
        'Игорь' => %w[Игоря Игорю Игорем Игоре Игорьдің],
        'Алексей' => %w[Алексея Алексею Алексеем Алексее],
        'Наиль' => %w[Наиля Наилю Наилем Наиле],
        'Иван' => %w[Ивана Ивану Иваном Иване Иванға],
        'Анна' => %w[Анны Анне Анну Анной Аннаға],
        'Мария' => %w[Марии Марию Марией Марияға],
        'Алия' => %w[Алии Алию Алией Алияға Алияның],
        'Петровский' => %w[Петровского Петровскому Петровским Петровском],
        'Петровская' => %w[Петровской Петровскую],
        'Лев' => %w[Льва Льву Львом Льве]
      }.each do |nominative, forms|
        canonical_token = described_class.mask_text(nominative)
        expect(canonical_token).to match(/\A\[PII_NAME_[0-9A-F]{8}\]\z/)
        forms.each do |inflected|
          expect(described_class.mask_text("Запишите #{inflected} на приём")).to eq("Запишите #{canonical_token} на приём")
        end
      end

      medical_text = described_class.mask_text('Запишите Льва: болит левое колено и левая рука')
      expect(medical_text).to include('левое колено', 'левая рука')
      expect(medical_text).not_to include('Льва')
    end
  end

  it 'aligns RU/KK/EN bare 10-digit landline phone contexts while ignoring order/contract/invoice numbers' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r3-phone-ctx:#{conversation.id}") do
      [
        'Тел. 7272501234',
        'Тел: 7272501234',
        'Телефон: 4951234567',
        'Телефон нөмірім 7272501234',
        'Нөмірім 7272501234',
        'Байланыс нөмірі: 7272501234',
        'Позвоните на 4951234567',
        'Перезвоните на 4951234567',
        'Наберите 4951234567',
        'Звоните 4951234567',
        'Номер телефона: 4951234567',
        'Сотовый: 4951234567',
        'Мобильный: 4951234567',
        'Phone: 4951234567',
        'Call 4951234567'
      ].each do |phrase|
        masked = described_class.mask_text(phrase)
        expect(masked).to include('[PII_PHONE_')
        expect(masked).not_to include('7272501234', '4951234567')
      end

      [
        'Номер заказа 4951234567',
        'Заказ № 4951234567',
        'Договор № 4951234567',
        'Счёт № 4951234567',
        'Номер договора 4951234567',
        'Номер счета 4951234567',
        'Тапсырыс нөмірі 7272501234'
      ].each do |safe_phrase|
        expect(described_class.mask_text(safe_phrase)).to eq(safe_phrase)
      end
    end
  end

  it 'masks 10-digit city phones after multi-word phone prefixes while keeping order numbers and public clinic phones intact' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r4-multiword-phone:#{conversation.id}") do
      described_class.register_clinic_phones!('+77272509988')

      [
        'Телефон для связи: 7272123456',
        'Телефон для обратной связи: 7272123456',
        'Тел. для связи: 7272123456',
        'Тел для связи: 7272123456',
        'Номер для связи: 7272123456',
        'Номер телефона для связи: 7272123456',
        'Контактный телефон для связи: 7272123456',
        'Контактный номер для связи: 7272123456',
        'Рабочий телефон: 7272123456',
        'Городской телефон: 7272123456',
        'Байланыс телефоны: 7272123456',
        'Байланыс нөмірі: 7272123456',
        'Байланыс үшін телефон: 7272123456',
        'Phone number: 7272123456',
        'Contact phone: 7272123456',
        'Phone for callback: 7272123456'
      ].each do |phrase|
        masked = described_class.mask_text(phrase)
        expect(masked).to include('[PII_PHONE_')
        expect(masked).not_to include('7272123456')
      end

      [
        'Номер заказа: 7272123456',
        'Order number: 7272123456',
        'Тапсырыс нөмірі: 7272123456'
      ].each do |safe_phrase|
        expect(described_class.mask_text(safe_phrase)).to eq(safe_phrase)
      end

      expect(described_class.mask_text('Телефон для связи: 7272509988')).to eq('Телефон для связи: 7272509988')
    end
  end

  it 'QA R5 P1 #4: masks NBSP/narrow-NBSP phone prefixes and never masks order numbers after phone keywords' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r5-nbsp-order:#{conversation.id}") do
      described_class.register_clinic_phones!('+77272509988')

      [
        "Телефон для связи:\u00A07272123456",
        "Contact phone:\u202F7272123456",
        "Телефон\u00A0для\u202Fсвязи:\u00A07272123456",
        "Телефон клиента:\u00A07272123456"
      ].each do |phrase|
        masked = described_class.mask_text(phrase)
        expect(masked).to include('[PII_PHONE_')
        expect(masked).not_to include('7272123456')
      end

      [
        'Для проверки нужны телефон и номер заказа: 1234567890',
        'Для проверки нужны телефон и номер заказа: 7272123456',
        'Для проверки нужны телефон и номер заказа: 4951234567',
        'Нужны телефон для связи и номер заказа: 7272123456',
        'Contact phone and order number: 7272123456',
        'Телефон мен тапсырыс нөмірі: 7272123456'
      ].each do |safe_phrase|
        expect(described_class.mask_text(safe_phrase)).to eq(safe_phrase)
      end

      expect(described_class.mask_text("Телефон для связи:\u00A07272509988")).to eq("Телефон для связи:\u00A07272509988")
    end
  end

  it 'QA R5 P1 #1: exclude_public_phones! gives current patient phone precedence over clinic allowlist' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r5-exclude-phone:#{conversation.id}") do
      described_class.register_clinic_phones!('+77272509988 +77015556677')
      described_class.exclude_public_phones!('+77015556677')
      described_class.register_clinic_phones!('+77015556677')

      expect(described_class.session_public_phones).to include('+77272509988')
      expect(described_class.session_public_phones).not_to include('+77015556677')
      expect(described_class.tokenize_phone('+77015556677')).to match(/\A\[PII_PHONE_[0-9A-F]{8}\]\z/)
      expect(described_class.tokenize_phone('+77272509988')).to eq('+77272509988')
      expect(described_class.mask_text('Пациент +77015556677, регистратура +77272509988')).to include('+77272509988', '[PII_PHONE_')
      expect(described_class.mask_text('Пациент +77015556677')).not_to include('7015556677')
    end
  end

  it 'QA R6 P1 #1: exclude_public_emails! and seed_contact! give patient phone/email precedence over clinic FAQ allowlist' do
    shared_phone = '+77015556699'
    shared_email = 'patient.shared@clinic.kz'
    clinic_phone = '+77272509988'
    clinic_email = 'reception@clinic.kz'
    patient_contact = create(:contact, account: account, name: 'Дамир', last_name: 'Сериков',
                                       phone_number: shared_phone, email: shared_email)

    described_class.with_session_scope(account_id: account.id, scope_id: "r6-exclude-email:#{conversation.id}") do
      described_class.register_clinic_contacts!("#{clinic_phone} #{shared_phone} #{clinic_email} #{shared_email}")
      described_class.seed_contact!(patient_contact)
      described_class.register_clinic_contacts!("#{shared_phone} #{shared_email}")

      snapshot = described_class.snapshot_scope
      described_class.adopt_scope(snapshot) do
        expect(described_class.tokenize_phone(shared_phone)).to match(/\A\[PII_PHONE_[0-9A-F]{8}\]\z/)
        expect(described_class.tokenize_email(shared_email)).to match(/\A\[PII_EMAIL_[0-9A-F]{8}\]\z/)
        expect(described_class.tokenize_phone(clinic_phone)).to eq(clinic_phone)
        expect(described_class.tokenize_email(clinic_email)).to eq(clinic_email)

        masked = described_class.mask_text("Пациент #{shared_phone} #{shared_email}; клиника #{clinic_phone} #{clinic_email}")
        expect(masked).to include('[PII_PHONE_', '[PII_EMAIL_', clinic_phone, clinic_email)
        expect(masked).not_to include('7015556699', shared_email)
      end
    end
  end

  it 'QA R6 P1 #3: masks contextual 10-digit geo phones after natural modifiers while preserving non-phone order/code labels' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r6-geo-modifiers:#{conversation.id}") do
      described_class.register_clinic_phones!('+77272509988')

      [
        'Телефон ребёнка: 7272123456',
        'Телефон для экстренной связи: 7272123456',
        'Телефон мамы 7272123456',
        'Телефон супруга: 7272123456',
        'Городской телефон: 7272123456',
        'Рабочий телефон дома: 7272123456',
        'Телефон доверенного лица: 7272123456',
        'Emergency contact phone: 7272123456',
        "Child's phone: 7272123456",
        'Phone for emergency contact: 7272123456',
        'Баланың телефоны: 7272123456',
        "Телефон\u00A0ребёнка:\u202F7272123456"
      ].each do |phrase|
        masked = described_class.mask_text(phrase)
        expect(masked).to include('[PII_PHONE_'), "Expected masked phone in #{phrase.inspect}, got #{masked.inspect}"
        expect(masked).not_to include('7272123456'), "Leaked raw phone in #{phrase.inspect}: #{masked.inspect}"
      end

      [
        'Для проверки нужны телефон и номер заказа: 1234567890',
        'Для проверки нужны телефон и номер заказа: 7272123456',
        'Phone and order number: 7272123456',
        'Телефон және тапсырыс нөмірі: 7272123456',
        'Телефон и артикул: 7272123456',
        'Телефон и код подтверждения: 7272123456',
        'Телефон для экстренной связи: 7272509988'
      ].each do |safe_phrase|
        expect(described_class.mask_text(safe_phrase)).to eq(safe_phrase)
      end
    end
  end

  it 'QA R7 P1 #2: masks 10-digit geo phones after extended natural modifier phrases while keeping non-phone labels open' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r7-geo-modifiers:#{conversation.id}") do
      described_class.register_clinic_phones!('+77272509988')

      [
        'Телефон для связи с мамой: 7272123456',
        'Контактный номер мамы: 7272123456',
        'Телефон для экстренной связи ребёнка: 7272123456',
        'Телефон для экстренной связи с мамой: 7272123456',
        'Контактный номер для экстренной связи с представителем: 7272123456',
        'Дополнительный номер телефона для экстренной связи с представителем: 7272123456',
        'Рабочий номер мужа: 7272123456',
        'Домашний номер ребёнка: 7272123456',
        'Личный номер пациента: 7272123456',
        'Запасной номер для связи с папой: 7272123456',
        'Экстренный номер представителя: 7272123456',
        'Номер телефона для связи с мамой: 7272123456',
        'Номер для связи с мамой: 7272123456',
        'Номер экстренной связи с мамой: 7272123456',
        'Контакт для связи с мамой: 7272123456',
        'Ватсап мамы: 7272123456',
        'Телефон (мама): 7272123456',
        'Контактный номер (мама): 7272123456',
        'Contact number of mom: 7272123456',
        'Emergency contact number for child: 7272123456',
        'Байланыс нөмірі анасының: 7272123456',
        "Телефон\u00A0для\u00A0связи\u00A0с\u00A0мамой:\u202F7272123456",
        "Контактный\u00A0номер\u202Fмамы:\u00A07272123456"
      ].each do |phrase|
        masked = described_class.mask_text(phrase)
        expect(masked).to include('[PII_PHONE_'), "Expected masked phone in #{phrase.inspect}, got #{masked.inspect}"
        expect(masked).not_to include('7272123456'), "Leaked raw phone in #{phrase.inspect}: #{masked.inspect}"
      end

      [
        'Контактный номер и номер заказа: 7272123456',
        'Контактный номер и артикул товара: 7272123456',
        'Контактный номер и код подтверждения: 7272123456',
        'Телефон и промокод: 7272123456',
        'Телефон (артикул): 7272123456',
        'Мой номер заказа: 7272123456',
        'Contact number and order number: 7272123456',
        'Байланыс нөмірі және тапсырыс нөмірі: 7272123456',
        'Телефон для связи с мамой: 7272509988',
        'Контактный номер мамы: 7272509988',
        'Телефон для экстренной связи ребёнка: 7272509988'
      ].each do |safe_phrase|
        expect(described_class.mask_text(safe_phrase)).to eq(safe_phrase)
      end
    end
  end

  it 'QA R8 P1 #2: masks 10-digit geo phones across parenthetical, colon, tight, and long clauses while keeping non-phone/public phones open' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r8-geo-parentheticals:#{conversation.id}") do
      described_class.register_clinic_phones!('+77272509988')

      [
        'Телефон (резервный) для экстренной связи 7272123456',
        'Контактный номер для связи (мамы или папы) 7272123456',
        'Дополнительный номер для экстренной связи с законным представителем (сотрудник социального учреждения) 7272123456',
        'Телефон: (мама) 7272123456',
        'Телефон(мама) 7272123456',
        'Номер родителя (мама) 7272123456',
        'Номер для экстренной связи (мама) 7272123456',
        'Телефон: (резервный) для экстренной связи: 7272123456',
        'Тел.(мама) 7272123456',
        'Заказ оформлен. Тел. (мама) 7272123456',
        "Дополнительный\u00A0номер\u202Fдля\u00A0экстренной\u00A0связи\u00A0с\u00A0" \
        "законным\u00A0представителем\u00A0(сотрудник\u00A0социального\u00A0учреждения)\u00A07272123456",
        'Contact number for emergency contact (mother or father): 7272123456',
        'Байланыс нөмірі (анасы немесе әкесі): 7272123456'
      ].each do |phrase|
        masked = described_class.mask_text(phrase)
        expect(masked).to include('[PII_PHONE_'), "Expected masked phone in #{phrase.inspect}, got #{masked.inspect}"
        expect(masked).not_to include('7272123456'), "Leaked raw phone in #{phrase.inspect}: #{masked.inspect}"
      end

      [
        'Телефон (артикул): 7272123456',
        'Телефон: (артикул) 7272123456',
        'Телефон(артикул) 7272123456',
        'Телефон (код): 7272123456',
        'Телефон (код доступа и активации): 7272123456',
        'Телефон (номер заказа): 7272123456',
        'Контактный номер и номер заказа (срочный): 7272123456',
        'Номер заказа (мама): 7272123456',
        'Phone (SKU): 7272123456',
        'Телефон (тапсырыс нөмірі): 7272123456',
        'У меня новый телефон. (Комментарий) 7272123456',
        "Телефон мамы.\n7272123456",
        'Телефон (резервный) для экстренной связи 7272509988',
        'Дополнительный номер для экстренной связи с законным представителем (сотрудник социального учреждения) 7272509988',
        'Телефон: (мама) 7272509988',
        'Телефон(мама) 7272509988',
        'Номер родителя (мама) 7272509988'
      ].each do |safe_phrase|
        expect(described_class.mask_text(safe_phrase)).to eq(safe_phrase)
      end
    end
  end

  it 'QA R9 P1 #2 & P2 #1: preserves phone label context across colon newlines while keeping new-line and hyphenated order numbers open' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r9-geo-newlines:#{conversation.id}") do
      described_class.register_clinic_phones!("Телефон:\n7272509988")

      [
        "Телефон:\n7272123456",
        "Телефон:\r\n7272123456",
        "Телефон:\n  7272123456",
        "Phone:\n7272123456",
        "Phone:\r\n  7272123456",
        "Телефон: \n\t7272123456",
        "Телефон (мамы):\n  7272123456",
        "Тел.:\n7272123456",
        "Байланыс нөмірі:\n7272123456",
        "Телефон нөмірі:\r\n  7272123456",
        'Телефон: 727-212-34-56',
        'Заказ 123, звоните 727-212-34-56'
      ].each do |phrase|
        masked = described_class.mask_text(phrase)
        expect(masked).to include('[PII_PHONE_'), "Expected masked phone in #{phrase.inspect}, got #{masked.inspect}"
        expect(masked).not_to include('7272123456', '727-212-34-56'), "Leaked raw phone in #{phrase.inspect}: #{masked.inspect}"
      end

      [
        "Телефон:\nНомер заказа: 7272123456",
        "Телефон клиента записан.\nНомер заказа: 7272123456",
        "Заказ:\n7272123456",
        "Номер заказа:\r\n  7272123456",
        "Код:\n7272123456",
        "Order:\r\n  7272123456",
        "Телефон (артикул):\n7272123456",
        "Телефон:\n7272509988",
        "Телефон мамы.\n7272123456",
        'Номер заказа: 727-212-34-56',
        'Order number: 495-123-45-67',
        'Заказ: 701-234-56-78',
        "Номер заказа:\n727-212-34-56"
      ].each do |safe_phrase|
        expect(described_class.mask_text(safe_phrase)).to eq(safe_phrase)
      end

      expect(described_class.mask_text('Номер заказа: +7 701 234-56-78')).to include('[PII_PHONE_')
    end
  end

  it 'QA R10 P1 #1: masks phones with order clarification/confirmation labels while keeping explicit service labels open' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r10-phone-order:#{conversation.id}") do
      described_class.register_clinic_phones!('+77272509988')

      [
        'Телефон для уточнения заказа: 727-212-34-56',
        'Phone for questions about the order: 727-212-34-56',
        "Телефон для подтверждения заказа:\n727-212-34-56",
        'Телефон для уточнения заказа: 7272123456',
        'Телефон по заказу: 727-212-34-56',
        'Байланыс нөмірі тапсырыс бойынша: 727-212-34-56'
      ].each do |phrase|
        masked = described_class.mask_text(phrase)
        expect(masked).to include('[PII_PHONE_'), "Expected masked phone in #{phrase.inspect}, got #{masked.inspect}"
        expect(masked).not_to include('727-212-34-56', '7272123456'), "Leaked raw phone in #{phrase.inspect}: #{masked.inspect}"
      end

      [
        'Номер заказа: 727-212-34-56',
        'Order #: 727-212-34-56',
        'Order ID: 727-212-34-56',
        'Заказ №: 727-212-34-56',
        'Артикул: 727-212-34-56',
        'Код: 727-212-34-56',
        "Телефон:\nНомер заказа: 727-212-34-56",
        "Заказ:\n727-212-34-56",
        'Телефон (номер заказа): 727-212-34-56',
        'Phone (SKU): 727-212-34-56',
        'Телефон для уточнения заказа: 727-250-99-88'
      ].each do |safe_phrase|
        expect(described_class.mask_text(safe_phrase)).to eq(safe_phrase)
      end
    end
  end

  it 'whitelists clinic Scheduling::Resource doctors (RU/KK inflections and display names) without weakening namesake patient masking' do
    create(:scheduling_resource, account: account, name: 'Сарсенов Ерлан',
                                 custom_attributes: { 'public_display_name' => 'Мирзоев Бахтияр' })
    create(:scheduling_resource, account: account, name: 'Иванова Анна Сергеевна')
    described_class.clear_whitelist_cache!
    namesake = create(:contact, account: account, name: 'Алмас', last_name: 'Сарсенов', phone_number: '+77015551234')
    namesake_conv = create(:conversation, account: account, inbox: conversation.inbox, contact: namesake)

    described_class.with_session_scope(account_id: account.id, scope_id: "r10-doc-wl:#{namesake_conv.id}",
                                       conversation: namesake_conv, contact: namesake) do
      expect(described_class.session_public_names).to include('Сарсенов Ерлан', 'Мирзоев Бахтияр', 'Иванова Анна Сергеевна')
      expect(%w[Мирзоев Ивановқа Сарсенов].map { |n| described_class.clinic_doctor_name?(n) }).to eq([true, true, false])
      expect(Llm::OutboundIinRedactor.redact_payload({ name: 'Мирзоев' })[:name]).to eq('Мирзоев')
      expect(Llm::OutboundIinRedactor.redact_payload({ name: 'Сарсенов' })[:name]).to include('[PII_NAME_')

      doc_text = 'Мирзоев дәрігерінің қабылдауы, запись к Сарсенову Ерлану, к Иванову и Ивановқа.'
      expect(described_class.mask_text(doc_text)).to eq(doc_text)

      patient_masked = described_class.mask_text('Пациент Сарсенов Алмас и Сарсенов подтвердили визит, а Сарсенов дәрігерінің кестесі ашық.')
      expect(patient_masked).to include('[PII_NAME_', 'Сарсенов дәрігерінің')
      expect(patient_masked.split('а Сарсенов').first).not_to include('Сарсенов', 'Алмас')
    end
  end

  it 'QA R11 P1 #1: masks phone labels whose purpose mentions order number/code/SKU while keeping separate service labels and clinic phones open' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r11-phone-purpose:#{conversation.id}") do
      described_class.register_clinic_phones!('+77272509988')

      [
        'Телефон для уточнения номера заказа: 727-212-34-56',
        'Телефон для уточнения номера заказа: 7272123456',
        'Телефон для сверки кода подтверждения заказа: 727-212-34-56',
        'Телефон для сверки кода подтверждения заказа: 7272123456',
        'Phone for questions about the order number: 727-212-34-56',
        'Phone for questions about the order number: 7272123456',
        'Номер телефона для уточнения номера заказа: 727-212-34-56',
        'Контактный телефон для проверки кода заказа: 7272123456',
        'Мобильный для уточнения номера договора: 727-212-34-56',
        'Тел. для уточнения артикула товара: 7272123456',
        'Phone for verifying the order confirmation code: 727-212-34-56',
        'Contact phone for checking order code: 7272123456',
        'Байланыс нөмірі тапсырыс нөмірін нақтылау үшін: 727-212-34-56',
        "Телефон для сверки кода подтверждения заказа:
727-212-34-56"
      ].each do |phrase|
        masked = described_class.mask_text(phrase)
        expect(masked).to include('[PII_PHONE_'), "Expected masked phone in #{phrase.inspect}, got #{masked.inspect}"
        expect(masked).not_to include('727-212-34-56', '7272123456')
      end

      [
        'Номер заказа: 727-212-34-56',
        'Артикул: 727-212-34-56',
        'Код подтверждения: 727-212-34-56',
        'Order number: 727-212-34-56',
        'Телефон для связи и номер заказа: 727-212-34-56',
        'Телефон для связи, номер заказа: 727-212-34-56',
        'Телефон (номер заказа): 727-212-34-56',
        'Телефон для уточнения номера заказа: 727-250-99-88'
      ].each do |safe_phrase|
        expect(described_class.mask_text(safe_phrase)).to eq(safe_phrase)
      end
    end
  end

  it 'QA R11 P1 #3: masks bare prepositions for doctor/patient surname collisions while keeping clinical doctor context open' do
    create(:scheduling_resource, account: account, name: 'Сарсенов Ерлан',
                                 custom_attributes: { 'public_display_name' => 'Сарсенов' })
    described_class.clear_whitelist_cache!
    namesake = create(:contact, account: account, name: 'Алмас', last_name: 'Сарсенов', phone_number: '+77015551234')
    namesake_conv = create(:conversation, account: account, inbox: conversation.inbox, contact: namesake)

    described_class.with_session_scope(account_id: account.id, scope_id: "r11-doc-collision-text:#{namesake_conv.id}",
                                       conversation: namesake_conv, contact: namesake) do
      expect(described_class.mask_text('У Сарсенова температура')).to match(/\AУ \[PII_NAME_[0-9A-F]{8}\] температура\z/)
      expect(described_class.mask_text('Поднимитесь к Сарсенову домой')).to match(/\AПоднимитесь к \[PII_NAME_[0-9A-F]{8}\] домой\z/)
      expect(described_class.mask_text('Запись к Сарсенову на 10:00')).to eq('Запись к Сарсенову на 10:00')
      expect(described_class.mask_text('Приём у Сарсенова в 14:00')).to eq('Приём у Сарсенова в 14:00')
      expect(described_class.mask_text('Врач Сарсенов принимает')).to eq('Врач Сарсенов принимает')
    end
  end

  it 'QA R11 P1 #3: enforces field-role priority on structured patient vs doctor fields under surname collisions' do
    create(:scheduling_resource, account: account, name: 'Сарсенов Ерлан',
                                 custom_attributes: { 'public_display_name' => 'Сарсенов' })
    create(:scheduling_resource, account: account, name: 'Мирзоев Бахтияр')
    described_class.clear_whitelist_cache!
    namesake = create(:contact, account: account, name: 'Алмас', last_name: 'Сарсенов', phone_number: '+77015551234')
    namesake_conv = create(:conversation, account: account, inbox: conversation.inbox, contact: namesake)

    described_class.with_session_scope(account_id: account.id, scope_id: "r11-doc-collision-fields:#{namesake_conv.id}",
                                       conversation: namesake_conv, contact: namesake) do
      patient_payload = Llm::OutboundIinRedactor.redact_payload(
        { client_last_name: 'Мирзоев', specialist: 'Сарсенов', resource_name: 'Сарсенов' }
      )
      expect(patient_payload[:client_last_name]).to match(/\A\[PII_NAME_[0-9A-F]{8}\]\z/)
      expect(patient_payload[:specialist]).to eq('Сарсенов')
      expect(patient_payload[:resource_name]).to eq('Сарсенов')
      expect(described_class.mask_text('У Мирзоева температура')).to match(/\AУ \[PII_NAME_[0-9A-F]{8}\] температура\z/)
      expect(Llm::OutboundIinRedactor.redact_payload({ specialist: 'Алмас' })[:specialist]).to match(/\A\[PII_NAME_[0-9A-F]{8}\]\z/)
    end
  end

  it 'QA R11 P1 #4: automatically seeds third-party patient names from conversation-linked Scheduling::Appointment records' do
    resource = create(:scheduling_resource, account: account, name: 'Каримова Дана')
    service = create(:scheduling_service, account: account, name: 'Консультация')
    third_party_a = create(:contact, account: account, name: 'Тимур', last_name: 'Жунусов', phone_number: '+77019991100')
    third_party_b = create(:contact, account: account, name: 'Асель', last_name: 'Байжанова', phone_number: '+77019992200')
    create(
      :scheduling_appointment,
      account: account, contact: contact, patient_contact: third_party_a, conversation: conversation,
      resource: resource, service: service, client_name: 'Тимур Жунусов',
      client_first_name: 'Тимур', client_last_name: 'Жунусов',
      starts_at: 1.day.from_now.change(hour: 10), ends_at: 1.day.from_now.change(hour: 10, min: 30)
    )
    create(
      :scheduling_appointment,
      account: account, contact: contact, patient_contact: third_party_b, conversation: conversation,
      resource: resource, service: service, client_name: 'Асель Байжанова',
      client_first_name: 'Асель', client_last_name: 'Байжанова',
      starts_at: 1.day.from_now.change(hour: 12), ends_at: 1.day.from_now.change(hour: 12, min: 30)
    )
    # Foreign-account appointment must never leak into this conversation scope
    foreign_conv = create(:conversation, account: other_account)
    create(
      :scheduling_appointment,
      account: other_account, conversation: foreign_conv,
      resource: create(:scheduling_resource, account: other_account, name: 'Врач Другой'),
      client_name: 'Секрет Чужой', starts_at: 1.day.from_now, ends_at: 1.day.from_now + 30.minutes
    )

    described_class.with_session_scope(account_id: account.id, scope_id: "r11-conv-apts:#{conversation.id}",
                                       conversation: conversation) do
      chat_masked = Llm::OutboundIinRedactor.redact_payload(
        { messages: [{ role: 'user', content: 'Пациент Тимур Жунусов и Асель Байжанова опаздывают.' }] }
      )
      content = chat_masked[:messages][0][:content]
      expect(content).not_to include('Тимур', 'Жунусов', 'Асель', 'Байжанова')
      expect(content.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(4)
      expect(described_class.session_token_map.values).to include('Тимур', 'Жунусов', 'Асель', 'Байжанова')
      expect(described_class.session_token_map.values).not_to include('Секрет', 'Чужой')
    end
  end

  describe 'QA R12 P1 #1: extended phone captions vs service & public controls' do
    let(:r12_scope_args) { { account_id: account.id, scope_id: "r12-phone-extended:#{conversation.id}" } }

    it 'masks 10-digit phones across 30 extended captions with conjunctions, №/#, and long clauses' do
      extended_phone_captions = [
        'Телефон для сверки номера или кода заказа: 7272123456',
        'Телефон для сверки номера или кода заказа: 727-212-34-56',
        'Телефон для уточнения номера и кода заказа: 7272123456',
        'Телефон для проверки номера или кода подтверждения заказа: 727-212-34-56',
        'Телефон для сверки № заказа: 7272123456',
        'Телефон для сверки № или кода заказа: 727-212-34-56',
        'Телефон для уточнения № заказа или кода подтверждения: 7272123456',
        'Телефон для проверки заказа № 12345 или кода подтверждения: 7272123456',
        'Телефон для сверки номера, кода или артикула заказа: 727-212-34-56',
        'Телефон для уточнения номера/кода заказа: 7272123456',
        'Телефон для сверки номера заказа и/или кода подтверждения: 727-212-34-56',
        'Контактный телефон клиента для уточнения и сверки номера, кода подтверждения или артикула оформленного заказа: 7272123456',
        'Рабочий телефон менеджера для обратной связи по вопросам уточнения номера или кода договора и заказа: 727-212-34-56',
        'Номер телефона для связи и уточнения номера или кода заказа: 7272123456',
        'Номер для обратной связи по вопросам сверки номера или кода заказа: 7272123456',
        'Телефон (для сверки номера или кода заказа): 7272123456',
        'Телефон (рабочий) для сверки номера или кода заказа: 727-212-34-56',
        'Телефон (уточнение номера или кода заказа): 7272123456',
        'Телефон, чтобы уточнить номер или код заказа: 7272123456',
        'Телефон для того, чтобы сверить № или код заказа: 727-212-34-56',
        'Телефон, по которому можно уточнить номер или код заказа: 7272123456',
        'Тел. для сверки № или кода заказа: 7272123456',
        'Телефон — для сверки номера или кода заказа: 727-212-34-56',
        "Телефон для сверки номера или кода заказа:\n7272123456",
        'Phone to verify the order number or confirmation code: 727-212-34-56',
        'Phone for checking order # or confirmation code: 7272123456',
        'Contact phone number for questions about the order number, contract # or confirmation code: 727-212-34-56',
        'Phone for verifying order no. or confirmation code: 7272123456',
        'Байланыс нөмірі тапсырыс нөмірі немесе растау коды бойынша: 7272123456',
        'Байланыс телефоны тапсырыс № мен кодын нақтылау үшін: 727-212-34-56'
      ]

      described_class.with_session_scope(**r12_scope_args) do
        described_class.register_clinic_phones!('+77272509988')
        expect(extended_phone_captions.size).to eq(30)
        unmasked = extended_phone_captions.reject { |phrase| described_class.mask_text(phrase).include?('[PII_PHONE_') }
        expect(unmasked).to be_empty
      end
    end

    it 'preserves all 30 non-phone service, order, contract, and sibling-field controls' do
      service_number_controls = [
        'Номер заказа: 727-212-34-56',
        'Номер заказа: 7272123456',
        'Заказ №: 727-212-34-56',
        'Заказ № 7272123456',
        'Заказ: 727-212-34-56',
        'Номер договора: 727-212-34-56',
        'Договор №: 7272123456',
        'Счёт: 727-212-34-56',
        'Лицевой счёт: 7272123456',
        'Артикул: 727-212-34-56',
        'Артикул товара: 7272123456',
        'Код: 727-212-34-56',
        'Код подтверждения: 727-212-34-56',
        'Код заказа: 7272123456',
        'Промокод: 727-212-34-56',
        'Полис: 727-212-34-56',
        'Талон: 7272123456',
        'Номер или код заказа: 727-212-34-56',
        'Order number: 495-123-45-67',
        'Order #: 727-212-34-56',
        'Order ID: 727-212-34-56',
        'SKU: 727-212-34-56',
        'Confirmation code: 727-212-34-56',
        'Телефон для связи и номер заказа: 727-212-34-56',
        'Телефон для связи, номер заказа: 727-212-34-56',
        'Phone for contact and order number: 727-212-34-56',
        'Телефон (номер заказа): 727-212-34-56',
        'Phone (SKU): 727-212-34-56',
        'Телефон:\nНомер заказа: 727-212-34-56',
        'Позвоните по телефону и назовите номер заказа: 727-212-34-56'
      ]

      described_class.with_session_scope(**r12_scope_args) do
        described_class.register_clinic_phones!('+77272509988')
        expect(service_number_controls.size).to eq(30)
        changed = service_number_controls.reject { |phrase| described_class.mask_text(phrase) == phrase }
        expect(changed).to be_empty
      end
    end

    it 'preserves all 15 public clinic and helpline phone controls' do
      public_phone_controls = [
        'Телефон клиники: +7 727 250-99-88',
        'Регистратура: 8 (727) 250-99-88',
        'Колл-центр: 727-250-99-88',
        'Телефон: 7272509988',
        'Телефон для сверки номера или кода заказа: 7272509988',
        'Телефон для сверки номера или кода заказа: 727-250-99-88',
        'Телефон для уточнения № заказа или кода подтверждения: 7272509988',
        'Phone to verify the order number or confirmation code: 727-250-99-88',
        'Байланыс нөмірі тапсырыс нөмірі немесе коды бойынша: 7272509988',
        'Телефон (для сверки номера или кода заказа): 7272509988',
        'Тел. для сверки № или кода заказа: 727-250-99-88',
        'Телефон:\n7272509988',
        'Звоните 7272509988',
        'Call us on +77272509988',
        'Наш контактный телефон: +7 (727) 250 99 88'
      ]

      described_class.with_session_scope(**r12_scope_args) do
        described_class.register_clinic_phones!('+77272509988')
        expect(public_phone_controls.size).to eq(15)
        changed = public_phone_controls.reject { |phrase| described_class.mask_text(phrase) == phrase }
        expect(changed).to be_empty
      end
    end
  end

  it 'QA R12 P1 #2: evaluates patient role before doctor heuristics and rejects extra adjacent patient words', :aggregate_failures do
    create(:scheduling_resource, account: account, name: 'Сарсенов Ерлан',
                                 custom_attributes: { 'public_display_name' => 'Сарсенов' })
    described_class.clear_whitelist_cache!
    namesake = create(:contact, account: account, name: 'Алмас', last_name: 'Сарсенов', phone_number: '+77015551234')
    namesake_conv = create(:conversation, account: account, inbox: conversation.inbox, contact: namesake)

    described_class.with_session_scope(account_id: account.id, scope_id: "r12-doc-priority:#{namesake_conv.id}",
                                       conversation: namesake_conv, contact: namesake) do
      patient_with_doc_ref = Llm::OutboundIinRedactor.redact_payload(
        { patient: { name: 'Сарсенов', resource_id: 12, doctor: 'Сарсенов' } }
      )
      expect(patient_with_doc_ref[:patient][:name]).to match(/\A\[PII_NAME_[0-9A-F]{8}\]\z/)
      expect(patient_with_doc_ref[:patient][:doctor]).to eq('Сарсенов')

      contact_with_specialty = Llm::OutboundIinRedactor.redact_payload(
        { contact: { name: 'Сарсенов', specialty: 'Кардиология' } }
      )
      expect(contact_with_specialty[:contact][:name]).to match(/\A\[PII_NAME_[0-9A-F]{8}\]\z/)

      flat_contact_card = Llm::OutboundIinRedactor.redact_payload(
        { contact_id: namesake.id, name: 'Сарсенов', specialty: 'Кардиология' }
      )
      expect(flat_contact_card[:name]).to match(/\A\[PII_NAME_[0-9A-F]{8}\]\z/)

      bare_specialty_card = Llm::OutboundIinRedactor.redact_payload(
        { id: 99, name: 'Сарсенов', specialty: 'Кардиология' }
      )
      expect(bare_specialty_card[:name]).to match(/\A\[PII_NAME_[0-9A-F]{8}\]\z/)

      extra_word_field = Llm::OutboundIinRedactor.redact_payload({ specialist: 'Сарсенов Ерлан Алмас' })
      expect(extra_word_field[:specialist]).to match(/\AСарсенов Ерлан \[PII_NAME_[0-9A-F]{8}\]\z/)
      expect(described_class.mask_text('Сарсенов Ерлан Алмас')).to eq(extra_word_field[:specialist])

      verified_catalog = Llm::OutboundIinRedactor.redact_payload(
        {
          resources: [{ id: 1, name: 'Сарсенов', specialty: 'Кардиология' }],
          catalog: [{ ref: 'resource:1', data: { name: 'Сарсенов', specialty: 'Кардиология' } }],
          specialist: 'Сарсенов'
        }
      )
      expect(verified_catalog[:resources][0][:name]).to eq('Сарсенов')
      expect(verified_catalog[:catalog][0][:data][:name]).to eq('Сарсенов')
      expect(verified_catalog[:specialist]).to eq('Сарсенов')
    end
  end

  it 'QA R12 P1 #4: prioritizes full-name match over female/male surname in both orders and exports phrases', :aggregate_failures do
    male = create(:contact, account: account, name: 'Марат', last_name: 'Ахметов', phone_number: '+77015550101')
    female = create(:contact, account: account, name: 'Айгерим', last_name: 'Ахметова', phone_number: '+77015550102')
    pair_conv = create(:conversation, account: account, inbox: conversation.inbox, contact: male)

    described_class.with_session_scope(account_id: account.id, scope_id: "r12-gender-surname:#{pair_conv.id}",
                                       conversation: pair_conv, contact: male) do
      described_class.seed_contact!(female)
      token_map = described_class.session_token_map

      forward = described_class.mask_text('Запишите Марата Ахметова на завтра')
      reversed = described_class.mask_text('Запишите Ахметова Марата на завтра')
      forward_tokens = forward.scan(/\[PII_NAME_[0-9A-F]{8}\]/)
      reversed_tokens = reversed.scan(/\[PII_NAME_[0-9A-F]{8}\]/)

      expect(forward_tokens.size).to eq(2)
      expect(token_map[forward_tokens[0]]).to eq('Марат')
      expect(token_map[forward_tokens[1]]).to eq('Ахметов')
      expect(reversed_tokens).to eq(forward_tokens.reverse)
      expect(token_map["#{forward_tokens[0]} #{forward_tokens[1]}"]).to eq('Марат Ахметов')
      expect(token_map["#{forward_tokens[1]} #{forward_tokens[0]}"]).to eq('Ахметов Марат')

      female_forward = described_class.mask_text('Запишите Айгерим Ахметову на завтра')
      female_tokens = female_forward.scan(/\[PII_NAME_[0-9A-F]{8}\]/)
      expect(token_map[female_tokens[0]]).to eq('Айгерим')
      expect(token_map[female_tokens[1]]).to eq('Ахметова')
    end
  end

  it 'QA R12 P1 #5: seeds the oldest (21st) linked appointment patient without dropping beyond 20 while excluding foreign accounts' do
    resource = create(:scheduling_resource, account: account, name: 'Каримова Дана')
    service = create(:scheduling_service, account: account, name: 'Консультация')
    oldest_patient = create(:contact, account: account, name: 'Данияр', last_name: 'Тулегенов', phone_number: '+77018880001')
    create(
      :scheduling_appointment,
      account: account, contact: contact, patient_contact: oldest_patient, conversation: conversation,
      resource: resource, service: service, client_name: 'Данияр Тулегенов',
      client_first_name: 'Данияр', client_last_name: 'Тулегенов',
      starts_at: 30.days.ago, ends_at: 30.days.ago + 30.minutes
    )
    20.times do |idx|
      p = create(:contact, account: account, name: "Пациент#{idx}", last_name: "Фамилия#{idx}",
                           phone_number: format('+77018881%03d', idx))
      create(
        :scheduling_appointment,
        account: account, contact: contact, patient_contact: p, conversation: conversation,
        resource: resource, service: service, client_name: "Пациент#{idx} Фамилия#{idx}",
        client_first_name: "Пациент#{idx}", client_last_name: "Фамилия#{idx}",
        starts_at: (20 - idx).days.ago, ends_at: (20 - idx).days.ago + 30.minutes
      )
    end
    foreign_conv = create(:conversation, account: other_account)
    create(
      :scheduling_appointment,
      account: other_account, conversation: foreign_conv,
      resource: create(:scheduling_resource, account: other_account, name: 'Врач Чужой'),
      client_name: 'Чужак Скрытый', starts_at: 1.day.from_now, ends_at: 1.day.from_now + 30.minutes
    )

    described_class.with_session_scope(account_id: account.id, scope_id: "r12-21-apts:#{conversation.id}",
                                       conversation: conversation) do
      chat_masked = Llm::OutboundIinRedactor.redact_payload(
        { messages: [{ role: 'user', content: 'Проверьте запись Данияра Тулегенова и Чужак Скрытый.' }] }
      )
      content = chat_masked[:messages][0][:content]
      expect(content).not_to include('Данияра', 'Тулегенова')
      expect(content).to include('Чужак Скрытый')
      expect(described_class.session_token_map.values).to include('Данияр', 'Тулегенов')
      expect(described_class.session_token_map.values).not_to include('Чужак', 'Скрытый')
    end
  end

  it 'QA R13 P1 #1: masks phone captions with parentheticals and number signs while preserving public phones' do
    clinic_phone = '+77273123456'
    described_class.with_session_scope(account_id: account.id, scope_id: "r13-p1-1-phones:#{account.id}") do
      described_class.send(:current_scope)[:clinic_phones] = Set.new([clinic_phone])
      phone_probes = [
        'Телефон для сверки номера заказа (или кода подтверждения): 7270000137',
        'Телефон для сверки заказа (код, номер договора): 7270000137',
        'Телефон №1 (основной, по заказу №45): 7270000137',
        'Телефон № 7270000137',
        'Phone #: 7270000137',
        'Callback number regarding order number (or verification code): 7270000137',
        'Байланыс телефоны тапсырыс нөмірі (немесе растау коды) бойынша: 7270000137'
      ]
      phone_probes.each do |probe|
        masked = described_class.mask_text(probe)
        expect(masked).not_to include('7270000137')
        expect(masked).to match(/\[PII_PHONE_[0-9A-F]{8}\]/)
      end
      public_probe = 'Телефон клиники для сверки номера заказа (или кода подтверждения): 7273123456'
      expect(described_class.mask_text(public_probe)).to include('7273123456')
    end
  end

  it 'QA R13 P1 #1: keeps service numbers unmasked across comma sequencer/directive shifts and trailing number signs' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r13-p1-1-service:#{account.id}") do
      service_controls = [
        'Позвоните для проверки записи, затем назовите номер заказа: 7270000137',
        'Позвоните для проверки записи, а затем скажите оператору код из смс: 7270000137',
        'Позвоните для проверки записи, при этом укажите номер счёта: 7270000137',
        'Телефон по заказу № 7270000137',
        'Телефон для сверки по заказу № 7270000137',
        'Call to check your appointment, then provide order number: 7270000137',
        'Тексеру үшін қоңырау шалыңыз, содан кейін тапсырыс нөмірін айтыңыз: 7270000137'
      ]
      service_controls.each do |control|
        expect(described_class.mask_text(control)).to eq(control)
      end
    end
  end

  it 'QA R13 P1 #2: pseudonymizes unseeded new contact names in contact/patient containers and serialized JSON' do
    create(:scheduling_resource, account: account, name: 'Сарсенов', specialty: 'Кардиолог')
    described_class.clear_whitelist_cache!
    described_class.with_session_scope(account_id: account.id, scope_id: "r13-p1-2:#{account.id}") do
      flat = Llm::OutboundIinRedactor.redact_payload(
        { 'contact_id' => 123, 'name' => 'Нурлан Садыков', 'resource_id' => 7, 'specialty' => 'Кардиолог' }
      )
      expect(flat['name']).to match(/\A\[PII_NAME_[0-9A-F]{8}\] \[PII_NAME_[0-9A-F]{8}\]\z/)
      list = Llm::OutboundIinRedactor.redact_payload({ 'contacts' => [{ 'name' => 'Нурлан Садыков' }] })
      expect(list.dig('contacts', 0, 'name')).to eq(flat['name'])
      nested = Llm::OutboundIinRedactor.redact_payload(
        { 'patient' => JSON.generate({ 'name' => 'Нурлан Садыков', 'specialty' => 'Кардиолог' }) }
      )
      expect(JSON.parse(nested['patient'])['name']).to eq(flat['name'])
    end
  end

  it 'QA R13 P1 #3: preserves confirmed doctor role inside nested resources JSON string and embedded JSON text' do
    create(:scheduling_resource, account: account, name: 'Сарсенов', specialty: 'Кардиолог')
    described_class.clear_whitelist_cache!
    patient = create(:contact, account: account, name: 'Алмас', last_name: 'Сарсенов')
    described_class.with_session_scope(account_id: account.id, scope_id: "r13-p1-3:#{patient.id}", contact: patient) do
      nested = Llm::OutboundIinRedactor.redact_payload(
        { 'resources' => JSON.generate([{ 'name' => 'Сарсенов', 'specialty' => 'Кардиолог' }]) }
      )
      expect(JSON.parse(nested['resources']).first['name']).to eq('Сарсенов')
      delayed = 'Результат: {"ok":true,"resource_name":"Сарсенов","patient_name":"Алмас Сарсенов"}. Готово.'
      redacted_delayed = Llm::OutboundIinRedactor.redact_payload(delayed)
      expect(redacted_delayed).to include('"resource_name":"Сарсенов"')
      expect(redacted_delayed).not_to include('Алмас')
      expect(redacted_delayed).to match(/"patient_name":"\[PII_NAME_[0-9A-F]{8}\] \[PII_NAME_[0-9A-F]{8}\]"/)
    end
  end

  it 'QA R13 P1 #4: matches reversed full name across comma and narrow NBSP in original and imported sessions' do
    male = create(:contact, account: account, name: 'Марат', last_name: 'Ахметов')
    female = create(:contact, account: account, name: 'Айгерим', last_name: 'Ахметова')
    token_map = nil
    described_class.with_session_scope(account_id: account.id, scope_id: "r13-p1-4-orig:#{male.id}", contact: male) do
      described_class.seed_contact!(female)
      token_map = described_class.session_token_map
      expect(described_class.unmask_text(described_class.mask_text('Ахметова, Марата'))).to eq('Ахметов, Марат')
      expect(described_class.unmask_text(described_class.mask_text("Ахметова\u202fМарата"))).to eq("Ахметов\u202fМарат")
    end
    described_class.with_session_scope(account_id: account.id, scope_id: "r13-p1-4-imp:#{male.id}") do
      described_class.import_external_token_map!(token_map)
      expect(described_class.unmask_text(described_class.mask_text('Ахметова, Марата'))).to eq('Ахметов, Марат')
      expect(described_class.unmask_text(described_class.mask_text("Ахметова\u202fМарата"))).to eq("Ахметов\u202fМарат")
    end
  end

  it 'QA R13 P1 #5: seeds appointment names when current contact is patient_contact booked by another contact' do
    other_account = create(:account)
    booker = create(:contact, account: account, name: 'Бахыт', last_name: 'Калиев')
    patient = create(:contact, account: account, name: 'Раиса', last_name: 'Лайтова')
    other_conversation = create(:conversation, account: account, contact: booker)
    current_conversation = create(:conversation, account: account, contact: patient)
    resource = create(:scheduling_resource, account: account, name: 'Каримова Дана')
    create(
      :scheduling_appointment,
      account: account, contact: booker, patient_contact: patient, conversation: other_conversation,
      resource: resource, client_name: 'Раиса Озернова', client_first_name: 'Раиса', client_last_name: 'Озернова',
      starts_at: 2.days.from_now, ends_at: 2.days.from_now + 30.minutes
    )
    foreign_conv = create(:conversation, account: other_account)
    create(
      :scheduling_appointment,
      account: other_account, conversation: foreign_conv,
      resource: create(:scheduling_resource, account: other_account, name: 'Врач Чужой'),
      client_name: 'Чужак Зарубежный', starts_at: 2.days.from_now, ends_at: 2.days.from_now + 30.minutes
    )

    described_class.with_session_scope(account_id: account.id, scope_id: "r13-p1-5:#{current_conversation.id}",
                                       conversation: current_conversation) do
      masked = described_class.mask_text('Проверьте визит Раисы Озерновой и Чужак Зарубежный.')
      expect(masked).to match(/Проверьте визит \[PII_NAME_[0-9A-F]{8}\] \[PII_NAME_[0-9A-F]{8}\] и Чужак Зарубежный\./)
    end
  end

  it 'QA R13 P1 #6: masks PII inside protocol-named keys of JSON utterances while keeping top-level protocol metadata' do
    patient = create(:contact, account: account, name: 'Алмас', last_name: 'Сарсенов', phone_number: '+77270000137')
    described_class.with_session_scope(account_id: account.id, scope_id: "r13-p1-6:#{patient.id}", contact: patient) do
      utterance = JSON.generate(
        {
          'status' => 'Перезвоните +77270000137, Алмас Сарсенов',
          'error' => 'Перезвоните +77270000137, Алмас Сарсенов',
          'id' => 'Перезвоните +77270000137, Алмас Сарсенов'
        }
      )
      redacted_str = Llm::OutboundIinRedactor.redact_payload(utterance)
      expect(redacted_str).not_to include('77270000137', 'Алмас', 'Сарсенов')
      top = Llm::OutboundIinRedactor.redact_payload(
        { 'status' => 'ok', 'tool_call_id' => 'call_123', 'operator_agent_aor' => 'sip:101@clinic.kz' }
      )
      expect(top).to eq({ 'status' => 'ok', 'tool_call_id' => 'call_123', 'operator_agent_aor' => 'sip:101@clinic.kz' })
    end
  end

  it 'QA R13 P1 #7: masks standalone imported patient surname colliding with clinic doctor in fresh Ruby session' do
    create(:scheduling_resource, account: account, name: 'Сарсенов Ерлан', custom_attributes: { 'public_display_name' => 'Сарсенов' })
    described_class.clear_whitelist_cache!
    patient = create(:contact, account: account, name: 'Алмас', last_name: 'Сарсенов')
    exported_map = nil
    described_class.with_session_scope(account_id: account.id, scope_id: "r13-p1-7-src:#{patient.id}", contact: patient) do
      exported_map = described_class.session_token_map
    end

    described_class.with_session_scope(account_id: account.id, scope_id: "r13-p1-7-imp:#{patient.id}") do
      described_class.import_external_token_map!(exported_map)
      masked = described_class.mask_text('У Сарсенова температура; Алмас Сарсенов дома. Запишите к врачу Сарсенову.')
      expect(masked).to match(/У \[PII_NAME_[0-9A-F]{8}\] температура; \[PII_NAME_[0-9A-F]{8}\] \[PII_NAME_[0-9A-F]{8}\] дома\./)
      expect(masked).to include('к врачу Сарсенову.')
    end
  end

  it 'QA R14 P1 #1: masks tight number-sign labels and EN Call-for parentheticals while keeping directive-shifted service numbers open' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r14-p1-1:#{conversation.id}") do
      described_class.register_clinic_phones!('+77272509988')

      [
        'Телефон №7270000137',
        'Phone #7270000137',
        'Phone No.7270000137',
        'Phone No. 7270000137',
        'Тел. №7270000137',
        'Call for appointment confirmation (order number, verification code): 7270000137',
        'Call for appointment confirmation (order number, verification code): 727-000-01-37',
        'Call for appointment confirmation (order number, verification code) 7270000137'
      ].each do |phrase|
        masked = described_class.mask_text(phrase)
        expect(masked).to include('[PII_PHONE_'), "Expected masked phone in #{phrase.inspect}, got #{masked.inspect}"
        expect(masked).not_to include('7270000137', '727-000-01-37')
      end

      [
        'Телефон для проверки записи, теперь продиктуйте номер заказа: 7270000137',
        'Телефон для проверки записи, сейчас назовите номер заказа: 7270000137',
        'Телефон для проверки записи, далее сообщите код подтверждения: 7270000137',
        'Phone for appointment confirmation, now read out your tracking number: 7270000137',
        'Call for appointment confirmation, now read out your tracking number: 7270000137',
        'Phone for appointment confirmation, then provide your order number: 7270000137',
        'Phone for appointment confirmation, next state your confirmation code: 7270000137',
        'Phone for appointment confirmation, now give your tracking number: 7270000137',
        'Байланыс нөмірі тапсырысты тексеру үшін, енді тапсырыс нөмірін айтыңыз: 7270000137',
        'Заказ №7270000137',
        'Order #7270000137',
        'Order No.7270000137',
        'Телефон №7272509988'
      ].each do |safe_phrase|
        expect(described_class.mask_text(safe_phrase)).to eq(safe_phrase)
      end
    end
  end

  it 'QA R14 P1 #2: masks nested profile.name of new contacts and keeps serialized service names open' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r14-p1-2:#{conversation.id}") do
      by_id = Llm::OutboundIinRedactor.redact_payload({ 'contact_id' => 51, 'profile' => { 'name' => 'Мадина Рахимова' } })
      expect(by_id.dig('profile', 'name')).to match(/\A\[PII_NAME_[0-9A-F]{8}\] \[PII_NAME_[0-9A-F]{8}\]\z/)

      by_kind = Llm::OutboundIinRedactor.redact_payload({ 'kind' => 'contact', 'profile' => { 'name' => 'Дана Омарова' } })
      expect(by_kind.dig('profile', 'name')).to match(/\A\[PII_NAME_[0-9A-F]{8}\] \[PII_NAME_[0-9A-F]{8}\]\z/)

      with_service = Llm::OutboundIinRedactor.redact_payload(
        {
          'contact' => {
            'name' => 'Мадина Рахимова',
            'service' => JSON.generate({ 'name' => 'УЗИ сердца' })
          }
        }
      )
      expect(with_service.dig('contact', 'name')).to eq(by_id.dig('profile', 'name'))
      expect(JSON.parse(with_service.dig('contact', 'service'))['name']).to eq('УЗИ сердца')
    end
  end

  it 'QA R14 P1 #3: preserves confirmed doctor in resources.items, truncated resources JSON, and kind=resource with first/last name' do
    create(:scheduling_resource, account: account, name: 'Сарсенов Ерлан', custom_attributes: { 'public_display_name' => 'Сарсенов' })
    described_class.clear_whitelist_cache!
    patient = create(:contact, account: account, name: 'Алмас', last_name: 'Сарсенов')
    described_class.with_session_scope(account_id: account.id, scope_id: "r14-p1-3:#{patient.id}", contact: patient) do
      wrapped = Llm::OutboundIinRedactor.redact_payload(
        { 'resources' => JSON.generate({ 'items' => [{ 'name' => 'Сарсенов', 'specialty' => 'Кардиолог' }] }) }
      )
      expect(JSON.parse(wrapped['resources']).dig('items', 0, 'name')).to eq('Сарсенов')

      resource_split = Llm::OutboundIinRedactor.redact_payload(
        { 'kind' => 'resource', 'name' => 'Сарсенов', 'first_name' => 'Ерлан', 'last_name' => 'Сарсенов' }
      )
      expect(resource_split).to eq({ 'kind' => 'resource', 'name' => 'Сарсенов', 'first_name' => 'Ерлан', 'last_name' => 'Сарсенов' })

      mixed_contact = Llm::OutboundIinRedactor.redact_payload(
        { 'kind' => 'resource', 'contact_id' => 51, 'first_name' => 'Алмас', 'last_name' => 'Сарсенов' }
      )
      expect(mixed_contact['first_name']).to match(/\A\[PII_NAME_[0-9A-F]{8}\]\z/)
      expect(mixed_contact['last_name']).to match(/\A\[PII_NAME_[0-9A-F]{8}\]\z/)

      truncated = '{"status":"ok","resources":[{"id":1,"name":"Сарсенов","specialty":"Кардиолог"},{"id":2,"name":"Сарсенов","slots":["10:00…'
      redacted_trunc = Llm::OutboundIinRedactor.redact_payload(truncated)
      expect(redacted_trunc.scan('"name":"Сарсенов"').size).to eq(2)
    end
  end

  it 'QA R14 P1 #4: masks plain email in operator_agent_aor across user JSON, embedded JSON, and top-level while keeping top-level sip URI' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r14-p1-4:#{conversation.id}") do
      utterance = JSON.generate({ 'operator_agent_aor' => 'patient.r14@example.test' })
      expect(Llm::OutboundIinRedactor.redact_payload(utterance)).to match(/"operator_agent_aor":"\[PII_EMAIL_[0-9A-F]{8}\]"/)

      embedded = 'Данные: {"operator_agent_aor":"patient.r14@example.test"} готово.'
      expect(Llm::OutboundIinRedactor.redact_payload(embedded)).to match(/"operator_agent_aor":"\[PII_EMAIL_[0-9A-F]{8}\]"/)

      top_email = Llm::OutboundIinRedactor.redact_payload({ 'operator_agent_aor' => 'patient.r14@example.test' })
      expect(top_email['operator_agent_aor']).to match(/\A\[PII_EMAIL_[0-9A-F]{8}\]\z/)

      user_sip = JSON.generate({ 'operator_agent_aor' => 'sip:patient.r14@example.test' })
      expect(Llm::OutboundIinRedactor.redact_payload(user_sip)).not_to include('patient.r14@example.test')

      top_sip = Llm::OutboundIinRedactor.redact_payload({ 'operator_agent_aor' => 'sip:101@clinic.kz' })
      expect(top_sip['operator_agent_aor']).to eq('sip:101@clinic.kz')
    end
  end

  it 'QA R15 P1 #1: masks quoted/wrapped local phones and longer purpose labels while preserving directive shifts and public phones' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r15-p1-1:#{conversation.id}") do
      described_class.register_clinic_phones!('+77272223344')

      wrapped_cases = [
        'Телефон: «7270000137»',
        'Телефон: "7270000137"',
        "Телефон: '7270000137'",
        'Телефон: (7270000137)',
        "Телефон:\n«7270000137»",
        'My landline for checking order no. 77 and confirmation code: 7270000137',
        'Мой городской для проверки заказа № 77 и кода подтверждения: «7270000137»',
        'Ұялы телефоным тапсырыс № 77 және растау кодын тексеруге: «7270000137»'
      ]
      wrapped_cases.each do |sample|
        masked = described_class.mask_text(sample)
        expect(masked).not_to include('7270000137'), "expected masked: #{sample} -> #{masked}"
        expect(masked).to include('[PII_PHONE_')
      end

      expect(described_class.mask_text('Телефон: «7270000137»')).to match(/\AТелефон: «\[PII_PHONE_[0-9A-F]{8}\]»\z/)

      controls = [
        'Телефон для проверки записи, теперь продиктуйте номер заказа: 7270000137',
        'Call for appointment confirmation, now read out your tracking number: 7270000137',
        'Call me to confirm, by the way my order number is 7270000137',
        'Номер заказа: «7270000137»',
        'Телефон клиники: «7272223344»'
      ]
      controls.each do |sample|
        masked = described_class.mask_text(sample)
        expect(masked).to eq(sample), "expected unchanged control: #{sample} -> #{masked}"
      end
    end
  end

  it 'QA R15 P1 #2: masks explicit patient/contact role even when resource_id is present while preserving doctors' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r15-p1-2:#{conversation.id}") do
      %w[contact patient client customer caller user subscriber].each do |role|
        res = Llm::OutboundIinRedactor.redact_payload({ 'role' => role, 'resource_id' => 7, 'name' => 'Нурлан Садыков' })
        expect(res['name']).to match(/\A\[PII_NAME_[0-9A-F]{8}\] \[PII_NAME_[0-9A-F]{8}\]\z/)
      end

      doctor = Llm::OutboundIinRedactor.redact_payload({ 'role' => 'doctor', 'resource_id' => 7, 'name' => 'Алия Нуртаева' })
      expect(doctor['name']).to eq('Алия Нуртаева')
    end
  end

  it 'QA R15 P1 #3: masks plaintext parts in mixed token + name fields while preserving token-only values' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r15-p1-3:#{conversation.id}") do
      mixed = Llm::OutboundIinRedactor.redact_payload(
        { 'client_name' => '[NAME_1] Садыков', 'patient_name' => 'Иван [PII_NAME_1234ABCD]' }
      )
      expect(mixed['client_name']).to match(/\A\[NAME_1\] \[PII_NAME_[0-9A-F]{8}\]\z/)
      expect(mixed['patient_name']).to match(/\A\[PII_NAME_[0-9A-F]{8}\] \[PII_NAME_1234ABCD\]\z/)

      pure = Llm::OutboundIinRedactor.redact_payload({ 'client_name' => '[PII_NAME_1234ABCD] [PII_NAME_5678EF01]' })
      expect(pure['client_name']).to eq('[PII_NAME_1234ABCD] [PII_NAME_5678EF01]')
    end
  end

  it 'QA R15 P1 #4: masks unseeded patient names in truncated JSON including lookahead kind and escaped keys' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r15-p1-4:#{conversation.id}") do
      trunc_cases = [
        '{"resources":[{"resource_id":1,"name":"Алия Нуртаева"}],"patient":{"contact_id":42,"name":"Нурлан Садыков"',
        '{"resources":[{"resource_id":1,"name":"Нурлан Садыков","kind":"patient"',
        '{"resources":[{"resource_id":1,"\u0063ontact_id":99,"name":"Нурлан Садыков"'
      ]
      trunc_cases.each do |raw|
        redacted = Llm::OutboundIinRedactor.redact_payload({ 'content' => raw })['content']
        expect(redacted).not_to include('Нурлан')
        expect(redacted).not_to include('Садыков')
        expect(redacted).to include('[PII_NAME_')
      end

      first_out = Llm::OutboundIinRedactor.redact_payload({ 'content' => trunc_cases.first })['content']
      expect(first_out).to include('Алия Нуртаева')
    end
  end

  it 'QA R15 P1 #6: restricts SIP exemption to strict top-level protocol AORs and masks IPv4 SIP and clinic emails in operator_agent_aor' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r15-p1-6:#{conversation.id}") do
      described_class.register_clinic_emails!('info@dostarmed.kz')

      nested_sip = Llm::OutboundIinRedactor.redact_payload(
        {
          'meta' => { 'operator_agent_aor' => 'sip:agent@pbx.example.com' },
          'contacts' => [{ 'operator_agent_aor' => 'sip:agent@pbx.example.com' }],
          'text' => '{"operator_agent_aor":"sip:1001@10.0.0.5"}'
        }
      )
      expect(nested_sip.dig('meta', 'operator_agent_aor')).to include('[PII_EMAIL_')
      expect(nested_sip.dig('contacts', 0, 'operator_agent_aor')).to include('[PII_EMAIL_')
      expect(nested_sip['text']).not_to include('10.0.0.5')

      bad_sip = Llm::OutboundIinRedactor.redact_payload({ 'operator_agent_aor' => 'sip:agent@pbx.example.com>' })
      expect(bad_sip['operator_agent_aor']).to include('[PII_EMAIL_')

      clinic_in_aor = Llm::OutboundIinRedactor.redact_payload({ 'operator_agent_aor' => 'info@dostarmed.kz' })
      expect(clinic_in_aor['operator_agent_aor']).to match(/\A\[PII_EMAIL_[0-9A-F]{8}\]\z/)
      expect(described_class.mask_text('Почта клиники info@dostarmed.kz')).to include('info@dostarmed.kz')
    end
  end

  it 'QA R16 P1 #3: masks bare 10-digit geo phones after reference code and inside Unicode single curly quotes without masking negative controls' do
    described_class.with_session_scope(account_id: account.id, scope_id: "r16-p1-3:#{conversation.id}") do
      positive_cases = [
        'My direct line for confirming booking no. 42 and reference code: 7270000137',
        'My landline for confirming booking no. 42 and reference code: 7270000137',
        'My phone for checking booking no. 42 and reference number: 7270000137',
        'My landline for confirming booking no. 42 and reference no. 99: 7270000137',
        'Phone: ‘7270000137’',
        'Телефон: ‚7270000137’',
        'Телефон: ‹7270000137›',
        "Phone:\n‘7270000137’"
      ]
      positive_cases.each do |raw|
        masked = described_class.mask_text(raw)
        expect(masked).not_to include('7270000137'), "expected masked: #{raw}"
        expect(masked).to include('[PII_PHONE_')
      end

      negative_cases = [
        'My direct line for confirming booking no. 42 and reference order 7270000137',
        'My direct line for confirming booking no. 42 and quote order 7270000137',
        'My direct line for confirming booking no. 42, by the way order 7270000137',
        'Мой телефон для проверки заказа, кстати код 7270000137'
      ]
      negative_cases.each do |raw|
        masked = described_class.mask_text(raw)
        expect(masked).to include('7270000137'), "expected unmasked: #{raw}"
      end
    end
  end
end
