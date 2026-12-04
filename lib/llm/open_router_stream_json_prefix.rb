# frozen_string_literal: true

# Incremental JSON-object prefix validator for streamed tool-call argument chunks.
module Llm::OpenRouterStreamJsonPrefix
  CACHE_KEY = :onelink_openrouter_stream_json_prefix_cache
  WS_BYTES = [32, 9, 13, 10].freeze

  module_function

  def state(raw) = cursor_for(raw).public_state
  def complete?(raw) = raw.is_a?(String) && !raw.empty? && cursor_for(raw).done?
  def accepts_value?(raw) = cursor_for(raw).accepts_value?
  def phase_group(raw) = cursor_for(raw).phase_group

  def valid_continuation?(existing, incoming)
    return false unless existing.is_a?(String) && incoming.is_a?(String)

    base = cursor_for(existing)
    return false if base.invalid?
    return true if incoming.empty?

    !base.dup.advance!(incoming).invalid?
  end

  def cursor_for(raw)
    return Cursor.invalid unless raw.is_a?(String)

    cache = (Thread.current[CACHE_KEY] ||= ObjectSpace::WeakMap.new)
    entry = cache[raw]
    return entry if entry&.exact_match?(raw)
    return entry.advance_from!(raw, entry.synced_len) if entry&.prefix_match?(raw)

    cache[raw] = Cursor.new.advance_from!(raw, 0)
  end

  def leading_bytes(incoming)
    return [nil, nil] unless incoming.is_a?(String) && !incoming.empty?

    first = incoming.getbyte(0)
    idx = 0
    len = incoming.bytesize
    idx += 1 while idx < len && WS_BYTES.include?(incoming.getbyte(idx))
    [first, idx < len ? incoming.getbyte(idx) : nil]
  end

  def phase_group_accepts?(group, first_byte, non_ws_byte) = Cursor.phase_group_accepts?(group, first_byte, non_ws_byte)
end

require_relative 'open_router_stream_json_prefix/cursor'
