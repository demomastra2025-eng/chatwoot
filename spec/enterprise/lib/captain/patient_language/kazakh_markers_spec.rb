# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::PatientLanguage::KazakhMarkers do
  def kazakh?(text) = described_class.kazakh?(text)

  # Suggestion eval 26.10: the decision model answered Russian, six times in six for the same input, for turns like these.
  describe 'a Kazakh text, with Russian words in it or after older Russian messages' do
    it 'is read by the Kazakh letters and words of a sentence that has a Russian loanword' do
      [
        'Маған жақсы гинеколог врач керек еді, кім қабылдайды',
        'Маған врач керек, қанша тұрады',
        'Дәрігер бүгін қабылдайды ма, УЗИ жасатқым келеді',
        'Анализ жауабы қашан дайын болады, ватсапқа жіберіңізші'
      ].each { |text| expect(kazakh?(text)).to be(true), text }
    end

    it 'is read over a turn of short messages that mix in Russian words, one message to a line' do
      expect(kazakh?("?\nЖақсы 21-не жазып қойыңыз\nБағасы қанша болады узи?\nБеременность жоқ")).to be(true)
      expect(kazakh?("Кешке 7-8 ге бола ма\nАборт жасатқым келген")).to be(true)
      expect(kazakh?("Ақпаратыңызға рақмет, осы айдың аяғына суббота күнге жазылсам дегем, себебі Темір ауданында тұрам\n" \
                     'Алия Аблаевна қабылдайма')).to be(true)
    end

    it 'is read in a very short text with the Kazakh letters' do
      ['Аборт жасатқым келеді', 'рақмет', 'Қанша тұрады?', 'жоқ, келе алмаймын'].each { |text| expect(kazakh?(text)).to be(true), text }
    end

    it 'is read when typed without the special letters, by words that are Kazakh whichever way they are written' do
      [
        'Ертен кешке канша болады',
        'Кешке 7-8 ге бола ма',
        'Рахмет, жок, керек емес',
        'Кайырлы тан, даригер кабылдайды ма',
        'Кайырлы кун, узи багасы каншадан',
        'Кеш жарык, ертен лорга жазылуга болама'
      ].each { |text| expect(kazakh?(text)).to be(true), text }
    end

    it 'recognizes medical loanwords with Kazakh suffixes and skips mixed-case medical abbreviations (#977)' do
      [
        "Кеш жарық\nЛор врачтын приемы кашан",
        'Лор врачтын приемы кашан',
        'Педиатр врачтин приемы канша',
        'Ертен узиге жазылуга болама',
        'Мрт анализге багасы каншадан'
      ].each { |text| expect(kazakh?(text)).to be(true), text }
    end
  end

  describe 'a text that is left to the model' do
    it 'is a Russian text, also with a Kazakh name in it' do
      [
        'Здравствуйте, подскажите стоимость приёма ЛОРа', 'Запишите Әлия на 10:00', 'Запишите ребёнка к Ғалымжану в субботу',
        'Әлия Нұрлан', 'Әлия принимает?', 'Нас трое: Ғалым, Нұрсултан и Айгерим', 'Добрый день! Хочу записаться к Қайрату Серикову'
      ].each { |text| expect(kazakh?(text)).to be(false), text }
    end

    it 'is a Russian sentence with one Kazakh word, thanks, homonyms out of context, or Russian -тин/-нин medical terms' do
      [
        'Спасибо, рахмет', 'Хочу записаться на приём к врачу, қанша стоит', 'Подскажите цену, рахмет большое', 'Рақмет', 'Сәлеметсіз бе',
        'Спасибо большое, жақсы', 'Ребёнок пьёт тан каждый день, рақмет', 'У нас мейн-кун дома, жақсы',
        'Здравствуйте, сдал ферритин и креатинин, мелатонин принимаю один раз',
        'Сәлеметсіз бе, давайте на русском, когда принимает лор врач?'
      ].each { |text| expect(kazakh?(text)).to be(false), text }
    end

    it 'is a text with no words: digits, an IIN, an emoji, mixed-case abbreviations, or nothing' do
      ['900101300123', '👍', 'УЗИ и ЭКГ', 'Лор и Узи', 'жсн 900101300123 осмс', '?', '', nil].each do |text|
        expect(kazakh?(text)).to be(false), text.inspect
      end
    end

    it 'is an English text' do
      expect(kazakh?('Hello, how much is a consultation?')).to be(false)
    end
  end

  describe '.kazakh_turn?' do
    it 'keeps the turn Kazakh after a Kazakh greeting followed by loanword-heavy question or short neutral follow-up' do
      [
        ['Кеш жарық', 'Лор врачтын приемы кашан'],
        ['Кеш жарық', 'Детский невропатолог первичный прием кашан'],
        ['Кеш жарық', 'Педиатр'],
        ['Кеш жарық', 'Детский невропатолог'],
        ['Кеш жарық', 'Лор'],
        ['Кеш жарық', '15:00'],
        ['Кеш жарық', 'Лор врачтын приемы кашан', 'Завтра?']
      ].each { |turn| expect(described_class.kazakh_turn?(turn)).to be(true), turn.inspect }
    end

    it 'yields to the model when the patient switches from a Kazakh greeting to a Russian question within the same turn' do
      russian_questions = [
        'Здравствуйте, давайте на русском, когда принимает лор врач?',
        'Здравствуйте, сколько стоит приём врача?',
        'У ребёнка с утра высокая температура и болит ухо, есть свободное окно к педиатру?',
        'Какая цена на общий анализ крови и биохимию для взрослого?',
        'Когда прием у терапевта?',
        'Мне делали операцию на прошлой неделе, пришли результаты гистологии?',
        'Я не понимаю казахский, расскажите про подготовку к колоноскопии',
        'У ребёнка сильный отёк после укуса осы на руке'
      ]

      russian_questions.each do |question|
        expect(described_class.kazakh_turn?(['Кеш жарық', question])).to be(false), question
        expect(described_class.kazakh_turn?(['Сәлеметсіз бе, маған дәрігер керек еді', question])).to be(false), question
      end
      expect(
        described_class.kazakh_turn?(['Здравствуйте, запишите пожалуйста ребёнка завтра утром к педиатру на осмотр', 'рақмет'])
      ).to be(false)
    end
  end

  describe '.count' do
    it 'does not count a name in the middle of a sentence or mixed-case abbreviations, and counts a capitalized opening word as weak' do
      expect(described_class.count('Әлия: Нұрлан УЗИ рақмет')).to eq(strong: 1, weak: 1, total: 2)
      expect(described_class.count('Лор Узи Жсн Осмс рақмет')).to eq(strong: 1, weak: 0, total: 1)
      expect(described_class.count('Маған врач керек')).to eq(strong: 0, weak: 2, total: 3)
    end

    it 'starts a sentence after a full stop, a question mark or a new line, with quotes and brackets in between' do
      expect(described_class.count("Да. Қайрат\n(Әлия) пришёл")).to eq(strong: 0, weak: 2, total: 4)
      expect(described_class.count('Да, Қайрат пришёл')).to eq(strong: 0, weak: 0, total: 2)
    end
  end

  describe '.clear_russian_turn?' do
    it 'requires positive Russian evidence and never treats unmarked Cyrillic Kazakh or mixed text as clear Russian' do
      [
        ['Тексеруге келгенде ашкарын келу шарт'],
        ['Озим тексерилип коргим келип отыр'],
        ['Здравствуйте, озим тексерилип коргим келип отыр'],
        ['Тексеруге келу шарт натощак утром завтра'],
        ['Детский невропатолог первичный прием']
      ].each { |turn| expect(described_class.clear_russian_turn?(turn)).to be(false), turn.inspect }
    end

    it 'recognizes genuinely clear Cyrillic Russian clinical turns' do
      [
        ['Здравствуйте хотели записаться'],
        ['Здравствуйте, подскажите пожалуйста стоимость КТ пазух носа?'],
        ['А сегодня вечером можно подойти без записи?']
      ].each { |turn| expect(described_class.clear_russian_turn?(turn)).to be(true), turn.inspect }
    end
  end
end
