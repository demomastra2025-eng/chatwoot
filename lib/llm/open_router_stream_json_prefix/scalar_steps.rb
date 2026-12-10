# frozen_string_literal: true

# Number and keyword (true/false/null) scanning steps for Cursor.
module Llm::OpenRouterStreamJsonPrefix::ScalarSteps
  DIGITS = /\d+/
  KEYWORDS = { 116 => 'true', 102 => 'false', 110 => 'null' }.freeze
  NUM_STEP_DISPATCH = {
    num_sign: :step_num_sign!, num_zero: :step_num_zero!, num_int: :step_num_int!,
    num_dot: :step_num_dot!, num_frac: :step_num_frac!, num_exp: :step_num_exp!,
    num_exp_sign: :step_num_exp_sign!, num_exp_digits: :step_num_exp_digits!
  }.freeze

  private

  def start_keyword!(scanner, byte)
    scanner.pos += 1
    @phase = :keyword
    @kw_target = KEYWORDS[byte]
    @kw_pos = 1
  end

  def step_keyword!(scanner, str)
    while @kw_pos < @kw_target.bytesize && !scanner.eos?
      return fail! unless str.getbyte(scanner.pos) == @kw_target.getbyte(@kw_pos)

      scanner.pos += 1
      @kw_pos += 1
    end
    @phase = :after_val if @kw_pos == @kw_target.bytesize
  end

  def start_number!(scanner, byte)
    return advance_phase!(scanner, :num_sign) if byte == 45
    return advance_phase!(scanner, :num_zero) if byte == 48
    return (scanner.skip(DIGITS) && (@phase = :num_int)) if byte.between?(49, 57)

    fail!
  end

  def step_number!(scanner, str) = send(NUM_STEP_DISPATCH[@phase], scanner, str.getbyte(scanner.pos))
  def step_num_dot!(scanner, byte) = step_num_digits!(scanner, byte, :num_frac)
  def step_num_exp_sign!(scanner, byte) = step_num_digits!(scanner, byte, :num_exp_digits)
  def step_num_exp_digits!(scanner, byte) = byte.between?(48, 57) ? scanner.skip(DIGITS) : (@phase = :after_val)

  def step_num_sign!(scanner, byte)
    return advance_phase!(scanner, :num_zero) if byte == 48
    return (scanner.skip(DIGITS) && (@phase = :num_int)) if byte.between?(49, 57)

    fail!
  end

  def step_num_zero!(scanner, byte)
    return advance_phase!(scanner, :num_dot) if byte == 46
    return advance_phase!(scanner, :num_exp) if byte == 101 || byte == 69
    return fail! if byte.between?(48, 57)

    @phase = :after_val
  end

  def step_num_int!(scanner, byte)
    return scanner.skip(DIGITS) if byte.between?(48, 57)
    return advance_phase!(scanner, :num_dot) if byte == 46
    return advance_phase!(scanner, :num_exp) if byte == 101 || byte == 69

    @phase = :after_val
  end

  def step_num_frac!(scanner, byte)
    return scanner.skip(DIGITS) if byte.between?(48, 57)
    return advance_phase!(scanner, :num_exp) if byte == 101 || byte == 69

    @phase = :after_val
  end

  def step_num_exp!(scanner, byte)
    return advance_phase!(scanner, :num_exp_sign) if byte == 43 || byte == 45

    step_num_digits!(scanner, byte, :num_exp_digits)
  end

  def step_num_digits!(scanner, byte, next_phase)
    return fail! unless byte.between?(48, 57)

    scanner.skip(DIGITS)
    @phase = next_phase
  end
end
