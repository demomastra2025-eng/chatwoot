# frozen_string_literal: true

# The answer of the agent of a reply suggestion, as the model writes it. A reply suggestion has a listener for the pieces of the
# text (the :answer_delta callback, see Captain::ReplySuggestion::DraftStream); the runner then asks the model to stream, and every
# piece of text that arrives is handed to the listener. Streaming changes how the answer arrives, never what it is: the runner gets
# the same complete message at the end, and everything after that (the checks, the outcome) runs on it as before.
#
# Only the agent that answers the manager streams. A live conversation, the playground and a council part do not: there is nobody to
# show the text to, or the text is not the answer (the editor of a council merges the texts of its parts).
module Captain::Runtime::AnswerStream
  EVENT = :answer_delta

  class << self
    def enabled?(context_wrapper)
      context = context_wrapper&.context
      return false unless Captain::Runtime::Runner.reply_suggestion?(context)
      return false if context[:part_run]

      context_wrapper.callback_manager.listening?(EVENT)
    end

    # The block the runtime gives to the model call: it passes the text of each streamed chunk to the listeners. A chunk without
    # text (a piece of a tool call, the usage at the end) says nothing. It never raises into the call it listens to.
    def consumer(agent_name, context_wrapper)
      manager = context_wrapper.callback_manager
      state = { final_by_key: {}, id_by_key: {}, last_key: nil }
      lambda do |chunk|
        piece = extract_chunk_piece(chunk, state)
        manager.emit(EVENT, agent_name, piece, context_wrapper) if piece.is_a?(String) && !piece.empty?
      rescue StandardError => e
        Rails.logger.warn("[Captain::Runtime] answer stream skipped a chunk: #{e.class}")
      end
    end

    private

    def extract_chunk_piece(chunk, state)
      text = chunk.respond_to?(:content) ? chunk.content : nil
      if text.is_a?(String) && !text.empty?
        state[:last_key] = nil
        return text
      end

      extract_final_tool_piece(chunk, state)
    end

    def extract_final_tool_piece(chunk, state)
      deltas = Llm::OpenRouterServerToolsPatch.stream_tool_deltas(chunk)
      return extract_stream_deltas_piece(deltas, state) if deltas.is_a?(Array) && deltas.any?

      extract_tool_calls_piece(chunk, state)
    end

    def extract_stream_deltas_piece(deltas, state)
      fragments = []
      deltas.each do |delta|
        key = delta_stream_key(delta, state)
        update_stream_tool_state!(state, key, name: delta[:name], id: delta[:id])
        next unless state[:final_by_key][key]

        args = delta[:arguments]
        fragments << args if args.is_a?(String) && !args.empty?
      end

      fragments.empty? ? nil : fragments.join
    end

    def extract_tool_calls_piece(chunk, state)
      tool_calls = chunk.respond_to?(:tool_calls) ? chunk.tool_calls : nil
      return nil unless tool_calls.respond_to?(:each) && tool_calls.any?

      fragments = tool_calls.filter_map { |map_key, tool_call| tool_call_fragment(map_key, tool_call, state) }
      fragments.empty? ? nil : fragments.join
    end

    def tool_call_fragment(map_key, tool_call, state)
      key = tool_call_stream_key(map_key, tool_call, state)
      update_stream_tool_state!(
        state, key,
        name: tool_call.respond_to?(:name) ? tool_call.name : nil,
        id: tool_call.respond_to?(:id) ? tool_call.id : nil
      )
      return unless state[:final_by_key][key]

      args = tool_call.respond_to?(:arguments) ? tool_call.arguments : nil
      args if args.is_a?(String) && !args.empty?
    end

    def delta_stream_key(delta, state)
      return delta[:index] unless delta[:index].nil?
      return delta[:id].to_s if delta[:id].present?

      state[:last_key]
    end

    def tool_call_stream_key(map_key, tool_call, state)
      id = tool_call.respond_to?(:id) ? tool_call.id : nil
      return id.to_s if id.present?
      return map_key.to_s if !map_key.nil? && map_key.to_s.present?

      state[:last_key]
    end

    def update_stream_tool_state!(state, key, name:, id:)
      state[:last_key] = key unless key.nil?
      reset_if_new_tool_id!(state, key, id)
      return if name.blank?

      state[:final_by_key][key] = (name.to_s == Llm::StructuredOutputTool::TOOL_NAME)
    end

    def reset_if_new_tool_id!(state, key, id)
      return if id.blank?

      normalized_id = id.to_s
      return if state[:id_by_key][key] == normalized_id

      state[:id_by_key][key] = normalized_id
      state[:final_by_key][key] = false
    end
  end
end
