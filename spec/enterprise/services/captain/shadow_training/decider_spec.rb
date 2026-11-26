require 'rails_helper'

RSpec.describe Captain::ShadowTraining::Decider do
  ['спасибо', 'спасибо большое', 'рахмет', 'рақмет', 'ок', '👍', '😊',
   'Отреагировал(а) ❤️ на ваше сообщение «Уточнили?»', 'Отреагировал на сообщение «Когда можно?»',
   'Reacted 👍 to your message', 'Ахаха?'].each do |text|
    it "filters #{text} without model tokens" do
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
                            snapshot: { 'history' => ['Question'] },
                            shadow_reply: 'AI reply', human_reply: 'Human reply', conversation: nil)
      allow(Captain::ShadowTraining::DataScope).to receive(:with).with(run).and_yield
      allow(described_class).to receive(:decide).and_return(choice)
      result = described_class.compare(run)
      expect(result.values_at('verdict', 'category', 'severity')).to eq(expected)
      expect { Captain::ShadowTraining::Comparison.validate!(result, facts: []) }.not_to raise_error
    end
  end

  it 'filters unambiguous RU/KK/EN pure closing acknowledgements without LLM tokens' do
    expect(Llm::DecisionChain).not_to receive(:decide)
    ['Благодарю вас!', 'Көп рахмет!', 'Спасибо 👍', 'Thank you so much'].each do |text|
      expect(described_class.substantive?(instance_double(Message, content: text))).to be(false)
    end
  end

  it 'sends booking confirmations to the classifier instead of filtering them locally' do
    account = create(:account)
    question_conv = create(:conversation, account: account)
    create(:message, conversation: question_conv, message_type: :outgoing, content: 'Записать вас завтра на 14:00?')
    coming_reply = create(:message, conversation: question_conv, content: 'Спасибо приду')
    agree_thanks_reply = create(:message, conversation: question_conv, content: 'Хорошо, спасибо 👍')

    imperative_conv = create(:conversation, account: account)
    create(:message, conversation: imperative_conv, message_type: :outgoing, content: 'Подтвердите запись на завтра в 14:00.')
    agreed_reply = create(:message, conversation: imperative_conv, content: 'Договорились')
    ok_reply = create(:message, conversation: imperative_conv, content: 'Хорошо')

    expect(Llm::DecisionChain).to receive(:decide).exactly(4).times.and_return(Llm::DecisionChain::Result.new(choice: 'prepare'))
    expect(described_class.substantive?(coming_reply)).to be(true)
    expect(described_class.substantive?(agree_thanks_reply)).to be(true)
    expect(described_class.substantive?(agreed_reply)).to be(true)
    expect(described_class.substantive?(ok_reply)).to be(true)
  end

  it 'filters passive acknowledgements without LLM after plain clinic info without a question or action prompt' do
    account = create(:account)
    info_conv = create(:conversation, account: account)
    create(:message, conversation: info_conv, message_type: :outgoing, content: 'Консультация стоит 10 000 тенге.')
    plain_ok = create(:message, conversation: info_conv, content: 'Хорошо')
    thanks_emoji = create(:message, conversation: info_conv, content: 'Спасибо 👍')
    ok_thanks = create(:message, conversation: info_conv, content: 'Хорошо, спасибо 👍')

    expect(Llm::DecisionChain).not_to receive(:decide)
    expect(described_class.substantive?(plain_ok)).to be(false)
    expect(described_class.substantive?(thanks_emoji)).to be(false)
    expect(described_class.substantive?(ok_thanks)).to be(false)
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
end
