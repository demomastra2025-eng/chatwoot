# frozen_string_literal: true

# String, escape, and RFC-8259 UTF-16 surrogate-pair scanning steps for Cursor.
module Llm::OpenRouterStreamJsonPrefix::StringSteps
  STRING_CHUNK = /[^"\\\x00-\x1f]+/
  SIMPLE_ESCAPE_BYTES = '"\\/bfnrt'.bytes.to_set.freeze

  private

  def enter_string!(scanner, after_phase)
    scanner.pos += 1
    @phase = :str
    @str_after = after_phase
    @str_mode = :normal
  end

  def step_string!(scanner, str)
    while @phase == :str && !scanner.eos?
      case @str_mode
      when :normal then step_string_normal!(scanner, str)
      when :escape then step_string_escape!(scanner, str)
      when :need_low then step_string_low_surrogate!(scanner, str)
      end
    end
  end

  def step_string_normal!(scanner, str)
    return if scanner.skip(STRING_CHUNK)

    byte = str.getbyte(scanner.pos)
    return advance_phase!(scanner, @str_after) if byte == 34
    return fail! unless byte == 92

    scanner.pos += 1
    @str_mode = :escape
    @esc_len = 1
    @esc_code = 0
  end

  def step_string_escape!(scanner, str)
    return step_escape_first!(scanner, str.getbyte(scanner.pos)) if @esc_len == 1

    step_escape_hex!(scanner, str)
  end

  def step_escape_first!(scanner, byte)
    if SIMPLE_ESCAPE_BYTES.include?(byte)
      scanner.pos += 1
      @str_mode = :normal
    elsif byte == 117
      scanner.pos += 1
      @esc_len = 2
    else
      fail!
    end
  end

  def step_escape_hex!(scanner, str)
    while @esc_len < 6 && !scanner.eos?
      return fail! unless (digit = hex_digit(str.getbyte(scanner.pos)))

      scanner.pos += 1
      @esc_code = (@esc_code << 4) | digit
      @esc_len += 1
      return fail! if @esc_len == 4 && @esc_code.between?(0xDC, 0xDF)
    end
    finish_unicode_escape! if @esc_len == 6
  end

  def finish_unicode_escape!
    return fail! if @esc_code.between?(0xDC00, 0xDFFF)

    if @esc_code.between?(0xD800, 0xDBFF)
      @str_mode = :need_low
      @low_pos = 0
    else
      @str_mode = :normal
    end
  end

  def step_string_low_surrogate!(scanner, str)
    while @low_pos < 6 && !scanner.eos?
      return fail! unless valid_low_surrogate_byte?(@low_pos, str.getbyte(scanner.pos))

      scanner.pos += 1
      @low_pos += 1
    end
    @str_mode = :normal if @low_pos == 6
  end

  def valid_low_surrogate_byte?(pos, byte)
    case pos
    when 0 then byte == 92
    when 1 then byte == 117
    when 2 then byte == 68 || byte == 100
    when 3 then byte.between?(67, 70) || byte.between?(99, 102)
    else !hex_digit(byte).nil?
    end
  end

  def hex_digit(byte)
    return byte - 48 if byte.between?(48, 57)
    return byte - 55 if byte.between?(65, 70)
    return byte - 87 if byte.between?(97, 102)

    nil
  end
end
