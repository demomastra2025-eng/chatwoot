# frozen_string_literal: true

# Kazakh in the words of a text, read from letters and words alone, with no model.
#
# A word is read as Kazakh by a letter that only Kazakh has (ә ғ қ ң ө ұ ү һ і) in a lowercase word (strong), or by a word or loanword
# suffix that is Kazakh however it is typed (CLEAR_WORDS / LOANWORD_FORMS: patients write on a Russian keyboard without the special
# letters), or by a capitalized word at the start of a sentence that has such a letter (weak: it may be a name, «Әлия принимает?»).
# Words that are names (capitalized in the middle of a sentence) and medical abbreviations (ЛОР/Лор/лор, УЗИ/узи, ИИН, ОСМС) are not
# counted at all. One Kazakh name or word in a Russian sentence is not enough, and an explicit switch to Russian goes to the model.
module Captain::PatientLanguage::KazakhMarkers
  SPECIAL_LETTERS = /[әғқңөұүһі]/
  SHARED_ABBREVIATIONS = %w[лор узи мрт экг эхокг ээг кт ктг пцр фгдс оак оам иин жсн осмс дмс смс].to_set.freeze
  CLEAR_WORDS = %w[рахмет рахмат салем саламатсыз салеметсиз саламатсызба салеметсизбе кайырлы кеш жарык кандай канша каншадан болады болмайды болама
                   болад болсын керек емес жок жаксы жарайды келген келди келем келемин барамын кешке ертен бугин танертен куни кунге сагат сагатта
                   нешеде уакыт кашан кайда калай неше деп дегем еди жане бирак себеби кейин кеше бурын дейин осы мына мен маган сиз сизге сиздерде
                   биз бизге даригер даригерге даригердин кабылдау кабылдайды кабылдайма кабылдауга багасы турады жазылу жазылуга жазылам жазылайын
                   жазылгым жазылсам жазып келе алмаймын алмайды алмаймыз айтынызшы жиберинизши барма ма ме ба бе ге].to_set.freeze
  PLAIN_SUFFIXES = /\A[а-яё]{3,}(?:нызшы|низши|нызба|низбе|мызба|мизбе|сыздар|сиздер|маймын|меймин|лайын|лейин)\z/
  LOANWORD_STEMS = %w[врач доктор лор узи мрт экг кт фгдс пцр рентген анализ прием приём клиника кабинет талон каспи оплата укол массаж скрининг
                      педиатр терапевт гинеколог невропатолог невролог стоматолог ортодонт хирург кардиолог эндокринолог дерматолог уролог офтальмолог
                      окулист маммолог онколог гастроэнтеролог ревматолог травматолог ортопед аллерголог пульмонолог проктолог флеболог узист].freeze
  LOANWORD_SUFFIXES = %w[тын тин дын дин нын нин га ге дан ден тан тен нан нен да де тар тер дар дер лар лер ма ме ба бе па пе].freeze
  LOANWORD_FORMS = /\A(?:#{Regexp.union(LOANWORD_STEMS)})(?:#{Regexp.union(LOANWORD_SUFFIXES)})\z/
  EXPLICIT_RUSSIAN_SWITCH = /(?<![[:alpha:]])(?:по[-\s]?русски|на\s+русском)(?![[:alpha:]])/i
  NON_RUSSIAN_SWITCH = /(?<![[:alpha:]])(?:қазақша|казакша|по[-\s]?казахски|на\s+казахском|
                         не\s+(?:\S+\s+){0,2}(?:по[-\s]?русски|на\s+русском)|(?:по[-\s]?русски|на\s+русском)\s+не)(?![[:alpha:]])/ix
  RUSSIAN_SWITCH_WORDS = %w[здравствуйте здравствуй привет добрый подскажите скажите пожалуйста спасибо можно нужно надо хочу хотела хотел запишите
                            записаться сколько стоит стоимость цена когда где какой какая какие есть нет принимает работает сегодня завтра меня мне
                            врачу врача приём прием давайте говорите пишите удобно].to_set.freeze
  POSITIVE_RUSSIAN_WORDS = ((RUSSIAN_SWITCH_WORDS - %w[прием]) + %w[
    здраствуйте доброе доброго утро день вечер ночи расскажите благодарю
    извините простите нужен нужна нужны хотели хотим могу можешь может можем можете будет будут буду будем был была было были сделать сделали
    сдать сдавать пройти подойти прийти приехать принимают работают болит болят беспокоит пришли пришлите узнать уточнить уточнили спросить
    записать записалась записался перенести перенесите отменить отмените понимаю цены цену куда откуда почему зачем какое какого какому каким
    каких кто что чего чему чем чтобы если или либо только еще уже очень сейчас послезавтра вчера утром вечером днем ночью натощак мной мой моя
    мое мои вас вам вами ваш ваша ваше ваши нам нами наш наша наше наши его ему нее ней них ним ними это этот эта эти себя себе без для при про
    через после перед между около возле кроме на за по до записи запись результаты крови пазух носа ухо ребенка ребенку взрослого взрослых общий
    высокая прошлой неделе операцию подготовку русском русски свободное свободные окно окошко
  ]).to_set.freeze
  RUSSIAN_LOANWORD_FORMS = /\A(?:#{Regexp.union(LOANWORD_STEMS - %w[лор узи мрт экг кт фгдс пцр клиника каспи оплата])})(?:а|у|ом|ем|ов)\z/
  RUSSIAN_MORPHOLOGY = /\A(?:[а-я]*ё[а-я]*|[а-я]{3,}(?:ться|тся|лась|лось|лись|лся|чься|ость|ости)|
                         [а-я]{2,}(?:ать|ять|ить|еть|уть|ыть)|[а-я]{3,}(?:ого|его|ому|ему|ую|юю|ое|ее|ые|ие))\z/x

  module_function

  def kazakh?(text)
    return false if text.to_s.match?(EXPLICIT_RUSSIAN_SWITCH)

    counts = count(text.to_s)
    marked = counts[:strong] + counts[:weak]
    total = counts[:total]
    return marked >= 3 && marked * 2 >= total if counts[:strong].zero?

    (marked >= 2 && marked * 5 >= total * 2) || (total <= 3 && marked * 2 >= total)
  end

  def kazakh_turn?(texts)
    list = Array(texts).compact_blank
    return false if list.empty? || russian_switch?(list.last) || !kazakh?(list.join("\n"))

    last_kk = list.rindex { |text| kazakh?(text) }
    last_kk ? list[(last_kk + 1)..].none? { |text| russian_switch?(text) } : true
  end

  def russian_switch?(text)
    str = text.to_s
    return true if str.match?(EXPLICIT_RUSSIAN_SWITCH)

    counts = count(str)
    marked = counts[:strong] + counts[:weak]
    return counts[:strong].zero? && counts[:total] >= 6 if marked == 1

    marked.zero? && (counts[:total] >= 3 || (counts[:total] == 2 && russian_pair?(str)))
  end

  def russian_pair?(str) = str.downcase.scan(/[[:alpha:]]{2,}/).count { |word| RUSSIAN_SWITCH_WORDS.include?(word) } >= 2

  def clear_russian_turn?(texts)
    joined = Array(texts).compact_blank.join("\n")
    return false unless cyrillic_candidate?(joined)

    meaningful = meaningful_words(joined)
    counts = tally_meaningful(meaningful)
    return false unless (counts[:strong] + counts[:weak]).zero?
    return true if joined.match?(EXPLICIT_RUSSIAN_SWITCH)

    ru = meaningful.count { |lower, _kind| positive_russian_word?(lower) }
    ru >= 2 && ru * 2 > counts[:total]
  end

  def cyrillic_candidate?(str) = str.match?(/[а-яё]{2,}/i) && !str.match?(/[a-z]{2,}/i) && !str.match?(NON_RUSSIAN_SWITCH)
  def positive_russian_word?(word) = POSITIVE_RUSSIAN_WORDS.include?(word) || word.match?(RUSSIAN_LOANWORD_FORMS) || word.match?(RUSSIAN_MORPHOLOGY)

  # { strong:, weak:, total: } of the words of the text.
  def count(text) = tally_meaningful(meaningful_words(text))

  def meaningful_words(text, str = text.to_s)
    str.to_enum(:scan, /[[:alpha:]]{2,}/).filter_map do
      match = Regexp.last_match
      (kind = word_kind(match[0], sentence_start?(str, match.begin(0)))) == :skipped ? nil : [match[0].downcase, kind]
    end
  end

  def word_kind(word, sentence_start)
    lower = word.downcase
    capital = word[0] != word[0].downcase
    return :skipped if skipped_word?(word, lower, capital, sentence_start)
    return capital ? :weak : :strong if lower.match?(SPECIAL_LETTERS)

    plain_kazakh_word?(lower) ? :weak : :plain
  end

  def skipped_word?(word, lower, capital, start) = word == word.upcase || SHARED_ABBREVIATIONS.include?(lower) || (capital && !start)
  def plain_kazakh_word?(lower) = CLEAR_WORDS.include?(lower) || lower.match?(PLAIN_SUFFIXES) || lower.match?(LOANWORD_FORMS)

  def tally_meaningful(meaningful)
    meaningful.each_with_index.with_object({ strong: 0, weak: 0, total: meaningful.size }) do |((lower, kind), idx), counts|
      resolved = kind == :plain && contextual_weak?(lower, meaningful, idx) ? :weak : kind
      counts[resolved] += 1 if resolved != :plain
    end
  end

  def contextual_weak?(lower, meaningful, index)
    prev_word, prev_kind = index.positive? ? meaningful[index - 1] : nil
    next_word, next_kind = meaningful[index + 1]
    return %w[кайырлы қайырлы].include?(prev_word) if %w[тан кун].include?(lower)
    return %w[ма ме ба бе].include?(next_word) if lower == 'бар'

    %w[приемы приёмы].include?(lower) && (marked_kind?(prev_kind) || marked_kind?(next_kind))
  end

  def marked_kind?(kind) = kind == :strong || kind == :weak
  def sentence_start?(text, index) = text[0...index].match?(/(?:\A|[.!?…\n])[[:space:]«"'(\[—–-]*\z/)
end
