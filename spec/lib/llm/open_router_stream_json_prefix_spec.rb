# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Llm::OpenRouterStreamJsonPrefix do
  describe 'Unicode and UTF-16 surrogate pair contract (R19 LOW 3)' do
    it 'returns :invalid without raising on invalid UTF-8 bytes' do
      bad_utf8 = "{\"a\":\"x\xFFy\"}".dup.force_encoding(Encoding::UTF_8)
      bad_binary = "{\"a\":\"x\xFFy\"}".b
      bad_tail = "\xFFy\"}".dup.force_encoding(Encoding::UTF_8)

      expect(described_class.state(bad_utf8)).to eq(:invalid)
      expect(described_class.complete?(bad_utf8)).to be(false)
      expect(described_class.state(bad_binary)).to eq(:invalid)
      expect(described_class.valid_continuation?('{"a":"x', bad_tail)).to be(false)
    end

    it 'rejects lone high and lone low UTF-16 surrogates' do
      [
        '{"a":"\uD800"}',
        '{"a":"\uDBFF"}',
        '{"a":"\uD83Da"}',
        '{"a":"\uD83D\u0041"}',
        '{"a":"\uD83D\uD83D\uDE00"}',
        '{"a":"\uDC00"}',
        '{"a":"\uDFFF"}'
      ].each do |raw|
        expect(described_class.state(raw)).to eq(:invalid), "expected :invalid for #{raw}"
        expect(described_class.complete?(raw)).to be(false)
      end
    end

    it 'accepts partial surrogate-pair prefixes as :open and complete valid surrogate pairs as :done' do
      [
        '{"a":"\uD83D',
        '{"a":"\uD83D\\',
        '{"a":"\uD83D\u',
        '{"a":"\uD83D\uD',
        '{"a":"\uD83D\uDE',
        '{"a":"\uD83D\uDE0'
      ].each do |prefix|
        expect(described_class.state(prefix)).to eq(:open), "expected :open for #{prefix}"
      end

      [
        '{"a":"\uD83D\uDE00"}',
        '{"a":"\uD800\uDC00"}',
        '{"a":"\uDBFF\uDFFF"}',
        '{"a":"\uD7FF"}',
        '{"a":"\uE000"}'
      ].each do |valid_json|
        expect(described_class.state(valid_json)).to eq(:done), "expected :done for #{valid_json}"
        expect(described_class.complete?(valid_json)).to be(true)
      end

      expect(described_class.valid_continuation?('{"a":"\uD83D\uDE', '00"}')).to be(true)
      expect(described_class.valid_continuation?('{"a":"\uD83D', '"}')).to be(false)
    end

    it 'advances cached cursors incrementally across split tokens and numbers' do
      buf = +''
      '{"a":"\uD83D\uDE00","n":-12.34e+5,"ok":true}'.chars.each do |ch|
        buf << ch
        expect(described_class.state(buf)).to eq(described_class.state(buf.dup))
      end

      expect(described_class.complete?(buf)).to be(true)
      expect(described_class.valid_continuation?('{"a":0', '1}')).to be(false)
      expect(described_class.valid_continuation?('{"a":1', '2}')).to be(true)
    end

    it 'reflects arbitrary in-place mutations and post-append freezing without stale cache hits (R20 LOW 3)' do
      mutable = +'{"v":"abcdef"}'
      expect(described_class.state(mutable)).to eq(:done)
      mutable.setbyte(1, 'x'.ord)
      expect(described_class.state(mutable)).to eq(:invalid)
      expect(described_class.complete?(mutable)).to be(false)

      open_buf = +'{"v":"abc'
      expect(described_class.state(open_buf)).to eq(:open)
      open_buf << '"}'
      open_buf.freeze
      expect(described_class.state(open_buf)).to eq(:done)
      expect(described_class.complete?(open_buf)).to be(true)
    end

    it 'recovers cleanly across all 3 internal UTF-8 split points of a 4-byte emoji (R20 LOW 3)' do
      full = '{"v":"😀"}'
      [1, 2, 3].each do |split_at|
        cut = 6 + split_at
        head = full.byteslice(0, cut).force_encoding(Encoding::UTF_8)
        rest_emoji = full.byteslice(cut, full.bytesize - cut - 2).force_encoding(Encoding::UTF_8)

        expect(described_class.valid_continuation?(head, "#{rest_emoji}\"}")).to be(true)

        buf = head.dup
        cursor = described_class::Cursor.new
        expect(described_class.state(buf, cursor)).to eq(:invalid)
        buf << rest_emoji
        expect(described_class.state(buf, cursor)).to eq(:open)
        buf << '"}'
        expect(described_class.state(buf, cursor)).to eq(:done)
        expect(described_class.complete?(buf, cursor)).to be(true)
      end
    end

    it 'keeps slot-owned cursor byte scanning strictly linear under forced GC.start every 32 chunks (R20 MEDIUM 1)' do
      chunk = '1234567,' * 4
      [128, 256, 512].each do |count|
        buf = +'{"nums":['
        cursor = described_class::Cursor.new
        buf_bytes = 0
        rescans = 0
        allow(cursor).to receive(:sync_fast_slice!).and_wrap_original do |orig, raw|
          buf_bytes += raw.bytesize - cursor.synced_len
          rescans += 1 if cursor.synced_len.zero? && raw.bytesize > 32
          orig.call(raw)
        end

        count.times do |idx|
          GC.start if idx.positive? && (idx % 32).zero?
          expect(described_class.valid_continuation?(buf, chunk, cursor)).to be(true)
          buf << chunk
        end

        expect(rescans).to eq(0)
        expect(buf_bytes).to eq(9 + ((count - 1) * 32))
      end
    end

    it 'scans leading whitespace incrementally in O(N) bytes across 128/256/512 chunks (R21 MEDIUM 3)' do
      sp32 = ' ' * 32
      counts = [128, 256, 512].map do |n|
        buf = +' '
        cursor = described_class::Cursor.new
        scanned = 0
        allow(cursor).to receive(:scan_leading_ws!).and_wrap_original do |orig, raw, len|
          scanned += (len - cursor.instance_variable_get(:@ws_checked_len))
          orig.call(raw, len)
        end
        expect(described_class.non_blank_bytes?(buf, cursor)).to be(false)
        n.times do
          buf << sp32
          expect(described_class.non_blank_bytes?(buf, cursor)).to be(false)
        end
        buf << '{}'
        expect(described_class.non_blank_bytes?(buf, cursor)).to be(true)
        expect(described_class.complete?(buf, cursor)).to be(true)
        scanned
      end

      expect(counts).to eq([1 + (128 * 32) + 2, 1 + (256 * 32) + 2, 1 + (512 * 32) + 2])
    end

    it 'accepts 3-chunk and 4-chunk UTF-8 emoji splits inside strings while rejecting invalid UTF-8 sequences (R21 LOW 1)' do
      p1 = "{\"v\":\"\xF0".dup.force_encoding(Encoding::UTF_8)
      p2 = "\x9F".dup.force_encoding(Encoding::UTF_8)
      p3 = "\x98".dup.force_encoding(Encoding::UTF_8)
      p4 = "\x80\"}".dup.force_encoding(Encoding::UTF_8)

      cursor = described_class::Cursor.new
      buf = p1.dup
      steps = [p2, p3, p4].map do |part|
        step = [described_class.state(buf, cursor), described_class.valid_continuation?(buf, part, cursor)]
        buf << part
        step
      end
      expect(steps).to eq([[:invalid, true], [:invalid, true], [:invalid, true]])
      expect(described_class.state(buf, cursor)).to eq(:done)
      expect(described_class.complete?(buf, cursor)).to be(true)

      [
        ["{\"v\":\"\xF0", "\x80"],
        ["{\"v\":\"\xED", "\xA0"],
        ["{\"v\":\"\xF4", "\x90"],
        ['{"v":"', "\xFF"],
        ['{"v":', "\xF0"],
        ['{"v":"\\', "\xF0"]
      ].each do |head, incoming|
        expect(described_class.valid_continuation?(head.dup.force_encoding(Encoding::UTF_8),
                                                   incoming.dup.force_encoding(Encoding::UTF_8))).to be(false)
      end
    end

    it 'rejects incompatible standalone JSON objects for string/escape/utf8 phase groups (R22 MEDIUM 2)' do
      lead = described_class.leading_bytes('{"title":"x"}')
      str_ok = described_class.str_continuation_mask('{"title":"x"}')
      rejected = %i[str_key str_val_obj str_val_arr str_esc str_hex str_low_bs utf8_split num_done_obj num_done_arr after_val_obj after_val_arr]
      expect(str_ok).to eq(0)
      expect(rejected.map { |group| described_class.phase_group_accepts?(group, *lead, str_ok: str_ok) }).to all(be(false))
      expect(described_class.phase_group_accepts?(:val, *lead, str_ok: str_ok)).to be(true)
      expect(['{}', '"}', 'n"}'].map { |frag| described_class.str_continuation_possible?(frag) }).to all(be(true))
    end

    it 'distinguishes key-string vs object/array value-string closes with zero false negatives (R24 MEDIUM 2)' do
      groups = ['{"ke', '{"k":"v', '{"k":["v'].map { |prefix| described_class.phase_group(prefix) }
      expect(groups).to eq(%i[str_key str_val_obj str_val_arr])

      rejected_masks = ['{":ordinal":0}', '{"}":0}', '{"]":0}', '{",x":0}'].map { |raw| described_class.str_continuation_mask(raw) }
      expect(rejected_masks).to eq([0, 0, 0, 0])

      matrix = [
        ['{":1":0}', [true, false, false]],
        ['": 1}', [true, false, false]],
        ['"}', [false, true, false]],
        ['"]}', [false, false, true]],
        ['", 2]}', [false, false, true]],
        ['", "b":1}', [false, true, true]]
      ]
      str_groups = %i[str_key str_val_obj str_val_arr]
      actual = matrix.map { |frag, _| str_groups.map { |g| described_class.str_continuation_possible?(frag, g) } }
      expect(actual).to eq(matrix.map(&:last))

      samples = [
        '{"k":"v","a":[1,"x",true,false,null,{"n":-0.5e+2}],"u":"\uD83D\uDE00","e":"a\nb\t\"c\\\\","utf":"привет😀"}',
        '{":ordinal":42,"arr":["a","b",{"nested":"val"}],"empty":{},"list":[]}'
      ]
      mismatches = []
      samples.each do |json|
        (1...json.bytesize).each do |cut|
          head = json.byteslice(0, cut)
          tail = json.byteslice(cut..)
          next unless described_class.valid_continuation?(head, tail)

          group = described_class.phase_group(head)
          lead = described_class.leading_bytes(tail)
          mask = described_class.str_continuation_mask(tail)
          mismatches << [group, head, tail] unless described_class.phase_group_accepts?(group, *lead, str_ok: mask)
        end
      end
      expect(mismatches).to eq([])
    end

    it 'validates UTF-8 buffers and parsed values across all four malformed UTF-8 sequences (R22 LOW 1)' do
      results = ["\xFF", "\xC0\xAF", "\xED\xA0\x80", "\xF4\x90\x80\x80"].map do |bad|
        raw = (+'' << '{"v":"'.b << bad.b << '"}'.b).force_encoding(Encoding::UTF_8)
        [described_class.valid_utf8_string?(raw), described_class.valid_utf8_string?(raw.b),
         described_class.valid_utf8_value?('v' => bad.dup.force_encoding(Encoding::UTF_8))]
      end
      expect(results.flatten).to all(be(false))
      expect(described_class.valid_utf8_string?('{"v":"😀"}')).to be(true)
      expect(described_class.valid_utf8_value?('v' => '😀')).to be(true)
    end
  end
end
