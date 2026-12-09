# frozen_string_literal: true

class Reports::EndToEnd::LedgerRowParser
  APPT_SPEC = {
    int: %i[id base_price_kzt price_kzt],
    opt_int: %i[contact_id conversation_id crm_deal_id owner_id created_by_id resource_id service_id],
    str: %i[status source service_name service_category resource_name resource_specialty],
    bool: %i[resource_active completed rescheduled early_cancelled true_no_show],
    time: %i[starts_at created_at]
  }.freeze

  DEAL_SPEC = {
    int: %i[id pipeline_id stage_id amount_kzt amount_minor],
    opt_int: %i[contact_id conversation_id selected_appointment_id owner_id creator_id],
    str: %i[outcome], bool: %i[ai_attributed], time: %i[created_at closed_at updated_at]
  }.freeze

  KASPI_SPEC = {
    int: %i[id net_amount_kzt],
    opt_int: %i[contact_id conversation_id appointment_id crm_deal_id created_by_id],
    str: [], bool: [], time: %i[effective_at]
  }.freeze

  class << self
    def cast_appointment(row)
      out = extract_spec(row, APPT_SPEC)
      out[:ai_created] = out[:source] == 'captain' || cast_bool(row['ai_command_created'])
      out
    end

    def cast_deal(row)
      out = extract_spec(row, DEAL_SPEC)
      out[:closing_reasons] = parse_reasons(row['closing_reasons'])
      out
    end

    def cast_kaspi(row)
      extract_spec(row, KASPI_SPEC)
    end

    def parse_utc(value)
      return value.utc if value.respond_to?(:utc)

      value.present? ? Time.zone.parse(value.to_s)&.utc : nil
    end

    def cast_bool(value)
      @bool_type ||= ActiveModel::Type::Boolean.new
      @bool_type.cast(value)
    end

    private

    def extract_spec(row, spec)
      out = {}
      spec[:int].each { |key| out[key] = row[key.to_s].to_i }
      spec[:opt_int].each { |key| out[key] = row[key.to_s]&.to_i }
      spec[:str].each { |key| out[key] = row[key.to_s] }
      extract_bool_and_time(row, spec, out)
    end

    def extract_bool_and_time(row, spec, out)
      spec[:bool].each { |key| out[key] = cast_bool(row[key.to_s]) }
      spec[:time].each { |key| out[key] = parse_utc(row[key.to_s]) }
      out
    end

    def parse_reasons(raw)
      items = raw.is_a?(String) ? JSON.parse(raw) : Array(raw)
      items.map(&:to_s).map(&:strip).reject(&:blank?)
    rescue JSON::ParserError
      []
    end
  end
end
