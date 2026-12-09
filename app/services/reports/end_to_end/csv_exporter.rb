# frozen_string_literal: true

class Reports::EndToEnd::CsvExporter
  SECTIONS = %w[
    all summary source_attribution clinic_breakdown doctors services
    crm_diagnostics closing_reasons stages team_end_to_end
    calls_diagnostics hourly_profile call_log ai_benefit
  ].freeze

  SOURCE_COLS = %i[
    source_type source_label ad_id headline lead_form_name utm_source utm_campaign inbox_name
    leads_count primary_leads_count repeat_leads_count bookings_count visits_count no_show_count
    deals_count won_deals_count lost_deals_count revenue_kzt kaspi_paid_kzt lost_revenue_kzt
  ].freeze

  DOCTOR_COLS = %i[
    resource_id resource_name specialty active appointments_count completed_count
    rescheduled_count early_cancelled_count true_no_show_count attendance_rate_percent
    net_attendance_rate_percent revenue_kzt lost_revenue_kzt
  ].freeze

  SERVICE_COLS = %i[
    service_id service_name category base_price_kzt appointments_count completed_count
    rescheduled_count early_cancelled_count true_no_show_count attendance_rate_percent
    revenue_kzt lost_revenue_kzt
  ].freeze

  STAGE_COLS = %i[
    pipeline_id pipeline_name stage_id stage_name position stage_outcome entered_deals_count
    progressed_deals_count won_deals_count lost_deals_count conversion_to_next_percent
    win_conversion_percent avg_duration_seconds median_duration_seconds p75_duration_seconds avg_duration_days
  ].freeze

  TEAM_COLS = %i[
    user_id name email role sla_compliance_percent overdue_count calls_total_count
    calls_over_threshold_count talk_time_seconds bookings_count visits_count visit_rate_percent
    deals_count won_deals_count win_rate_percent revenue_kzt kaspi_paid_kzt lost_revenue_kzt
  ].freeze

  HOURLY_COLS = %i[hour total_calls inbound_count outbound_count answered_count missed_count answer_rate_percent].freeze

  CALL_LOG_COLS = %i[
    id started_at direction status answered duration_seconds business_hours missed
    callback_within_24h callback_at agent_name inbox_name contact_name from_number to_number
  ].freeze

  AI_DAILY_COLS = %i[
    date conversations_count messages_count resolved_count handoff_count ai_closed_percent
    after_hours_conversations_count bookings_count revenue_kzt saved_minutes saved_hours
  ].freeze

  def initialize(payload, section: nil)
    @payload = payload
    @section = (section.presence || 'all').to_s
    raise ArgumentError, "Unsupported CSV section: #{@section}" unless SECTIONS.include?(@section)
  end

  def perform
    blocks = section_blocks
    blocks.map { |lines| lines.map { |cells| CSVSafe.generate_line(cells) }.join }.join("\n")
  end

  private

  def section_blocks # rubocop:disable Metrics/CyclomaticComplexity
    case @section
    when 'summary' then [kv_block('summary', @payload.fetch(:summary))]
    when 'source_attribution' then [table_block('source_attribution', SOURCE_COLS, @payload.dig(:source_attribution, :rows))]
    when 'clinic_breakdown' then clinic_blocks
    when 'doctors' then [table_block('clinic_doctors', DOCTOR_COLS, @payload.dig(:clinic_breakdown, :doctors))]
    when 'services' then [table_block('clinic_services', SERVICE_COLS, @payload.dig(:clinic_breakdown, :services))]
    when 'crm_diagnostics' then crm_blocks
    when 'closing_reasons' then [closing_reasons_block]
    when 'stages' then [table_block('crm_stages', STAGE_COLS, @payload.dig(:crm_diagnostics, :stage_conversion_and_time))]
    else secondary_section_blocks
    end
  end

  def secondary_section_blocks
    case @section
    when 'team_end_to_end' then [table_block('team_end_to_end', TEAM_COLS, @payload.dig(:team_end_to_end, :agents))]
    when 'calls_diagnostics' then calls_blocks
    when 'hourly_profile' then [table_block('calls_hourly_profile', HOURLY_COLS, @payload.dig(:calls_diagnostics, :hourly_profile))]
    when 'call_log' then [table_block('calls_log', CALL_LOG_COLS, @payload.dig(:calls_diagnostics, :call_log))]
    when 'ai_benefit' then ai_blocks
    else all_blocks
    end
  end

  def all_blocks
    [
      kv_block('meta', @payload.fetch(:meta, {})),
      kv_block('summary', @payload.fetch(:summary, {})),
      table_block('source_attribution', SOURCE_COLS, @payload.dig(:source_attribution, :rows))
    ] + clinic_blocks + crm_blocks + [
      table_block('team_end_to_end', TEAM_COLS, @payload.dig(:team_end_to_end, :agents))
    ] + calls_blocks + ai_blocks
  end

  def clinic_blocks
    [
      kv_block('clinic_attendance', @payload.dig(:clinic_breakdown, :attendance) || {}),
      kv_block('clinic_reminders', @payload.dig(:clinic_breakdown, :reminders) || {}),
      table_block('clinic_doctors', DOCTOR_COLS, @payload.dig(:clinic_breakdown, :doctors)),
      table_block('clinic_services', SERVICE_COLS, @payload.dig(:clinic_breakdown, :services))
    ]
  end

  def crm_blocks
    [
      kv_block('crm_summary', @payload.dig(:crm_diagnostics, :summary) || {}),
      closing_reasons_block,
      table_block('crm_stages', STAGE_COLS, @payload.dig(:crm_diagnostics, :stage_conversion_and_time))
    ]
  end

  def closing_reasons_block
    cols = %i[reason deals_count share_percent lost_revenue_kzt]
    table_block('crm_closing_reasons', cols, @payload.dig(:crm_diagnostics, :closing_reasons))
  end

  def calls_blocks
    [
      kv_block('calls_summary', @payload.dig(:calls_diagnostics, :summary) || {}),
      table_block('calls_hourly_profile', HOURLY_COLS, @payload.dig(:calls_diagnostics, :hourly_profile)),
      table_block('calls_log', CALL_LOG_COLS, @payload.dig(:calls_diagnostics, :call_log))
    ]
  end

  def ai_blocks
    esc_cols = %i[reason_id label count share_percent]
    [
      kv_block('ai_benefit_summary', (@payload.dig(:ai_benefit, :summary) || {}).merge(@payload.dig(:ai_benefit, :night_weekend) || {})),
      table_block('ai_daily_series', AI_DAILY_COLS, @payload.dig(:ai_benefit, :daily_series)),
      table_block('ai_escalation_reasons', esc_cols, @payload.dig(:ai_benefit, :escalation_reasons))
    ]
  end

  def kv_block(title, hash)
    lines = [["# #{title}"], %w[metric value]]
    hash.each { |key, val| lines << [key.to_s, val] }
    lines
  end

  def table_block(title, columns, rows)
    lines = [["# #{title}"], columns.map(&:to_s)]
    Array(rows).each { |row| lines << columns.map { |col| row[col] } }
    lines
  end
end
