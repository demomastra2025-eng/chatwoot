require 'rails_helper'

RSpec.describe Telephony::Autodialer::Scheduler do
  let(:account) { create(:account) }
  let(:due_at) { ActiveSupport::TimeZone['Asia/Almaty'].local(2026, 12, 1, 10) }
  let(:attempts) { Telephony::Autodialer::Attempt }
  let(:dispatch_job) { Telephony::Autodialer::DispatchJob }

  before { account.enable_features!('channel_voice') }

  around { |example| travel_to(due_at) { example.run } }

  it 'schedules exactly one attempt for a due visit and re-enqueues its lost job on the next sweep' do
    create(:telephony_autodialer_setting, account: account, enabled: true)
    appointment = visit(account: account, starts_at: 2.hours.from_now)
    visit(account: account, starts_at: 121.minutes.from_now)
    visit(account: account, starts_at: 114.minutes.from_now)
    visit(account: account, starts_at: 2.hours.from_now, status: 'confirmed')

    expect { described_class.new.perform }.to change(attempts, :count).by(1)
    attempt = attempts.sole
    expect(attempt).to have_attributes(appointment_id: appointment.id, scheduled_at: due_at, status: 'queued')
    outbox = have_enqueued_job(dispatch_job).with(attempt.id)
    expect { described_class.new.perform }.to outbox
    expect(attempts.count).to eq(1)
  end

  it 'ignores disabled or unconfigured accounts' do
    create(:telephony_autodialer_setting, account: account)
    visit(account: account, starts_at: 2.hours.from_now)
    visit(account: create(:account), starts_at: 2.hours.from_now)
    expect { described_class.new.perform }.not_to change(attempts, :count)
  end

  it 'ignores enabled settings when channel_voice is disabled on the account' do
    account.disable_features!('channel_voice')
    create(:telephony_autodialer_setting, account: account, enabled: true)
    visit(account: account, starts_at: 2.hours.from_now)

    expect { described_class.new.perform }.not_to have_enqueued_job(dispatch_job)
    expect(attempts.count).to eq(0)
  end

  it 'replans an unused first attempt to the moved time without allocating another attempt' do
    create(:telephony_autodialer_setting, account: account, enabled: true)
    appointment = visit(account: account, starts_at: 2.hours.from_now)
    described_class.new.perform
    first = attempts.sole

    appointment.update!(starts_at: appointment.starts_at + 1.hour, ends_at: appointment.ends_at + 1.hour)
    travel 1.hour
    expect { described_class.new.perform }.not_to change(attempts, :count)
    expect(first.reload).to have_attributes(scheduled_at: Time.current, status: 'queued')
    expect(first.current_version?(appointment)).to be true
  end

  it 'leaves a used first attempt allocated after a move and queues line recovery independently' do
    create(:telephony_autodialer_setting, account: account, enabled: true)
    appointment = visit(account: account, starts_at: 2.hours.from_now)
    attempt = create(:telephony_autodialer_attempt, :answered, appointment: appointment, started_at: 4.minutes.ago)
    appointment.update!(starts_at: appointment.starts_at - 1.minute, ends_at: appointment.ends_at - 1.minute)
    recovery = have_enqueued_job(Telephony::Autodialer::ReconcileJob).with(attempt.id)
    expect { described_class.new.perform }.to recovery
    expect(attempt.reload.current_version?(appointment)).to be false
  end

  it 'skips orphaned enabled settings whose account is missing without blocking healthy accounts' do
    orphan_account = create(:account)
    orphan_setting = create(:telephony_autodialer_setting, account: orphan_account, enabled: true)
    Account.where(id: orphan_account.id).delete_all
    expect(Telephony::Autodialer::Setting.exists?(orphan_setting.id)).to be true

    create(:telephony_autodialer_setting, account: account, enabled: true)
    visit(account: account, starts_at: 2.hours.from_now)

    expect { described_class.new.perform }.to have_enqueued_job(dispatch_job)
    expect(attempts.where(account_id: account.id).count).to eq(1)
  end

  it 'does not re-enqueue orphaned queued attempts whose account is missing' do
    orphan_account = create(:account)
    orphan_attempt = create(:telephony_autodialer_attempt, account: orphan_account, scheduled_at: due_at, status: 'queued')
    Account.where(id: orphan_account.id).delete_all
    expect(attempts.exists?(orphan_attempt.id)).to be true

    expect { described_class.new.perform }.not_to have_enqueued_job(dispatch_job).with(orphan_attempt.id)
  end

  it 'isolates per-account sweep errors and still schedules healthy accounts' do
    broken_account = create(:account)
    broken_account.enable_features!('channel_voice')
    broken_setting = create(:telephony_autodialer_setting, account: broken_account, enabled: true)
    create(:telephony_autodialer_setting, account: account, enabled: true)
    visit(account: account, starts_at: 2.hours.from_now)

    scheduler = described_class.new
    allow(scheduler).to receive(:schedule_due_visits).and_call_original
    allow(scheduler).to receive(:schedule_due_visits).with(broken_setting, anything).and_raise(StandardError, 'synthetic sweep boom')
    allow(Rails.logger).to receive(:error)

    expect { scheduler.perform }.to have_enqueued_job(dispatch_job)
    expect(attempts.where(account_id: account.id).count).to eq(1)
    expect(Rails.logger).to have_received(:error).with(/sweep_account failed account_id=#{broken_account.id}.*synthetic sweep boom/)
  end

  def visit(account:, starts_at:, status: 'scheduled')
    create(:scheduling_appointment, account: account, starts_at: starts_at, ends_at: starts_at + 30.minutes, status: status)
  end
end
