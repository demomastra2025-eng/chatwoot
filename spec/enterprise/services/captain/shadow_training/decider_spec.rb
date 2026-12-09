require 'rails_helper'

RSpec.describe Captain::ShadowTraining::Decider do
  ['До свидания', 'Всего доброго', 'Спокойной ночи', 'Сау болыңыз', 'Goodbye', 'Bye', '👍', '😊',
   'Отреагировал(а) ❤️ на ваше сообщение «Уточнили?»', 'Отреагировал на сообщение «Когда можно?»',
   'Reacted 👍 to your message', 'Ахаха?'].each do |text|
    it "filters #{text} unconditionally without model tokens" do
      expect(Llm::DecisionChain).not_to receive(:decide)
      expect(described_class.substantive?(instance_double(Message, content: text))).to be(false)
    end
  end

  it 'filters structured reaction messages without model tokens even when text contains a question mark' do
    expect(Llm::DecisionChain).not_to receive(:decide)
    reacted = instance_double(Message, content: 'Уточнили?', content_attributes: { 'reaction' => { 'emoji' => '👍', 'message_id' => '1' } })
    flagged = instance_double(Message, content: 'Уточнили?', content_attributes: { 'is_reaction' => true })

    expect(described_class.substantive?(reacted)).to be(false)
    expect(described_class.substantive?(flagged)).to be(false)
  end

  it 'sends a substantive question to the bounded native decision stack' do
    account = create(:account)
    conversation = create(:conversation, account: account)
    message = create(:message, conversation: conversation, content: 'Спасибо, сколько стоит консультация?')
    expect(Llm::DecisionChain).to receive(:decide).with(hash_including(feature: :agent_routing, total_timeout: 6.5))
                                                  .and_return(Llm::DecisionChain::Result.new(choice: 'prepare'))
    expect(described_class.substantive?(message)).to be(true)
  end

  ['Уточнили?', 'Вы уточнили?', 'Готово?', 'Когда результаты?', 'А цена?', 'Цена?', 'Какая цена?', 'А стоимость?',
   'Сколько стоит?', 'А сколько стоит?', 'Почем?', 'Қанша тұрады?', 'Бағасы қанша?', 'Когда можно?', 'Қашан болады?',
   'Во сколько можно прийти?', 'До скольки работаете?', 'Можно записаться?', 'Как записаться?', 'Запись есть?',
   'Есть запись?', 'Есть свободные окошки?', 'Жазылуға бола ма?', 'К какому врачу?', 'Какой врач?',
   'Анализы готовы?', 'Когда анализы?', 'Когда будут анализы?', 'А завтра можно?', 'А завтра в 10:30?'].each do |followup|
    it "rescues short clinical or booking follow-up #{followup.inspect} when the decider falsely returns skip" do
      account = create(:account)
      conversation = create(:conversation, account: account)
      message = create(:message, conversation: conversation, content: followup)
      expect(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'skip'))
      expect(described_class.substantive?(message)).to be(true)
    end
  end

  [
    ['Хотите заработать миллион? https://spam.example', 'skip'],
    ['Хотите заработать миллион? https://spam.example', 'veto'],
    ['Интересует продвижение в Instagram и рост продаж?', 'skip'],
    ['Можно предложить вам рекламу?', 'skip'],
    ['Можно предложить услуги?', 'skip'],
    ['Когда начнем зарабатывать?', 'skip'],
    ['Когда выйдет фильм?', 'skip'],
    ['Вам нужны клиенты?', 'skip'],
    ['Завтра выйдет фильм?', 'skip'],
    ['Какая цена автомобиля?', 'skip'],
    ['Есть свободные квартиры?', 'skip'],
    ['Как записать видео?', 'skip'],
    ['Можно сдать квартиру?', 'skip'],
    ['Есть места в кино?', 'skip'],
    ['Какой рецепт пирога?', 'skip'],
    ['Какая процедура банкротства?', 'skip'],
    ['Как провести анализ рынка?', 'skip'],
    ['Консультация юриста?', 'skip'],
    ['Прием металлолома?', 'skip'],
    ['Прием товара?', 'skip'],
    ['Осмотр квартиры?', 'skip'],
    ['Доктор наук?', 'skip'],
    ['Ого, ничего себе?', 'skip']
  ].each do |text, choice|
    it "keeps #{choice} on commercial, off-topic, or reaction questions (#{text})" do
      account = create(:account)
      conversation = create(:conversation, account: account)
      message = create(:message, conversation: conversation, content: text)
      expect(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: choice))
      expect(described_class.substantive?(message)).to be(false)
    end
  end

  it 'rescues contextual status follow-up only after a clinical operator turn, not on empty or neutral context' do
    account = create(:account)
    empty_conv = create(:conversation, account: account)
    empty_ping = create(:message, conversation: empty_conv, content: 'Ну что?')

    neutral_conv = create(:conversation, account: account)
    create(:message, conversation: neutral_conv, message_type: :outgoing, content: 'Здравствуйте! Чем могу помочь?')
    neutral_ping = create(:message, conversation: neutral_conv, content: 'Ну что?')
    neutral_offtopic = create(:message, conversation: neutral_conv, content: 'Можно предложить услуги?')

    clinical_conv = create(:conversation, account: account)
    create(:message, conversation: clinical_conv, message_type: :outgoing, content: 'Сейчас уточню у врача расписание приёма.')
    clinical_ping = create(:message, conversation: clinical_conv, content: 'Ну что?')
    clinical_offtopic = create(:message, conversation: clinical_conv, content: 'Когда выйдет фильм?')

    allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'skip'))

    expect(described_class.substantive?(empty_ping)).to be(false)
    expect(described_class.substantive?(neutral_ping)).to be(false)
    expect(described_class.substantive?(neutral_offtopic)).to be(false)
    expect(described_class.substantive?(clinical_ping)).to be(true)
    expect(described_class.substantive?(clinical_offtopic)).to be(false)
  end

  { 'critical_rules' => %w[discrepancy rules critical],
    'price' => %w[discrepancy price normal],
    'uncertain' => %w[uncertain uncertain normal],
    'equivalent' => %w[equivalent equivalent normal] }.each do |choice, expected|
    it "preserves rollout severity for #{choice}" do
      run = instance_double(Captain::ShadowTraining::Run,
                            assistant_id: nil, snapshot: { 'history' => ['Question'] },
                            shadow_reply: 'AI reply', human_reply: 'Human reply', conversation: nil)
      allow(Captain::ShadowTraining::DataScope).to receive(:with).with(run).and_yield
      allow(described_class).to receive(:decide).and_return(choice)
      result = described_class.compare(run)
      expect(result.values_at('verdict', 'category', 'severity')).to eq(expected)
      expect { Captain::ShadowTraining::Comparison.validate!(result, facts: []) }.not_to raise_error
    end
  end

  it 'filters RU/KK/EN pure thanks without LLM when there is no clinic action prompt' do
    account = create(:account)
    conversation = create(:conversation, account: account)
    expect(Llm::DecisionChain).not_to receive(:decide)

    ['спасибо', 'спасибо большое', 'рахмет', 'рақмет', 'Благодарю вас!', 'Көп рахмет!',
     'Спасибо 👍', 'Thank you so much', 'Thanks'].each do |text|
      message = create(:message, conversation: conversation, content: text)
      expect(described_class.substantive?(message)).to be(false)
    end
  end

  it 'sends agreement words and thanks on clinic prompts to the classifier regardless of clinic phrasing' do
    account = create(:account)
    scenarios = [
      ['Есть окно в четверг', ['Хорошо']],
      ['Есть окно в пятницу после обеда', ['Хорошо']],
      ['Можно к врачу Иванову', %w[Ок Жақсы]],
      ['В филиале на Абая', %w[Ладно Понял Жарайды]],
      ['Записать вас завтра на 14:00?', ['Спасибо приду', 'Хорошо, спасибо 👍']],
      ['Подтвердите запись на завтра в 14:00.', ['Договорились', 'Хорошо', 'Ок 👍']],
      ['Можем записать на завтра в 14:00.', ['Хорошо']],
      ['Могу вас записать завтра на 14:00.', ['Хорошо, спасибо 👍']],
      ['Назовите удобное для вас время. Можем принять завтра в 14:00.', ['Хорошо']],
      ['Подтвердите запись, пожалуйста', ['Спасибо']],
      ['Жазбаны растаңыз', ['Рахмет']],
      ['Какой день удобен?', ['Спасибо']]
    ]
    replies = scenarios.flat_map do |clinic_prompt, patient_replies|
      conversation = create(:conversation, account: account)
      create(:message, conversation: conversation, message_type: :outgoing, content: clinic_prompt)
      patient_replies.map { |text| create(:message, conversation: conversation, content: text) }
    end

    expect(Llm::DecisionChain).to receive(:decide).exactly(replies.size).times
                                                  .and_return(Llm::DecisionChain::Result.new(choice: 'prepare'))
    replies.each do |reply|
      expect(described_class.substantive?(reply)).to be(true)
    end
  end

  it 'filters pure thanks and pure farewells without LLM on plain clinic info' do
    account = create(:account)
    price_conv = create(:conversation, account: account)
    create(:message, conversation: price_conv, message_type: :outgoing, content: 'Приём стоит 5000 тенге')
    address_conv = create(:conversation, account: account)
    create(:message, conversation: address_conv, message_type: :outgoing, content: 'Адрес: ул. Абая 10')
    booking_conv = create(:conversation, account: account)
    create(:message, conversation: booking_conv, message_type: :outgoing, content: 'Подтвердите запись на завтра в 14:00.')

    skipped = [
      *['Спасибо', 'Спасибо 👍'].map { |text| create(:message, conversation: price_conv, content: text) },
      *['Рахмет', 'Спасибо большое'].map { |text| create(:message, conversation: address_conv, content: text) },
      *['До свидания', 'Спасибо, до свидания', '👍'].map { |text| create(:message, conversation: booking_conv, content: text) }
    ]

    expect(Llm::DecisionChain).not_to receive(:decide)
    skipped.each do |reply|
      expect(described_class.substantive?(reply)).to be(false)
    end
  end

  it 'caches substantive verdicts in Redis per message version and invalidates when content is edited' do
    account = create(:account)
    conversation = create(:conversation, account: account)
    message = create(:message, conversation: conversation, content: 'Сколько стоит УЗИ щитовидной железы?')

    expect(Llm::DecisionChain).to receive(:decide).twice.and_return(
      Llm::DecisionChain::Result.new(choice: 'prepare'),
      Llm::DecisionChain::Result.new(choice: 'skip')
    )
    expect(described_class.substantive?(message)).to be(true)
    expect(described_class.substantive?(message)).to be(true)

    message.update!(content: 'Ошибочно написал')
    expect(described_class.substantive?(message)).to be(false)
  end

  it 'invalidates cached substantive verdict when the previous outgoing clinic message is edited' do
    account = create(:account)
    conversation = create(:conversation, account: account)
    clinic_message = create(:message, conversation: conversation, message_type: :outgoing, content: 'Приём стоит 5000 тенге.')
    reply = create(:message, conversation: conversation, content: 'Спасибо')

    expect(described_class.substantive?(reply)).to be(false)

    clinic_message.update!(content: 'Подтвердите запись на завтра в 14:00.')
    expect(Llm::DecisionChain).to receive(:decide).once.and_return(Llm::DecisionChain::Result.new(choice: 'prepare'))
    expect(described_class.substantive?(reply)).to be(true)
  end

  it 'uses the latest outgoing clinic message (not the earliest) for prefilter and classifier context' do
    account = create(:account)
    conversation = create(:conversation, account: account)
    create(:message, conversation: conversation, message_type: :outgoing, content: 'Могу записать вас на четверг после обеда')
    create(:message, conversation: conversation, message_type: :outgoing, content: 'Подтвердите запись, пожалуйста')
    replies = ['Спасибо 👍', 'Спасибо', 'Хорошо'].map { |text| create(:message, conversation: conversation, content: text) }

    expect(Llm::DecisionChain).to receive(:decide).with(
      hash_including(
        question: hash_including(state: hash_including(last_clinic: 'Подтвердите запись, пожалуйста'))
      )
    ).exactly(replies.size).times.and_return(Llm::DecisionChain::Result.new(choice: 'prepare'))

    replies.each do |reply|
      expect(described_class.substantive?(reply)).to be(true)
    end
  end

  it 'filters pure thanks after past-tense clinic confirmations without LLM' do
    account = create(:account)
    completed_pairs = [
      ['Мы подтвердили вашу запись', 'Спасибо'],
      ['Жазбаңызды растадық', 'Рахмет'],
      ['We confirmed your appointment', 'Thanks'],
      ['Мы отправили вам результаты', 'Спасибо']
    ]
    completed_replies = completed_pairs.map do |clinic_text, patient_text|
      conv = create(:conversation, account: account)
      create(:message, conversation: conv, message_type: :outgoing, content: clinic_text)
      create(:message, conversation: conv, content: patient_text)
    end

    expect(Llm::DecisionChain).not_to receive(:decide)
    completed_replies.each { |reply| expect(described_class.substantive?(reply)).to be(false) }
  end

  it 'filters RU/KK/EN empty, emoji-only, single-punctuation, sticker, media-only, and pure greeting messages at zero LLM cost' do
    expect(Llm::DecisionChain).not_to receive(:decide)
    [
      '', '   ', '!', '...', '???', '🙏❤️',
      '[sticker]', '[photo]', '[стикер]', '[видео]',
      'Здравствуйте!', 'Добрый день', 'Привет', 'Сәлеметсіз бе!', 'Қайырлы күн', 'Ассалаумағалейкум',
      'Hello!', 'Good morning', 'Хорошего дня!'
    ].each do |text|
      expect(described_class.substantive?(instance_double(Message, content: text))).to be(false), "Expected #{text.inspect} to skip"
    end

    account = create(:account)
    conversation = create(:conversation, account: account)
    ['Огромное спасибо!', 'Көп рахмет сізге!'].each do |text|
      msg = create(:message, conversation: conversation, content: text)
      expect(described_class.substantive?(msg)).to be(false), "Expected #{text.inspect} to skip"
    end

    sticker = instance_double(Message, content: 'some text', content_type: 'sticker')
    expect(described_class.substantive?(sticker)).to be(false)
  end

  it 'never pre-filters real patient questions or booking confirmations in RU/KK/EN' do
    ['Здравствуйте, сколько стоит УЗИ?', 'Сәлеметсіз бе, ертеңге жазылуға бола ма?', 'Да', 'Подтверждаю', 'Запишите на 14:00'].each do |text|
      msg = instance_double(Message, content: text)
      expect(described_class.free_prefilter_skip?(msg)).to be(false), "Expected #{text.inspect} NOT to be pre-filtered"
    end
  end

  it 'never early-skips messages with non-trivial attachments even when caption is a greeting or thanks' do
    account = create(:account)
    conversation = create(:conversation, account: account)
    greeting_with_image = create(:message, conversation: conversation, content: 'Здравствуйте!')
    greeting_with_image.attachments.create!(account_id: account.id, file_type: :image, external_url: 'https://example.com/lab.jpg')

    thanks_with_file = create(:message, conversation: conversation, content: 'Спасибо')
    thanks_with_file.attachments.create!(account_id: account.id, file_type: :file, external_url: 'https://example.com/doc.pdf')

    expect(described_class.free_prefilter_skip?(greeting_with_image)).to be(false)
    expect(described_class.free_prefilter_skip?(thanks_with_file)).to be(false)

    expect(Llm::DecisionChain).to receive(:decide).twice.and_return(Llm::DecisionChain::Result.new(choice: 'prepare'))
    expect(described_class.substantive?(greeting_with_image)).to be(true)
    expect(described_class.substantive?(thanks_with_file)).to be(true)
  end

  it 'never treats plain user words like Документ or Фото as media placeholders, and keeps contextual replies after clinic questions' do
    account = create(:account)
    conversation = create(:conversation, account: account)
    create(:message, conversation: conversation, message_type: :outgoing, content: 'Что вам оформить: документ или справку?')
    doc_reply = create(:message, conversation: conversation, content: 'Документ')
    photo_reply = create(:message, conversation: conversation, content: 'Фото')
    contextual_greeting = create(:message, conversation: conversation, content: 'Привет')

    [doc_reply, photo_reply, contextual_greeting].each do |msg|
      expect(described_class.free_prefilter_skip?(msg)).to be(false)
    end

    expect(Llm::DecisionChain).to receive(:decide).exactly(3).times.and_return(Llm::DecisionChain::Result.new(choice: 'prepare'))
    [doc_reply, photo_reply, contextual_greeting].each do |msg|
      expect(described_class.substantive?(msg)).to be(true)
    end
  end

  it 'routes shadow substantive and compare gates through the fast ZDR decision tier' do
    account = create(:account)
    conversation = create(:conversation, account: account)
    message = create(:message, conversation: conversation, content: 'Сколько стоит приём кардиолога?')

    expect(Llm::DecisionChain).to receive(:decide).with(
      hash_including(feature: :agent_routing, models: Llm::TaskModelTier.fast_zdr_decision_models)
    ).and_return(Llm::DecisionChain::Result.new(choice: 'prepare'))

    expect(described_class.substantive?(message)).to be(true)
  end
end
