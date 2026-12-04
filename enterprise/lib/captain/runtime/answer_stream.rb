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
      { schema: schema, tool_transport: tool_transport, final_by_key: {}, id_by_key: {}, last_key: nil,
        buffered: [], suppressed: false, any_tool_seen: false, non_final_seen: false, final_keys: Set.new }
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
    def raw_text_blocked?(state) = state[:tool_transport] || state[:any_tool_seen] || state[:suppressed]

    def emit_or_buffer_chunk(chunk, state, emit)
      piece = extract_final_tool_piece(chunk, state)
      state[:buffered] << piece if !state[:suppressed] && non_empty_string?(piece)
      if !raw_text_blocked?(state) && (text = chunk_text(chunk))
        (state[:last_key] = nil) || emit.call(text)
      end
    end

    def flush_terminal!(state, reasons, emit)
      state[:buffered].each(&emit) if flushable_final_buffer?(state, reasons)
      state.replace(fresh_stream_state(state[:schema], tool_transport: state[:tool_transport]))
    end

    def flushable_final_buffer?(state, finish_reasons)
      return false if state[:suppressed] || state[:buffered].empty? || !finish_reasons.intersect?(CLEAN_TOOL_FINISH_REASONS)

      Llm::StructuredOutputPolicy.valid_payload?(state[:schema], JSON.parse(state[:buffered].join))
    rescue JSON::ParserError
      false
    end

    def suppress_buffered_final!(state) = (state[:suppressed] = true) && state[:buffered].clear

    def extract_chunk_piece(chunk, state)
      !state[:tool_transport] && (t = chunk_text(chunk)) ? ((state[:last_key] = nil) || t) : extract_final_tool_piece(chunk, state)
    end

    def extract_final_tool_piece(chunk, state)
      deltas = Llm::OpenRouterServerToolsPatch.stream_tool_deltas(chunk)
      return deltas_piece(deltas, state) if deltas.is_a?(Array) && deltas.any?

      tool_calls = read_attr(chunk, :tool_calls)
      calls_piece(tool_calls, state) if tool_calls.respond_to?(:each) && tool_calls.any?
    end

    def calls_piece(calls, state) = (state[:any_tool_seen] = true) && join_fragments(calls.filter_map { |k, tc| tool_call_fragment(k, tc, state) })

    def deltas_piece(deltas, state)
      (state[:any_tool_seen] = true) && (seen = Set.new) && join_fragments(deltas.filter_map { |d| stream_delta_fragment(d, state, seen) })
    end

    def stream_delta_fragment(delta, state, seen)
      key = delta[:index].nil? ? (delta[:id].presence&.to_s || state[:last_key]) : delta[:index]
      suppress_buffered_final!(state) if !key.nil? && !seen.add?(key)
      apply_tool_fragment(state, key, name: delta[:name], id: delta[:id], args: delta[:arguments])
    end

    def tool_call_fragment(map_key, tool_call, state)
      id = read_attr(tool_call, :id)
      key = id.present? ? id.to_s : (map_key.to_s.presence || state[:last_key])
      apply_tool_fragment(state, key, name: read_attr(tool_call, :name), id: id, args: read_attr(tool_call, :arguments))
    end

    def apply_tool_fragment(state, key, name:, id:, args:)
      state[:last_key] = key unless key.nil?
      bind_tool_id!(state, key, id)
      record_tool_name!(state, key, name) if name.present?
      state[:final_by_key][key] && non_empty_string?(args) ? args : nil
    end

    def record_tool_name!(state, key, name)
      is_final = (name.to_s == Llm::StructuredOutputTool::TOOL_NAME)
      state[:final_by_key][key] = is_final
      is_final ? state[:final_keys] << [key, state[:id_by_key][key]] : state[:non_final_seen] = true
      suppress_buffered_final!(state) if (state[:non_final_seen] && state[:final_keys].any?) || state[:final_keys].size > 1
    end

    def bind_tool_id!(state, key, id)
      return if id.blank? || state[:id_by_key][key] == id.to_s

      prev = state[:id_by_key][key]
      state[:id_by_key][key] = id.to_s
      return (state[:final_keys] << [key, id.to_s] if state[:final_keys].delete?([key, nil])) if prev.nil?

      (state[:final_by_key][key] = false) || (suppress_buffered_final!(state) if state[:final_keys].any?)
    end

    def read_attr(obj, method_name) = obj.respond_to?(method_name) ? obj.public_send(method_name) : nil
    def join_fragments(fragments) = fragments.empty? ? nil : fragments.join
    def chunk_text(chunk) = chunk.respond_to?(:content) && non_empty_string?(chunk.content) ? chunk.content : nil
    def non_empty_string?(value) = value.is_a?(String) && !value.empty?
  end
end
