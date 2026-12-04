# frozen_string_literal: true

class Captain::Conversation::CrossInboxCampaignFilter
  UNICODE_TRIM_REGEX = /\A[#{Regexp.escape(Message::UNICODE_WHITESPACE_CHARS)}]+|[#{Regexp.escape(Message::UNICODE_WHITESPACE_CHARS)}]+\z/
  RULE_KEYS = %i[
    any_lang_any_ns any_lang_exact_ns any_lang_wildcard_ns any_lang_excluded_ns
    exact_lang_any_ns exact_lang_exact_ns exact_lang_wildcard_ns exact_lang_excluded_ns
  ].freeze

  def self.call(scope, conversation: nil, inbox_id: nil) = new(scope, conversation: conversation, inbox_id: inbox_id).call

  def initialize(scope, conversation: nil, inbox_id: nil)
    @scope = scope
    @conversation = conversation
    @inbox_id = inbox_id.presence || conversation&.inbox_id
  end

  def call
    return @scope if @inbox_id.blank?

    @scope.where(Arel.sql(exclusion_sql(whatsapp_catalog_marketing_rules)))
  end

  private

  def exclusion_sql(catalog_rules)
    table = Message.connection.quote_table_name(Message.table_name)
    outgoing_type = Message.message_types[:outgoing].to_i
    "(#{table}.inbox_id = #{@inbox_id.to_i} OR #{table}.message_type <> #{outgoing_type} " \
      "OR NOT COALESCE((#{broadcast_subquery_sql(table, catalog_rules)}), FALSE))"
  end

  def broadcast_subquery_sql(table, catalog_rules)
    predicate = broadcast_predicate_sql(table, catalog_rules)
    joins = [attrs_subquery_sql, parsed_lateral_sql]
    joins << template_lateral_sql if catalog_rules.present?
    "SELECT (#{predicate}) FROM #{joins.join(' CROSS JOIN LATERAL ')}"
  end

  def attrs_subquery_sql
    add_sql = Message.attributes_json_object_sql('additional_attributes', Message.table_name)
    cnt_sql = Message.attributes_json_object_sql('content_attributes', Message.table_name)
    "(SELECT #{add_sql} AS add_j, #{cnt_sql} AS cnt_j OFFSET 0) AS a"
  end

  def parsed_lateral_sql
    add_tpl = Message.json_object_sql("(a.add_j -> 'template_params')")
    cnt_tpl = Message.json_object_sql("(a.cnt_j -> 'template_params')")
    "(SELECT #{add_tpl} AS add_tpl, #{cnt_tpl} AS cnt_tpl, #{whatsapp_delivery_pricing_category_sql('a.cnt_j')} AS delivery_cat OFFSET 0) AS p"
  end

  def template_lateral_sql
    ws = Message::UNICODE_WHITESPACE_SQL
    chosen = "CASE WHEN BTRIM(COALESCE(p.add_tpl ->> 'name', ''), #{ws}) <> '' THEN p.add_tpl ELSE p.cnt_tpl END"
    "(SELECT LOWER(BTRIM(COALESCE(c.tpl ->> 'name', ''), #{ws})) AS tpl_name, " \
      "LOWER(REPLACE(COALESCE(NULLIF(BTRIM(COALESCE(c.tpl ->> 'language', ''), #{ws}), ''), " \
      "BTRIM(COALESCE(c.tpl ->> 'language_code', ''), #{ws})), '-', '_')) AS tpl_lang, " \
      "BTRIM(COALESCE(c.tpl ->> 'namespace', ''), #{ws}) AS tpl_ns " \
      "FROM (SELECT #{chosen} AS tpl) AS c OFFSET 0) AS t"
  end

  def broadcast_predicate_sql(table, catalog_rules)
    clauses = [
      Message.json_present_sql('a.add_j', 'campaign_id'),
      Message.json_present_sql('a.add_j', 'campaign_run_id'),
      Message.json_present_sql('a.cnt_j', 'campaign_id'),
      Message.json_present_sql('a.cnt_j', 'campaign_run_id'),
      marketing_category_sql('a.add_j', 'p.add_tpl'),
      marketing_category_sql('a.cnt_j', 'p.cnt_tpl'),
      "p.delivery_cat = 'marketing'"
    ]
    clauses << catalog_marketing_template_sql(table, catalog_rules) if catalog_rules.present?
    clauses.join(' OR ')
  end

  def marketing_category_sql(attrs_alias, tpl_alias)
    ws = Message::UNICODE_WHITESPACE_SQL
    "(LOWER(BTRIM(COALESCE(#{tpl_alias} ->> 'category', ''), #{ws})) = 'marketing' " \
      "OR LOWER(BTRIM(COALESCE(#{attrs_alias} ->> 'campaign_category', ''), #{ws})) = 'marketing')"
  end

  def whatsapp_delivery_pricing_category_sql(content_alias)
    delivery_sql = Message.json_object_sql("(#{content_alias} -> 'whatsapp_delivery')")
    pricing_sql = Message.json_object_sql("(#{delivery_sql} -> 'pricing')")
    "LOWER(BTRIM(COALESCE(#{pricing_sql} ->> 'category', ''), #{Message::UNICODE_WHITESPACE_SQL}))"
  end

  def catalog_marketing_template_sql(table, catalog_rules)
    "(t.tpl_name <> '' AND NOT (#{explicit_template_category_present_sql}) AND (#{catalog_rules_lookup_sql(table, catalog_rules)}))"
  end

  def explicit_template_category_present_sql
    ws = Message::UNICODE_WHITESPACE_SQL
    [
      "BTRIM(COALESCE(p.add_tpl ->> 'category', ''), #{ws}) <> ''",
      "BTRIM(COALESCE(a.add_j ->> 'campaign_category', ''), #{ws}) <> ''",
      "BTRIM(COALESCE(p.cnt_tpl ->> 'category', ''), #{ws}) <> ''",
      "BTRIM(COALESCE(a.cnt_j ->> 'campaign_category', ''), #{ws}) <> ''",
      "p.delivery_cat NOT IN ('', 'unknown')"
    ].join(' OR ')
  end

  def catalog_rules_lookup_sql(table, catalog_rules)
    any_lang_sql = lang_ns_branches_sql("t.tpl_lang = ''", inbox_name_sql(table), inbox_name_ns_sql(table), catalog_rules, :any_lang)
    exact_lang_sql = lang_ns_branches_sql("t.tpl_lang <> ''", inbox_name_lang_sql(table), inbox_name_lang_ns_sql(table), catalog_rules, :exact_lang)
    (any_lang_sql + exact_lang_sql).join(' OR ')
  end

  def lang_ns_branches_sql(lang_guard, base_sql, ns_sql, rules, prefix)
    out = []
    any_ns = rules[:"#{prefix}_any_ns"]
    exact_ns = rules[:"#{prefix}_exact_ns"]
    wildcard_ns = rules[:"#{prefix}_wildcard_ns"]
    excluded_ns = rules[:"#{prefix}_excluded_ns"]
    out << "(#{lang_guard} AND t.tpl_ns = '' AND #{any_array_sql(base_sql, any_ns)})" if any_ns.any?
    out << "(#{lang_guard} AND t.tpl_ns <> '' AND #{any_array_sql(ns_sql, exact_ns)})" if exact_ns.any?
    if wildcard_ns.any?
      excl = excluded_ns.any? ? " AND NOT (#{any_array_sql(ns_sql, excluded_ns)})" : ''
      out << "(#{lang_guard} AND t.tpl_ns <> '' AND #{any_array_sql(base_sql, wildcard_ns)}#{excl})"
    end
    out
  end

  def any_array_sql(expr, values) = "#{expr} = ANY(ARRAY[#{quoted_sql_list(values)}]::text[])"

  def inbox_name_sql(table) = "CONCAT(#{table}.inbox_id::text, ':', t.tpl_name)"

  def inbox_name_ns_sql(table) = "CONCAT(#{table}.inbox_id::text, ':', OCTET_LENGTH(t.tpl_name)::text, ':', t.tpl_name, ':', t.tpl_ns)"

  def inbox_name_lang_sql(table) = "CONCAT(#{table}.inbox_id::text, ':', OCTET_LENGTH(t.tpl_name)::text, ':', t.tpl_name, ':', t.tpl_lang)"

  def inbox_name_lang_ns_sql(table)
    "CONCAT(#{table}.inbox_id::text, ':', OCTET_LENGTH(t.tpl_name)::text, ':', t.tpl_name, ':', " \
      "OCTET_LENGTH(t.tpl_lang)::text, ':', t.tpl_lang, ':', t.tpl_ns)"
  end

  def quoted_sql_list(values) = values.map { |value| Message.connection.quote(value) }.join(', ')

  def whatsapp_catalog_marketing_rules
    account_id = @conversation&.account_id || Inbox.where(id: @inbox_id).pick(:account_id)
    return nil if account_id.blank?

    rows = Inbox.joins('INNER JOIN channel_whatsapp ON channel_whatsapp.id = inboxes.channel_id')
                .where(account_id: account_id, channel_type: 'Channel::Whatsapp').where.not(id: @inbox_id)
                .pluck(:id, Arel.sql('channel_whatsapp.message_templates'))
    compile_catalog_rules(rows) if rows.any?
  end

  def compile_catalog_rules(rows)
    rules = RULE_KEYS.index_with { [] }
    rows.each { |wa_inbox_id, templates| collect_inbox_catalog_rules(wa_inbox_id, templates, rules) if templates.is_a?(Array) }
    rules if rules.values.any?(&:any?)
  end

  def collect_inbox_catalog_rules(wa_inbox_id, templates, rules)
    group_catalog_entries(templates).each do |name, entries|
      next unless entries.any? { |entry| entry[:marketing] }

      ordered = entries.sort_by { |entry| [entry[:priority], entry[:ord]] }
      record_template_rules(wa_inbox_id, name, ordered, rules)
    end
  end

  def record_template_rules(wa_inbox_id, name, ordered, rules)
    record_ns_rules(ordered, "#{wa_inbox_id}:#{name}", rules, :any_lang) { |ns| "#{wa_inbox_id}:#{name.bytesize}:#{name}:#{ns}" }
    ordered.group_by { |entry| entry[:lang] }.each do |lang, lang_entries|
      next if lang.empty? || lang_entries.none? { |entry| entry[:marketing] }

      base_key = "#{wa_inbox_id}:#{name.bytesize}:#{name}:#{lang}"
      record_ns_rules(lang_entries, base_key, rules, :exact_lang) { |ns| "#{wa_inbox_id}:#{name.bytesize}:#{name}:#{lang.bytesize}:#{lang}:#{ns}" }
    end
  end

  def record_ns_rules(entries, base_key, rules, prefix, &)
    rules[:"#{prefix}_any_ns"] << base_key if entries.first[:marketing]
    wildcard_marketing = entries.find { |entry| entry[:ns].empty? }&.dig(:marketing) == true
    rules[:"#{prefix}_wildcard_ns"] << base_key if wildcard_marketing
    record_known_ns_rules(entries, rules, prefix, wildcard_marketing, &)
  end

  def record_known_ns_rules(entries, rules, prefix, wildcard_marketing)
    target = rules[:"#{prefix}_#{wildcard_marketing ? 'excluded' : 'exact'}_ns"]
    entries.filter_map { |entry| entry[:ns].presence }.uniq.each do |ns|
      target << yield(ns) if ns_winner_marketing?(entries, ns) != wildcard_marketing
    end
  end

  def ns_winner_marketing?(entries, namespace)
    entries.find { |entry| entry[:ns].empty? || entry[:ns] == namespace }&.dig(:marketing) == true
  end

  def group_catalog_entries(templates)
    templates.each_with_index.with_object(Hash.new { |hash, key| hash[key] = [] }) do |(tpl, ord), grouped|
      next unless tpl.is_a?(Hash)

      name = normalize_token(tpl['name'])
      grouped[name] << build_catalog_entry(tpl, ord) unless name.empty?
    end
  end

  def build_catalog_entry(tpl, ord)
    { lang: normalize_token(tpl['language']).tr('-', '_'), ns: trim_unicode(tpl['namespace']),
      priority: normalize_token(tpl['status']) == 'approved' ? 0 : 1, ord: ord,
      marketing: normalize_token(tpl['category']) == 'marketing' }
  end

  def normalize_token(value) = trim_unicode(value).downcase

  def trim_unicode(value) = value.to_s.gsub(UNICODE_TRIM_REGEX, '')
end
