require 'rails_helper'

RSpec.describe Captain::ShadowTraining::SamplingPolicy do
  let(:account) { create(:account, custom_attributes: { plan_tariff: 'text_call' }) }

  it 'keeps the non-AI tariff free unless SuperAdmin explicitly enables it' do
    expect(described_class.new(account).rate).to eq(0)
    account.update!(shadow_training_settings: { mode: 'custom', percentage: 75 })
    expect(described_class.new(account).rate).to eq(75)
  end

  it 'ramps new AI accounts up and transitions at the configured calendar duration' do
    account.update!(custom_attributes: { plan_tariff: 'ai_agent_rop' })
    expect(described_class.new(account, now: account.created_at + 13.days).rate).to eq(100)
    expect(described_class.new(account, now: account.created_at + 14.days).rate).to eq(10)
    account.update!(shadow_training_settings: { mode: 'auto', ramp_up_days: 30 })
    expect(described_class.new(account, now: account.created_at + 29.days).rate).to eq(100)
    expect(described_class.new(account, now: account.created_at + 30.days).rate).to eq(10)
  end

  it 'honors an explicit ramp-up start and disabling automatic transition' do
    account.update!(shadow_training_settings: { mode: 'ramp_up', auto_transition: false })
    expect(described_class.new(account, now: account.created_at + 60.days).rate).to eq(100)
    account.update!(shadow_training_settings: { mode: 'ramp_up', ramp_up_started_at: 1.day.ago.iso8601 })
    expect(described_class.new(account).rate).to eq(100)
  end

  it 'transitions early only with readiness evidence when auto-transition is enabled' do
    account.update!(shadow_training_settings: { mode: 'ramp_up' })
    policy = described_class.new(account)
    allow(policy).to receive(:ready?).and_return(true)
    expect(policy.mode).to eq('maintenance')
    account.update!(shadow_training_settings: { mode: 'ramp_up', auto_transition: false })
    expect(described_class.new(account).mode).to eq('ramp_up')
  end

  it 'uses the readiness service evidence threshold without treating missing evidence as ready' do
    account.update!(shadow_training_settings: { mode: 'ramp_up' })
    assistant = create(:captain_assistant, account: account)
    service_class = Class.new do
      def initialize(_assistant); end

      def summary; end
    end
    stub_const('Captain::RolloutService', service_class)
    service = instance_double(Captain::RolloutService)
    allow(service_class).to receive(:new).with(assistant).and_return(service)
    allow(service).to receive(:summary).and_return(evaluated: 50, accuracy: 85, open_critical: 0)
    expect(described_class.new(account).rate).to eq(10)
    allow(service).to receive(:summary).and_return(evaluated: 49, accuracy: 100, open_critical: 0)
    expect(described_class.new(account).rate).to eq(100)
    allow(service).to receive(:summary).and_return(evaluated: 100, accuracy: 84, open_critical: 0)
    expect(described_class.new(account).rate).to eq(100)
    allow(service).to receive(:summary).and_return(evaluated: 100, accuracy: 100, open_critical: 1)
    expect(described_class.new(account).rate).to eq(100)
  end

  it 'selects identical deterministic turns in independent prefetch and capture policy instances' do
    account.update!(shadow_training_settings: { mode: 'maintenance' })
    prefetch = described_class.new(account)
    capture = described_class.new(account.reload)
    turns = (1..1000).map { |id| instance_double(Message, id: id, conversation_id: 73) }
    first = turns.select { |turn| prefetch.sampled?(turn) }.map(&:id)
    second = turns.select { |turn| capture.sampled?(turn) }.map(&:id)
    expect(first).to eq(second)
    expect(first.size).to be_between(60, 140)
    expect(first).to eq(turns.reverse.select { |turn| capture.sampled?(turn) }.map(&:id).reverse)
  end

  it 'pins an inbound cohort across percentage changes while honoring off and forced capture' do
    account.update!(shadow_training_settings: { mode: 'custom', percentage: 100 })
    conversation = create(:conversation, account: account)
    inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Цена?')
    expect(described_class.new(account).selected?(inbound)).to be(true)
    account.update!(shadow_training_settings: { mode: 'custom', percentage: 1 })
    expect(described_class.new(account).selected?(inbound.reload)).to be(true)
    account.update!(shadow_training_settings: { mode: 'off' })
    expect(described_class.new(account).selected?(inbound.reload)).to be(false)
  end

  it 'short-circuits active? for ramp_up, maintenance, and off without querying rollout readiness' do
    account.update!(shadow_training_settings: { mode: 'ramp_up' })
    policy = described_class.new(account)
    expect(policy).not_to receive(:ready?)
    expect(Captain::RolloutService).not_to receive(:ready_for_account?)
    expect(policy.active?).to be(true)

    account.update!(shadow_training_settings: { mode: 'maintenance' })
    expect(described_class.new(account).active?).to be(true)

    account.update!(shadow_training_settings: { mode: 'off' })
    expect(described_class.new(account).active?).to be(false)
  end

  it 'evaluates real RolloutService.ready_for_account? in a single evidence aggregation' do
    account.update!(shadow_training_settings: { mode: 'ramp_up' })
    assistant = create(:captain_assistant, :legacy, account: account, active: true, usage_mode: 'external_agent')
    expect(described_class.new(account).rate).to eq(100)
    50.times do |i|
      Captain::RolloutEvidence.create!(account_id: account.id, assistant_id: assistant.id,
                                       conversation_id: i + 1, source_key: "ready:#{i}", kind: 'equivalent')
    end
    expect(described_class.new(account).rate).to eq(10)
  end

  it 'bypasses sampling for negative feedback and handoff while preserving explicit zero percent' do
    account.update!(shadow_training_settings: { mode: 'custom', percentage: 1 })
    turn = instance_double(Message, id: 1, conversation_id: 73)
    policy = described_class.new(account)
    allow(policy).to receive(:bucket).and_return(99)
    expect(policy.sampled?(turn)).to be(false)
    expect(policy.sampled?(turn, forced: true)).to be(true)
    account.update!(shadow_training_settings: { mode: 'off' })
    expect(described_class.new(account).sampled?(turn, forced: true)).to be(false)
  end

  describe 'prefetch/capture sampling parity' do
    it 'routes exactly the same 1000 inbound turn keys through both call sites' do
      account = create(:account, shadow_training_settings: { mode: 'maintenance' })
      user = create(:user, account: account)
      conversation = create(:conversation, account: account, assignee: user)
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Цена?')
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: '1000')
      prefetch = Captain::ReplySuggestion::PrefetchJob.new
      capture = Captain::ShadowTraining::CaptureService.new(human)
      allow(Message).to receive(:find_by).and_return(inbound)
      allow(inbound).to receive(:reload).and_return(inbound)
      allow(prefetch).to receive(:eligible?).and_return(true)
      allow(capture).to receive_messages(matching_inbound: inbound, first_reply?: true)
      allow(account.users).to receive(:exists?).and_return(true)
      allow(Captain::ShadowTraining::Run).to receive(:find_by).and_return(nil)
      policy = described_class.new(account)
      allow(described_class).to receive(:new).and_return(policy)
      allow(policy).to receive(:selected?) { |turn, **| policy.sampled?(turn) }
      prefetched = []
      captured = []
      allow(Redis::Alfred).to receive(:set) {
        prefetched << inbound.id
        false
      }
      allow(capture).to receive(:create_run) {
        captured << inbound.id
        nil
      }
      (1..1000).each do |id|
        allow(inbound).to receive(:id).and_return(id)
        prefetch.perform(id)
        capture.send(:capture)
      end
      expect(prefetched).to eq(captured)
      expect(captured.size).to be_between(60, 140)
    end
  end

  describe 'ramp_up per-clinic daily cap' do
    it 'caps selected turns per clinic per Almaty day during ramp_up and isolates other clinics' do
      account.update!(shadow_training_settings: { mode: 'ramp_up', ramp_up_daily_cap: 2 })
      other_account = create(:account, shadow_training_settings: { mode: 'ramp_up', ramp_up_daily_cap: 2 })
      now = Time.utc(2026, 11, 26, 10, 0)
      conv = create(:conversation, account: account)
      other_conv = create(:conversation, account: other_account)
      m1 = create(:message, conversation: conv, sender: conv.contact, content: 'Цена 1?')
      m2 = create(:message, conversation: conv, sender: conv.contact, content: 'Цена 2?')
      m3 = create(:message, conversation: conv, sender: conv.contact, content: 'Цена 3?')
      other_m = create(:message, conversation: other_conv, sender: other_conv.contact, content: 'Цена?')

      policy = described_class.new(account, now: now)
      Redis::Alfred.delete(policy.ramp_up_daily_key)
      other_policy = described_class.new(other_account, now: now)
      Redis::Alfred.delete(other_policy.ramp_up_daily_key)

      expect(policy.selected?(m1)).to be(true)
      expect(policy.selected?(m2)).to be(true)
      expect(policy.ramp_up_daily_cap_reached?).to be(true)
      expect(policy.selected?(m3)).to be(false)
      expect(other_policy.selected?(other_m)).to be(true)

      next_day_policy = described_class.new(account, now: now + 1.day)
      Redis::Alfred.delete(next_day_policy.ramp_up_daily_key)
      m4 = create(:message, conversation: conv, sender: conv.contact, content: 'Цена 4?')
      expect(next_day_policy.selected?(m4)).to be(true)
    end
  end
end
