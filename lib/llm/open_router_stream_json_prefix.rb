# frozen_string_literal: true

# Incremental JSON-object prefix validator for streamed tool-call argument chunks.
module Llm::OpenRouterStreamJsonPrefix
  module_function

  def state(raw, cursor = nil) = cursor_for(raw, cursor).public_state

  def complete?(raw, cursor = nil)
    return false unless raw.is_a?(String) && !raw.empty?
    return false if first_non_ws_byte(raw, cursor) != 123

    cursor_for(raw, cursor).done?
  end

  def accepts_value?(raw, cursor = nil) = cursor_for(raw, cursor).accepts_value?
  def phase_group(raw, cursor = nil) = cursor_for(raw, cursor).phase_group
  def closing_signature(raw, cursor = nil) = cursor_for(raw, cursor).closing_signature
  def first_non_ws_byte(raw, cursor = nil) = cursor ? cursor.first_non_ws_byte!(raw) : ByteHelpers.first_non_ws_byte(raw)
  def non_blank_bytes?(raw, cursor = nil) = cursor ? cursor.non_blank_bytes?(raw) : ByteHelpers.non_blank_bytes?(raw)
  def leading_bytes(incoming) = ByteHelpers.leading_bytes(incoming)

  def required_closes(incoming, in_string: false, escaped: false)
    ByteHelpers.required_closes(incoming, in_string: in_string, escaped: escaped)
  end

  def phase_group_accepts?(group, first_byte, non_ws_byte) = Cursor.phase_group_accepts?(group, first_byte, non_ws_byte)

  def valid_continuation?(existing, incoming, cursor = nil)
    return false unless existing.is_a?(String) && incoming.is_a?(String)

    base = cursor_for(existing, cursor)
    return valid_utf8_split_continuation?(base, existing, incoming) if base.utf8_invalid?
    return false if base.invalid?
    return true if incoming.empty?

    !base.dup.advance_stream_chunk!(incoming).permanently_invalid?
  end

  def cursor_for(raw, cursor = nil)
    return Cursor.invalid unless raw.is_a?(String)

    (cursor || Cursor.new).sync!(raw)
  end

  def valid_utf8_split_continuation?(base, existing, incoming)
    return false if incoming.empty?

    pending = existing.byteslice(base.synced_len..)
    combined = (+'' << pending.b << incoming.b).force_encoding(Encoding::UTF_8)
    !base.dup.clear_utf8_invalid!.advance_stream_chunk!(combined).permanently_invalid?
  end
end

require_relative 'open_router_stream_json_prefix/cursor'
