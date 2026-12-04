# frozen_string_literal: true

require 'strscan'
require_relative 'string_steps'
require_relative 'scalar_steps'

# Incremental, resumable RFC-8259 JSON-object prefix state machine with strict UTF-8 and surrogate-pair validation.
class Llm::OpenRouterStreamJsonPrefix::Cursor
  include Llm::OpenRouterStreamJsonPrefix::StringSteps
  include Llm::OpenRouterStreamJsonPrefix::ScalarSteps

  WS = /[ \t\r\n]+/
  VALUE_START_BYTES = '{["-0123456789tfn'.bytes.to_set.freeze
  ARR_VAL_START_BYTES = (VALUE_START_BYTES | [']'.ord]).freeze
  NON_WS_ALLOWED = {
    root: '{'.bytes.to_set.freeze, obj_key_or_end: '"}'.bytes.to_set.freeze,
    obj_key: '"'.bytes.to_set.freeze, obj_colon: ':'.bytes.to_set.freeze,
    val: VALUE_START_BYTES, arr_val: ARR_VAL_START_BYTES, after_val: ',}]'.bytes.to_set.freeze
  }.freeze
  NUM_CONT_BYTES = "0123456789.eE+-,}] \t\r\n".bytes.to_set.freeze
  WS_OK_GROUPS = %i[root obj_key_or_end obj_key obj_colon val arr_val after_val num_done done].freeze
  NUM_GROUPS = %i[num num_done].freeze
  NUM_COMPLETE_PHASES = %i[num_zero num_int num_frac num_exp_digits].freeze
  OPEN_PHASES = %i[str num_sign num_dot num_exp num_exp_sign keyword].freeze
  NUM_PHASES = (NUM_COMPLETE_PHASES + %i[num_sign num_dot num_exp num_exp_sign]).freeze
  FAST_ENCODINGS = [Encoding::UTF_8, Encoding::ASCII_8BIT, Encoding::US_ASCII].freeze
  OBJECT_STEP_DISPATCH = { root: :step_root!, obj_key_or_end: :step_obj_key_or_end!, obj_key: :step_obj_key!, obj_colon: :step_obj_colon! }.freeze

  attr_reader :synced_len

  def self.invalid = (@invalid ||= new(phase: :invalid))

  def self.phase_group_accepts?(group, first_byte, non_ws_byte)
    return true if group == :str
    return WS_OK_GROUPS.include?(group) if non_ws_byte.nil?
    return NUM_CONT_BYTES.include?(first_byte) if NUM_GROUPS.include?(group)
    return first_byte.between?(97, 122) if group == :keyword

    NON_WS_ALLOWED[group]&.include?(non_ws_byte) || false
  end

  def initialize(phase: :root)
    @stack = []
    @phase = phase
    @str_after = nil
    @str_mode = :normal
    @esc_len = @esc_code = @low_pos = @kw_pos = @synced_len = 0
    @kw_target = @b0 = @bmid = @blast = nil
  end

  def initialize_copy(source)
    super
    @stack = source.instance_variable_get(:@stack).dup
  end

  def invalid? = @phase == :invalid
  def done? = @phase == :done
  def accepts_value? = @phase == :val || @phase == :arr_val

  def public_state
    return :open if OPEN_PHASES.include?(@phase)
    return :after_val if NUM_COMPLETE_PHASES.include?(@phase)

    @phase
  end

  def phase_group
    return :num_done if NUM_COMPLETE_PHASES.include?(@phase)
    return :num if NUM_PHASES.include?(@phase)

    @phase
  end

  def exact_match?(raw) = raw.frozen? || (raw.bytesize == @synced_len && prefix_intact?(raw))
  def prefix_match?(raw) = !raw.frozen? && FAST_ENCODINGS.include?(raw.encoding) && raw.bytesize > @synced_len && prefix_intact?(raw)

  def advance!(chunk)
    return self if invalid?
    return fail! unless (str = normalize_utf8(chunk))

    scan_from!(str, 0)
    self
  end

  def advance_from!(raw, start_pos)
    return record_sync!(raw) if invalid?
    return fail_sync!(raw) unless (str = normalize_utf8(raw))

    scan_from!(str, start_pos)
    record_sync!(raw)
  end

  private

  def prefix_intact?(raw)
    @synced_len.zero? ||
      (raw.getbyte(0) == @b0 && raw.getbyte(@synced_len - 1) == @blast && raw.getbyte(@synced_len >> 1) == @bmid)
  end

  def record_sync!(raw)
    @synced_len = raw.bytesize
    if @synced_len.positive?
      @b0 = raw.getbyte(0)
      @bmid = raw.getbyte(@synced_len >> 1)
      @blast = raw.getbyte(@synced_len - 1)
    end
    self
  end

  def fail! = ((@phase = :invalid) && self)
  def fail_sync!(raw) = (fail! && record_sync!(raw))

  def normalize_utf8(raw)
    return nil unless raw.is_a?(String) && raw.valid_encoding?
    return raw if raw.encoding == Encoding::UTF_8 || raw.ascii_only?
    return utf8_from_binary(raw) if raw.encoding == Encoding::ASCII_8BIT

    raw.encode(Encoding::UTF_8)
  rescue EncodingError
    nil
  end

  def utf8_from_binary(raw)
    utf8 = raw.dup.force_encoding(Encoding::UTF_8)
    utf8 if utf8.valid_encoding?
  end

  def scan_from!(str, start_pos)
    return if start_pos >= str.bytesize

    scanner = StringScanner.new(str)
    scanner.pos = start_pos
    step_phase!(scanner, str) until @phase == :invalid || scanner.eos?
  end

  def step_phase!(scanner, str)
    return step_string!(scanner, str) if @phase == :str
    return step_keyword!(scanner, str) if @phase == :keyword
    return step_number!(scanner, str) if NUM_PHASES.include?(@phase)

    step_structural!(scanner, str)
  end

  def step_structural!(scanner, str)
    scanner.skip(WS)
    return if scanner.eos?

    byte = str.getbyte(scanner.pos)
    case @phase
    when :val then start_value!(scanner, byte)
    when :arr_val then byte == 93 ? advance_close!(scanner, :arr) : start_value!(scanner, byte)
    when :after_val then step_after_val!(scanner, byte)
    else step_object!(scanner, byte)
    end
  end

  def step_object!(scanner, byte)
    handler = OBJECT_STEP_DISPATCH[@phase]
    handler ? send(handler, scanner, byte) : fail!
  end

  def step_root!(scanner, byte) = byte == 123 ? open_container!(scanner, :obj, :obj_key_or_end) : fail!
  def step_obj_key!(scanner, byte) = byte == 34 ? enter_string!(scanner, :obj_colon) : fail!
  def step_obj_colon!(scanner, byte) = byte == 58 ? advance_phase!(scanner, :val) : fail!

  def step_obj_key_or_end!(scanner, byte)
    return advance_close!(scanner, :obj) if byte == 125
    return enter_string!(scanner, :obj_colon) if byte == 34

    fail!
  end

  def step_after_val!(scanner, byte)
    return advance_phase!(scanner, @stack.last == :obj ? :obj_key : :val) if byte == 44
    return advance_close!(scanner, :obj) if byte == 125
    return advance_close!(scanner, :arr) if byte == 93

    fail!
  end

  def open_container!(scanner, kind, next_phase)
    scanner.pos += 1
    @stack << kind
    @phase = next_phase
  end

  def advance_close!(scanner, kind)
    return fail! unless @stack.last == kind

    scanner.pos += 1
    @stack.pop
    @phase = @stack.empty? ? :done : :after_val
  end

  def advance_phase!(scanner, next_phase)
    scanner.pos += 1
    @phase = next_phase
  end

  def start_value!(scanner, byte)
    return open_container!(scanner, :obj, :obj_key_or_end) if byte == 123
    return open_container!(scanner, :arr, :arr_val) if byte == 91
    return enter_string!(scanner, :after_val) if byte == 34
    return start_keyword!(scanner, byte) if KEYWORDS.key?(byte)

    start_number!(scanner, byte)
  end
end
