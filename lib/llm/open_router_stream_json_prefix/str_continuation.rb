# frozen_string_literal: true

# Fast byte-level pre-filter distinguishing key-string vs object/array value-string continuations.
module Llm::OpenRouterStreamJsonPrefix::StrContinuation
  KEY_BIT = 1
  VAL_OBJ_BIT = 2
  VAL_ARR_BIT = 4
  ALL_BITS = KEY_BIT | VAL_OBJ_BIT | VAL_ARR_BIT
  AFTER_CLOSE_BYTES = [44, 93, 125].freeze
  SIMPLE_ESCAPE_BYTES = '"\\/bfnrt'.bytes.to_set.freeze

  module_function

  def mask(incoming)
    return ALL_BITS unless incoming.is_a?(String) && !incoming.empty?

    scan_mask(incoming, incoming.bytesize)
  end

  def possible?(incoming, group = nil)
    bits = mask(incoming)
    group ? bits.anybits?(Llm::OpenRouterStreamJsonPrefix::Cursor::STR_GROUP_BITS.fetch(group, 0)) : bits.positive?
  end

  def scan_mask(raw, len)
    idx = 0
    while idx < len
      byte = raw.getbyte(idx)
      return after_close_mask(raw, idx + 1, len) if byte == 34
      return 0 unless (idx = next_byte_idx(raw, byte, idx, len))
    end
    ALL_BITS
  end

  def next_byte_idx(raw, byte, idx, len)
    return nil if byte < 0x20
    return idx + 1 unless byte == 92

    advance_escape_idx(raw, idx, len)
  end

  def after_close_mask(raw, idx, len)
    pos = skip_ws(raw, idx, len)
    return ALL_BITS if pos >= len

    after = skip_ws(raw, pos + 1, len)
    after_token_mask(raw.getbyte(pos), after < len ? raw.getbyte(after) : nil)
  end

  def after_token_mask(byte, after_byte)
    case byte
    when 58 then after_byte.nil? || value_start_byte?(after_byte) ? KEY_BIT : 0
    when 44 then after_comma_mask(after_byte)
    when 125 then after_close_byte_mask(after_byte, VAL_OBJ_BIT)
    when 93 then after_close_byte_mask(after_byte, VAL_ARR_BIT)
    else 0
    end
  end

  def after_comma_mask(after_byte)
    return VAL_OBJ_BIT | VAL_ARR_BIT if after_byte.nil? || after_byte == 34

    value_start_byte?(after_byte) ? VAL_ARR_BIT : 0
  end

  def after_close_byte_mask(after_byte, bit) = after_byte.nil? || AFTER_CLOSE_BYTES.include?(after_byte) ? bit : 0
  def value_start_byte?(byte) = Llm::OpenRouterStreamJsonPrefix::Cursor::VALUE_START_BYTES.include?(byte)

  def skip_ws(raw, idx, len)
    ws = Llm::OpenRouterStreamJsonPrefix::ByteHelpers::WS_BYTES
    idx += 1 while idx < len && ws.include?(raw.getbyte(idx))
    idx
  end

  def advance_escape_idx(raw, idx, len)
    return len if idx + 1 >= len

    esc = raw.getbyte(idx + 1)
    return idx + 2 if SIMPLE_ESCAPE_BYTES.include?(esc)
    return nil unless esc == 117

    stop = [idx + 6, len].min
    pos = idx + 2
    pos += 1 while pos < stop && Llm::OpenRouterStreamJsonPrefix::Cursor::HEX_BYTES.include?(raw.getbyte(pos))
    pos == stop ? pos : nil
  end
end
