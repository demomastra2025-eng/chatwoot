# frozen_string_literal: true

# Resolves an account's configured clinic branches and matches mentions strictly
# against that directory so patient home addresses can never be stored as branches.
class Captain::Conversation::ClinicBranchDirectory # rubocop:disable Metrics/ClassLength
  Entry = Struct.new(:canonical, :token_sets, keyword_init: true)

  CABINET_ONLY_PATTERN = /\A(?:каб(?:инет)?\.?\s*|room\s*)?\d+[а-яa-z]?\z/iu
  BRANCH_SECTION_HEADER = /
    \A[#*\-\s]*
    (?:филиал\p{L}*|отделени\p{L}*|branches?|locations?|адрес\p{L}*\s+филиал\p{L}*|бөлімше\p{L}*)
    \s*[:—-]\s*(.*)\z
  /xiu
  BULLET_LINE = /\A\s*(?:[-*•]|\d+[.)])\s+(.+)\z/u
  SECTION_BREAK_HEADER = /\A(?:#|[A-ZА-ЯЁҚҒҮҰӨІҺ][^:]{1,40}:)/u

  CONTEXT_BRANCH_PATTERNS = [
    /(?:филиал\p{L}*(?:\s+(?:на|в))?\s+(?:«[^»]+»|"[^"]+"|(?:(?:ул\.?|пр\.?|мкр\.?|жк)\s+)?[\p{L}\p{N}-]+))/iu,
    /(?:[\p{L}\p{N}-]+\s+(?:филиал\p{L}*|branch\b))/iu,
    /(?:\bbranch\s+(?:at\s+|on\s+|in\s+)?[A-Za-z0-9-]+)/i,
    /(?:(?:левый|правый)\s+берег\p{L}*)/iu
  ].freeze

  ADDRESS_ABBREV_DOT = /
    (?<!\p{L})
    (?:ул|пр-т|просп|пр|бул|б-р|мкр-н|мкр|м-н|пер|пл|наб|ш|туп|пос|пгт|обл|р-н|жк|
       им|св|акад|проф|д-ра|д-р|ген|марш|ат|
       көш|даңғ|ықш|ауд|
       корп|кор|стр|лит|оф|под|подъезд|эт|кв|д|г|с|к|п|
       dr|prof|st|str|ave|av|rd|blvd|ln|ct|apt|ap|fl|ste|bldg|no|nr)\.
  /xiu

  CLINICAL_STOP_KEYWORDS = /
    (?:(?:и|но|а|мне|нам|and|but)\s+)?
    (?:нуж(?:ен|н\p{L}*)|хоч\p{L}*|хотел\p{L}*|запи\p{L}*|подскаж\p{L}*|узна\p{L}*|можн\p{L}*|могу|можем|интересу\p{L}*|
       в\s+филиал\p{L}*|филиал\p{L}*|в\s+клиник\p{L}*|клиник\p{L}*|к\s+врач\p{L}*|к\s+доктор\p{L}*|
       на\s+узи|на\s+при[её]м|на\s+консультац|на\s+осмотр|на\s+анализ|керек|жазыл\p{L}*|жазың\p{L}*|
       need\b|want\b|book\b|branch\b|clinic\b)
  /xiu

  HOME_CLAUSE_STOP = /(?=,?\s+#{CLINICAL_STOP_KEYWORDS}|[.!?\n;]|\z)/iu
  HOME_CONTINUATION_STOP = /(?=(?:\A|,?\s+)#{CLINICAL_STOP_KEYWORDS}|[.!?;]|\z)/iu
  HOME_ADDRESS_CONTINUATION = /\A(?:#{ADDRESS_ABBREV_DOT}|[^.!?;])*?#{HOME_CONTINUATION_STOP}/iu

  HOME_ADDRESS_LEAD = /
    (?:(?:я|мы|пациент|реб[её]нок)\s+)?
    (?:жив[уёеи]\p{L}*|прожива\p{L}*|прописан\p{L}*|нахож\p{L}*\s+по\s+адресу|выезд\s+на\s+дом|вызов\s+на\s+дом)|
    (?<!\p{L})(?:по\s+)?прописк\p{L}*|
    (?:мой|наш|свой|домашн\p{L}*|личный|фактическ\p{L}*)\s+адрес\p{L}*|
    адрес\p{L}*\s+(?:проживан\p{L}*|прописк\p{L}*|регистрац\p{L}*|пациент\p{L}*|дома|доставки|выезда)|
    (?:мекенжай\p{L}*|тұратын\s+(?:жер\p{L}*|мекенжай\p{L}*))|
    (?:(?:i|we)\s+live\s+(?:at|on|in)|(?:my|our|home|residential)\s+address(?:\s+is)?)
  /xiu

  HOME_ADDRESS_CLAUSE = /(?:#{HOME_ADDRESS_LEAD})(?:#{ADDRESS_ABBREV_DOT}|[^.!?\n;])*?#{HOME_CLAUSE_STOP}/iu

  LABELED_ADDRESS_CLAUSE = /
    (?<!\p{L})(?:адрес|прописк\p{L}*|мекенжай\p{L}*|address)\s*:
    (?:#{ADDRESS_ABBREV_DOT}|[^.!?\n;])*?#{HOME_CLAUSE_STOP}
  /xiu

  HOME_ADDRESS_INTRO_TAIL = /
    (?:\A|[.!?\n;]\s*)
    (?:(?:вот|это|ниже|у\s+меня|пишу|отправляю|скидываю|here(?:'s|\s+is)|this\s+is|below\s+is|міне)\s+){0,2}
    (?:
      (?:(?:мой|наш|свой|домашн\p{L}*|личный|фактическ\p{L}*)\s+){1,2}адрес\p{L}*(?:\s+(?:проживан\p{L}*|прописк\p{L}*|регистрац\p{L}*|дома))?|
      адрес\p{L}*\s+(?:проживан\p{L}*|прописк\p{L}*|регистрац\p{L}*|пациент\p{L}*|дома|доставки|выезда)|
      (?:по\s+)?прописк\p{L}*|
      (?:(?:я|мы|пациент|реб[её]нок)\s+)?(?:жив[уёеи]\p{L}*|прожива\p{L}*|прописан\p{L}*|нахож\p{L}*)\s+по\s+адресу|
      (?:(?:менің|біздің|тұратын)\s+)?мекенжай\p{L}*|
      (?:(?:my|our|home|residential)\s+){1,2}address(?:\s+is)?
    )
    (?:\s+(?:такой|ниже|следующий|below|мынау|төменде))?
    [\s:.,!—-]*\z
  /xiu

  KK_HOME_ADDRESS_CLAUSE = /
    (?:\A|[.!?\n;,])\s*
    [^.!?\n;,]{0,80}?
    (?:көшес\p{L}*|көш\.|даңғыл\p{L}*|даңғ\.|ықшам\s*аудан\p{L}*|мкр\.?|ул\.?|улиц\p{L}*|пр\.?|үй\p{L}*|пәтер\p{L}*)
    [^.!?\n;]{0,60}?
    \bтұрам\p{L}*
  /xiu

  OPEN_QUOTE = '[«"“„\'‘‹]'
  CLOSE_QUOTE = '[»"”‟\'’›]'
  STREET_HONORIFIC = /(?:им\.?|имени|св\.?|свят\p{L}*|акад\.?|академик\p{L}*|проф\.?|профессор\p{L}*|д-ра\.?|д-р\.?|ат\.?|dr\.?|prof\.?|st\.?)/iu
  QUOTED_STREET_NAME = /#{OPEN_QUOTE}\s*[\p{L}\p{N}.-]+(?:\s+[\p{L}\p{N}.-]+){0,4}\s*#{CLOSE_QUOTE}/iu
  STREET_PREFIX = /
    (?:ул\.?|улиц\p{L}*|пр-т\.?|просп\.?|проспект\p{L}*|пр\.?|бул\.?|б-р\.?|бульвар\p{L}*|
       мкр-н\.?|мкр\.?|м-н\.?|микрорайон\p{L}*|пер\.?|переул\p{L}*|пл\.|площад\p{L}*|
       наб\.|набережн\p{L}*|ш\.|шоссе|туп\.|тупик\p{L}*|жк|көш\.|даңғ\.)
  /xiu

  CLINIC_CONTEXT_PREFIX = /
    (?:филиал\p{L}*|клиник\p{L}*|отделени\p{L}*|медцентр\p{L}*|центр\p{L}*|бөлімше\p{L}*|branch|clinic|location)
    (?:\s+(?:на|в|по|по\s+адресу|у|at|on|in))?
    (?:\s+#{STREET_PREFIX})?
    (?:\s+#{STREET_HONORIFIC}){0,2}
    \s*[:—-]?\s*\z
  /xiu

  CLINIC_KEYWORD_PATTERN = /\b(?:филиал\p{L}*|клиник\p{L}*|отделени\p{L}*|медцентр\p{L}*|бөлімше\p{L}*|branch|clinic)\b/iu
  RESIDENTIAL_UNIT_PATTERN = /(?<!\p{L})(?:кв\.?|квартир\p{L}*|подъезд\p{L}*|под\.|этаж\p{L}*|эт\.|пәтер\p{L}*|apt\.?|ap\.|flat)\s*№?\s*#?\s*\d/iu

  UNIT_MARKER = %r{
    (?<!\p{L})
    (?:дом|д\.?|корп\.?|стр\.?|лит\.?|оф\.?|кв\.?|квартир\p{L}*|подъезд\p{L}*|под\.|этаж\p{L}*|эт\.|
       пәтер\p{L}*|үй\p{L}*|apt\.?|ap\.|flat|bldg\.?|house)
    \s*№?\s*\#?\s*\d+[\p{L}\d/-]*
  }xiu

  STRICT_UNIT_MARKER = %r{
    (?<!\p{L})
    (?:дом|д\.|корп\.?|стр\.|лит\.|кв\.?|квартир\p{L}*|подъезд\p{L}*|под\.|этаж\p{L}*|эт\.|
       пәтер\p{L}*|үй\p{L}*|apt\.?|ap\.|flat|bldg\.?|house)
    \s*№?\s*\#?\s*\d+[\p{L}\d/-]*
  }xiu

  RESIDENTIAL_ADDRESS_SPAN = %r{
    (?<!\p{L})
    #{STREET_PREFIX}
    (?:\s+|(?<=\.)\s*)
    (?:#{STREET_HONORIFIC}\s+){0,2}
    (?:#{QUOTED_STREET_NAME}|[\p{L}\p{N}-]+(?:\s+[\p{L}\p{N}-]+){0,3})
    (?:
      (?:,?\s*#{UNIT_MARKER})+
      |
      (?:,\s*|\s+)№?\s*\d+[\p{L}\d/-]*(?:,?\s*#{UNIT_MARKER})*
    )
  }xiu

  STREET_DOCTOR_SPAN = /
    (?<!\p{L})
    #{STREET_PREFIX}
    (?:\s+|(?<=\.)\s*)
    (?:#{STREET_HONORIFIC}\s+){0,2}
    #{OPEN_QUOTE}?\s*
    (?:врач\p{L}*|доктор\p{L}*|дәрігер\p{L}*|doctor|dr\.?)\s+[\p{L}-]+
    \s*#{CLOSE_QUOTE}?
  /xiu

  KK_STREET_ADDRESS_SPAN = %r{
    (?<!\p{L})
    (?:#{QUOTED_STREET_NAME}\s+|(?:[\p{L}-]+\s+){1,3})
    (?:(?:ат\.?|атындағы)\s+)?
    (?:көшес\p{L}*|көш\.|даңғыл\p{L}*|даңғ\.)
    (?:(?:,?\s*№?\s*\d+[\p{L}\d/-]*(?:-?(?:үй|пәтер)\p{L}*)?)|(?:,?\s*(?:үй|пәтер|д\.?|кв\.?)\s*№?\s*\d+[\p{L}\d/-]*))*
  }xiu

  BARE_RESIDENTIAL_UNIT_SPAN = %r{
    (?:\A|[,;.!?\n:]\s*)
    (?:#{STREET_HONORIFIC}\s+){0,2}
    (?:#{QUOTED_STREET_NAME}|[\p{L}-]+(?:\s+[\p{L}-]+){0,3})
    (?:
      (?:,\s*|\s+)№?\s*\d+[\p{L}\d/-]*(?:,\s*|\s+)#{STRICT_UNIT_MARKER}
      |
      (?:,\s*|\s+)#{STRICT_UNIT_MARKER}
    )
    (?:,?\s*#{STRICT_UNIT_MARKER})*
  }xiu

  EN_STREET_ADDRESS_SPAN = %r{
    (?<!\p{L})
    \d+[\p{L}\d/-]*\s+(?:(?:dr\.?|doctor)\s+)?(?:[A-Za-z-]+\s+){1,3}
    (?:st\.?|street|ave\.?|avenue|rd\.?|road|blvd\.?|boulevard|ln\.?|lane)
    (?:,?\s*(?:apt\.?|ap\.|flat|unit|suite|ste\.?|fl\.?|floor)\s*\#?\s*\d+[\p{L}\d/-]*)?
    (?!\p{L})
  }xiu

  GENERIC_TOKENS = %w[
    филиал филиала филиале филиалу филиалов филиалы филиалына филиалға
    отделение отделения отделении бөлімше бөлімшесі
    branch branches address адрес адреса мекенжай
    ул улица улицы улице пр проспект проспекте мкр микрорайон жк дом д кв квартира
    на в к по у с из до от для при и или но а
    этот эта это эти ваш наш мой какой какая какие другой другая
    at on in to for by of the a an and or our your this that which any near
  ].to_set.freeze

  SOURCE_TAG_PREFIX = /\A(\[[^\]]+\]\s*)(.*)\z/

  class << self
    def home_address_intro?(text)
      cleaned = Captain::PromptClock.unstamped(text.to_s).squish
      cleaned.present? && cleaned.match?(HOME_ADDRESS_INTRO_TAIL)
    end

    def strip_home_addresses(text, continuation: false)
      cleaned = Captain::PromptClock.unstamped(text.to_s)
      return '' if cleaned.blank?

      cleaned = cleaned.sub(HOME_ADDRESS_CONTINUATION, ' ') if continuation
      cleaned = cleaned.gsub(HOME_ADDRESS_CLAUSE, ' ').gsub(KK_HOME_ADDRESS_CLAUSE, ' ')
      cleaned = strip_non_clinic_span(cleaned, LABELED_ADDRESS_CLAUSE)
      cleaned = strip_non_clinic_span(cleaned, RESIDENTIAL_ADDRESS_SPAN)
      cleaned = cleaned.gsub(STREET_DOCTOR_SPAN, ' ')
      cleaned = strip_non_clinic_span(cleaned, KK_STREET_ADDRESS_SPAN)
      cleaned = strip_non_clinic_span(cleaned, BARE_RESIDENTIAL_UNIT_SPAN, check_match_keyword: true)
      strip_non_clinic_span(cleaned, EN_STREET_ADDRESS_SPAN).squish
    end

    def for(account_id: nil, conversation: nil, known_branches: nil)
      return known_branches if known_branches.is_a?(self)

      raw_entries = known_branches.nil? ? load_account_branches(account_id: account_id, conversation: conversation) : Array(known_branches)
      new(raw_entries)
    end

    def load_account_branches(account_id: nil, conversation: nil)
      account = resolve_account(account_id: account_id, conversation: conversation)
      return [] if account.nil?

      configured_attribute_branches(account) +
        knowledge_location_branches(account.id) +
        organization_account_branches(account) +
        clinic_context_branches(account.captain_clinic_context)
    rescue StandardError
      []
    end

    def knowledge_location_branches(account_id, public_only: false)
      return [] unless defined?(Captain::KnowledgeNode)

      scope = Captain::KnowledgeNode.where(account_id: account_id, node_type: 'location')
      scope = scope.visibility_general if public_only
      scope.pluck(:canonical_name, :aliases, :attributes_data).filter_map do |canonical, aliases, attributes|
        contact_details = attributes.is_a?(Hash) ? attributes.slice('address', 'phone') : {}
        build_knowledge_location(canonical, aliases)&.merge(contact_details.symbolize_keys)
      end
    rescue StandardError
      []
    end

    private

    def resolve_account(account_id:, conversation:)
      conversation&.try(:account) || (Account.find_by(id: account_id) if account_id.present?)
    end

    def configured_attribute_branches(account)
      sources = [account.try(:settings), account.try(:custom_attributes), account.try(:internal_attributes)]
      sources.flat_map do |hash|
        next [] unless hash.is_a?(Hash)

        Array(hash['branches'] || hash[:branches]) + Array(hash['clinic_branches'] || hash[:clinic_branches])
      end
    end

    def build_knowledge_location(canonical, aliases)
      name = canonical.to_s.squish
      return if cabinet_or_blank?(name)

      { canonical: name, aliases: Array(aliases).map { |a| a.to_s.squish }.reject { |a| cabinet_or_blank?(a) } }
    end

    def cabinet_or_blank?(value)
      value.blank? || value.match?(CABINET_ONLY_PATTERN)
    end

    def organization_account_branches(account)
      org_id = account.try(:organization_id)
      return [] if org_id.blank?

      Account.where(organization_id: org_id).pluck(:name).compact_blank
    rescue StandardError
      []
    end

    def clinic_context_branches(text)
      return [] if text.blank?

      state = { in_section: false, found: [] }
      text.to_s.each_line { |raw_line| process_context_line(raw_line.strip, state) }
      state[:found]
    end

    def process_context_line(line, state)
      return state[:in_section] = false if line.blank?

      apply_section_line(line, state)
      state[:found].concat(extract_inline_context_branches(line))
    end

    def apply_section_line(line, state)
      if (match = line.match(BRANCH_SECTION_HEADER))
        state[:in_section] = true
        state[:found].concat(split_branch_list(match[1]))
      elsif state[:in_section] && (bullet = line.match(BULLET_LINE))
        state[:found].concat(extract_bullet_branch(bullet[1]))
      elsif state[:in_section] && line.match?(SECTION_BREAK_HEADER)
        state[:in_section] = false
      end
    end

    def split_branch_list(fragment)
      fragment.to_s.split(/[,;|]/).filter_map { |item| clean_branch_label(item) }
    end

    def extract_bullet_branch(item)
      primary = item.to_s.split(/\s*[(\[—–]|\s+-\s+/, 2).first
      label = clean_branch_label(primary)
      label ? [label] : []
    end

    def extract_inline_context_branches(line)
      CONTEXT_BRANCH_PATTERNS.flat_map { |pattern| line.scan(pattern).filter_map { |raw| clean_branch_label(raw) } }
    end

    def strip_non_clinic_span(text, pattern, check_match_keyword: false)
      text.gsub(pattern) do |match|
        pre = Regexp.last_match.pre_match.to_s
        next match if preserve_clinic_span?(pre, match, check_match_keyword: check_match_keyword)

        ' '
      end
    end

    def preserve_clinic_span?(pre, match, check_match_keyword:)
      return false if match.match?(RESIDENTIAL_UNIT_PATTERN)
      return true if pre.match?(CLINIC_CONTEXT_PREFIX)

      check_match_keyword && match.match?(CLINIC_KEYWORD_PATTERN)
    end

    def clean_branch_label(raw)
      raw.to_s.tr('«»"\'“”', ' ').sub(/\A[\s\-•*]+/, '').sub(/[\s.,;:!?]+\z/, '').squish.presence
    end
  end

  def initialize(raw_entries)
    @entries = build_entries(raw_entries)
  end

  def empty?
    @entries.empty?
  end

  def match_all(text)
    text_tokens = matchable_tokens(text)
    return [] if text_tokens.empty?

    collect_unique_matches(text_tokens)
  end

  def canonical_match(value)
    return nil if empty? || value.blank?

    prefix, body = split_source_tag(value.to_s.squish)
    matched = exact_canonical_match(body) || match_all(body).first
    return nil if matched.blank?

    prefix.present? ? "#{prefix}#{matched}" : matched
  end

  private

  def matchable_tokens(text)
    return [] if empty? || text.blank?

    scrubbed = strip_home_addresses(text)
    scrubbed.blank? ? [] : extract_match_tokens(scrubbed)
  end

  def collect_unique_matches(text_tokens)
    @entries.each_with_object([]) do |entry, matched|
      next unless entry_matches_tokens?(entry, text_tokens)
      next if matched.any? { |existing| same_branch?(existing, entry.canonical) }

      matched << entry.canonical
    end
  end

  def build_entries(raw_entries)
    seen = {}
    Array(raw_entries).each do |raw|
      canonical, aliases = unpack_raw_entry(raw)
      next if canonical.blank?

      token_sets = ([canonical] + aliases).filter_map { |label| meaningful_tokens(label).presence }.uniq
      next if token_sets.empty?

      merge_entry(seen, canonical, token_sets)
    end
    seen.values
  end

  def merge_entry(seen, canonical, token_sets)
    key = token_sets.first.join(' ')
    if seen.key?(key)
      seen[key].token_sets = (seen[key].token_sets + token_sets).uniq
    else
      seen[key] = Entry.new(canonical: canonical, token_sets: token_sets)
    end
  end

  def unpack_raw_entry(raw)
    return [raw.to_s.squish, []] unless raw.is_a?(Hash)

    attrs = raw.stringify_keys
    canonical = (attrs['canonical'] || attrs['name'] || attrs['title'] || attrs['label']).to_s.squish
    aliases = Array(attrs['aliases']).map { |a| a.to_s.squish }.compact_blank
    [canonical, aliases]
  end

  def exact_canonical_match(body)
    normalized = body.to_s.squish.downcase
    return nil if normalized.blank?

    @entries.find { |entry| entry.canonical.downcase == normalized }&.canonical
  end

  def strip_home_addresses(text)
    self.class.strip_home_addresses(text)
  end

  def entry_matches_tokens?(entry, text_tokens)
    entry.token_sets.any? do |required_tokens|
      required_tokens.all? { |req| text_tokens.any? { |tok| token_match?(req, tok) } }
    end
  end

  def token_match?(required, candidate)
    return true if required == candidate
    return false if required.length < 4 || candidate.length < 4

    stem_match?(required, candidate)
  end

  def stem_match?(required, candidate)
    req_stem = Llm::PiiNameLexicon.stem_word(required)
    return false if req_stem.length < 4

    req_stem == Llm::PiiNameLexicon.stem_word(candidate) ||
      (candidate.start_with?(req_stem) && candidate.length <= required.length + 3)
  end

  def meaningful_tokens(label)
    extract_match_tokens(label).reject { |tok| GENERIC_TOKENS.include?(tok) || tok.length < 3 || tok.match?(/\A\d+\z/) }
  end

  def extract_match_tokens(text)
    utf8_text = text.to_s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: '')
    utf8_text.scan(/[\p{L}\p{N}-]+/).map { |tok| Llm::PiiNameLexicon.normalize_word(tok) }.compact_blank.uniq
  end

  def same_branch?(left, right)
    left_key = meaningful_tokens(left).join(' ')
    right_key = meaningful_tokens(right).join(' ')
    left_key.present? && left_key == right_key
  end

  def split_source_tag(value)
    match = value.match(SOURCE_TAG_PREFIX)
    match ? [match[1], match[2]] : [nil, value]
  end
end
