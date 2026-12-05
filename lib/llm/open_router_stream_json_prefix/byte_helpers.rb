# frozen_string_literal: true

# Byte-safe whitespace, UTF-8 boundary, and bracket-closing helpers for OpenRouterStreamJsonPrefix.
module Llm::OpenRouterStreamJsonPrefix::ByteHelpers
  WS_BYTES = [32, 9, 13, 10].freeze
  ASCII_WS_BYTES = [32, 9, 10, 11, 12, 13].freeze

  module_function

  def first_non_ws_byte(raw, ws_bytes = ASCII_WS_BYTES)
    return nil unless raw.is_a?(String) && !raw.empty?

    idx = 0
    len = raw.bytesize
    idx += 1 while idx < len && ws_bytes.include?(raw.getbyte(idx))
    idx < len ? raw.getbyte(idx) : nil
  end

  def non_blank_bytes?(raw) = !first_non_ws_byte(raw, ASCII_WS_BYTES).nil?

  def leading_bytes(incoming)
    return [nil, nil] unless incoming.is_a?(String) && !incoming.empty?

    [incoming.getbyte(0), first_non_ws_byte(incoming, WS_BYTES)]
  end

  def incomplete_utf8_tail_len(raw)
    len = raw.bytesize
    return 0 if len.zero?

    cont = count_trailing_continuations(raw, len)
    lead_idx = len - cont - 1
    return 0 if lead_idx.negative? || cont > 2

    valid_incomplete_utf8_prefix?(raw, lead_idx, cont + 1) ? cont + 1 : 0
  end

  def count_trailing_continuations(raw, len)
    cont = 0
    cont += 1 while cont < 3 && cont < len && (raw.getbyte(len - 1 - cont) & 0xC0) == 0x80
    cont
  end

  def valid_incomplete_utf8_prefix?(raw, lead_idx, tail_len)
    lead = raw.getbyte(lead_idx)
    return lead.between?(0xC2, 0xF4) if tail_len == 1

    second = raw.getbyte(lead_idx + 1)
    return valid_three_byte_lead?(lead, second) || valid_four_byte_lead?(lead, second) if tail_len == 2

    valid_four_byte_lead?(lead, second)
  end

  def valid_three_byte_lead?(lead, second)
    (lead == 0xE0 && second >= 0xA0) || (lead == 0xED && second <= 0x9F) || (lead.between?(0xE1, 0xEF) && lead != 0xED)
  end

  def valid_four_byte_lead?(lead, second)
    (lead == 0xF0 && second >= 0x90) || lead.between?(0xF1, 0xF3) || (lead == 0xF4 && second <= 0x8F)
  end

  def required_closes(incoming, in_string: false, escaped: false)
    return '' unless incoming.is_a?(String) && !incoming.empty?

    state = { in_str: in_string, escaped: escaped, local: [], closes: +'' }
    incoming.bytesize.times do |idx|
      return :invalid unless step_close_byte!(state, incoming.getbyte(idx))
    end
    state[:closes]
  end

  def step_close_byte!(state, byte)
    return step_close_string_byte!(state, byte) if state[:in_str]

    step_close_structural_byte!(state, byte)
  end

  def step_close_string_byte!(state, byte)
    if state[:escaped]
      state[:escaped] = false
    elsif byte == 92
      state[:escaped] = true
    elsif byte == 34
      state[:in_str] = false
    end
    true
  end

  def step_close_structural_byte!(state, byte)
    case byte
    when 34 then state[:in_str] = true
    when 123 then state[:local] << 125
    when 91 then state[:local] << 93
    when 125, 93 then return pop_or_record_close!(state, byte)
    end
    true
  end

  def pop_or_record_close!(state, byte)
    return (state[:closes] << byte) && true if state[:local].empty?
    return state[:local].pop && true if state[:local].last == byte

    false
  end
end
