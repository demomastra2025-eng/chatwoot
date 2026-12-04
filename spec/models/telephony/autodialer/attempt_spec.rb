require 'rails_helper'

RSpec.describe Telephony::Autodialer::Attempt do
  let(:appointment) { create(:scheduling_appointment) }

  it 'uses stable deterministic identifiers for both Local legs of each stored attempt' do
    attempt = create(:telephony_autodialer_attempt, appointment: appointment)
    expect(attempt.reload.ari_channel_id).to eq("#{attempt.idempotency_key}-1")
    expect(attempt.other_channel_id).to eq("#{attempt.idempotency_key}-2")
  end

  it 'rejects duplicate visit attempts and attempt numbers greater than two at the database' do
    create(:telephony_autodialer_attempt, appointment: appointment)
    duplicate = build(:telephony_autodialer_attempt, appointment: appointment)
    invalid = build(
      :telephony_autodialer_attempt, appointment: appointment, attempt_number: 3,
                                     idempotency_key: SecureRandom.uuid, ari_channel_id: 'invalid-attempt'
    )
    expect { described_class.transaction(requires_new: true) { duplicate.save! } }.to raise_error(ActiveRecord::RecordNotUnique)
    expect do
      described_class.transaction(requires_new: true) do
        invalid.save!(validate: false)
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /autodialer_attempt_number/)
    expect(invalid).not_to be_valid
  end

  it 'enforces the single pilot reservation across accounts at the database' do
    create(:telephony_autodialer_attempt, appointment: appointment, line_reserved: true)
    competing = build(:telephony_autodialer_attempt, line_reserved: true, appointment: create(:scheduling_appointment))
    expect { described_class.transaction(requires_new: true) { competing.save! } }.to raise_error(ActiveRecord::RecordNotUnique)
  end

  it 'invalidates the version on a move even in the same day' do
    attempt = create(:telephony_autodialer_attempt, appointment: appointment)
    expect(attempt.current_version?(appointment.reload)).to be true
    appointment.update!(starts_at: appointment.starts_at + 1.hour, ends_at: appointment.ends_at + 1.hour)
    expect(attempt.current_version?(appointment.reload)).to be false
  end

  it 'cascades deletion across settings, attempts, callback receipts, and clips when the account is destroyed' do
    account = create(:account)
    setting = create(:telephony_autodialer_setting, account: account)
    attempt = described_class.create!(
      account: account, appointment_id: 99_999, appointment_version: 'v1', scheduled_at: Time.current, attempt_number: 1
    )
    receipt = Telephony::Autodialer::CallbackReceipt.create!(
      attempt: attempt, event_id: 'evt-account-destroy-cascade', body_sha256: 'a' * 64, result: 'processed'
    )
    clip = Telephony::Autodialer::Clip.create!(
      account: account, language: 'ru', input_sha256: 'b' * 64, sha256: 'c' * 64, duration_ms: 1200
    )

    expect { account.destroy! }.not_to raise_error
    expect(Telephony::Autodialer::Setting.exists?(setting.id)).to be false
    expect(described_class.exists?(attempt.id)).to be false
    expect(Telephony::Autodialer::CallbackReceipt.exists?(receipt.id)).to be false
    expect(Telephony::Autodialer::Clip.exists?(clip.id)).to be false
  end
end
