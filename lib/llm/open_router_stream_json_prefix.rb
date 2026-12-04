# frozen_string_literal: true

require 'strscan'

# Validates whether a string is a syntactically valid prefix of a JSON object and classifies its trailing state.
module Llm::OpenRouterStreamJsonPrefix
  WS = /[ \t\r\n]*/
  STRING_CHUNK = /[^"\\\x00-\x1f]+/
  ESCAPE_SEQ = %r{\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4})}
  TRUNCATED_ESCAPE = /\\(?:u[0-9a-fA-F]{0,3})?\z/
  KEYWORDS = %w[true false null].freeze

  module_function

  def valid_continuation?(existing, incoming)
    existing.is_a?(String) && incoming.is_a?(String) && state("#{existing}#{incoming}") != :invalid
  end

  def accepts_value?(raw) = %i[val arr_val].include?(state(raw))
  def state(raw) = raw.is_a?(String) ? scan(StringScanner.new(raw)) : :invalid

  def scan(scanner)
    stack = []
    cur = :root
    loop do
      scanner.skip(WS)
      return cur if scanner.eos?

      cur = step(scanner, stack, cur)
      return cur if %i[open invalid].include?(cur)
    end
  end

  def step(scanner, stack, cur)
    case cur
    when :val then scan_value(scanner, stack)
    when :arr_val then scanner.scan(']') ? close_container(stack, :arr) : scan_value(scanner, stack)
    when :after_val then step_after_val(scanner, stack)
    else step_object(scanner, stack, cur)
    end
  end

  def step_object(scanner, stack, cur)
    case cur
    when :root then open_container(scanner, stack, '{', :obj, :obj_key_or_end)
    when :obj_key_or_end then scanner.scan('}') ? close_container(stack, :obj) : scan_key(scanner)
    when :obj_key then scan_key(scanner)
    when :obj_colon then scanner.scan(':') ? :val : :invalid
    else :invalid
    end
  end

  def scan_key(scanner) = scanner.scan('"') ? scan_string(scanner, :obj_colon) : :invalid

  def step_after_val(scanner, stack)
    return (stack.last == :obj ? :obj_key : :val) if scanner.scan(',')
    return close_container(stack, :obj) if scanner.scan('}')
    return close_container(stack, :arr) if scanner.scan(']')

    :invalid
  end

  def open_container(scanner, stack, token, kind, next_state)
    return :invalid unless scanner.scan(token)

    stack << kind
    next_state
  end

  def close_container(stack, kind)
    return :invalid unless stack.last == kind

    stack.pop
    stack.empty? ? :done : :after_val
  end

  def scan_value(scanner, stack)
    return open_container(scanner, stack, '{', :obj, :obj_key_or_end) if scanner.check('{')
    return open_container(scanner, stack, '[', :arr, :arr_val) if scanner.check('[')
    return scan_string(scanner, :after_val) if scanner.scan('"')
    return scan_number(scanner) if scanner.check(/[-0-9]/)
    return scan_keyword(scanner) if scanner.check(/[tfn]/)

    :invalid
  end

  def scan_string(scanner, after_state)
    loop do
      return :open if scanner.eos?
      next if scanner.scan(STRING_CHUNK) || scanner.scan(ESCAPE_SEQ)
      return after_state if scanner.scan('"')
      return :open if scanner.scan(TRUNCATED_ESCAPE)

      return :invalid
    end
  end

  def scan_number(scanner)
    scanner.scan('-')
    return :open if scanner.eos?
    return :invalid unless scanner.scan(/0|[1-9]\d*/)

    scan_number_fraction(scanner)
  end

  def scan_number_fraction(scanner)
    return :after_val if scanner.eos?

    if scanner.scan('.')
      return :open if scanner.eos?
      return :invalid unless scanner.scan(/\d+/)
    end
    scan_number_exponent(scanner)
  end

  def scan_number_exponent(scanner)
    return :after_val if scanner.eos? || !scanner.scan(/[eE]/)
    return :open if scanner.eos?

    scanner.scan(/[+-]/)
    return :open if scanner.eos?

    scanner.scan(/\d+/) ? :after_val : :invalid
  end

  def scan_keyword(scanner)
    return :after_val if scanner.scan(/true|false|null/)

    KEYWORDS.any? { |kw| kw.start_with?(scanner.rest) } ? :open : :invalid
  end
end
