# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Onelink::Mcp::ResponseRedactor do
  describe '.csv' do
    it 'writes UTF-8 CSV when the input uses another tagged encoding' do
      value = "summary\nCafé\n"

      expect(described_class.csv(value.encode(Encoding::ISO_8859_1))).to eq(value)
    end

    it 'rejects invalid bytes even if the input is tagged UTF-8' do
      expect { described_class.csv("summary\n\xFF\n") }.to raise_error(Encoding::InvalidByteSequenceError)
    end
  end
end
