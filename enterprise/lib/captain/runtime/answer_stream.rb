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
      streaming_final_tool = false
      lambda do |chunk|
        piece, streaming_final_tool = extract_chunk_piece(chunk, streaming_final_tool)
        manager.emit(EVENT, agent_name, piece, context_wrapper) if piece.is_a?(String) && piece.present?
      rescue StandardError => e
        Rails.logger.warn("[Captain::Runtime] answer stream skipped a chunk: #{e.class}")
      end
    end

    private

    def extract_chunk_piece(chunk, streaming_final_tool)
      text = chunk.respond_to?(:content) ? chunk.content : nil
      return [text, false] if text.is_a?(String) && text.present?

      extract_final_tool_piece(chunk, streaming_final_tool)
    end

    def extract_final_tool_piece(chunk, streaming_final_tool)
      tool_calls = chunk.respond_to?(:tool_calls) ? chunk.tool_calls : nil
      return [nil, streaming_final_tool] unless tool_calls.respond_to?(:each_value) && tool_calls.present?

      fragments = []
      tool_calls.each_value do |tool_call|
        streaming_final_tool = next_streaming_final_tool_state(tool_call, streaming_final_tool)
        fragment = final_tool_argument_fragment(tool_call) if streaming_final_tool
        fragments << fragment if fragment
      end

      [fragments.join.presence, streaming_final_tool]
    end

    def next_streaming_final_tool_state(tool_call, current_state)
      name = tool_call.respond_to?(:name) ? tool_call.name : nil
      return name.to_s == Llm::StructuredOutputTool::TOOL_NAME if name.present?

      id = tool_call.respond_to?(:id) ? tool_call.id : nil
      return false if id.present?

      current_state
    end

    def final_tool_argument_fragment(tool_call)
      args = tool_call.respond_to?(:arguments) ? tool_call.arguments : nil
      args if args.is_a?(String) && args.present?
    end
  end
end
