require 'rails_helper'

RSpec.describe Captain::ObservabilityProjection do
  let(:payload) do
    { model: 'private', provider: 'private', by_model: { 'private' => 2 }, cost_by_model: { 'private' => 1 },
      top_providers: ['private'], provider_failure_count: 3, status: 'completed', duration_ms: 123,
      details: [{ 'model_name' => 'private', 'nested' => { 'gen_ai.provider.name' => 'private', 'count' => 2 } }] }
  end

  it 'removes technical identifiers recursively while retaining business metrics' do
    expect(described_class.call(payload)).to eq(provider_failure_count: 3, status: 'completed', duration_ms: 123,
                                                details: [{ 'nested' => { 'count' => 2 } }])
    expect(payload).to have_key(:model)
  end

  it 'preserves platform diagnostics unchanged' do
    expect(described_class.call(payload, platform: true)).to equal(payload)
  end
end
