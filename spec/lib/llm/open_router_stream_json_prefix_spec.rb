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
  end
end
