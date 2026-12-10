# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::Memory::CustomerProfileStore do
  self.use_transactional_tests = false

  let(:now) { Time.zone.parse('2026-12-06 14:00:00 +0500') }

  it 'handles concurrent first-write upserts without losing facts or raising RecordNotUnique' do
    fresh_account = create(:account)
    fresh_contact = create(:contact, account: fresh_account, name: 'Concurrent Patient')
    barrier = Queue.new

    threads = [
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          barrier.pop
          described_class.upsert_facts!(fresh_contact, [{ key: 'preferred_branch', value: 'Филиал на Абая', category: 'preference' }], now: now)
        end
      end,
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          barrier.pop
          described_class.upsert_facts!(fresh_contact, [{ key: 'allergies', value: 'Лидокаин', category: 'medical' }], now: now)
        end
      end
    ]
    2.times { barrier.push(:go) }
    threads.each(&:join)

    facts = described_class.active_facts(fresh_contact, now: now)
    expect(facts.dig('preferred_branch', 'value')).to eq('Филиал на Абая')
    expect(facts.dig('allergies', 'value')).to eq('Лидокаин')
    expect(Captain::ContactMemory.where(account_id: fresh_account.id, contact_id: fresh_contact.id).count).to eq(1)
  ensure
    fresh_contact&.destroy
    fresh_account&.destroy
  end
end
