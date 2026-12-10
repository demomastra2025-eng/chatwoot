# frozen_string_literal: true

require 'strscan'
require_relative 'byte_helpers'
require_relative 'sync_steps'
require_relative 'string_steps'
require_relative 'scalar_steps'

# Incremental, resumable RFC-8259 JSON-object prefix state machine with strict UTF-8 and surrogate-pair validation.
class Llm::OpenRouterStreamJsonPrefix::Cursor
  include Llm::OpenRouterStreamJsonPrefix::SyncSteps
  include Llm::OpenRouterStreamJsonPrefix::StringSteps
  include Llm::OpenRouterStreamJsonPrefix::ScalarSteps

  WS = /[ \t\r\n]+/
  VALUE_START_BYTES = '{["-0123456789tfn'.bytes.to_set.freeze
  ARR_VAL_START_BYTES = (VALUE_START_BYTES | [']'.ord]).freeze
  NON_WS_ALLOWED = {
    root: '{'.bytes.to_set.freeze, obj_key_or_end: '"}'.bytes.to_set.freeze,
    obj_key: '"'.bytes.to_set.freeze, obj_colon: ':'.bytes.to_set.freeze,
    val: VALUE_START_BYTES, arr_val: ARR_VAL_START_BYTES,
    after_val_obj: ',}'.bytes.to_set.freeze, after_val_arr: ',]'.bytes.to_set.freeze
  }.freeze
  NUM_CONT_BYTES = {
    num: "0123456789.eE+-,}] \t\r\n".bytes.to_set.freeze,
    num_done_obj: "0123456789.eE+-,} \t\r\n".bytes.to_set.freeze,
    num_done_arr: "0123456789.eE+-,] \t\r\n".bytes.to_set.freeze
  }.freeze
  WS_OK_GROUPS = %i[root obj_key_or_end obj_key obj_colon val arr_val after_val_obj after_val_arr num_done_obj num_done_arr done].freeze
  STR_GROUP_BITS = { str_key: 1, str_val_obj: 2, str_val_arr: 4 }.freeze
  STR_GROUPS = %i[str_key str_val_obj str_val_arr str_esc str_hex str_low_bs utf8_split].freeze
  STR_ESC_BYTES = '"\/bfnrtu'.bytes.to_set.freeze
  HEX_BYTES = '0123456789abcdefABCDEF'.bytes.to_set.freeze
  ALL_PHASE_GROUPS = %i[
    root obj_key_or_end obj_key obj_colon val arr_val after_val_obj after_val_arr
    num num_done_obj num_done_arr keyword str_key str_val_obj str_val_arr str_esc str_hex str_low_bs utf8_split
  ].freeze
  NUM_COMPLETE_PHASES = %i[num_zero num_int num_frac num_exp_digits].freeze
  OPEN_PHASES = %i[str num_sign num_dot num_exp num_exp_sign keyword].freeze
  NUM_PHASES = (NUM_COMPLETE_PHASES + %i[num_sign num_dot num_exp num_exp_sign]).freeze
  OBJECT_STEP_DISPATCH = { root: :step_root!, obj_key_or_end: :step_obj_key_or_end!, obj_key: :step_obj_key!, obj_colon: :step_obj_colon! }.freeze

  attr_reader :synced_len

  def self.invalid = (@invalid ||= new(phase: :invalid))

  def self.phase_group_accepts?(group, first_byte, non_ws_byte, str_ok: true)
    return %i[utf8_split invalid].exclude?(group) if first_byte.nil?
    return string_group_accepts?(group, first_byte, str_ok) if STR_GROUPS.include?(group)
    return WS_OK_GROUPS.include?(group) if non_ws_byte.nil?

    non_str_group_accepts?(group, first_byte, non_ws_byte)
  end

  def self.non_str_group_accepts?(group, first_byte, non_ws_byte)
    return NUM_CONT_BYTES[group].include?(first_byte) if NUM_CONT_BYTES.key?(group)
    return first_byte.between?(97, 122) if group == :keyword

    NON_WS_ALLOWED[group]&.include?(non_ws_byte) || false
  end

  def self.string_group_accepts?(group, first_byte, str_ok)
    bit = STR_GROUP_BITS[group]
    return (str_ok.is_a?(Integer) ? str_ok.anybits?(bit) : str_ok == true) if bit

    case group
    when :str_esc then STR_ESC_BYTES.include?(first_byte)
    when :str_hex then HEX_BYTES.include?(first_byte)
    when :str_low_bs then first_byte == 92
    when :utf8_split then (first_byte & 0xC0) == 0x80
    else false
    end
  end

  def initialize(phase: :root) = reset!(phase: phase)

  def initialize_copy(source) = super.tap { @stack = source.instance_variable_get(:@stack).dup }

  def invalid? = @phase == :invalid || @utf8_invalid
  def permanently_invalid? = @phase == :invalid
  def utf8_invalid? = @utf8_invalid
  def can_hold_incomplete_utf8? = @phase == :str && @str_mode == :normal
  def done? = @phase == :done && !@utf8_invalid
  def accepts_value? = !@utf8_invalid && (@phase == :val || @phase == :arr_val)
  def clear_utf8_invalid! = ((@utf8_invalid = false) || self)

  def public_state
    return :invalid if invalid?
    return :open if OPEN_PHASES.include?(@phase)
    return :after_val if NUM_COMPLETE_PHASES.include?(@phase)

    @phase
  end

  def phase_group
    return :utf8_split if @utf8_invalid
    return string_phase_group if @phase == :str
    return container_phase_group(:after_val_obj, :after_val_arr) if @phase == :after_val

    number_phase_group || @phase
  end

  def closing_signature = (@closing_signature ||= @stack.reverse_each.map { |kind| kind == :obj ? '}' : ']' }.join.freeze)

  def advance!(chunk)
    return self if invalid?
    return fail! unless (str = normalize_utf8(chunk))

    scan_from!(str, 0)
    self
  end

  def advance_stream_chunk!(chunk)
    return self if invalid?

    if (str = normalize_utf8(chunk))
      scan_from!(str, 0)
      return self
    end

    advance_incomplete_utf8!(chunk)
  end

  private

  def string_phase_group
    return (@str_after == :obj_colon ? :str_key : container_phase_group(:str_val_obj, :str_val_arr)) if @str_mode == :normal
    return :str_low_bs if @str_mode == :need_low && @low_pos.zero?

    escape_first_byte? ? :str_esc : :str_hex
  end

  def escape_first_byte? = (@str_mode == :escape && @esc_len == 1) || (@str_mode == :need_low && @low_pos == 1)

  def container_phase_group(obj_group, arr_group) = @stack.last == :obj ? obj_group : arr_group

  def number_phase_group
    return container_phase_group(:num_done_obj, :num_done_arr) if NUM_COMPLETE_PHASES.include?(@phase)

    :num if NUM_PHASES.include?(@phase)
  end

  def reset!(phase: :root)
    @stack = []
    @phase = phase
    @str_after = nil
    @str_mode = :normal
    @esc_len = @esc_code = @low_pos = @kw_pos = @synced_len = @last_checked_len = 0
    @kw_target = @closing_signature = nil
    @utf8_invalid = false
    reset_ws_state!
    self
  end

  def fail! = ((@phase = :invalid) && self)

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

  def step_object!(scanner, byte) = ((h = OBJECT_STEP_DISPATCH[@phase]) ? send(h, scanner, byte) : fail!)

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
    @closing_signature = nil
    @phase = next_phase
  end

  def advance_close!(scanner, kind)
    return fail! unless @stack.last == kind

    scanner.pos += 1
    @stack.pop
    @closing_signature = nil
    @phase = @stack.empty? ? :done : :after_val
  end

  def advance_phase!(scanner, next_phase) = ((scanner.pos += 1) && (@phase = next_phase))

  def start_value!(scanner, byte)
    return open_container!(scanner, :obj, :obj_key_or_end) if byte == 123
    return open_container!(scanner, :arr, :arr_val) if byte == 91
    return enter_string!(scanner, :after_val) if byte == 34
    return start_keyword!(scanner, byte) if KEYWORDS.key?(byte)

    start_number!(scanner, byte)
  end
end
