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
  CLEAR_WORDS = %w[
    рахмет рахмат салем саламатсыз салеметсиз саламатсызба салеметсизбе кайырлы кеш жарык кандай канша каншадан
    болады болмайды болама болад болсын керек емес жок жаксы жарайды келген келди келем келемин барамын кешке
    ертен бугин танертен куни кунге сагат сагатта нешеде уакыт кашан кайда калай неше деп дегем еди жане бирак
    себеби кейин кеше бурын дейин осы мына мен маган сиз сизге сиздерде биз бизге даригер даригерге даригердин
    кабылдау кабылдайды кабылдайма кабылдауга багасы турады жазылу жазылуга жазылам жазылайын жазылгым жазылсам
    жазып келе алмаймын алмайды алмаймыз айтынызшы жиберинизши барма ма ме ба бе ге
  ].to_set.freeze
  PLAIN_SUFFIXES = /\A[а-яё]{3,}(?:нызшы|низши|нызба|низбе|мызба|мизбе|сыздар|сиздер|маймын|меймин|лайын|лейин)\z/
  LOANWORD_STEMS = %w[
    врач доктор лор узи мрт экг кт фгдс пцр рентген анализ прием приём клиника кабинет талон каспи оплата укол
    массаж скрининг педиатр терапевт гинеколог невропатолог невролог стоматолог ортодонт хирург кардиолог
    эндокринолог дерматолог уролог офтальмолог окулист маммолог онколог гастроэнтеролог ревматолог травматолог
    ортопед аллерголог пульмонолог проктолог флеболог узист
  ].freeze
  LOANWORD_SUFFIXES = %w[тын тин дын дин нын нин га ге дан ден тан тен нан нен да де тар тер дар дер лар лер ма ме ба бе па пе].freeze
  LOANWORD_FORMS = /\A(?:#{Regexp.union(LOANWORD_STEMS)})(?:#{Regexp.union(LOANWORD_SUFFIXES)})\z/
  EXPLICIT_RUSSIAN_SWITCH = /(?<![[:alpha:]])(?:по[-\s]?русски|на\s+русском)(?![[:alpha:]])/i
  RUSSIAN_SWITCH_WORDS = %w[
    здравствуйте здравствуй привет добрый подскажите скажите пожалуйста спасибо можно нужно надо хочу хотела хотел
    запишите записаться сколько стоит стоимость цена когда где какой какая какие есть нет принимает работает сегодня
    завтра меня мне врачу врача приём прием давайте говорите пишите удобно
  ].to_set.freeze
  GREETING_PREFIXES = %w[кайырлы қайырлы].to_set.freeze
  GREETING_HOMONYMS = %w[тан кун].to_set.freeze
  POSSESSIVE_LOANWORDS = %w[приемы приёмы].to_set.freeze
  SHORT_TEXT_WORDS = 3
  TYPED_PLAIN_WORDS = 3

  module_function

  def kazakh?(text)
    str = text.to_s
    return false if str.match?(EXPLICIT_RUSSIAN_SWITCH)

    counts = count(str)
    marked = counts[:strong] + counts[:weak]
    total = counts[:total]
    return marked >= TYPED_PLAIN_WORDS && marked * 2 >= total if counts[:strong].zero?

    (marked >= 2 && marked * 5 >= total * 2) || (total <= SHORT_TEXT_WORDS && marked * 2 >= total)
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
    joined.match?(/[а-яё]{2,}/i) && !joined.match?(/[a-z]{2,}/i) && russian_switch?(joined) && count(joined).values_at(:strong, :weak).sum.zero?
  end

  # { strong:, weak:, total: } of the words of the text.
  def count(text)
    str = text.to_s
    meaningful = str.to_enum(:scan, /[[:alpha:]]{2,}/).filter_map do
      match = Regexp.last_match
      word = match[0]
      kind = word_kind(word, sentence_start?(str, match.begin(0)))
      [word.downcase, kind] if kind != :skipped
    end
    tally_meaningful(meaningful)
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
    counts = { strong: 0, weak: 0, total: meaningful.size }
    meaningful.each_with_index do |(lower, kind), idx|
      resolved = kind == :plain && contextual_weak?(lower, meaningful, idx) ? :weak : kind
      counts[resolved] += 1 if resolved != :plain
    end
    counts
  end

  def contextual_weak?(lower, meaningful, index)
    prev_word, prev_kind = index.positive? ? meaningful[index - 1] : nil
    next_word, next_kind = meaningful[index + 1]
    return GREETING_PREFIXES.include?(prev_word) if GREETING_HOMONYMS.include?(lower)
    return %w[ма ме ба бе].include?(next_word) if lower == 'бар'

    POSSESSIVE_LOANWORDS.include?(lower) && (marked_kind?(prev_kind) || marked_kind?(next_kind))
  end

  def marked_kind?(kind) = kind == :strong || kind == :weak

  def sentence_start?(text, index)
    text[0...index].match?(/(?:\A|[.!?…\n])[[:space:]«"'(\[—–-]*\z/)
  end
end
