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

  def phase_group_accepts?(group, first_byte, non_ws_byte, str_ok: true)
    Cursor.phase_group_accepts?(group, first_byte, non_ws_byte, str_ok: str_ok)
  end

  def phase_groups = Cursor::ALL_PHASE_GROUPS
  def normal_str_group?(group) = Cursor::STR_GROUP_BITS.key?(group)
  def str_continuation_mask(incoming) = StrContinuation.mask(incoming)
  def str_continuation_possible?(incoming, group = nil) = StrContinuation.possible?(incoming, group)

  def valid_utf8_string?(value)
    return false unless value.is_a?(String) && value.valid_encoding?
    return true if value.encoding == Encoding::UTF_8 || value.ascii_only?
    return value.dup.force_encoding(Encoding::UTF_8).valid_encoding? if value.encoding == Encoding::ASCII_8BIT

    value.encode(Encoding::UTF_8).valid_encoding?
  rescue EncodingError
    false
  end

  def valid_utf8_value?(value)
    case value
    when String then value.valid_encoding?
    when Array then value.all? { valid_utf8_value?(it) }
    when Hash then value.all? { |k, v| valid_utf8_value?(k) && valid_utf8_value?(v) }
    else true
    end
  end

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
require_relative 'open_router_stream_json_prefix/str_continuation'
