# frozen_string_literal: true

class Reports::EndToEnd::ClinicBreakdownQuery
  OPEN_APPT_STATUSES = %w[scheduled confirmed].freeze

  def initialize(account:, period_range:, preloaded_appointments: nil)
    @account = account
    @range = period_range
    @preloaded_appointments = preloaded_appointments
  end

  def perform
    return empty_result if @range.inbox_filter_unmatched?

    appts, kaspis = period_appointments
    kaspis_by_appt = kaspis.group_by { |pay| pay[:appointment_id] }
    {
      attendance: build_attendance(appts, kaspis),
      losses: build_losses(appts, kaspis),
      doctors: build_doctors(appts, kaspis_by_appt),
      services: build_services(appts, kaspis_by_appt),
      daily_series: build_daily_series(appts),
      reminders: Reports::EndToEnd::ClinicRemindersQuery.new(account: @account, period_range: @range).perform
    }
  end

  def attendance
    build_attendance(*period_appointments)
  end

  private

  def period_appointments
    return [[], []] if @range.inbox_filter_unmatched?

    appts = fetch_period_appointments
    [appts, fetch_appointment_kaspis(appts)]
  end

  def fetch_period_appointments
    return @preloaded_appointments if @preloaded_appointments

    Reports::EndToEnd::RevenueLedger.fetch_appointments(
      account_id: @account.id, inbox_id: @range.inbox_id,
      where_sql: 'sa.starts_at >= :from_at AND sa.starts_at < :until_at',
      binds: { from_at: @range.from_at, until_at: @range.until_at }
    )
  end

  def fetch_appointment_kaspis(appts)
    return [] if appts.empty?

    Reports::EndToEnd::RevenueLedger.fetch_kaspi_payments(
      account_id: @account.id, inbox_id: @range.inbox_id,
      where_sql: 'kp.appointment_id IN (:aids)', binds: { aids: appts.pluck(:id) }
    )
  end

  def build_attendance(appts, kaspis)
    ledger = Reports::EndToEnd::RevenueLedger.summarize(appointments: appts, kaspi_payments: kaspis)
    counts = status_counts(appts)
    counts.merge(attendance_rates_and_money(appts, counts, ledger))
  end

  def attendance_rates_and_money(appts, counts, ledger)
    net_denom = [counts[:total] - counts[:rescheduled_count] - counts[:early_cancelled_count], 0].max
    {
      attendance_rate_percent: pct(counts[:completed_count], counts[:total]),
      net_attendance_rate_percent: pct(counts[:completed_count], net_denom),
      no_show_rate_percent: pct(counts[:true_no_show_count], counts[:total]),
      revenue_kzt: ledger[:revenue_kzt], kaspi_paid_kzt: ledger[:kaspi_paid_kzt],
      average_visit_check_kzt: avg_kzt(ledger[:revenue_kzt], counts[:completed_count]),
      lost_revenue_kzt: ledger[:lost_revenue_kzt],
      rescheduled_saved_kzt: sum_prices(appts.select { |item| item[:rescheduled] })
    }
  end

  def status_counts(appts)
    {
      total_appointments: appts.size, total: appts.size,
      completed_count: appts.count { |item| item[:completed] },
      scheduled_open_count: appts.count { |item| OPEN_APPT_STATUSES.include?(item[:status]) },
      rescheduled_count: appts.count { |item| item[:rescheduled] },
      early_cancelled_count: appts.count { |item| item[:early_cancelled] },
      true_no_show_count: appts.count { |item| item[:true_no_show] }
    }
  end

  def build_losses(appts, kaspis)
    ledger = Reports::EndToEnd::RevenueLedger.summarize(appointments: appts, kaspi_payments: kaspis)
    groups = partition_loss_groups(appts)
    lost_cnt = groups[:no_show].size + groups[:late_cancelled].size
    {
      total_lost_appointments_count: lost_cnt, true_no_show_count: lost_cnt,
      explicit_no_show_count: groups[:no_show].size, late_cancelled_count: groups[:late_cancelled].size,
      early_cancelled_count: groups[:early_cancelled].size, rescheduled_count: groups[:rescheduled].size,
      lost_revenue_kzt: ledger[:lost_revenue_kzt],
      early_cancelled_amount_kzt: sum_prices(groups[:early_cancelled]),
      rescheduled_saved_kzt: sum_prices(groups[:rescheduled]),
      breakdown: groups.map { |cat, list| { category: cat.to_s, count: list.size, amount_kzt: sum_prices(list) } }
    }
  end

  def partition_loss_groups(appts)
    {
      no_show: appts.select { |item| item[:status] == 'no_show' },
      late_cancelled: appts.select { |item| item[:true_no_show] && item[:status] != 'no_show' },
      early_cancelled: appts.select { |item| item[:early_cancelled] },
      rescheduled: appts.select { |item| item[:rescheduled] }
    }
  end

  def build_doctors(appts, kaspis_by_appt)
    grouped = appts.group_by { |item| [item[:resource_id], item[:resource_name] || 'Без врача', item[:resource_specialty], item[:resource_active]] }
    rows = grouped.map do |(rid, rname, spec, active), group|
      group_entity_row(group, kaspis_by_appt).merge(resource_id: rid, resource_name: rname, specialty: spec, active: active)
    end
    rows.sort_by { |row| [-row[:revenue_kzt], -row[:appointments_count], row[:resource_name].to_s] }
  end

  def build_services(appts, kaspis_by_appt)
    grouped = appts.group_by { |item| [item[:service_id], item[:service_name] || 'Без услуги', item[:service_category], item[:base_price_kzt]] }
    rows = grouped.map do |(sid, sname, cat, base), group|
      group_entity_row(group, kaspis_by_appt).merge(service_id: sid, service_name: sname, category: cat, base_price_kzt: base)
    end
    rows.sort_by { |row| [-row[:revenue_kzt], -row[:appointments_count], row[:service_name].to_s] }
  end

  def group_entity_row(group, kaspis_by_appt)
    group_kaspis = group.flat_map { |appt| kaspis_by_appt.fetch(appt[:id], []) }
    ledger = Reports::EndToEnd::RevenueLedger.summarize(appointments: group, kaspi_payments: group_kaspis)
    counts = status_counts(group)
    net_denom = [counts[:total] - counts[:rescheduled_count] - counts[:early_cancelled_count], 0].max
    {
      appointments_count: counts[:total], completed_count: counts[:completed_count],
      rescheduled_count: counts[:rescheduled_count], early_cancelled_count: counts[:early_cancelled_count],
      true_no_show_count: counts[:true_no_show_count],
      attendance_rate_percent: pct(counts[:completed_count], counts[:total]),
      net_attendance_rate_percent: pct(counts[:completed_count], net_denom),
      revenue_kzt: ledger[:revenue_kzt], lost_revenue_kzt: ledger[:lost_revenue_kzt]
    }
  end

  def build_daily_series(appts)
    by_day = appts.group_by { |item| item[:starts_at]&.in_time_zone(@range.timezone)&.to_date }
    (@range.from_date..@range.to_date).map do |date|
      day_appts = by_day.fetch(date, [])
      {
        date: date.iso8601,
        appointments_count: day_appts.size,
        completed_count: day_appts.count { |item| item[:completed] }
      }
    end
  end

  def empty_result
    {
      attendance: build_attendance([], []), losses: build_losses([], []),
      doctors: [], services: [], daily_series: build_daily_series([]),
      reminders: Reports::EndToEnd::ClinicRemindersQuery.empty
    }
  end

  def sum_prices(items) = items.sum { |item| item[:price_kzt] }
  def pct(num, den) = Reports::EndToEnd::PeriodRange.percentage(num, den)
  def avg_kzt(total, count) = count.positive? ? (total.to_f / count).round(0).to_i : 0
end
