# frozen_string_literal: true

class Reports::EndToEnd::SourceAttributionQuery
  REFERRALS_SQL = <<~SQL.squish.freeze
    SELECT r.id, COALESCE(r.contact_id, conv.contact_id) AS contact_id, r.received_at AS touch_at,
           COALESCE(NULLIF(BTRIM(r.ad_id), ''), 'unknown') AS ad_id,
           COALESCE(NULLIF(BTRIM(r.headline), ''), 'Без названия') AS headline,
           COALESCE(NULLIF(r.attribution_type, ''), 'unknown') AS attribution_type,
           inb.id AS inbox_id, inb.name AS inbox_name, inb.channel_type
    FROM meta_ad_referrals r
    INNER JOIN inboxes inb ON inb.id = r.inbox_id AND inb.account_id = r.account_id AND inb.account_id = :account_id
    LEFT JOIN conversations conv ON conv.id = r.conversation_id AND conv.account_id = r.account_id
    WHERE r.account_id = :account_id AND r.received_at >= :from_at AND r.received_at < :until_at
      AND (:inbox_id IS NULL OR r.inbox_id = :inbox_id)
    ORDER BY r.received_at ASC, r.id ASC
  SQL

  SUBMISSIONS_SQL = <<~SQL.squish.freeze
    SELECT ls.id, ls.contact_id, ls.created_at AS touch_at, lf.id AS lead_form_id,
           COALESCE(NULLIF(BTRIM(lf.name), ''), 'unknown') AS lead_form_name,
           COALESCE(NULLIF(ls.source_kind, ''), 'unknown') AS source_kind,
           COALESCE(NULLIF(ls.utm ->> 'utm_source', ''), 'unknown') AS utm_source,
           COALESCE(NULLIF(ls.utm ->> 'utm_campaign', ''), 'unknown') AS utm_campaign,
           inb.id AS inbox_id, inb.name AS inbox_name, inb.channel_type
    FROM lead_submissions ls
    INNER JOIN lead_forms lf ON lf.id = ls.lead_form_id AND lf.account_id = ls.account_id AND lf.account_id = :account_id
    LEFT JOIN inboxes inb ON inb.id = ls.inbox_id AND inb.account_id = ls.account_id
    WHERE ls.account_id = :account_id AND ls.created_at >= :from_at AND ls.created_at < :until_at
      AND (:inbox_id IS NULL OR ls.inbox_id = :inbox_id)
    ORDER BY ls.created_at ASC, ls.id ASC
  SQL

  INBOX_TOUCHES_SQL = <<~SQL.squish.freeze
    SELECT DISTINCT ON (conv.contact_id)
           conv.contact_id, m.id AS message_id, m.created_at AS touch_at,
           inb.id AS inbox_id, inb.name AS inbox_name, inb.channel_type,
           ref.ad_id, ref.headline, ref.attribution_type,
           NOT EXISTS (
             SELECT 1 FROM conversations pc
             INNER JOIN messages pm ON pm.conversation_id = pc.id AND pm.account_id = :account_id
             WHERE pc.account_id = :account_id AND pc.contact_id = conv.contact_id
               AND pm.message_type = 0 AND NOT pm.private AND (pm.created_at, pm.id) < (m.created_at, m.id)
           ) AS is_new_lead
    FROM messages m
    INNER JOIN conversations conv ON conv.id = m.conversation_id AND conv.account_id = :account_id
    INNER JOIN inboxes inb ON inb.id = m.inbox_id AND inb.account_id = :account_id
    LEFT JOIN LATERAL (
      SELECT COALESCE(NULLIF(BTRIM(mr.ad_id), ''), 'unknown') AS ad_id,
             COALESCE(NULLIF(BTRIM(mr.headline), ''), 'Без названия') AS headline,
             COALESCE(NULLIF(mr.attribution_type, ''), 'unknown') AS attribution_type
      FROM meta_ad_referrals mr
      WHERE mr.account_id = :account_id AND mr.message_id = m.id ORDER BY mr.id ASC LIMIT 1
    ) ref ON true
    WHERE m.account_id = :account_id AND m.message_type = 0 AND NOT m.private
      AND conv.contact_id IS NOT NULL AND m.created_at >= :from_at AND m.created_at < :until_at
      AND (:inbox_id IS NULL OR m.inbox_id = :inbox_id)
    ORDER BY conv.contact_id, m.created_at ASC, m.id ASC
  SQL

  def initialize(account:, period_range:, now: Time.current)
    @account = account
    @range = period_range
    @now = now
  end

  def perform
    return Reports::EndToEnd::SourceAttributionRows.empty if @range.inbox_filter_unmatched?

    refs = select_rows(REFERRALS_SQL)
    subs = select_rows(SUBMISSIONS_SQL)
    touches = select_rows(INBOX_TOUCHES_SQL)
    contacts_map = build_contact_attributions(refs, subs, touches)
    outcomes = load_cohort_outcomes(contacts_map)
    Reports::EndToEnd::SourceAttributionRows.new(refs: refs, subs: subs, contacts_map: contacts_map, outcomes: outcomes).perform
  end

  private

  def select_rows(sql_template)
    binds = { account_id: @account.id, from_at: @range.from_at, until_at: @range.until_at, inbox_id: @range.inbox_id }
    sql = ActiveRecord::Base.sanitize_sql_array([sql_template, binds])
    ActiveRecord::Base.connection.select_all(sql, 'SourceAttribution').to_a
  end

  def build_contact_attributions(refs, subs, touches)
    map = {}
    touches_by_cid = touches.index_by { |row| row['contact_id'].to_i }
    refs.each { |ref| register_referral_contact(map, ref, touches_by_cid) }
    subs.each { |sub| register_submission_contact(map, sub, touches_by_cid) }
    touches.each { |touch| register_inbox_contact(map, touch) }
    map
  end

  def register_referral_contact(map, ref, touches_by_cid)
    cid = positive_contact_id(ref['contact_id'], map)
    return unless cid

    touch = touches_by_cid[cid]
    map[cid] = base_contact_entry(cid, 'meta_ad', ref['touch_at'], touch).merge(
      ad_id: ref['ad_id'], headline: ref['headline'], attribution_type: ref['attribution_type'],
      inbox_id: ref['inbox_id']&.to_i, inbox_name: ref['inbox_name'], channel_type: ref['channel_type']
    )
  end

  def register_submission_contact(map, sub, touches_by_cid)
    cid = positive_contact_id(sub['contact_id'], map)
    return unless cid

    touch = touches_by_cid[cid]
    map[cid] = base_contact_entry(cid, 'lead_submission', sub['touch_at'], touch).merge(
      lead_form_id: sub['lead_form_id'].to_i, lead_form_name: sub['lead_form_name'], source_kind: sub['source_kind'],
      utm_source: sub['utm_source'], utm_campaign: sub['utm_campaign'],
      inbox_id: (sub['inbox_id'] || touch&.fetch('inbox_id', nil))&.to_i,
      inbox_name: sub['inbox_name'] || touch&.fetch('inbox_name', nil),
      channel_type: sub['channel_type'] || touch&.fetch('channel_type', nil)
    )
  end

  def register_inbox_contact(map, touch)
    cid = positive_contact_id(touch['contact_id'], map)
    return unless cid

    kind = touch['ad_id'].present? ? 'meta_ad' : 'inbox'
    map[cid] = {
      contact_id: cid, source_type: kind, touch_at: parse_utc(touch['touch_at']),
      is_new_lead: cast_bool(touch['is_new_lead']), ad_id: touch['ad_id'], headline: touch['headline'],
      attribution_type: touch['attribution_type'], inbox_id: touch['inbox_id'].to_i,
      inbox_name: touch['inbox_name'], channel_type: touch['channel_type']
    }
  end

  def positive_contact_id(raw_id, map)
    cid = raw_id.to_i
    cid if cid.positive? && !map.key?(cid)
  end

  def base_contact_entry(cid, source_type, primary_time, touch)
    {
      contact_id: cid, source_type: source_type,
      touch_at: earliest_time(primary_time, touch&.fetch('touch_at', nil)),
      is_new_lead: touch ? cast_bool(touch['is_new_lead']) : true
    }
  end

  def load_cohort_outcomes(contacts_map)
    return { appts: {}, deals: {}, kaspis: {} } if contacts_map.empty?

    cids = contacts_map.keys
    min_touch = contacts_map.values.pluck(:touch_at).min
    binds = { cids: cids, min_touch: min_touch, observed_at: @now }
    appts = filter_after_touch(fetch_cohort_appts(binds), contacts_map, :created_at)
    deals = filter_after_touch(fetch_cohort_deals(binds), contacts_map, :created_at)
    kaspis = fetch_cohort_kaspis(cids, appts, deals, min_touch, contacts_map)
    { appts: appts.group_by { |item| item[:contact_id] }, deals: deals.group_by { |item| item[:contact_id] }, kaspis: kaspis }
  end

  def fetch_cohort_appts(binds)
    Reports::EndToEnd::RevenueLedger.fetch_appointments(
      account_id: @account.id, inbox_id: @range.inbox_id,
      where_sql: 'COALESCE(sa.contact_id, sa.patient_contact_id) IN (:cids) AND sa.created_at >= :min_touch AND sa.created_at <= :observed_at',
      binds: binds
    )
  end

  def fetch_cohort_deals(binds)
    return [] if @range.pipeline_filter_unmatched?

    Reports::EndToEnd::RevenueLedger.fetch_deals(
      account_id: @account.id, inbox_id: @range.inbox_id, pipeline_id: @range.pipeline_id,
      where_sql: 'COALESCE(dc.contact_id, conv.contact_id) IN (:cids) AND d.created_at >= :min_touch AND d.created_at <= :observed_at',
      binds: binds
    )
  end

  def fetch_cohort_kaspis(cids, appts, deals, min_touch, contacts_map)
    appt_owner = appts.to_h { |item| [item[:id], item[:contact_id]] }
    deal_owner = deals.to_h { |item| [item[:id], item[:contact_id]] }
    raw = Reports::EndToEnd::RevenueLedger.fetch_kaspi_payments(
      account_id: @account.id, inbox_id: @range.inbox_id,
      where_sql: 'COALESCE(kp.paid_at, kp.created_at) >= :min_touch AND COALESCE(kp.paid_at, kp.created_at) <= :observed_at ' \
                 'AND (COALESCE(kp.contact_id, conv.contact_id) IN (:cids) OR kp.appointment_id IN (:aids) OR kp.crm_deal_id IN (:dids))',
      binds: { cids: cids, aids: appt_owner.keys.presence || [-1], dids: deal_owner.keys.presence || [-1], min_touch: min_touch, observed_at: @now }
    )
    group_kaspis_by_contact(raw, appt_owner, deal_owner, contacts_map)
  end

  def group_kaspis_by_contact(raw, appt_owner, deal_owner, contacts_map)
    grouped = Hash.new { |hash, key| hash[key] = [] }
    raw.each do |pay|
      cid = appt_owner[pay[:appointment_id]] || deal_owner[pay[:crm_deal_id]] || pay[:contact_id]
      touch = contacts_map.dig(cid, :touch_at)
      grouped[cid] << pay if touch && pay[:effective_at] >= touch
    end
    grouped
  end

  def filter_after_touch(items, contacts_map, time_key)
    items.select { |item| (touch = contacts_map.dig(item[:contact_id], :touch_at)) && item[time_key] >= touch }
  end

  def earliest_time(lhs, rhs) = [parse_utc(lhs), parse_utc(rhs)].compact.min
  def parse_utc(val) = Reports::EndToEnd::LedgerRowParser.parse_utc(val)
  def cast_bool(val) = Reports::EndToEnd::LedgerRowParser.cast_bool(val)
end
