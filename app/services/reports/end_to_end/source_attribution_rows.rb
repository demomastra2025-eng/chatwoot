# frozen_string_literal: true

class Reports::EndToEnd::SourceAttributionRows
  def initialize(refs:, subs:, contacts_map:, outcomes:)
    @refs = refs
    @subs = subs
    @contacts_by_cid = contacts_map
    @contacts = contacts_map.values
    @outcomes = outcomes
  end

  def perform
    meta_rows = build_meta_ad_rows(@contacts.select { |item| item[:source_type] == 'meta_ad' })
    sub_rows = build_submission_rows(@contacts.select { |item| item[:source_type] == 'lead_submission' })
    inbox_rows = build_inbox_rows(@contacts.select { |item| item[:source_type] == 'inbox' })
    channel_rows = build_channel_summary_rows(@contacts)
    unified = (meta_rows + sub_rows + inbox_rows).sort_by { |row| [-row[:revenue_kzt], -row[:leads_count], row[:source_label].to_s] }
    {
      summary: aggregate_contacts(@contacts), meta_ads: meta_rows, lead_submissions: sub_rows,
      inboxes: inbox_rows, by_inbox: channel_rows, rows: unified
    }
  end

  def self.empty
    new(refs: [], subs: [], contacts_map: {}, outcomes: { appts: {}, deals: {}, kaspis: {} }).perform
  end

  private

  def build_meta_ad_rows(ad_contacts)
    ref_groups = @refs.group_by { |ref| [ref['ad_id'], ref['headline'], resolved_raw_inbox_id(ref)] }
    by_key = ad_contacts.group_by { |item| [item[:ad_id], item[:headline], item[:inbox_id]&.to_i] }
    rows = (ref_groups.keys + by_key.keys).uniq.map do |key|
      meta_ad_row(key, by_key.fetch(key, []), ref_groups.fetch(key, []))
    end
    rows.sort_by { |row| [-row[:revenue_kzt], -row[:leads_count], -row[:referrals_count]] }
  end

  def meta_ad_row(key, contacts, matching_refs)
    ad_id, headline, inbox_id = key
    inbox_name, channel_type = resolve_inbox_metadata(contacts.first, matching_refs.first)
    source_key = inbox_id ? "meta_ad:#{ad_id}:#{headline}:inbox:#{inbox_id}" : "meta_ad:#{ad_id}:#{headline}"
    aggregate_contacts(contacts).merge(
      source_type: 'meta_ad', source_key: source_key, source_label: "#{headline} (#{ad_id})",
      ad_id: ad_id, headline: headline, referrals_count: matching_refs.empty? ? contacts.size : matching_refs.size,
      inbox_id: inbox_id, inbox_name: inbox_name, channel_type: channel_type
    )
  end

  def build_submission_rows(sub_contacts)
    sub_groups = @subs.group_by { |sub| submission_key_from_raw(sub) }
    by_key = sub_contacts.group_by { |item| submission_key_from_contact(item) }
    rows = (sub_groups.keys + by_key.keys).uniq.map do |key|
      submission_row(key, by_key.fetch(key, []), sub_groups.fetch(key, []))
    end
    rows.sort_by { |row| [-row[:revenue_kzt], -row[:leads_count], -row[:submissions_count]] }
  end

  def submission_key_from_raw(sub)
    [sub['lead_form_id'].to_i, sub['lead_form_name'], sub['source_kind'], sub['utm_source'], sub['utm_campaign'], resolved_raw_inbox_id(sub)]
  end

  def submission_key_from_contact(contact)
    [*contact.values_at(:lead_form_id, :lead_form_name, :source_kind, :utm_source, :utm_campaign), contact[:inbox_id]&.to_i]
  end

  def submission_row(key, contacts, matching_subs)
    fid, fname, skind, usrc, ucamp, inbox_id = key
    inbox_name, channel_type = resolve_inbox_metadata(contacts.first, matching_subs.first)
    source_key = inbox_id ? "lead_form:#{fid}:#{usrc}:#{ucamp}:inbox:#{inbox_id}" : "lead_form:#{fid}:#{usrc}:#{ucamp}"
    aggregate_contacts(contacts).merge(
      source_type: 'lead_submission', source_key: source_key, source_label: "#{fname} (#{skind})",
      lead_form_id: fid, lead_form_name: fname, source_kind: skind, utm_source: usrc, utm_campaign: ucamp,
      submissions_count: matching_subs.empty? ? contacts.size : matching_subs.size,
      inbox_id: inbox_id, inbox_name: inbox_name, channel_type: channel_type
    )
  end

  def resolved_raw_inbox_id(raw)
    raw_inbox = raw['inbox_id']
    return raw_inbox.to_i if raw_inbox.present? && raw_inbox.to_i.positive?

    cid = raw['contact_id'].to_i
    @contacts_by_cid[cid]&.dig(:inbox_id)&.to_i if cid.positive?
  end

  def resolve_inbox_metadata(contact, raw)
    name = raw&.fetch('inbox_name', nil) || contact&.dig(:inbox_name)
    ctype = raw&.fetch('channel_type', nil) || contact&.dig(:channel_type)
    [name, ctype]
  end

  def build_inbox_rows(inbox_contacts)
    grouped = inbox_contacts.group_by { |item| [item[:inbox_id], item[:inbox_name], item[:channel_type]] }
    rows = grouped.map do |(iid, iname, ctype), contacts|
      aggregate_contacts(contacts).merge(
        source_type: 'inbox', source_key: "inbox:#{iid}", source_label: iname.to_s,
        inbox_id: iid, inbox_name: iname, channel_type: ctype
      )
    end
    rows.sort_by { |row| [-row[:revenue_kzt], -row[:leads_count]] }
  end

  def build_channel_summary_rows(all_contacts)
    grouped = all_contacts.select { |item| item[:inbox_id].to_i.positive? }.group_by { |item| item[:inbox_id].to_i }
    rows = grouped.map do |iid, contacts|
      first = contacts.first
      aggregate_contacts(contacts).merge(
        inbox_id: iid, inbox_name: first[:inbox_name], channel_type: first[:channel_type]
      )
    end
    rows.sort_by { |row| [-row[:revenue_kzt], -row[:leads_count], row[:inbox_id]] }
  end

  def aggregate_contacts(contacts)
    appts = contacts.flat_map { |item| @outcomes[:appts].fetch(item[:contact_id], []) }
    deals = contacts.flat_map { |item| @outcomes[:deals].fetch(item[:contact_id], []) }
    kaspis = contacts.flat_map { |item| @outcomes[:kaspis].fetch(item[:contact_id], []) }
    ledger = Reports::EndToEnd::RevenueLedger.summarize(appointments: appts, deals: deals, kaspi_payments: kaspis)
    appt_stats = summarize_appointments(appts)
    deal_stats = summarize_deals(deals)
    build_lead_counts(contacts, appt_stats, deal_stats)
      .merge(build_conversions(contacts.size, appt_stats, deal_stats))
      .merge(ledger)
  end

  def summarize_appointments(appts)
    booked_ids = Set.new
    visited_ids = Set.new
    visits = 0
    no_shows = 0
    appts.each do |appt|
      cid = appt[:contact_id]
      booked_ids << cid
      if appt[:completed]
        visits += 1
        visited_ids << cid
      end
      no_shows += 1 if appt[:true_no_show]
    end
    { total: appts.size, visits: visits, no_shows: no_shows, booked_leads: booked_ids.size, visited_leads: visited_ids.size }
  end

  def summarize_deals(deals)
    dealt_ids = Set.new
    won_ids = Set.new
    won = 0
    lost = 0
    deals.each do |deal|
      cid = deal[:contact_id]
      dealt_ids << cid
      case deal[:outcome]
      when 'won'
        won += 1
        won_ids << cid
      when 'lost'
        lost += 1
      end
    end
    { total: deals.size, won: won, lost: lost, dealt_leads: dealt_ids.size, won_leads: won_ids.size }
  end

  def build_lead_counts(contacts, appt_stats, deal_stats)
    primary = contacts.count { |item| item[:is_new_lead] }
    leads_cnt = contacts.size
    build_cohort_counts(leads_cnt, appt_stats, deal_stats).merge(
      leads_count: leads_cnt, primary_leads_count: primary, repeat_leads_count: leads_cnt - primary,
      bookings_count: appt_stats[:total], visits_count: appt_stats[:visits],
      no_show_count: appt_stats[:no_shows], deals_count: deal_stats[:total],
      won_deals_count: deal_stats[:won], lost_deals_count: deal_stats[:lost]
    )
  end

  def build_cohort_counts(leads_cnt, appt_stats, deal_stats)
    booked_leads = [appt_stats[:booked_leads], leads_cnt].min
    visited_leads = [appt_stats[:visited_leads], booked_leads].min
    dealt_leads = [deal_stats[:dealt_leads], leads_cnt].min
    won_leads = [deal_stats[:won_leads], dealt_leads].min
    {
      booked_leads_count: booked_leads, visited_leads_count: visited_leads,
      dealt_leads_count: dealt_leads, won_leads_count: won_leads
    }
  end

  def build_conversions(leads_cnt, appt_stats, deal_stats)
    {
      booking_conversion_percent: pct(appt_stats[:booked_leads], leads_cnt),
      visit_conversion_percent: pct(appt_stats[:visited_leads], leads_cnt),
      win_conversion_percent: pct(deal_stats[:won], deal_stats[:total])
    }
  end

  def pct(num, den) = Reports::EndToEnd::PeriodRange.percentage(num, den)
end
