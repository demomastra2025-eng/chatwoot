# frozen_string_literal: true

class Reports::EndToEnd::TeamRevenueAllocator
  def self.allocate(units:, appointments:, deals:)
    new(units: units, appointments: appointments, deals: deals).perform
  end

  def initialize(units:, appointments:, deals:)
    @units = units
    @appointments = appointments
    @deals = deals
  end

  def perform
    appt_uid = @appointments.to_h { |item| [item[:id], appt_user_id(item)] }
    deal_uid = @deals.to_h { |item| [item[:id], deal_user_id(item)] }
    ledgers = Hash.new { |h, k| h[k] = empty_ledger }
    @units.each { |unit| allocate_unit(unit, ledgers, appt_uid, deal_uid) }
    ledgers
  end

  private

  def empty_ledger
    { revenue_kzt: 0, kaspi_paid_kzt: 0, kaspi_paid_count: 0, lost_revenue_kzt: 0 }
  end

  def allocate_unit(unit, ledgers, appt_uid, deal_uid)
    return allocate_standalone_kaspi(unit, ledgers) if unit[:kind] == :standalone_kaspi

    allocate_cluster_kaspi(unit[:kaspi_payments], ledgers, appt_uid, deal_uid)
    allocate_cluster_appointments(unit, ledgers)
    allocate_cluster_deals(unit, ledgers, appt_uid, deal_uid)
  end

  def allocate_standalone_kaspi(unit, ledgers)
    pay = unit[:kaspi_payments].first
    return unless pay

    bucket = ledgers[pay[:created_by_id]]
    bucket[:revenue_kzt] += unit[:revenue_kzt].to_i
    bucket[:kaspi_paid_kzt] += pay[:net_amount_kzt].to_i
    bucket[:kaspi_paid_count] += 1
  end

  def allocate_cluster_kaspi(payments, ledgers, appt_uid, deal_uid)
    payments.each do |pay|
      bucket = ledgers[kaspi_user_id(pay, appt_uid, deal_uid)]
      bucket[:kaspi_paid_kzt] += pay[:net_amount_kzt].to_i
      bucket[:kaspi_paid_count] += 1
    end
  end

  def allocate_cluster_appointments(unit, ledgers)
    kaspi_by_appt = unit[:kaspi_payments].group_by { |pay| pay[:appointment_id] }
    unit[:appointments].each do |appt|
      uid = appt_user_id(appt)
      appt_paid = kaspi_by_appt.fetch(appt[:id], []).sum { |pay| pay[:net_amount_kzt].to_i }
      rev = [appt[:completed] ? appt[:price_kzt].to_i : 0, appt_paid].max
      ledgers[uid][:revenue_kzt] += rev if rev.positive?
      ledgers[uid][:lost_revenue_kzt] += appt[:price_kzt].to_i if appt[:true_no_show]
    end
  end

  def allocate_cluster_deals(unit, ledgers, appt_uid, deal_uid)
    allocate_proportional(unit[:deals_revenue_kzt].to_i, deal_revenue_shares(unit, appt_uid, deal_uid), ledgers, :revenue_kzt)
    lost_shares = unit[:deals].select { |d| d[:outcome] == 'lost' }.map { |d| [deal_user_id(d), d[:amount_kzt].to_i] }
    allocate_proportional(unit[:lost_deals_revenue_kzt].to_i, lost_shares, ledgers, :lost_revenue_kzt)
  end

  def deal_revenue_shares(unit, appt_uid, deal_uid)
    won = unit[:deals].select { |d| d[:outcome] == 'won' }
    return won.map { |d| [deal_user_id(d), d[:amount_kzt].to_i] } if won.any?

    unit[:kaspi_payments].map { |pay| [kaspi_user_id(pay, appt_uid, deal_uid), pay[:net_amount_kzt].to_i] }
  end

  def allocate_proportional(total, shares, ledgers, field)
    return unless total.positive? && shares.any?

    parts = build_proportional_parts(total, normalized_weights(shares))
    distribute_remainder(parts, total)
    parts.each { |item| ledgers[item[:uid]][field] += item[:floor] }
  end

  def normalized_weights(shares)
    total_weight = shares.sum(&:last)
    total_weight.positive? ? shares : shares.map { |(uid, _)| [uid, 1] }
  end

  def build_proportional_parts(total, weights)
    denom = weights.sum(&:last).to_f
    weights.each_with_index.map do |(uid, weight), idx|
      exact = (total * weight) / denom
      { uid: uid, idx: idx, floor: exact.floor, rem: exact - exact.floor }
    end
  end

  def distribute_remainder(parts, total)
    remainder = total - parts.sum { |item| item[:floor] }
    parts.sort_by { |item| [-item[:rem], item[:idx]] }.first(remainder).each { |item| item[:floor] += 1 }
  end

  def appt_user_id(item) = item[:owner_id] || item[:created_by_id]
  def deal_user_id(item) = item[:owner_id] || item[:creator_id]
  def kaspi_user_id(pay, appt_uid, deal_uid) = appt_uid[pay[:appointment_id]] || deal_uid[pay[:crm_deal_id]] || pay[:created_by_id]
end
