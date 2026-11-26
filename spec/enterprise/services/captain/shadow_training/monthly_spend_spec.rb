require 'rails_helper'

RSpec.describe Captain::ShadowTraining::MonthlySpend do
  let(:account) { create(:account) }
  let(:now) { Time.utc(2026, 11, 1, 0) }

  it 'sums only this account background calls and native Decisions within the Almaty calendar month, without outer duplicates' do
    base = { account: account, project_case_id: 'shadow_training' }
    create(:llm_event, **base, created_at: Time.utc(2026, 10, 31, 19), estimated_cost: '0.1')
    create(:llm_event, **base, event_name: 'llm.decision.complete', created_at: now, estimated_cost: '0.02')
    create(:llm_event, **base, event_name: 'llm.embedding.complete', created_at: now, estimated_cost: '0.03')
    create(:llm_event, **base, event_name: 'llm.chat.request', created_at: now, estimated_cost: '9')
    create(:llm_event, **base, created_at: Time.utc(2026, 10, 31, 18, 59, 59), estimated_cost: '9')
    create(:llm_event, **base, created_at: Time.utc(2026, 11, 30, 19), estimated_cost: '9')
    create(:llm_event, account: account, created_at: now, estimated_cost: '9')
    create(:llm_event, **base, account: create(:account), created_at: now, estimated_cost: '9')
    result = described_class.new(account, now: now).call
    expect(result).to include(pairs: 0, usd: BigDecimal('0.15'), kzt: OwnerFinance.to_kzt('0.15', 'USD'))
  end

  it 'counts completed pairs by completion time, not capture time' do
    user = create(:user, account: account)
    conversation = create(:conversation, account: account)
    inbound = create(:message, conversation: conversation, sender: conversation.contact)
    reply = create(:message, conversation: conversation, sender: user, message_type: :outgoing)
    run = Captain::ShadowTraining::Run.create!(account: account, conversation: conversation, user: user,
                                               inbound_message: inbound, human_message: reply, human_reply: 'Synthetic reply', snapshot: { mode: 'synthetic' },
                                               status: 'completed', completed_at: now, created_at: Time.utc(2026, 10, 1), updated_at: now)
    Captain::ShadowTraining::DataScope.with(run) do
      expect(Llm::ObservabilityPayload.normalize[:project_case_id]).to eq('shadow_training')
    end
    expect(Llm::ObservabilityPayload.normalize[:project_case_id]).to be_nil
    expect(described_class.new(account, now: now).call[:pairs]).to eq(1)
    run.update_columns(completed_at: Time.utc(2026, 10, 31, 18, 59))
    run.update_columns(updated_at: now + 2.days)
    expect(described_class.new(account, now: now).call[:pairs]).to eq(0)
  end

  describe 'hard monthly per-clinic budget ceiling' do
    it 'flags budget_exceeded? when monthly shadow spend reaches the account or ENV ceiling' do
      account.update!(shadow_training_settings: { monthly_budget_usd: 2.5 })
      create(:llm_event, account: account, project_case_id: 'shadow_training',
                         event_name: 'llm.chat.complete', created_at: now, estimated_cost: '2.0')

      spend = described_class.new(account, now: now)
      expect(spend.budget_limit_usd).to eq(BigDecimal('2.5'))
      expect(spend.budget_exceeded?).to be(false)
      expect(spend.remaining_usd).to eq(BigDecimal('0.5'))

      create(:llm_event, account: account, project_case_id: 'shadow_training',
                         event_name: 'llm.decision.complete', created_at: now, estimated_cost: '0.6')

      expect(described_class.new(account, now: now).budget_exceeded?).to be(true)
      expect(described_class.new(account, now: now).remaining_usd).to eq(BigDecimal(0))
    end

    it 'supports unlimited override cleanly' do
      account.update!(shadow_training_settings: { monthly_budget_usd: 'unlimited' })
      create(:llm_event, account: account, project_case_id: 'shadow_training',
                         event_name: 'llm.chat.complete', created_at: now, estimated_cost: '99.0')

      spend = described_class.new(account, now: now)
      expect(spend.budget_limit_usd).to be_nil
      expect(spend.budget_exceeded?).to be(false)
    end

    it 'tracks atomic in-flight reservations so concurrent jobs at $0.90/$1.00 cannot burst past the cap' do
      account.update!(shadow_training_settings: { monthly_budget_usd: 1.0 })
      create(:llm_event, account: account, project_case_id: 'shadow_training',
                         event_name: 'llm.chat.complete', created_at: now, estimated_cost: '0.90')

      spend = described_class.new(account, now: now)
      expect(spend.reserve_inflight!('req-1', estimated_cost_usd: 0.10, now: now)).to be(true)
      expect(spend.reserved_usd(now: now)).to eq(BigDecimal('0.10'))
      expect(spend.budget_exceeded?).to be(true)
      expect(spend.reserve_inflight!('req-2', estimated_cost_usd: 0.10, now: now)).to be(false)

      spend.release_inflight!('req-1', now: now)
      expect(spend.reserved_usd(now: now)).to eq(BigDecimal(0))
      expect(spend.budget_exceeded?).to be(false)
    end

    it 'includes the new job estimated cost under lock so two concurrent jobs at $0.85/$1.00 cannot overspend to $1.05' do
      account.update!(shadow_training_settings: { monthly_budget_usd: 1.0 })
      create(:llm_event, account: account, project_case_id: 'shadow_training',
                         event_name: 'llm.chat.complete', created_at: now, estimated_cost: '0.85')

      spend = described_class.new(account, now: now)
      expect(spend.reserve_inflight!('req-1', estimated_cost_usd: 0.10, now: now)).to be(true)
      expect(spend.effective_usd(now: now)).to eq(BigDecimal('0.95'))
      expect(spend.reserve_inflight!('req-2', estimated_cost_usd: 0.10, now: now)).to be(false)
      expect(spend.reserved_usd(now: now)).to eq(BigDecimal('0.10'))
    end

    it 'fails closed when Redis errors during atomic reservation' do
      account.update!(shadow_training_settings: { monthly_budget_usd: 1.0 })
      allow(Redis::Alfred).to receive(:reserve_shadow_budget).and_raise(Redis::CannotConnectError, 'redis down')

      spend = described_class.new(account, now: now)
      expect(spend.reserve_inflight!('req-redis-err', estimated_cost_usd: 0.10, now: now)).to be(false)
    end

    it 'admits strictly one of two $0.10 reservations at $0.85/$1.00 even when PostgreSQL stalls longer than a lock TTL' do
      account.update!(shadow_training_settings: { monthly_budget_usd: 1.0 })
      create(:llm_event, account: account, project_case_id: 'shadow_training',
                         event_name: 'llm.chat.complete', created_at: now, estimated_cost: '0.85')

      slow_spend = described_class.new(account, now: now)
      fast_spend = described_class.new(account, now: now)
      slow_started = Queue.new
      allow_slow_continue = Queue.new

      allow(slow_spend).to receive(:current_usd) do
        slow_started << true
        allow_slow_continue.pop
        BigDecimal('0.85')
      end

      slow_result = nil
      slow_thread = Thread.new do
        slow_result = slow_spend.reserve_inflight!('req-slow', estimated_cost_usd: 0.10, now: now)
      end

      slow_started.pop
      fast_result = fast_spend.reserve_inflight!('req-fast', estimated_cost_usd: 0.10, now: now)
      allow_slow_continue << true
      slow_thread.join

      expect([fast_result, slow_result]).to eq([true, false])
      expect(fast_spend.reserved_usd(now: now)).to eq(BigDecimal('0.10'))
    end

    it 'prevents a stale PostgreSQL read from admitting a second job even after the first job completes and releases' do
      account.update!(shadow_training_settings: { monthly_budget_usd: 1.0 })
      create(:llm_event, account: account, project_case_id: 'shadow_training',
                         event_name: 'llm.chat.complete', created_at: now, estimated_cost: '0.85')

      slow_spend = described_class.new(account, now: now)
      fast_spend = described_class.new(account, now: now)
      slow_started = Queue.new
      allow_slow_continue = Queue.new

      allow(slow_spend).to receive(:current_usd) do
        slow_started << true
        allow_slow_continue.pop
        BigDecimal('0.85')
      end

      slow_result = nil
      slow_thread = Thread.new do
        slow_result = slow_spend.reserve_inflight!('req-stale', estimated_cost_usd: 0.10, now: now)
      end

      slow_started.pop
      expect(fast_spend.reserve_inflight!('req-fast', estimated_cost_usd: 0.10, now: now)).to be(true)
      create(:llm_event, account: account, project_case_id: 'shadow_training',
                         event_name: 'llm.chat.complete', created_at: now, estimated_cost: '0.10')
      fast_spend.release_inflight!('req-fast', now: now)

      allow_slow_continue << true
      slow_thread.join

      expect(slow_result).to be(false)
    end

    it 'retains the reservation fail-closed when PostgreSQL times out during release! so stale reads cannot overspend' do
      account.update!(shadow_training_settings: { monthly_budget_usd: 1.0 })
      create(:llm_event, account: account, project_case_id: 'shadow_training',
                         event_name: 'llm.chat.complete', created_at: now, estimated_cost: '0.85')

      stale_spend = described_class.new(account, now: now)
      fast_spend = described_class.new(account, now: now)
      stale_started = Queue.new
      allow_stale_continue = Queue.new

      allow(stale_spend).to receive(:current_usd) do
        stale_started << true
        allow_stale_continue.pop
        BigDecimal('0.85')
      end

      stale_result = nil
      stale_thread = Thread.new do
        stale_result = stale_spend.reserve_inflight!('req-stale-timeout', estimated_cost_usd: 0.10, now: now)
      end

      stale_started.pop
      expect(fast_spend.reserve_inflight!('req-fast-timeout', estimated_cost_usd: 0.10, now: now)).to be(true)
      create(:llm_event, account: account, project_case_id: 'shadow_training',
                         event_name: 'llm.chat.complete', created_at: now, estimated_cost: '0.10')

      allow(fast_spend).to receive(:current_usd).and_raise(ActiveRecord::QueryCanceled, 'canceling statement due to statement timeout')
      expect(fast_spend.release_inflight!('req-fast-timeout', now: now)).to be(false)
      expect(fast_spend.reserved_usd(now: now)).to eq(BigDecimal('0.10'))

      allow_stale_continue << true
      stale_thread.join

      expect(stale_result).to be(false)

      allow(fast_spend).to receive(:current_usd).and_call_original
      expect(fast_spend.release_inflight!('req-fast-timeout', now: now)).to be(true)
      expect(fast_spend.reserved_usd(now: now)).to eq(BigDecimal(0))
    end

    it 'safely releases a reservation without DB lookup when cost_incurred is false' do
      account.update!(shadow_training_settings: { monthly_budget_usd: 1.0 })
      create(:llm_event, account: account, project_case_id: 'shadow_training',
                         event_name: 'llm.chat.complete', created_at: now, estimated_cost: '0.85')

      spend = described_class.new(account, now: now)
      expect(spend.reserve_inflight!('req-aborted', estimated_cost_usd: 0.10, now: now)).to be(true)

      allow(spend).to receive(:current_usd).and_raise(ActiveRecord::QueryCanceled, 'statement timeout')
      expect(spend.release_inflight!('req-aborted', now: now, cost_incurred: false)).to be(true)
      expect(spend.reserved_usd(now: now)).to eq(BigDecimal(0))

      allow(spend).to receive(:current_usd).and_call_original
      expect(spend.reserve_inflight!('req-next', estimated_cost_usd: 0.10, now: now)).to be(true)
    end
  end

  describe '#call accuracy and factual_errors' do
    it 'exposes exact fractional accuracy and factual_errors breakdown for the current month' do
      user = create(:user, account: account)
      assistant = create(:captain_assistant, account: account)
      [
        %w[equivalent equivalent],
        %w[discrepancy price],
        %w[discrepancy rules],
        %w[uncertain uncertain]
      ].each do |verdict, category|
        conv = create(:conversation, account: account)
        inbound = create(:message, conversation: conv, sender: conv.contact, content: 'Сколько стоит?')
        human = create(:message, conversation: conv, sender: user, message_type: :outgoing, content: '10 000 тг')
        Captain::ShadowTraining::Run.create!(
          account: account, conversation: conv, user: user, assistant: assistant,
          inbound_message: inbound, human_message: human, human_reply: human.content,
          shadow_reply: '10 000 тг', status: 'completed', completed_at: now,
          snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [] },
          comparison: { 'verdict' => verdict, 'category' => category }
        )
      end

      result = described_class.new(account, now: now).call
      expect(result).to include(
        pairs: 4,
        accuracy: 0.3333,
        accuracy_percent: 33.33,
        verifiable_count: 3,
        equivalent_count: 1,
        discrepancy_count: 2,
        uncertain_count: 1,
        factual_errors: { price: 1, specialist: 0, rules: 1, availability: 0 }
      )
    end
  end
end
