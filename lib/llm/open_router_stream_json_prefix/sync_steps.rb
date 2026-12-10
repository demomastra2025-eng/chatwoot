# frozen_string_literal: true

# Append-only cursor syncing and UTF-8 split recovery helpers for Cursor.
module Llm::OpenRouterStreamJsonPrefix::SyncSteps
  FAST_ENCODINGS = [Encoding::UTF_8, Encoding::ASCII_8BIT, Encoding::US_ASCII].freeze

  def sync!(raw)
    return self.class.invalid unless raw.is_a?(String)
    return reset_and_scan!(raw) if requires_reset?(raw)
    return self if raw.bytesize == @last_checked_len
    return mark_checked!(raw.bytesize) if @phase == :invalid && !@utf8_invalid

    sync_fast_slice!(raw)
  end

  def first_non_ws_byte!(raw)
    return nil unless raw.is_a?(String) && !raw.empty?

    len = raw.bytesize
    reset_ws_state! if len < @ws_checked_len
    return @first_non_ws_byte unless @first_non_ws_byte.nil?
    return nil if len == @ws_checked_len

    scan_leading_ws!(raw, len)
  end

  def non_blank_bytes?(raw) = !first_non_ws_byte!(raw).nil?

  private

  def reset_ws_state!
    @ws_checked_len = 0
    @first_non_ws_byte = nil
  end

  def scan_leading_ws!(raw, len)
    idx = @ws_checked_len
    ws = Llm::OpenRouterStreamJsonPrefix::ByteHelpers::ASCII_WS_BYTES
    idx += 1 while idx < len && ws.include?(raw.getbyte(idx))
    @ws_checked_len = idx
    @first_non_ws_byte = idx < len ? raw.getbyte(idx) : nil
  end

  def requires_reset?(raw) = FAST_ENCODINGS.exclude?(raw.encoding) || raw.bytesize < @synced_len
  def mark_checked!(len) = ((@last_checked_len = len) && self)

  def reset_and_scan!(raw)
    reset!
    return sync_fast_slice!(raw) if FAST_ENCODINGS.include?(raw.encoding)

    advance!(raw)
    @synced_len = @last_checked_len = raw.bytesize
    self
  end

  def sync_fast_slice!(raw)
    slice = @synced_len.zero? ? raw : raw.byteslice(@synced_len..)
    if (str = normalize_utf8(slice))
      @utf8_invalid = false
      scan_from!(str, 0)
      @synced_len = @last_checked_len = raw.bytesize
      return self
    end

    handle_invalid_utf8_slice!(slice, raw.bytesize)
  end

  def advance_incomplete_utf8!(chunk)
    tail = Llm::OpenRouterStreamJsonPrefix::ByteHelpers.incomplete_utf8_tail_len(chunk)
    return fail! if tail.zero?
    return fail! unless scan_valid_prefix!(chunk, chunk.bytesize - tail, update_synced: false) && can_hold_incomplete_utf8?

    @utf8_invalid = true
    self
  end

  def handle_invalid_utf8_slice!(slice, total_len)
    tail = Llm::OpenRouterStreamJsonPrefix::ByteHelpers.incomplete_utf8_tail_len(slice)
    return fail_permanent!(total_len) if tail.zero?
    return fail_permanent!(total_len) unless scan_valid_prefix!(slice, slice.bytesize - tail) && can_hold_incomplete_utf8?

    @utf8_invalid = true
    @last_checked_len = total_len
    self
  end

  def scan_valid_prefix!(slice, prefix_len, update_synced: true)
    return true unless prefix_len.positive?

    valid_prefix = normalize_utf8(slice.byteslice(0, prefix_len))
    return false unless valid_prefix

    scan_from!(valid_prefix, 0)
    return false if @phase == :invalid

    @synced_len += prefix_len if update_synced
    true
  end

  def fail_permanent!(total_len)
    @phase = :invalid
    @utf8_invalid = false
    @synced_len = @last_checked_len = total_len
    self
  end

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
end
