# frozen_string_literal: true

require 'openssl'
require_relative 'pii_name_lexicon'
require_relative 'pii_shadow_auditor'

module Llm; end

# Reversible, tenant- and conversation-scoped server-side PII pseudonymization vault.
# Masks contact card full names (FIO), emails, and free-text/structured phone numbers into deterministic
# session tokens ([PII_NAME_XXXXXXXX], [PII_PHONE_XXXXXXXX], [PII_EMAIL_XXXXXXXX]) before prompts/payloads
# leave OneLink, while preserving clinic doctors, services, clinic KB phones/emails, prices, dates, times,
# and detokenizing back strictly inside the same (account_id, scope_id) for built-in tools and customer replies.
# rubocop:disable Metrics/ModuleLength, Metrics/CollectionLiteralLength
module Llm::PiiSessionPseudonymizer
  THREAD_KEY = :llm_pii_session_pseudonymizer_scope
  REDIS_KEY_PREFIX = 'pii_vault:v1'
  REDIS_TTL_SECONDS = 7.days.to_i
  WHITELIST_TTL_SECONDS = 300
  TOKEN_PATTERN = /\[PII_(NAME|PHONE|EMAIL)_([0-9A-F]{8})\]/
  REDACTED_PLACEHOLDER = '[СКРЫТО]'
  REDACTED_PHONE_PLACEHOLDER = '[ТЕЛЕФОН СКРЫТ]'
  REDACTED_EMAIL_PLACEHOLDER = '[EMAIL СКРЫТ]'

  RAW_TECHNICAL_PLACEHOLDER_PATTERN = /
    \[(?:REDACTED|IIN|PHONE|EMAIL|NAME|PII(?:_[A-Z0-9_]+)?)\] |
    \{\{\s*(?:PII_[A-Z0-9_]+|REDACTED|IIN)\s*\}\} |
    <\s*(?:PII_[A-Z0-9_]+|REDACTED|IIN)\s*>
  /xi

  PHONE_HSEP = "[ \t\u00A0().\u2010-\u2015-]"
  KZ_CIS_PHONE_PATTERN = /
    (?<![0-9A-Za-z_])
    (?:
      (?:\+7|8)#{PHONE_HSEP}*[79]\d{2} |
      7#{PHONE_HSEP}*7\d{2}
    )
    (?:
      #{PHONE_HSEP}*\d{3}#{PHONE_HSEP}*\d{2}#{PHONE_HSEP}*\d{2} |
      \d#{PHONE_HSEP}*\d{2}#{PHONE_HSEP}*\d{2}#{PHONE_HSEP}*\d{2}
    )
    (?!\d)
  /x
  KZ_LOCAL_TEN_DIGIT_PHONE_PATTERN = /
    (?<![0-9A-Za-z_+])
    \(?(?:70[0125678]|747|75[01]|76[0-4]|77[15678])\)?
    [ \t\u00A0.\u2010-\u2015-]*\d{3}
    [ \t\u00A0.\u2010-\u2015-]*\d{2}
    [ \t\u00A0.\u2010-\u2015-]*\d{2}
    (?!\d)
  /x
  INTL_PHONE_PATTERN = /
    (?<![0-9A-Za-z_])
    \+(?:996|998|992|993|994|374|375|380|90|971|1|44|49)
    #{PHONE_HSEP}*(?:\d#{PHONE_HSEP}*){8,12}\d
    (?!\d)
  /x
  ALL_PHONE_PATTERNS = [KZ_CIS_PHONE_PATTERN, INTL_PHONE_PATTERN, KZ_LOCAL_TEN_DIGIT_PHONE_PATTERN].freeze
  EMAIL_PATTERN = /
    (?<![A-Za-z0-9_%+-])
    [A-Za-z0-9_%+-][A-Za-z0-9._%+-]*
    @[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}
    (?![A-Za-z0-9_%+-]|\.[A-Za-z0-9])
  /x

  DOCTOR_CONTEXT_SUFFIX = /
    (?:\A|[^[:alpha:]])
    (?:к|у|врач[ауеом]*|доктор[ауеом]*|специалист[ауеом]*|профессор[ауеом]*|дәрігер[гедің]*|маман[ғадр]*|
       doctor|dr\.?|prof\.?|physician|specialist|
       [а-яёәіңғүұқөһ-]+(?:лог|певт|иатр|ург|ортопед|окулист|стоматолог|акушер|узист|массажист)[ауеом]*|лор[уаом]*)
    \s+\z
  /xiu

  STATIC_STOPWORDS = %w[
    узи мрт кт экг эхо ээг фгдс лор оак оам пцр ифа осмс гобмп иин жсн фио
    алматы астана шымкент караганда актобе тараз павлодар семей атырау костанай
    кызылорда уральск актау туркестан кокшетау талдыкорган петропавловск экибастуз
    темиртау рудный жанаозен казахстан республика область город улица проспект микрорайон
    здравствуйте добрый доброе доброго день вечер утро ночи привет салеметсиз сәлеметсіз
    қайырлы күн кеш таң спасибо рахмет пожалуйста подскажите скажите запишите запись
    клиника центр медицинский медцентр больница поликлиника отделение кабинет филиал
    доктор врач специалист терапевт педиатр гинеколог уролог невролог кардиолог хирург
    эндокринолог дерматолог офтальмолог окулист стоматолог ортопед травматолог
    гастроэнтеролог аллерголог онколог маммолог проктолог психиатр психолог логопед
    массажист медсестра администратор оператор менеджер консультант ассистент
    прием приём первичный повторный консультация осмотр анализ анализы кровь крови
    брюшной полости щитовидной железы малого таза молочных желез почек печени сердца
    каспи kaspi whatsapp telegram instagram medelement onelink google apple
    понедельник вторник среда четверг пятница суббота воскресенье
    январь февраль март апрель май июнь июль август сентябрь октябрь ноябрь декабрь
    января февраля марта апреля мая июня июля августа сентября октября ноября декабря
    сегодня завтра послезавтра вчера утром днем вечером срочно цена стоимость оплата
    good morning afternoon evening hello clinic doctor dr prof physician specialist can see me appointment thank thanks
    дәрігер дәрігерге дәрігердің дәрігері маман маманға мамандар емхана клиникаға
    жазылу жазылайын жазыңызшы ертең ертеңге бүгін кешке таңертең сәлем салем қалайсыз
    бала баланы балаға баламды қызымды ұлымды мен менің маған біз бізге сіз сізге
    болады қашан қанша теңге бағасы адрес мекенжай
    это можно нужно хочу хотела хотел прошу помогите записаться отмена отменить
    перенести перенесите проверьте ребенок ребёнок ребенка ребёнка муж мужа жена жены
    мама маму папа папу сын сына дочь дочку пациент пациента клиент клиента
    имя фамилия отчество аты тегі жөні на в к по за до от из со и а но
  ].to_set.freeze

  IGNORED_CONTACT_NAMES = [
    '[удалено]', 'удалено', 'unresolved medelement patient', 'unknown', 'гость', 'клиент', 'пациент'
  ].to_set.freeze

  @whitelist_cache = {}
  @whitelist_mutex = Mutex.new
  @seeded_pattern_cache = {}.freeze

  module_function

  def current_scope = Thread.current[THREAD_KEY]
  def active? = current_scope.present?
  def redaction_enabled? = true

  def clear_whitelist_cache!
    @whitelist_mutex.synchronize { @whitelist_cache.clear }
  end

  def with_session_scope(account_id:, scope_id:, conversation: nil, contact: nil, &)
    return yield if account_id.blank? || scope_id.blank?

    Llm::IinTokenVault.with_scope(account_id: account_id, scope_id: scope_id) do
      with_scope(account_id: account_id, scope_id: scope_id, conversation: conversation, contact: contact, &)
    end
  end

  def with_scope(account_id:, scope_id:, conversation: nil, contact: nil, &)
    return yield if account_id.blank? || scope_id.blank?

    previous = Thread.current[THREAD_KEY]
    return reuse_existing_scope(previous, conversation, contact, &) if same_scope?(previous, account_id, scope_id)

    activate_new_scope(previous, account_id, scope_id, conversation, contact, &)
  end

  def reuse_existing_scope(scope, conversation, contact)
    seed_scope!(scope, conversation: conversation, contact: contact) if conversation || contact
    yield
  end

  def activate_new_scope(previous, account_id, scope_id, conversation, contact)
    Thread.current[THREAD_KEY] = build_scope(
      account_id: account_id.to_i, scope_id: scope_id.to_s, conversation: conversation, contact: contact
    )
    yield
  ensure
    Thread.current[THREAD_KEY] = previous
  end

  def snapshot_scope
    scope = current_scope
    return nil if scope.blank?

    {
      account_id: scope[:account_id],
      scope_id: scope[:scope_id],
      memory: scope[:memory].dup,
      whitelist: scope[:whitelist],
      seeded_names: scope[:seeded_names].dup,
      seeded_phones: scope[:seeded_phones].dup,
      seeded_emails: scope[:seeded_emails].dup,
      clinic_phones: scope[:clinic_phones].dup,
      clinic_emails: scope[:clinic_emails].dup
    }
  end

  def adopt_scope(snapshot)
    return yield if snapshot.blank?

    previous = Thread.current[THREAD_KEY]
    Thread.current[THREAD_KEY] = restore_scope_from_snapshot(snapshot)
    yield
  ensure
    Thread.current[THREAD_KEY] = previous if snapshot.present?
  end

  def register_clinic_phones!(text)
    return unless active? && text.is_a?(String) && text.present?

    scope = current_scope
    extract_canonical_phones(text).each { |phone| scope[:clinic_phones] << phone }
  end

  def register_clinic_emails!(text)
    return unless active? && text.is_a?(String) && text.present?

    scope = current_scope
    extract_canonical_emails(text).each { |email| scope[:clinic_emails] << email }
  end

  def register_clinic_contacts!(text)
    register_clinic_phones!(text)
    register_clinic_emails!(text)
  end

  def tokenize_name(raw_value)
    cleaned = raw_value.to_s.squish
    return raw_value if !active? || cleaned.blank? || IGNORED_CONTACT_NAMES.include?(cleaned.downcase)
    return raw_value if cleaned.include?('[PII_') || cleaned.include?('[IIN_')

    register_token('NAME', normalize_name_key(cleaned), cleaned)
  end

  def tokenize_phone(raw_value)
    cleaned = raw_value.to_s.strip
    return raw_value if !active? || cleaned.blank? || cleaned.include?('[PII_')

    canonical = canonical_phone(cleaned)
    return raw_value if canonical.blank? || clinic_phone?(current_scope, canonical)

    register_token('PHONE', canonical, canonical)
  end

  def tokenize_email(raw_value)
    cleaned = raw_value.to_s.strip
    return raw_value if !active? || cleaned.blank? || cleaned.include?('[PII_')

    canonical = canonical_email(cleaned)
    return raw_value if canonical.blank? || clinic_email?(current_scope, canonical)

    register_token('EMAIL', canonical, canonical)
  end

  def mask_text(text)
    return text unless active? && text.is_a?(String) && text.present?

    scope = current_scope
    out = mask_phones(text, scope)
    out = mask_emails(out, scope)
    masked = mask_seeded_names(out, scope)
    Llm::PiiShadowAuditor.record_mask_pass!(text, masked, account_id: scope[:account_id]) if defined?(Llm::PiiShadowAuditor)
    masked
  end

  def redact_text_stateless(text, account_id: nil)
    return text unless text.is_a?(String) && text.present?

    whitelist = account_id.present? ? clinic_whitelist_for(account_id.to_i) : empty_whitelist
    out = replace_phones(text, whitelist[:clinic_phones]) { REDACTED_PHONE_PLACEHOLDER }
    replace_emails(out, whitelist[:clinic_emails]) { REDACTED_EMAIL_PLACEHOLDER }
  end

  def unmask_text(text)
    return text unless active? && text.is_a?(String) && text.include?('[PII_')

    scope = current_scope
    s_key = scope_key(scope)
    text.gsub(TOKEN_PATTERN) do |full|
      kind = Regexp.last_match(1)
      token_id = Regexp.last_match(2)
      resolve_token(scope, s_key, kind, token_id) || full
    end
  end

  def unmask_customer_text(text)
    return text unless text.is_a?(String)

    unmasked = active? && text.include?('[PII_') ? unmask_text(text) : text
    stripped = strip_tokens(unmasked, REDACTED_PLACEHOLDER)
    scrub_technical_placeholders(stripped)
  end

  def scrub_technical_placeholders(text)
    return text unless text.is_a?(String) && text.match?(RAW_TECHNICAL_PLACEHOLDER_PATTERN)

    text.gsub(RAW_TECHNICAL_PLACEHOLDER_PATTERN, '')
        .gsub(/[ \t]{2,}/, ' ')
        .gsub(/[ \t]+([,.;:!?])/, '\1')
        .strip
  end

  def unmask_deep(value)
    return value unless active?

    case value
    when String then unmask_text(value)
    when Array then value.map { |item| unmask_deep(item) }
    when Hash then value.transform_values { |item| unmask_deep(item) }
    else value
    end
  end

  def strip_tokens(text, replacement = REDACTED_PLACEHOLDER)
    text.is_a?(String) && text.include?('[PII_') ? text.gsub(TOKEN_PATTERN, replacement) : text
  end

  def purge_scope!(account_id:, scope_id:)
    return 0 if account_id.blank? || scope_id.blank? || !defined?(Redis::Alfred)

    pattern = "#{REDIS_KEY_PREFIX}:#{scope_digest("acct:#{account_id.to_i}:#{scope_id}")}:*"
    keys = []
    Redis::Alfred.scan_each(match: pattern) { |key| keys << key }
    keys.sum { |key| Redis::Alfred.delete(key).to_i }
  rescue StandardError
    0
  end

  def phone_like_value?(value)
    return false unless value.is_a?(String) || value.is_a?(Integer)

    canonical_phone(value.to_s).present?
  end

  def email_like_value?(value)
    value.is_a?(String) && canonical_email(value).present?
  end

  def clinic_phone_value?(value, account_id: nil)
    canonical = canonical_phone(value.to_s)
    return false if canonical.blank?
    return clinic_phone?(current_scope, canonical) if active?

    account_id.present? && clinic_whitelist_for(account_id.to_i)[:clinic_phones].include?(canonical)
  end

  def clinic_email_value?(value, account_id: nil)
    canonical = canonical_email(value.to_s)
    return false if canonical.blank?
    return clinic_email?(current_scope, canonical) if active?

    account_id.present? && clinic_whitelist_for(account_id.to_i)[:clinic_emails].include?(canonical)
  end

  def clinic_doctor_name?(value, account_id: nil)
    words = value.to_s.scan(/[[:alpha:]-]{2,}/)
    return false if words.empty?

    whitelist = if active?
                  current_scope[:whitelist]
                elsif account_id.present?
                  clinic_whitelist_for(account_id.to_i)
                else
                  empty_whitelist
                end
    matches_clinic_doctor?(words, whitelist)
  end

  def restore_scope_from_snapshot(snapshot)
    {
      account_id: snapshot[:account_id],
      scope_id: snapshot[:scope_id],
      memory: snapshot[:memory].dup,
      whitelist: snapshot[:whitelist] || empty_whitelist,
      seeded_names: Array(snapshot[:seeded_names]).dup,
      seeded_phones: Array(snapshot[:seeded_phones]).dup,
      seeded_emails: Array(snapshot[:seeded_emails]).dup,
      clinic_phones: Set.new(snapshot[:clinic_phones]),
      clinic_emails: Set.new(snapshot[:clinic_emails])
    }
  end

  def build_scope(account_id:, scope_id:, conversation:, contact:)
    scope = {
      account_id: account_id,
      scope_id: scope_id,
      memory: {},
      whitelist: clinic_whitelist_for(account_id),
      seeded_names: [],
      seeded_phones: [],
      seeded_emails: [],
      clinic_phones: Set.new,
      clinic_emails: Set.new
    }
    seed_scope!(scope, conversation: conversation, contact: contact)
    scope
  end

  def seed_scope!(scope, conversation: nil, contact: nil)
    seed_contacts_list!(scope, [contact, conversation&.try(:contact)])
    seed_conversation_appointments!(scope, conversation) if conversation.respond_to?(:scheduling_appointments)
    finalize_seeded_lists!(scope)
  rescue StandardError
    scope
  end

  def seed_contacts_list!(scope, raw_contacts)
    raw_contacts.compact.uniq { |item| item.try(:id) || item.object_id }.each { |item| seed_contact!(scope, item) }
  end

  def finalize_seeded_lists!(scope)
    scope[:seeded_names] = scope[:seeded_names].uniq.sort_by { |n| -n.length }
    scope[:seeded_phones] = scope[:seeded_phones].uniq.sort_by { |p| -p.length }
    scope[:seeded_emails] = scope[:seeded_emails].uniq.sort_by { |e| -e.length }
  end

  def seed_contact!(scope, contact)
    seed_contact_phones!(scope, contact)
    seed_contact_emails!(scope, contact)
    seed_contact_names!(scope, contact)
  end

  def seed_contact_phones!(scope, contact)
    seed_phone_candidate!(scope, contact.try(:phone_number))
    Array(contact.try(:custom_attributes).to_h['secondary_phones']).each { |p| seed_phone_candidate!(scope, p) }
    return unless defined?(ContactPhone) && contact.try(:id).present?

    ContactPhone.where(contact_id: contact.id).pluck(:phone_number).each { |p| seed_phone_candidate!(scope, p) }
  end

  def seed_contact_emails!(scope, contact)
    seed_email_candidate!(scope, contact.try(:email))
  end

  def seed_contact_names!(scope, contact)
    parts = extract_contact_name_parts(contact)
    contact_name_variants(parts).each { |phrase| seed_name_candidate!(scope, phrase, allow_single: true) }
    parts.each_value do |part|
      seed_name_candidate!(scope, part, allow_single: true)
      part.scan(/[[:alpha:]-]+/).each { |word| seed_name_candidate!(scope, word, allow_single: true) }
    end
  end

  def extract_contact_name_parts(contact)
    attrs = contact.try(:custom_attributes).to_h
    {
      first: contact.try(:name).to_s.squish,
      last: contact.try(:last_name).to_s.squish,
      middle: contact.try(:middle_name).to_s.squish,
      med_first: attrs['medelement_first_name'].to_s.squish,
      med_last: attrs['medelement_last_name'].to_s.squish
    }
  end

  def contact_name_variants(parts)
    [
      [parts[:last], parts[:first], parts[:middle]].compact_blank.join(' '),
      [parts[:first], parts[:last], parts[:middle]].compact_blank.join(' '),
      [parts[:first], parts[:last]].compact_blank.join(' '),
      [parts[:last], parts[:first]].compact_blank.join(' '),
      [parts[:med_last], parts[:med_first]].compact_blank.join(' '),
      [parts[:med_first], parts[:med_last]].compact_blank.join(' ')
    ]
  end

  def seed_conversation_appointments!(scope, conversation)
    conversation.scheduling_appointments.limit(10).pluck(
      :client_name, :client_first_name, :client_last_name, :client_middle_name, :client_phone
    ).each do |c_name, c_first, c_last, c_mid, c_phone|
      seed_phone_candidate!(scope, c_phone)
      [c_name, [c_last, c_first, c_mid].compact_blank.join(' '), c_first, c_last].each do |candidate|
        seed_name_candidate!(scope, candidate, allow_single: true)
      end
    end
  end

  def seed_phone_candidate!(scope, raw_phone)
    canonical = canonical_phone(raw_phone)
    return if canonical.blank? || clinic_phone?(scope, canonical)

    register_in_scope(scope, 'PHONE', canonical, canonical)
    scope[:seeded_phones] << canonical
    raw_clean = raw_phone.to_s.strip
    scope[:seeded_phones] << raw_clean if raw_clean.length >= 10
  end

  def seed_email_candidate!(scope, raw_email)
    canonical = canonical_email(raw_email)
    return if canonical.blank? || clinic_email?(scope, canonical)

    register_in_scope(scope, 'EMAIL', canonical, canonical)
    scope[:seeded_emails] << canonical
  end

  def seed_name_candidate!(scope, raw_name, allow_single: false)
    cleaned = raw_name.to_s.squish
    return if invalid_seeded_name_string?(cleaned)

    words = cleaned.scan(/[[:alpha:]-]+/)
    return unless seedable_name_words?(words, scope[:whitelist], allow_single: allow_single)

    register_in_scope(scope, 'NAME', normalize_name_key(cleaned), cleaned)
    scope[:seeded_names] << cleaned
  end

  def invalid_seeded_name_string?(cleaned)
    cleaned.length < 3 || IGNORED_CONTACT_NAMES.include?(cleaned.downcase) ||
      cleaned.match?(/\d/) || cleaned.include?('[PII_') || cleaned.include?('[IIN_')
  end

  def seedable_name_words?(words, whitelist, allow_single:)
    return false if words.size < (allow_single ? 1 : 2)
    return seedable_single_word?(words.first, whitelist) if words.one?

    !words.all? { |w| stopword_or_service_word?(w, whitelist) } && !matches_clinic_doctor?(words, whitelist)
  end

  def seedable_single_word?(word, whitelist)
    word.length >= 3 && !stopword_or_service_word?(word, whitelist) && !whitelisted_word?(word, whitelist)
  end

  def mask_phones(text, scope)
    out = text.dup
    scope[:seeded_phones].each do |seeded_phone|
      next unless out.include?(seeded_phone)

      canonical = canonical_phone(seeded_phone)
      next if canonical.blank? || clinic_phone?(scope, canonical)

      token = register_in_scope(scope, 'PHONE', canonical, canonical)
      out.gsub!(/(?<!\d)#{Regexp.escape(seeded_phone)}(?!\d)/, token)
    end
    replace_phones(out, all_clinic_phones(scope)) { |canonical| register_in_scope(scope, 'PHONE', canonical, canonical) }
  end

  def replace_phones(text, clinic_phones)
    ALL_PHONE_PATTERNS.reduce(text) do |acc, pattern|
      acc.gsub(pattern) do |match|
        canonical = canonical_phone(match)
        next match if canonical.blank? || clinic_phones.include?(canonical)

        yield(canonical)
      end
    end
  end

  def mask_emails(text, scope)
    replace_emails(text, all_clinic_emails(scope)) { |canonical| register_in_scope(scope, 'EMAIL', canonical, canonical) }
  end

  def replace_emails(text, clinic_emails)
    return text unless text.include?('@')

    text.gsub(EMAIL_PATTERN) do |match|
      canonical = canonical_email(match)
      next match if canonical.blank? || clinic_emails.include?(canonical)

      yield(canonical)
    end
  end

  def mask_seeded_names(text, scope)
    return text if scope[:seeded_names].empty?

    out = text.dup
    scope[:seeded_names].each do |seeded|
      pattern = seeded_name_pattern(seeded)
      next unless out.match?(pattern)

      out = out.gsub(pattern) do |matched|
        m = Regexp.last_match
        if doctor_context?(m.pre_match.last(32)) || part_of_clinic_doctor_mention?(m.pre_match, matched, m.post_match, scope[:whitelist])
          matched
        else
          register_in_scope(scope, 'NAME', normalize_name_key(seeded), seeded)
        end
      end
    end
    out
  end

  def seeded_name_pattern(seeded)
    words = seeded.scan(/[[:alpha:]-]+/)
    if words.empty?
      /(?<![[:alpha:]])#{Regexp.escape(seeded)}(?![[:alpha:]])/iu
    else
      flex_parts = words.map do |w|
        stem = Llm::PiiNameLexicon.stem_word(normalize_word(w))
        stem.length >= 3 ? "#{Regexp.escape(stem)}[[:alpha:]]{0,4}" : Regexp.escape(w)
      end
      /(?<![[:alpha:]\[])#{flex_parts.join('[ \t\u00A0]+')}(?![[:alpha:]\]])/iu
    end
  end

  def part_of_clinic_doctor_mention?(pre_match, matched, post_match, whitelist)
    return false unless whitelist.is_a?(Hash) && whitelist[:doctor_sets].present?

    before_words = pre_match.to_s.split(/[\r\n,.!?;:()\[\]{}]+/).last.to_s.scan(/[[:alpha:]-]{2,}/).last(2)
    matched_words = matched.to_s.scan(/[[:alpha:]-]{2,}/)
    after_words = post_match.to_s.split(/[\r\n,.!?;:()\[\]{}]+/).first.to_s.scan(/[[:alpha:]-]{2,}/).first(2)
    matches_clinic_doctor?(before_words + matched_words + after_words, whitelist)
  end

  def doctor_context?(prefix)
    prefix.to_s.match?(DOCTOR_CONTEXT_SUFFIX)
  end

  def stopword_or_service_word?(word, whitelist)
    norm = normalize_word(word)
    return true if norm.length < 2
    return true if STATIC_STOPWORDS.include?(norm) || STATIC_STOPWORDS.include?(word_stem(norm))

    service_words = whitelist.is_a?(Hash) ? whitelist[:service_words] : whitelist
    word_in_set?(norm, service_words)
  end

  def matches_clinic_doctor?(words, whitelist)
    return false unless whitelist.is_a?(Hash)

    Array(whitelist[:doctor_sets]).any? do |doc_entry|
      required = [doc_entry[:word_count], 2].min
      required.positive? && words.count { |w| word_in_set?(normalize_word(w), doc_entry[:terms]) } >= required
    end
  end

  def whitelisted_word?(word, whitelist)
    return false if whitelist.blank?

    norm = normalize_word(word)
    all_words = whitelist.is_a?(Hash) ? whitelist[:all_words] : whitelist
    word_in_set?(norm, all_words)
  end

  def word_in_set?(norm, set)
    set.present? && (set.include?(norm) || set.include?(word_stem(norm)))
  end

  def all_clinic_phones(scope)
    base = scope[:whitelist][:clinic_phones]
    scope[:clinic_phones].empty? ? base : (base | scope[:clinic_phones])
  end

  def all_clinic_emails(scope)
    base = scope[:whitelist][:clinic_emails]
    scope[:clinic_emails].empty? ? base : (base | scope[:clinic_emails])
  end

  def clinic_phone?(scope, canonical)
    scope[:clinic_phones].include?(canonical) || scope[:whitelist][:clinic_phones].include?(canonical)
  end

  def clinic_email?(scope, canonical)
    scope[:clinic_emails].include?(canonical) || scope[:whitelist][:clinic_emails].include?(canonical)
  end

  def empty_whitelist
    {
      service_words: Set.new.freeze,
      doctor_sets: [].freeze,
      all_words: Set.new.freeze,
      clinic_phones: Set.new.freeze,
      clinic_emails: Set.new.freeze
    }.freeze
  end

  def clinic_whitelist_for(account_id)
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @whitelist_mutex.synchronize do
      cached = @whitelist_cache[account_id]
      return cached[:data] if cached && cached[:expires_at] > now
    end

    data = load_clinic_whitelist(account_id)
    @whitelist_mutex.synchronize do
      @whitelist_cache[account_id] = { data: data, expires_at: now + WHITELIST_TTL_SECONDS }
    end
    data
  rescue StandardError
    empty_whitelist
  end

  def load_clinic_whitelist(account_id)
    service_words = Set.new
    fetch_clinic_non_doctor_names(account_id).each { |entry| add_whitelist_words!(service_words, entry) }
    doctor_sets = build_doctor_whitelist_sets(account_id)
    all_words = (service_words + doctor_sets.flat_map { |d| d[:terms].to_a }).to_set
    clinic_phones, clinic_emails = extract_clinic_contacts(account_id)
    {
      service_words: service_words.freeze,
      doctor_sets: doctor_sets.freeze,
      all_words: all_words.freeze,
      clinic_phones: clinic_phones.freeze,
      clinic_emails: clinic_emails.freeze
    }.freeze
  end

  def extract_clinic_contacts(account_id)
    phones = Set.new
    emails = Set.new
    fetch_clinic_contact_texts(account_id).each do |chunk|
      extract_canonical_phones(chunk).each { |p| phones << p }
      extract_canonical_emails(chunk).each { |e| emails << e }
    end
    [phones, emails]
  end

  def fetch_clinic_contact_texts(account_id)
    texts = []
    append_account_and_assistant_texts!(texts, account_id)
    append_kb_texts!(texts, account_id)
    append_channel_phone_texts!(texts, account_id)
    texts
  end

  def append_account_and_assistant_texts!(texts, account_id)
    if defined?(Account)
      attrs = Account.where(id: account_id).pick(:custom_attributes)
      texts << attrs['captain_clinic_context'].to_s if attrs.is_a?(Hash) && attrs['captain_clinic_context'].present?
    end
    return unless defined?(Captain::Assistant)

    Captain::Assistant.where(account_id: account_id).pluck(:description, :config, :response_guidelines, :guardrails).each do |row|
      row.each { |item| collect_text_leaves!(texts, item) }
    end
  end

  def append_kb_texts!(texts, account_id)
    if defined?(Captain::AssistantResponse)
      Captain::AssistantResponse.where(account_id: account_id).approved.limit(200).pluck(:answer).each { |a| texts << a.to_s if a.present? }
    end
    return unless defined?(Captain::Document)

    Captain::Document.where(account_id: account_id).limit(100).pluck(:content).each { |c| texts << c.to_s if c.present? }
  end

  def append_channel_phone_texts!(texts, account_id)
    texts.concat(Channel::Whatsapp.where(account_id: account_id).pluck(:phone_number).compact_blank) if defined?(Channel::Whatsapp)
    texts.concat(Channel::WhatsappWeb.where(account_id: account_id).pluck(:phone_number).compact_blank) if defined?(Channel::WhatsappWeb)
    return unless defined?(Telephony::NumberBinding)

    Telephony::NumberBinding.where(account_id: account_id).pluck(:phone_number, :display_phone_number, :ingress_number).flatten.each do |num|
      texts << num.to_s if num.present?
    end
  end

  def collect_text_leaves!(texts, value)
    case value
    when String then texts << value if value.present?
    when Array then value.each { |item| collect_text_leaves!(texts, item) }
    when Hash then value.each_value { |item| collect_text_leaves!(texts, item) }
    end
  end

  def extract_canonical_phones(text)
    return [] unless text.is_a?(String) && text.present?

    ALL_PHONE_PATTERNS.flat_map { |pat| text.scan(pat) }.filter_map { |raw| canonical_phone(raw) }.uniq
  end

  def extract_canonical_emails(text)
    return [] unless text.is_a?(String) && text.include?('@')

    text.scan(EMAIL_PATTERN).filter_map { |raw| canonical_email(raw) }.uniq
  end

  def fetch_clinic_non_doctor_names(account_id)
    names = []
    names << Account.where(id: account_id).pick(:name) if defined?(Account)
    names.concat(Scheduling::Service.where(account_id: account_id).pluck(:name)) if defined?(Scheduling::Service)
    names.concat(Captain::Assistant.where(account_id: account_id).pluck(:name)) if defined?(Captain::Assistant)
    names.compact_blank
  end

  def build_doctor_whitelist_sets(account_id)
    return [] unless defined?(Scheduling::Resource)

    Scheduling::Resource.where(account_id: account_id).pluck(:name).compact_blank.filter_map do |doc_name|
      raw_tokens = doc_name.to_s.scan(/[[:alpha:]]{2,}/)
      next if raw_tokens.empty?

      terms = Set.new
      add_whitelist_words!(terms, doc_name)
      { word_count: raw_tokens.size, terms: terms.freeze }.freeze
    end
  end

  def add_whitelist_words!(words, entry)
    entry.to_s.scan(/[[:alpha:]]{2,}/).each do |word|
      norm = normalize_word(word)
      words << norm
      stem = word_stem(norm)
      words << stem if stem.length >= 4
    end
  end

  def normalize_word(word)
    word.to_s.unicode_normalize(:nfkc).downcase
  end

  def word_stem(norm_word)
    return norm_word if norm_word.length < 5

    norm_word.sub(/(?:овой|евой|иной|ому|ему|ой|ей|ом|ем|ами|ями|ах|ях|у|ю|а|я|е|ы|и)\z/u, '')
  end

  def normalize_name_key(value)
    value.to_s.unicode_normalize(:nfkc).squish.downcase
  end

  def canonical_email(raw_value)
    str = raw_value.to_s.strip.downcase
    str.match?(/\A[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}\z/) ? str : nil
  end

  def canonical_phone(raw_value)
    str = raw_value.to_s.strip
    return nil if str.blank?

    digits = str.gsub(/\D/, '')
    return "+7#{digits[1..]}" if kz_cis_eleven_digit_phone?(digits)
    return "+7#{digits}" if kz_ten_digit_phone?(digits)
    return "+#{digits}" if str.start_with?('+') && digits.length.between?(10, 15)

    normalize_via_contact_phone_normalizer(str, digits)
  rescue StandardError
    nil
  end

  def kz_cis_eleven_digit_phone?(digits)
    digits.length == 11 && digits.start_with?('77', '87', '79', '89')
  end

  def kz_ten_digit_phone?(digits)
    digits.length == 10 && digits.match?(/\A(?:70[0125678]|747|75[01]|76[0-4]|77[15678])\d{7}\z/)
  end

  def normalize_via_contact_phone_normalizer(str, digits)
    return nil unless defined?(Contacts::PhoneNumberNormalizer) && digits.length.between?(10, 15)

    normalized = Contacts::PhoneNumberNormalizer.normalize(str)
    normalized if normalized.present? && normalized.start_with?('+')
  end

  def register_token(kind, canonical_key, original_value)
    register_in_scope(current_scope, kind, canonical_key, original_value)
  end

  def register_in_scope(scope, kind, canonical_key, original_value)
    s_key = scope_key(scope)
    token_id = hmac_token_id(s_key, kind, canonical_key)
    compound_id = "#{kind}:#{token_id}"
    unless scope[:memory].key?(compound_id)
      scope[:memory][compound_id] = original_value
      write_redis_entry(s_key, kind, token_id, original_value)
    end
    "[PII_#{kind}_#{token_id}]"
  end

  def same_scope?(previous, account_id, scope_id)
    previous.present? && previous[:account_id] == account_id.to_i && previous[:scope_id] == scope_id.to_s
  end

  def scope_key(scope) = "acct:#{scope[:account_id]}:#{scope[:scope_id]}"

  def hmac_token_id(s_key, kind, canonical_key)
    OpenSSL::HMAC.hexdigest('SHA256', secret_material, "pii_token:v1:#{s_key}:#{kind}:#{canonical_key}")[0, 8].upcase
  end

  def scope_digest(s_key)
    OpenSSL::HMAC.hexdigest('SHA256', secret_material, "pii_scope:v1:#{s_key}")[0, 24]
  end

  def redis_key(s_key, kind, token_id)
    "#{REDIS_KEY_PREFIX}:#{scope_digest(s_key)}:#{kind}:#{token_id}"
  end

  def secret_material
    key = Rails.application.secret_key_base.to_s
    return key if key.present?
    raise 'Rails.application.secret_key_base is required for Llm::PiiSessionPseudonymizer' if Rails.env.production?

    'onelink-nonprod-pii-session-pseudonymizer-key'
  end

  def encryptor_for(s_key)
    key = OpenSSL::HMAC.digest('SHA256', secret_material, "pii_vault_enc:v1:#{s_key}")
    ActiveSupport::MessageEncryptor.new(key, cipher: 'aes-256-gcm')
  end

  def write_redis_entry(s_key, kind, token_id, value)
    return unless defined?(Redis::Alfred)

    encrypted = encryptor_for(s_key).encrypt_and_sign(value.to_s, purpose: "#{s_key}:#{kind}:#{token_id}")
    Redis::Alfred.set(redis_key(s_key, kind, token_id), encrypted, ex: REDIS_TTL_SECONDS)
  rescue StandardError
    nil
  end

  def resolve_token(scope, s_key, kind, token_id)
    compound_id = "#{kind}:#{token_id}"
    scope[:memory][compound_id] || read_redis_entry(scope, s_key, kind, token_id)
  end

  def read_redis_entry(scope, s_key, kind, token_id)
    return nil unless defined?(Redis::Alfred)

    encrypted = Redis::Alfred.get(redis_key(s_key, kind, token_id))
    return nil if encrypted.blank?

    decrypted = encryptor_for(s_key).decrypt_and_verify(encrypted, purpose: "#{s_key}:#{kind}:#{token_id}")
    decrypted.is_a?(String) && decrypted.present? ? (scope[:memory]["#{kind}:#{token_id}"] = decrypted) : nil
  rescue StandardError
    nil
  end

  private_class_method :restore_scope_from_snapshot, :build_scope, :seed_scope!, :seed_contacts_list!,
                       :finalize_seeded_lists!, :seed_contact!, :seed_contact_phones!, :seed_contact_emails!,
                       :seed_contact_names!, :extract_contact_name_parts, :contact_name_variants,
                       :seed_conversation_appointments!, :seed_phone_candidate!, :seed_email_candidate!,
                       :seed_name_candidate!, :invalid_seeded_name_string?, :seedable_name_words?,
                       :seedable_single_word?, :mask_phones, :replace_phones, :mask_emails, :replace_emails,
                       :mask_seeded_names, :seeded_name_pattern, :part_of_clinic_doctor_mention?,
                       :doctor_context?, :stopword_or_service_word?, :matches_clinic_doctor?,
                       :whitelisted_word?, :word_in_set?, :all_clinic_phones, :all_clinic_emails,
                       :clinic_phone?, :clinic_email?, :empty_whitelist, :clinic_whitelist_for,
                       :load_clinic_whitelist, :extract_clinic_contacts, :fetch_clinic_contact_texts,
                       :append_account_and_assistant_texts!, :append_kb_texts!, :append_channel_phone_texts!,
                       :collect_text_leaves!, :extract_canonical_phones, :extract_canonical_emails,
                       :fetch_clinic_non_doctor_names, :build_doctor_whitelist_sets, :add_whitelist_words!,
                       :normalize_word, :word_stem, :normalize_name_key, :canonical_email, :canonical_phone,
                       :kz_cis_eleven_digit_phone?, :kz_ten_digit_phone?, :normalize_via_contact_phone_normalizer,
                       :register_token, :register_in_scope, :same_scope?, :scope_key, :hmac_token_id,
                       :scope_digest, :redis_key, :secret_material, :encryptor_for, :write_redis_entry,
                       :resolve_token, :read_redis_entry
end
# rubocop:enable Metrics/ModuleLength, Metrics/CollectionLiteralLength
