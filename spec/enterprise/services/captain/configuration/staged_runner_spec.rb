require 'rails_helper'

RSpec.describe Captain::Configuration::StagedRunner do
  let(:account) { create(:account, id: 74) }
  let(:assistant) { create(:captain_assistant, account: account, description: 'Before') }
  let(:plan) do
    [{ kind: 'assistant', selector: { id: assistant.id }, before: { description: 'Before' }, after: { description: 'After' },
       fingerprints: { description: Digest::MD5.hexdigest('Before') } }]
  end
  let(:runner) { described_class.new(account: account, plan: plan) }

  it 'does not write in dry-run, applies with validation, repeats idempotently and rolls back exactly' do
    runner.apply
    expect(assistant.reload.description).to eq('Before')
    receipt = runner.apply(dry_run: false)
    expect(assistant.reload.description).to eq('After')
    expect(runner.apply(dry_run: false, receipt: receipt)).to eq(receipt)
    runner.rollback(receipt: receipt, dry_run: false)
    expect(assistant.reload.description).to eq('Before')
  end

  it 'does not modify any record on a later baseline mismatch' do
    other = create(:captain_assistant, account: account, description: 'Concurrent')
    plan << plan.first.deep_dup.merge(selector: { id: other.id })
    expect { runner.apply(dry_run: false) }.to raise_error(described_class::Mismatch)
    expect(assistant.reload.description).to eq('Before')
  end

  it 'refuses rollback of concurrently edited data' do
    receipt = runner.apply(dry_run: false)
    assistant.update!(description: 'Edited')
    expect { runner.rollback(receipt: receipt, dry_run: false) }.to raise_error(described_class::Mismatch)
    expect(assistant.reload.description).to eq('Edited')
  end
end
