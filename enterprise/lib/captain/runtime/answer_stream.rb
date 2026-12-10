# frozen_string_literal: true

# Streams assistant answer deltas for reply suggestions to listeners (see Captain::ReplySuggestion::DraftStream).
module Captain::Runtime::AnswerStream
  EVENT = :answer_delta
  CLEAN_TOOL_FINISH_REASONS = %w[tool_calls stop tool_use end_turn function_call completed].freeze

  class << self
    def enabled?(wrapper)
      ctx = wrapper&.context
      ctx.present? && Captain::Runtime::Runner.reply_suggestion?(ctx) && !ctx[:part_run] && wrapper.callback_manager.listening?(EVENT)
    end

    def consumer(agent_name, context_wrapper, schema: nil, tool_transport: false)
      emit = ->(piece) { context_wrapper.callback_manager.emit(EVENT, agent_name, piece, context_wrapper) }
      state = fresh_stream_state(schema, tool_transport: tool_transport)
      lambda do |chunk|
        process_chunk(chunk, state, emit)
      rescue StandardError => e
        Rails.logger.warn("[Captain::Runtime] answer stream skipped a chunk: #{e.class}")
      end
    end

    private

    def fresh_stream_state(schema, tool_transport: false)
      { schema: schema, tool_transport: tool_transport, tracker: ToolTracker.new,
        buffered: [], suppressed: false, finish_reasons: [], end_hook_registered: false }
    end

    def process_chunk(chunk, state, emit)
      if (status = Llm::OpenRouterServerToolsPatch.stream_chunk_status(chunk))
        process_status_aware_chunk(chunk, status, state, emit)
      else
        process_legacy_chunk(chunk, state, emit)
      end
    end

    def process_legacy_chunk(chunk, state, emit)
      piece = extract_chunk_piece(chunk, state)
      emit.call(piece) if !state[:suppressed] && non_empty_string?(piece)
    end

    def process_status_aware_chunk(chunk, status, state, emit)
      managed = register_managed_stream!(status, state, emit)
      finish_reasons = Array(status[:finish_reasons])
      state[:finish_reasons].concat(finish_reasons)
      refused?(status, finish_reasons) ? suppress_buffered_final!(state) : emit_or_buffer_chunk(chunk, state, emit)
      flush_terminal!(state, state[:finish_reasons].uniq, emit) if !managed && finish_reasons.any?
    end

    def register_managed_stream!(status, state, emit)
      return false unless status[:stream_managed]
      return true if state[:end_hook_registered]

      registered = Llm::OpenRouterServerToolsPatch.register_stream_end_callback! { |end_status| safe_finish_stream!(state, end_status, emit) }
      state[:end_hook_registered] = registered
    end

    def safe_finish_stream!(state, end_status, emit)
      finish_managed_stream!(state, end_status, emit)
    rescue StandardError => e
      Rails.logger.warn("[Captain::Runtime] answer stream end failed: #{e.class}")
    end

    def finish_managed_stream!(state, end_status, emit)
      reasons = (state[:finish_reasons] + Array(end_status[:finish_reasons])).uniq
      suppress_buffered_final!(state) if !end_status[:completed] || end_status[:ambiguous_tool_calls] || refused?(end_status, reasons)
      flush_terminal!(state, reasons, emit)
    end

    def refused?(status, reasons) = status[:refusal].present? || reasons.intersect?(Llm::StructuredOutputPolicy::CONTENT_FILTER_FINISH_REASONS)
    def clean_finish_reasons?(reasons) = reasons.any? && reasons.all? { CLEAN_TOOL_FINISH_REASONS.include?(it) }
    def raw_text_blocked?(state) = state[:tool_transport] || state[:tracker].any_tool_seen? || state[:suppressed]

    def emit_or_buffer_chunk(chunk, state, emit)
      piece = state[:tracker].extract_piece(chunk, on_suppress: -> { suppress_buffered_final!(state) })
      state[:buffered] << piece if !state[:suppressed] && non_empty_string?(piece)
      return if raw_text_blocked?(state) || !(text = chunk_text(chunk))

      state[:tracker].clear_last_key!
      emit.call(text)
    end

    def flush_terminal!(state, reasons, emit)
      flushable_final_pieces(state, reasons).each(&emit)
      state.replace(fresh_stream_state(state[:schema], tool_transport: state[:tool_transport]))
    end

    def flushable_final_pieces(state, finish_reasons)
      return [] if state[:suppressed] || state[:tracker].final_conflict? || !clean_finish_reasons?(finish_reasons)

      pieces = resolved_final_pieces(state)
      return [] if pieces.empty?

      valid_final_payload?(state[:schema], pieces.join) ? pieces : []
    rescue JSON::ParserError
      []
    end

    def valid_final_payload?(schema, raw)
      parsed = JSON.parse(raw)
      Llm::OpenRouterStreamJsonPrefix.valid_utf8_value?(parsed) && Llm::StructuredOutputPolicy.valid_payload?(schema, parsed)
    end

    def resolved_final_pieces(state)
      resolved = state[:tracker].resolved_final_arguments
      return [] unless resolved

      state[:buffered].all?(&:valid_encoding?) && state[:buffered].join == resolved ? state[:buffered] : [resolved]
    end

    def suppress_buffered_final!(state)
      state[:suppressed] = true
      state[:buffered].clear
    end

    def extract_chunk_piece(chunk, state)
      piece = state[:tracker].extract_piece(chunk, on_suppress: -> { suppress_buffered_final!(state) })
      return piece if non_empty_string?(piece)
      return nil if raw_text_blocked?(state) || !(text = chunk_text(chunk))

      state[:tracker].clear_last_key!
      text
    end

    def chunk_text(chunk) = chunk.respond_to?(:content) && non_empty_string?(chunk.content) ? chunk.content : nil
    def non_empty_string?(value) = value.is_a?(String) && !value.empty?
  end
end
