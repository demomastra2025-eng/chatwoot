# frozen_string_literal: true

class Captain::ToolResult
  NORMALIZED_KEYS = %i[success data message error retryable audit].freeze
  MCP_ERROR_KEY = 'isError'
  MCP_ERROR_MESSAGE = 'MCP tool returned an error'
  ERROR_PREFIX = 'ERROR:'
  DEFAULT_SUCCESS_MESSAGE = 'Done'
  # The statuses of a successful answer that changed or created nothing: an update that asked for what the appointment already has,
  # a booking that already exists. The call succeeded; no mutation happened.
  NO_CHANGE_STATUSES = %w[unchanged already_booked].freeze

  CODE_CATALOG = {
    'resource_required' => 'input',
    'invalid_date' => 'input',
    'invalid_date_range' => 'input',
    'invalid_service_id' => 'input',
    'invalid_resource_ids' => 'input',
    'invalid_duration' => 'input',
    'handoff_context_missing' => 'input',
    'contact_missing' => 'input',
    'invalid_appointment_status' => 'input',
    'invalid_appointment_date_range' => 'input',
    'invalid_appointment_date' => 'input',
    'invalid_appointment_pagination' => 'input',
    'invalid_tool_arguments' => 'input',
    'query_required' => 'input',
    'validation_error' => 'input',
    'invalid_iin' => 'input',
    'custom_field_required' => 'input',
    'service_required' => 'input',
    'start_off_grid' => 'input',
    'start_in_past' => 'input',
    'slot_not_searched' => 'input',
    'patient_details_missing' => 'input',
    'medelement_cabinet_invalid' => 'input',
    'service_not_available_for_resource' => 'input',
    'outside_working_hours' => 'input',
    'schedule_not_open' => 'input',
    'resource_not_found' => 'catalog',
    'resource_unavailable' => 'catalog',
    'service_resource_mismatch' => 'catalog',
    'medelement_service_unmapped' => 'catalog',
    'unknown_service' => 'catalog',
    'record_not_found' => 'catalog',
    'db_record_invalid' => 'data',
    'slot_unavailable' => 'data',
    'appointment_not_found' => 'data',
    'appointment_read_only' => 'data',
    'patient_identity_conflict' => 'data',
    'provider_command_in_progress' => 'data',
    'provider_unavailable' => 'transport',
    'medelement_availability_unverified' => 'transport',
    'pending_provider_confirmation' => 'transport',
    'provider_confirmation_failed' => 'transport',
    'transport_timeout' => 'transport',
    'internal_failure' => 'internal',
    'internal_exception' => 'internal',
    'db_unavailable' => 'internal',
    'unclassified_failure' => 'internal',
    'tool_not_bound' => 'policy',
    'tool_policy_denied' => 'policy',
    'tool_inactive' => 'policy',
    'patient_scope_denied' => 'policy',
    'acknowledgement_turn' => 'policy',
    'playground_policy_blocked' => 'policy',
    'playground_confirmation_required' => 'policy',
    'unsupported_external_tool_in_playground' => 'policy',
    'blocked_external_service' => 'policy',
    'blocked_no_adapter' => 'policy',
    'safety_arguments_blocked' => 'safety',
    'safety_result_blocked' => 'safety',
    'safety_unavailable' => 'safety',
    'tool_request_limit' => 'runtime',
    'tool_budget_exceeded' => 'runtime',
    'tool_attempt_limit' => 'runtime',
    'duplicate_failed_tool_call' => 'runtime',
    'parallel_mutating_tool_call' => 'runtime',
    'mutation_retry_blocked' => 'runtime',
    'suggestion_card_limit' => 'runtime',
    'agent_task_not_active' => 'runtime'
  }.transform_values(&:freeze).freeze

  SCHEDULING_FAILURE_CODES = {
    'RESOURCE_REQUIRED' => 'resource_required', 'RESOURCE_NOT_FOUND' => 'resource_not_found',
    'RESOURCE_UNAVAILABLE' => 'resource_unavailable', 'RESOURCE_NOT_AVAILABLE_FOR_SCHEDULING' => 'resource_unavailable',
    'SERVICE_RESOURCE_MISMATCH' => 'service_resource_mismatch', 'SERVICE_NOT_AVAILABLE_FOR_RESOURCE' => 'service_not_available_for_resource',
    'QUERY_REQUIRED' => 'query_required', 'VALIDATION_ERROR' => 'validation_error', 'INVALID_IIN' => 'invalid_iin',
    'CUSTOM_FIELD_REQUIRED' => 'custom_field_required', 'SERVICE_REQUIRED' => 'service_required',
    'START_OFF_GRID' => 'start_off_grid', 'START_IN_PAST' => 'start_in_past',
    'SLOT_CONFLICT' => 'slot_unavailable', 'APPOINTMENT_SLOT_UNAVAILABLE' => 'slot_unavailable',
    'OUTSIDE_WORKING_HOURS' => 'outside_working_hours', 'BLOCKED_BY_BREAK' => 'outside_working_hours',
    'BLOCKED_BY_HOLIDAY' => 'outside_working_hours', 'BLOCKED_BY_VACATION' => 'outside_working_hours',
    'MEDELEMENT_HORIZON_EXCEEDED' => 'schedule_not_open',
    'MEDELEMENT_SERVICE_UNMAPPED' => 'medelement_service_unmapped',
    'MEDELEMENT_CABINET_INVALID' => 'medelement_cabinet_invalid', 'MEDELEMENT_CABINET_REQUIRED' => 'medelement_cabinet_invalid',
    'MEDELEMENT_PATIENT_NAME_INCOMPLETE' => 'patient_details_missing', 'CLIENT_MIDDLE_NAME_REQUIRED' => 'patient_details_missing',
    'CLIENT_BIRTH_DATE_REQUIRED' => 'patient_details_missing', 'IIN_REQUIRED' => 'patient_details_missing',
    'MEDELEMENT_PATIENT_IDENTITY_CONFLICT' => 'patient_identity_conflict',
    'MEDELEMENT_COMMAND_IN_PROGRESS' => 'provider_command_in_progress',
    'MEDELEMENT_BOOKING_UNKNOWN' => 'provider_confirmation_failed',
    'MEDELEMENT_BOOKING_REQUIRES_VERIFICATION' => 'provider_confirmation_failed',
    'APPOINTMENT_NOT_FOUND' => 'appointment_not_found', 'RECORD_NOT_AVAILABLE' => 'appointment_not_found',
    'APPOINTMENT_READ_ONLY' => 'appointment_read_only', 'APPOINTMENT_SOURCE_READ_ONLY' => 'appointment_read_only',
    'APPOINTMENT_EXTERNAL_REF_RESERVED' => 'appointment_read_only', 'MEDELEMENT_RESOURCE_CHANGE_UNSUPPORTED' => 'appointment_read_only',
    'INVALID_DATE' => 'invalid_date', 'INVALID_DATE_RANGE' => 'invalid_date_range',
    'INVALID_SERVICE_ID' => 'invalid_service_id', 'UNKNOWN_SERVICE' => 'unknown_service',
    'INVALID_RESOURCE_IDS' => 'invalid_resource_ids', 'INVALID_DURATION' => 'invalid_duration',
    'PROVIDER_UNAVAILABLE' => 'provider_unavailable', 'MEDELEMENT_AVAILABILITY_UNVERIFIED' => 'medelement_availability_unverified',
    'INTERNAL_FAILURE' => 'internal_failure'
  }.freeze

  COMPACT_REASON_CODES = {
    'time_taken' => 'slot_unavailable',
    'schedule_not_open' => 'schedule_not_open',
    'not_found' => 'appointment_not_found',
    'validation_error' => 'validation_error',
    'invalid_date' => 'invalid_date',
    'invalid_date_range' => 'invalid_date_range',
    'invalid_duration' => 'invalid_duration',
    'invalid_service_id' => 'invalid_service_id',
    'unknown_service' => 'unknown_service',
    'medelement_service_unmapped' => 'medelement_service_unmapped',
    'provider_unavailable' => 'provider_unavailable',
    'internal_failure' => 'internal_failure',
    'pending_provider_confirmation' => 'pending_provider_confirmation',
    'staff_will_help' => 'provider_confirmation_failed'
  }.freeze

  class InputFailure < ArgumentError
    attr_reader :telemetry_code

    def initialize(telemetry_code, message)
      @telemetry_code = telemetry_code
      super(message)
    end
  end

  class << self
    def failure_metadata(code:, http_status: nil, missing_arg_keys: [])
      code = 'unclassified_failure' unless CODE_CATALOG.key?(code)
      status = http_status if http_status.is_a?(Integer) && (100..599).cover?(http_status)
      { error_code: code, error_category: CODE_CATALOG.fetch(code), http_status: status,
        missing_arg_keys: Array(missing_arg_keys).select { |key| key.in?(%w[from to]) }.uniq.sort }
    end

    def exception_metadata(error)
      http_status = resolved_http_status(error.status) if error.is_a?(Scheduling::Error)
      failure_metadata(code: error_code_for_exception(error), http_status: http_status)
    end

    def error_code_for_exception(error)
      case error
      when InputFailure then error.telemetry_code
      when Scheduling::Error then scheduling_failure_code(error.code)
      when ::Crm::Error then crm_failure_code(error)
      else generic_exception_code(error)
      end
    end

    def generic_exception_code(error)
      {
        ActiveRecord::RecordNotFound => 'record_not_found', ActiveRecord::RecordInvalid => 'db_record_invalid',
        ActiveRecord::ConnectionNotEstablished => 'db_unavailable', ActiveRecord::StatementInvalid => 'db_unavailable',
        Timeout::Error => 'transport_timeout', Net::ReadTimeout => 'transport_timeout', Net::OpenTimeout => 'transport_timeout'
      }.find { |type, _value| error.is_a?(type) }&.last || 'internal_exception'
    end

    def scheduling_failure_code(code)
      SCHEDULING_FAILURE_CODES.fetch(code.to_s, 'unclassified_failure')
    end

    def compact_failure_metadata(payload)
      return unless payload.is_a?(Hash)

      body = payload.deep_stringify_keys
      code = body['code'].present? ? scheduling_failure_code(body['code']) : 'unclassified_failure'
      code = COMPACT_REASON_CODES.fetch(body['reason'].to_s, 'unclassified_failure') if code == 'unclassified_failure'
      return if code == 'unclassified_failure'

      failure_metadata(code: code)
    end

    def success(message: nil, data: nil, audit: nil)
      normalize(
        {
          success: true,
          message: message,
          data: data,
          audit: audit
        }
      )
    end

    def failure(error:, message: nil, data: nil, retryable: nil, audit: nil)
      normalize(
        {
          success: false,
          message: message,
          data: data,
          error: error_message(error),
          retryable: retryable,
          audit: audit
        }
      )
    end

    def normalize(result, error: nil, retryable: nil, audit: nil)
      payload = normalized_payload(result)

      if error.present?
        payload[:error] = error_message(error)
        payload[:success] = false
      elsif payload[:error].present?
        payload[:success] = false
      end

      payload[:retryable] = retryable unless retryable.nil?
      payload[:audit] = audit if audit.present?
      payload.compact
    end

    def error?(result)
      normalized = normalize(result)
      normalized[:success] == false || normalized[:error].present?
    end

    # A successful result whose status says that nothing was changed or created (NO_CHANGE_STATUSES). Reads the JSON text a tool
    # returns, a hash, and a normalized result that keeps the tool's JSON in its message or data.
    def no_change?(result)
      return false if result.is_a?(String) && NO_CHANGE_STATUSES.none? { |status| result.include?(status) }

      body = result_body(result)
      !error?(result) && body[:success] != false && body[:error].blank? && NO_CHANGE_STATUSES.include?(body[:status].to_s)
    end

    def render(result, fallback_message: DEFAULT_SUCCESS_MESSAGE)
      normalized = normalize(result)
      return render_error(normalized, fallback_message) if error?(normalized)

      render_success(normalized, fallback_message)
    end

    def render_success(normalized, fallback_message)
      return normalized[:message].to_s if normalized[:message].present? && normalized[:data].blank?
      return serialize_payload(normalized[:data]) if normalized[:data].present? && normalized[:message].blank?

      if normalized[:message].present? && normalized[:data].present?
        return serialize_payload({ message: normalized[:message],
                                   data: normalized[:data] })
      end

      fallback_message
    end

    def success_output(message: nil, data: nil, audit: nil)
      render(success(message: message, data: data, audit: audit))
    end

    def failure_output(error:, message: nil, data: nil, retryable: nil, audit: nil)
      render(failure(error: error, message: message, data: data, retryable: retryable, audit: audit))
    end

    def error_output(message)
      text = Captain::EncodingNormalizer.string(message.to_s).strip
      return ERROR_PREFIX if text.blank?
      return text if text.start_with?(ERROR_PREFIX)

      "#{ERROR_PREFIX} #{text}"
    end

    private

    def result_body(result)
      body = json_object(result)
      return body if body.key?(:status)

      nested = body[:data].is_a?(Hash) ? body[:data].with_indifferent_access : json_object(body[:message])
      nested.key?(:status) ? nested : body
    end

    def json_object(value)
      value = JSON.parse(value) if value.is_a?(String) && value.lstrip.start_with?('{')
      (value.is_a?(Hash) ? value : {}).with_indifferent_access
    rescue JSON::ParserError
      ActiveSupport::HashWithIndifferentAccess.new
    end

    def normalized_payload(result)
      return normalize_mcp_hash(result) if mcp_result_hash?(result)
      return normalize_hash(result) if normalized_hash?(result)

      normalize_raw(result)
    end

    def render_error(normalized, fallback_message)
      return serialize_payload(normalized[:data]) if normalized[:error].blank? && compact_reason_failure?(normalized[:data])

      message = normalized[:error].presence || normalized[:message].presence || fallback_message
      message = message.delete_prefix(ERROR_PREFIX).strip if message.is_a?(String)
      return error_output(message) if unstructured_error?(normalized)

      error_output(
        serialize_payload(
          {
            error: message,
            data: normalized[:data],
            retryable: normalized[:retryable]
          }.compact
        )
      )
    end

    def unstructured_error?(normalized)
      normalized[:data].blank? && normalized[:retryable].nil?
    end

    def mcp_result_hash?(result)
      result.is_a?(Hash) && result.keys.map(&:to_s).include?(MCP_ERROR_KEY)
    end

    def normalize_mcp_hash(result)
      normalized = Captain::EncodingNormalizer.utf8(result).deep_symbolize_keys
      return { success: true, data: normalized } unless truthy_error?(normalized[:isError])

      {
        success: false,
        error: mcp_error_message(normalized),
        data: normalized[:structuredContent]
      }
    end

    def mcp_error_message(result)
      structured_content = result[:structuredContent]
      structured_error = structured_content[:error] if structured_content.is_a?(Hash)
      candidates = [
        structured_error.is_a?(Hash) ? structured_error[:message] : nil,
        structured_error.is_a?(String) ? structured_error : nil,
        structured_content.is_a?(Hash) ? structured_content[:message] : nil,
        mcp_content_text(result[:content])
      ]
      candidates.compact_blank.first || MCP_ERROR_MESSAGE
    end

    def mcp_content_text(content)
      Array(content).filter_map do |item|
        next item if item.is_a?(String)
        next unless item.is_a?(Hash)

        item[:text] || item['text']
      end.join("\n").strip
    end

    def normalized_hash?(result)
      return false unless result.is_a?(Hash)

      result.keys.map(&:to_s).intersect?(NORMALIZED_KEYS.map(&:to_s))
    end

    def normalize_hash(result)
      normalized = Captain::EncodingNormalizer.utf8(result).deep_symbolize_keys
      success = normalized.key?(:success) ? normalized[:success] : !truthy_error?(normalized[:error])
      audit = normalized[:audit]
      if success == false && (!audit.is_a?(Hash) || audit[:failure_metadata].blank?)
        inferred = compact_failure_metadata(normalized[:data])
        audit = (audit.is_a?(Hash) ? audit : {}).merge(failure_metadata: inferred) if inferred
      end
      {
        success: success,
        data: normalized[:data],
        message: normalized[:message],
        error: normalized[:error],
        retryable: normalized[:retryable],
        audit: audit
      }
    end

    def normalize_raw(result)
      return normalize_raw(result.content) if halt_result?(result)
      return normalize_string_raw(result) if result.is_a?(String)

      { success: true, data: Captain::EncodingNormalizer.utf8(result) }
    end

    def normalize_string_raw(result)
      normalized_result = Captain::EncodingNormalizer.string(result)
      compact_result = JSON.parse(normalized_result) if normalized_result.start_with?('{')
      return compact_failure_result(compact_result) if compact_reason_failure?(compact_result)
      return error_string_result(normalized_result) if error_string?(normalized_result)

      { success: true, message: normalized_result }
    rescue JSON::ParserError
      { success: true, message: result }
    end

    def compact_failure_result(compact_result)
      metadata = compact_failure_metadata(compact_result)
      { success: false, data: compact_result, retryable: false, audit: (metadata ? { failure_metadata: metadata } : nil) }.compact
    end

    def error_string_result(normalized_result)
      metadata = error_string_failure_metadata(normalized_result)
      { success: false, error: normalized_result, audit: (metadata ? { failure_metadata: metadata } : nil) }.compact
    end

    def crm_failure_code(error)
      return 'internal_failure' unless error.code.to_s == 'VALIDATION_ERROR'
      return 'custom_field_required' if error.message.to_s.match?(/\Acustom_attributes\.\S+ is required\z/)

      'validation_error'
    end

    def resolved_http_status(status)
      return status if status.is_a?(Integer)
      return Rack::Utils.status_code(status) if status.is_a?(Symbol)
    rescue ArgumentError
      nil
    end

    def error_string_failure_metadata(text)
      body = text.delete_prefix(ERROR_PREFIX).strip
      return unless body.start_with?('{')

      parsed = JSON.parse(body)
      compact_failure_metadata(parsed['data']) if parsed.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end

    def compact_reason_failure?(result)
      result = result.deep_stringify_keys if result.is_a?(Hash)
      return true if compact_appointment_failure?(result)

      return false unless result.is_a?(Hash) && result['success'] == false

      reasons = %w[time_taken staff_will_help not_found validation_error schedule_not_open invalid_date invalid_date_range
                   invalid_duration invalid_service_id unknown_service medelement_service_unmapped provider_unavailable internal_failure]
      keys = %w[success reason last_available_date code correction field error_class next_tool nearest_starts services more_services]
      result['reason'].in?(reasons) && (result.keys - keys).empty?
    end

    def compact_appointment_failure?(result)
      result.is_a?(Hash) && result['success'] == false && result['provider_confirmed'] == false &&
        result['appointment_id'].present? && result['reason'].in?(%w[pending_provider_confirmation staff_will_help]) &&
        result['provider_confirmation_operation'].in?(%w[create_reception move_reception remove_reception]) &&
        result['provider_confirmation_scope'].in?(%w[medelement onelink]) &&
        (result.keys - %w[
          success reason appointment_id doctor_name local_date local_time status provider_confirmed
          provider_confirmation_status provider_confirmation_operation provider_confirmation_scope
          move_state requested_local_date requested_local_time move_guidance error_class
        ]).empty?
    end

    def error_string?(result)
      result.is_a?(String) && result.start_with?(ERROR_PREFIX)
    end

    def truthy_error?(value)
      return value if value.in?([true, false])

      value.present?
    end

    def error_message(error)
      return Captain::EncodingNormalizer.string(error.to_s) unless error.is_a?(StandardError)

      Captain::EncodingNormalizer.string("#{error.is_a?(InputFailure) ? 'ArgumentError' : error.class.name}: #{error.message}")
    end

    def serialize_payload(value)
      return Captain::EncodingNormalizer.string(value) if value.is_a?(String)

      JSON.generate(Captain::EncodingNormalizer.utf8(value))
    rescue StandardError
      Captain::EncodingNormalizer.string(value.to_s)
    end

    def halt_result?(result)
      defined?(RubyLLM::Tool::Halt) && result.is_a?(RubyLLM::Tool::Halt)
    end
  end
end
