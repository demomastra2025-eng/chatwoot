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
  end
end
