# frozen_string_literal: true

# Streams assistant answer deltas for reply suggestions to listeners (see Captain::ReplySuggestion::DraftStream).
module Captain::Runtime::AnswerStream
  EVENT = :answer_delta

  class << self
    def enabled?(context_wrapper)
      context = context_wrapper&.context
      Captain::Runtime::Runner.reply_suggestion?(context) && !context[:part_run] && context_wrapper.callback_manager.listening?(EVENT)
    end

    def consumer(agent_name, context_wrapper)
      emit = ->(piece) { context_wrapper.callback_manager.emit(EVENT, agent_name, piece, context_wrapper) }
      state = fresh_stream_state
      lambda do |chunk|
        process_chunk(chunk, state, emit)
      rescue StandardError => e
        Rails.logger.warn("[Captain::Runtime] answer stream skipped a chunk: #{e.class}")
      end
    end

    private

    def fresh_stream_state
      { final_by_key: {}, id_by_key: {}, last_key: nil, buffered: [], suppressed: false, non_final_seen: false, final_keys: Set.new }
    end

    def process_chunk(chunk, state, emit)
      status = Llm::OpenRouterServerToolsPatch.stream_chunk_status(chunk)
      return process_status_aware_chunk(chunk, status, state, emit) unless status.nil?

      (piece = extract_chunk_piece(chunk, state)) && non_empty_string?(piece) && emit.call(piece)
    end

    def process_status_aware_chunk(chunk, status, state, emit)
      finish_reasons = Array(status[:finish_reasons])
      terminal = finish_reasons.any?
      if refused_chunk_status?(status, finish_reasons)
        suppress_buffered_final!(state)
        state.replace(fresh_stream_state) if terminal
        return
      end

      emit_or_buffer_chunk(chunk, state, emit)
      flush_terminal!(state, emit) if terminal
    end

    def refused_chunk_status?(status, finish_reasons)
      status[:refusal].present? || finish_reasons.intersect?(Llm::StructuredOutputPolicy::CONTENT_FILTER_FINISH_REASONS)
    end

    def emit_or_buffer_chunk(chunk, state, emit)
      if (text = chunk_text(chunk))
        state[:last_key] = nil
        emit.call(text) unless state[:suppressed]
        return
      end

      piece = extract_final_tool_piece(chunk, state)
      state[:buffered] << piece if !state[:suppressed] && non_empty_string?(piece)
    end

    def flush_terminal!(state, emit)
      state[:buffered].each { |buffered| emit.call(buffered) } unless state[:suppressed]
      state.replace(fresh_stream_state)
    end

    def suppress_buffered_final!(state) = (state[:suppressed] = true) && state[:buffered].clear

    def extract_chunk_piece(chunk, state)
      (text = chunk_text(chunk)) ? ((state[:last_key] = nil) || text) : extract_final_tool_piece(chunk, state)
    end

    def extract_final_tool_piece(chunk, state)
      deltas = Llm::OpenRouterServerToolsPatch.stream_tool_deltas(chunk)
      return join_fragments(deltas.filter_map { |delta| stream_delta_fragment(delta, state) }) if deltas.is_a?(Array) && deltas.any?

      extract_chunk_tool_calls_piece(chunk, state)
    end

    def extract_chunk_tool_calls_piece(chunk, state)
      tool_calls = chunk.respond_to?(:tool_calls) ? chunk.tool_calls : nil
      return nil unless tool_calls.respond_to?(:each) && tool_calls.any?

      join_fragments(tool_calls.filter_map { |map_key, tc| tool_call_fragment(map_key, tc, state) })
    end

    def stream_delta_fragment(delta, state)
      key = delta[:index].nil? ? (delta[:id].presence&.to_s || state[:last_key]) : delta[:index]
      update_stream_tool_state!(state, key, name: delta[:name], id: delta[:id])
      delta[:arguments] if state[:final_by_key][key] && non_empty_string?(delta[:arguments])
    end

    def tool_call_fragment(map_key, tool_call, state)
      id = read_attr(tool_call, :id)
      key = id.present? ? id.to_s : (map_key.to_s.presence || state[:last_key])
      update_stream_tool_state!(state, key, name: read_attr(tool_call, :name), id: id)
      args = read_attr(tool_call, :arguments)
      args if state[:final_by_key][key] && non_empty_string?(args)
    end

    def update_stream_tool_state!(state, key, name:, id:)
      state[:last_key] = key unless key.nil?
      reset_if_new_tool_id!(state, key, id)
      return if name.blank?

      is_final = (name.to_s == Llm::StructuredOutputTool::TOOL_NAME)
      state[:final_by_key][key] = is_final
      is_final ? state[:final_keys] << [key, state[:id_by_key][key]] : state[:non_final_seen] = true
      suppress_buffered_final!(state) if (state[:non_final_seen] && state[:final_keys].any?) || state[:final_keys].size > 1
    end

    def reset_if_new_tool_id!(state, key, id)
      return if id.blank? || state[:id_by_key][key] == id.to_s

      state[:id_by_key][key] = id.to_s
      state[:final_by_key][key] = false
    end

    def read_attr(obj, method_name) = obj.respond_to?(method_name) ? obj.public_send(method_name) : nil
    def join_fragments(fragments) = fragments.empty? ? nil : fragments.join
    def chunk_text(chunk) = chunk.respond_to?(:content) && non_empty_string?(chunk.content) ? chunk.content : nil
    def non_empty_string?(value) = value.is_a?(String) && !value.empty?
  end
end
