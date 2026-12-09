# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::ShadowTraining::Generator do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 100 }) }
  let(:user) { create(:user, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }

  def build_agent_context(now_text:, legacy_prompt:)
    base = { 'system_prompt' => "Static clinic rules\n\n# Now\n#{now_text}", 'faq' => [] }
    return base if legacy_prompt

    base.merge('stable_system_prompt' => 'Static clinic rules', 'volatile_system_prompt' => "# Now\n#{now_text}")
  end

  def build_run(message_text:, now_text:, facts:, legacy_prompt: false)
    conv = create(:conversation, account: account)
    inbound = create(:message, conversation: conv, sender: conv.contact, content: message_text)
    human = create(:message, conversation: conv, sender: user, message_type: :outgoing, content: 'Human reply')
    Captain::ShadowTraining::Run.create!(
      account: account, conversation: conv, user: user, assistant: assistant,
      inbound_message: inbound, human_message: human, human_reply: human.content,
      snapshot: {
        'mode' => 'canonical_prompt_without_tools', 'limitations' => [],
        'history' => [{ 'role' => 'user', 'content' => message_text, 'message_id' => inbound.id }],
        'agent_contexts' => { assistant.id.to_s => build_agent_context(now_text: now_text, legacy_prompt: legacy_prompt) },
        'facts' => facts
      }
    )
  end

  it 'enables session prompt caching, scoped cache key, and low reasoning effort on GPT-6 Luna' do
    facts = [{ 'ref' => 'service:10', 'updated_at' => '2026-11-25T08:00:00Z', 'data' => { 'name' => 'УЗИ', 'base_price' => 15_000 } }]
    run = build_run(message_text: 'Сколько стоит УЗИ?', now_text: 'Current time: 2026-11-25 10:00 +05:00', facts: facts)
    allow(Llm::Config).to receive(:model_for).and_return('openai/gpt-6-luna')
    captured = nil
    allow(Llm::Runtime).to receive(:chat) do |**kwargs|
      captured = kwargs
      Struct.new(:content).new({ 'response' => 'УЗИ стоит 15000 тг.' })
    end

    described_class.new(run).call

    expect(captured).to include(cache_policy: 'session', reasoning: { effort: 'low' })
    expect(captured[:options]).to include(prompt_cache_key_scope: 'shadow')
    request = Llm::FeatureRequest.new(**captured)
    expect(request.session_cache_key).to eq("llm:captain_agent:#{account.id}:assistant_#{assistant.id}")
  end

  it 'keeps the system prefix byte-identical across timestamps, fact updated_at drift, and messages' do
    facts_a = [
      { 'ref' => 'faq:2', 'updated_at' => '2026-11-25T08:00:00Z', 'data' => { 'question' => 'Q2', 'answer' => 'A2', 'empty' => '' } },
      { 'ref' => 'service:10', 'updated_at' => '2026-11-25T08:00:00Z',
        'data' => { 'name' => 'УЗИ', 'base_price' => 15_000, 'category' => nil, 'duration_min' => 0 } }
    ]
    facts_b = [
      { 'ref' => 'service:10', 'updated_at' => '2026-11-26T12:30:00Z',
        'data' => { 'name' => 'УЗИ', 'base_price' => 15_000, 'category' => '', 'duration_min' => 0 } },
      { 'ref' => 'faq:2', 'updated_at' => '2026-11-26T12:30:00Z', 'data' => { 'question' => 'Q2', 'answer' => 'A2', 'empty' => nil } }
    ]
    run_a = build_run(message_text: 'Сколько стоит УЗИ?', now_text: 'Current time: 2026-11-25 10:00 +05:00', facts: facts_a)
    run_b = build_run(message_text: 'Когда можно записаться?', now_text: 'Current time: 2026-11-26 15:45 +05:00', facts: facts_b)
    captured = []
    allow(Llm::Runtime).to receive(:chat) do |**kwargs|
      captured << kwargs[:messages]
      Struct.new(:content).new({ 'response' => 'УЗИ стоит 15000 тг.' })
    end

    described_class.new(run_a).call
    described_class.new(run_b).call

    sys_a = captured.first.first[:content]
    expect(sys_a).to eq(captured.last.first[:content])
    expect(sys_a).to include('Static clinic rules', 'service:10', '15000', '"duration_min":0')
    expect(sys_a).not_to include('updated_at', '2026-11-25', '2026-11-26', '"category"', '"empty"')
    expect(captured.first.last[:content]).to include('Current time: 2026-11-25 10:00 +05:00', 'Сколько стоит УЗИ?')
    expect(captured.first.last[:content]).not_to include('service:10')
  end

  it 'splits legacy snapshots before # Now so already-queued runs also keep a stable cacheable prefix' do
    facts = [{ 'ref' => 'service:1', 'updated_at' => '2026-11-25T00:00:00Z', 'data' => { 'name' => 'Приём', 'base_price' => 10_000 } }]
    run_a = build_run(message_text: 'Цена?', now_text: 'Current time: 2026-11-25 09:00', facts: facts, legacy_prompt: true)
    run_b = build_run(message_text: 'Адрес?', now_text: 'Current time: 2026-11-25 18:00', facts: facts, legacy_prompt: true)
    captured = []
    allow(Llm::Runtime).to receive(:chat) do |**kwargs|
      captured << kwargs[:messages]
      Struct.new(:content).new({ 'response' => 'Ответ' })
    end

    described_class.new(run_a).call
    described_class.new(run_b).call

    expect(captured.first.first[:content]).to eq(captured.last.first[:content])
    expect(captured.first.first[:content]).not_to include('# Now')
    expect(captured.first.last[:content]).to include('# Now', '09:00', 'Цена?')
  end

  it 'compacts and budgets oversized catalogs deterministically while preserving services ahead of overflowing FAQs' do
    oversized_faqs = (1..40).map do |idx|
      { 'ref' => "faq:#{idx}", 'updated_at' => '2026-11-25T00:00:00Z',
        'data' => { 'question' => "Question #{idx}", 'answer' => ('A' * 3000) } }
    end
    service = { 'ref' => 'service:1', 'updated_at' => '2026-11-25T00:00:00Z',
                'data' => { 'name' => 'Консультация', 'base_price' => 12_000, 'direction' => nil } }
    raw_facts = oversized_faqs + [service]
    run = build_run(message_text: 'Сколько стоит?', now_text: 'Current time: 2026-11-25 10:00', facts: raw_facts)
    captured_messages = nil
    allow(Llm::Runtime).to receive(:chat) do |**kwargs|
      captured_messages = kwargs[:messages]
      Struct.new(:content).new({ 'response' => '12000 тг.' })
    end

    described_class.new(run).call

    system_content = captured_messages.first[:content]
    expect(system_content).to include('service:1', 'Консультация')
    expect(system_content.length).to be < JSON.generate(raw_facts).length
    expect(system_content.length).to be <= described_class::MAX_CATALOG_CHARS + 1000
  end

  it 'omits legacy unpriced catalog values without removing the service, specialist links or positive prices' do
    facts = [
      { 'ref' => 'service:1', 'data' => { 'name' => 'Анализ', 'base_price' => 0.0 } },
      { 'ref' => 'price:1', 'data' => { 'service_id' => 1, 'resource_id' => 3, 'price' => '0' } },
      { 'ref' => 'price:2', 'data' => { 'service_id' => 1, 'resource_id' => 4, 'price' => 2500 } }
    ]
    run = build_run(message_text: 'Сколько стоит анализ?', now_text: 'Current time: 10:00', facts: facts)
    allow(Llm::Runtime).to receive(:chat) do |messages:, **|
      entries = JSON.parse(messages.first[:content].lines.last)
      expect(entries).to eq([
                              { 'ref' => 'service:1', 'name' => 'Анализ' },
                              { 'ref' => 'price:1', 'service_id' => 1, 'resource_id' => 3 },
                              { 'ref' => 'price:2', 'service_id' => 1, 'resource_id' => 4, 'price' => 2500 }
                            ])
      Struct.new(:content).new({ 'response' => 'Стоимость 2500 тг.' })
    end

    described_class.new(run).call
  end

  it 'restores only public clinic details and removes technical tokens before returning the reply' do
    context = 'МЦ "Лазурь", проспект Левина Гранатова, 12. Тел: +7 700 123 45 67.'
    organization = create(:organization, name: 'Лазурь', address: 'проспект Левина Гранатова, 12', phone: '+7 700 123 45 67')
    account.update!(organization: organization, captain_clinic_context: context)
    create(:scheduling_resource, account: account, name: 'Тестова Милана Викторовна')
    create(:scheduling_service, account: account, name: 'Массаж кисти', base_price: 15_000)
    run = build_run(message_text: 'Где принимает врач?', now_text: 'Current time: 10:00', facts: [])
    ctx = run.snapshot.dig('agent_contexts', assistant.id.to_s).merge('stable_system_prompt' => context)
    run.update!(snapshot: run.snapshot.merge('agent_contexts' => { assistant.id.to_s => ctx }))
    allow(Llm::Runtime).to receive(:chat) do
      pii = Llm::PiiSessionPseudonymizer
      doctor = pii.tokenize_name('Тестова Милана Викторовна')
      clinic = pii.tokenize_name('Лазурь')
      address = pii.tokenize_name('Левина Гранатова')
      phone = pii.send(:register_token, 'PHONE', '77001234567', '+7 700 123 45 67')
      service = pii.tokenize_name('Массаж кисти')
      private_name = pii.tokenize_name('Клиентов Андрей Петрович')
      private_iin = Llm::IinTokenVault.tokenize('900101300123')
      reply = %(МЦ "#{clinic}", проспект #{address}, 12. Врач #{doctor}. Тел: #{phone}. Пациент: #{private_name} #{private_iin} [ORG_1].)
      reply << " Услуга: #{service}, 15 000 тенге."
      Struct.new(:content).new({ 'response' => reply })
    end

    result = described_class.new(run).call

    expect(result).to include('МЦ "Лазурь"', 'проспект Левина Гранатова, 12', 'Тестова Милана Викторовна', '+7 700 123 45 67',
                              'Массаж кисти, 15 000 тенге')
    expect(result).not_to match(/PII_|IIN_TOKEN_|ORG_1|Клиентов|900101300123/)
  end

  it 'compresses long snapshot histories into 3-layer memory in dynamic user content while preserving static system prefix' do
    account.update!(captain_clinic_context: 'Филиалы: Достык.')
    facts = [{ 'ref' => 'service:10', 'updated_at' => '2026-11-25T08:00:00Z', 'data' => { 'name' => 'УЗИ', 'base_price' => 15_000 } }]
    long_history = [
      { 'role' => 'user', 'content' => 'Нужен детский стоматолог для ребёнка 7 лет, филиал Достык, аллергия на лидокаин.' },
      { 'role' => 'assistant', 'content' => 'Хорошо, отметили филиал Достык и аллергию на лидокаин.' }
    ]
    12.times do |idx|
      long_history << { 'role' => 'user', 'content' => "Уточнение #{idx + 1}: можно ли уточнить расписание и цены?" }
      long_history << { 'role' => 'assistant', 'content' => "Ответ #{idx + 1}: работаем ежедневно с 09:00 до 19:00." }
    end
    long_history << { 'role' => 'user', 'content' => 'Запишите на субботу пожалуйста.' }

    run = build_run(message_text: 'Запишите на субботу пожалуйста.', now_text: 'Current time: 2026-11-26 10:00', facts: facts)
    run.update!(snapshot: run.snapshot.merge('history' => long_history))
    captured = nil
    allow(Llm::Runtime).to receive(:chat) do |**kwargs|
      captured = kwargs[:messages]
      Struct.new(:content).new({ 'response' => 'Запишем вас на субботу.' })
    end

    described_class.new(run).call

    expect(captured.first[:content]).not_to include('Patient Fact Card', 'Достык')
    expect(captured.last[:content]).to include('Patient Fact Card', 'Достык', 'аллергия на лидокаин', 'Запишите на субботу пожалуйста.')
    expect(captured.last[:content]).not_to include('Уточнение 1:')
  end

  context 'when executing redacted shadow runs across conversations' do
    let(:clinic_rules) { 'МО «Әлия», проспект Алии Молдагуловой, 12; ул. Рыскулова, 45. Тел: +7 701 758 55 21. Тест ИИН 940720300129.' }
    let(:facts) { [{ 'ref' => 'service:10', 'updated_at' => '2026-11-26T08:00:00Z', 'data' => { 'name' => 'УЗИ', 'base_price' => 15_000 } }] }
    let(:run_a) do
      build_run(message_text: 'Меня зовут Айгуль Серикова, +7 705 111 22 33, ИИН 900101300123',
                now_text: 'Current time: 2026-11-26 10:00 +05:00', facts: facts)
    end
    let(:run_b) do
      build_run(message_text: 'Меня зовут Марат Омаров, +7 707 444 55 66, ИИН 940720300129',
                now_text: 'Current time: 2026-11-26 10:07 +05:00', facts: facts)
    end
    let(:captured_redacted) { [] }
    let(:captured_cache_keys) { [] }
    let(:captured_flags) { [] }

    before do
      organization = create(:organization, name: 'Әлия', address: 'проспект Алии Молдагуловой, 12', phone: '+7 701 758 55 21')
      account.update!(organization: organization, custom_attributes: { 'clinic_branches' => [{ 'address' => 'ул. Рыскулова, 45' }] })
      [run_a, run_b].each do |run|
        ctx = run.snapshot.dig('agent_contexts', assistant.id.to_s).merge('stable_system_prompt' => clinic_rules)
        run.update!(snapshot: run.snapshot.merge('agent_contexts' => { assistant.id.to_s => ctx }))
      end
      allow(Llm::Config).to receive(:model_for).and_return('openai/gpt-6-luna')
      allow(Llm::Models).to receive(:model_config).and_return('supported_parameters' => %w[temperature max_tokens])
      allow(Llm::Runtime).to receive(:chat) do |**kwargs|
        captured_flags << Llm::OutboundIinRedactor.static_system_prefix?
        captured_redacted << Llm::OutboundIinRedactor.redact_payload({ model: 'openai/gpt-6-luna', messages: kwargs[:messages] })
        compiled = Llm::OpenRouterRequestCompiler.call(request: Llm::FeatureRequest.new(**kwargs), model: 'openai/gpt-6-luna')
        captured_cache_keys << compiled.params[:prompt_cache_key]
        Struct.new(:content).new({ 'response' => 'Запишем вас, +7 705 111 22 33.' })
      end
    end

    it 'emits byte-identical redacted messages[0] and identical prompt_cache_key across different shadow conversations' do
      described_class.new(run_a).call
      described_class.new(run_b).call

      expect(captured_flags).to eq([true, true])
      expect(captured_redacted[0][:messages][0][:content]).to eq(captured_redacted[1][:messages][0][:content])
      expect(captured_redacted[0][:messages][0][:content]).to include(
        'проспект Алии Молдагуловой', 'ул. Рыскулова', '+7 701 758 55 21', '[IIN_REDACTED]'
      )
      expect(captured_redacted[0][:messages][0][:content]).not_to include('940720300129', '[PII_', '[IIN_TOKEN_')
      expect(captured_cache_keys).to eq(["llm:captain_agent:#{account.id}:assistant_#{assistant.id}:shadow"] * 2)
    end

    it 'still applies conversation-scoped pseudonymization to shadow messages[1..] and reply output' do
      replies = [described_class.new(run_a).call, described_class.new(run_b).call]

      expect(captured_redacted[0][:messages].last[:content]).to include('[PII_PHONE_', '[IIN_TOKEN_')
      expect(captured_redacted[0][:messages].last[:content]).not_to include('+7 705 111 22 33', '900101300123')
      expect(captured_redacted[1][:messages].last[:content]).to include('[PII_PHONE_', '[IIN_TOKEN_')
      expect(captured_redacted[1][:messages].last[:content]).not_to include('+7 707 444 55 66', '940720300129')
      expect(replies).to all(include('[СКРЫТО]'))
      expect(replies.join).not_to include('[PII_', '+7 705 111 22 33')
    end
  end
end
