# frozen_string_literal: true

# Streams assistant answer deltas for reply suggestions to listeners (see Captain::ReplySuggestion::DraftStream).
module Captain::Runtime::AnswerStream
  EVENT = :answer_delta
  CLEAN_TOOL_FINISH_REASONS = %w[tool_calls stop].freeze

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
      { schema: schema, tool_transport: tool_transport, tracker: ToolTracker.new, buffered: [], suppressed: false }
    end

    def process_chunk(chunk, state, emit)
      if (status = Llm::OpenRouterServerToolsPatch.stream_chunk_status(chunk))
        process_status_aware_chunk(chunk, status, state, emit)
      elsif (piece = extract_chunk_piece(chunk, state)) && non_empty_string?(piece)
        emit.call(piece)
      end
    end

    def process_status_aware_chunk(chunk, status, state, emit)
      finish_reasons = Array(status[:finish_reasons])
      refused?(status, finish_reasons) ? suppress_buffered_final!(state) : emit_or_buffer_chunk(chunk, state, emit)
      flush_terminal!(state, finish_reasons, emit) if finish_reasons.any?
    end

    def refused?(status, reasons) = status[:refusal].present? || reasons.intersect?(Llm::StructuredOutputPolicy::CONTENT_FILTER_FINISH_REASONS)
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
      return [] if state[:suppressed] || state[:tracker].final_conflict? || !finish_reasons.intersect?(CLEAN_TOOL_FINISH_REASONS)

      pieces = resolved_final_pieces(state)
      return [] if pieces.empty?

      Llm::StructuredOutputPolicy.valid_payload?(state[:schema], JSON.parse(pieces.join)) ? pieces : []
    rescue JSON::ParserError
      []
    end

    def resolved_final_pieces(state)
      resolved = state[:tracker].resolved_final_arguments
      return [] unless resolved

      state[:buffered].join == resolved ? state[:buffered] : [resolved]
    end

    def suppress_buffered_final!(state)
      state[:suppressed] = true
      state[:buffered].clear
    end

    def extract_chunk_piece(chunk, state)
      if !state[:tool_transport] && (text = chunk_text(chunk))
        state[:tracker].clear_last_key!
        return text
      end

      state[:tracker].extract_piece(chunk, on_suppress: -> { suppress_buffered_final!(state) })
    end

    def chunk_text(chunk) = chunk.respond_to?(:content) && non_empty_string?(chunk.content) ? chunk.content : nil
    def non_empty_string?(value) = value.is_a?(String) && !value.empty?
  end
end
