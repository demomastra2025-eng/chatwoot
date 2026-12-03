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
end
