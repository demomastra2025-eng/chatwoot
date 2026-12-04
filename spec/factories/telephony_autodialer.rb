FactoryBot.define do
  factory :telephony_autodialer_setting, class: 'Telephony::Autodialer::Setting' do
    account
  end

  factory :telephony_autodialer_attempt, class: 'Telephony::Autodialer::Attempt' do
    transient do
      appointment { association :scheduling_appointment }
    end

    account { appointment.account }
    appointment_id { appointment.id }
    appointment_version { Telephony::Autodialer::Attempt.version_for(appointment) }
    contact_id { appointment.contact_id }
    conversation_id { appointment.conversation_id }
    scheduled_at { Time.current }
    attempt_number { 1 }

    trait :answered do
      status { 'answered' }
      started_at { Time.current }
      line_reserved { true }
      sip_channel_id { '1234.3' }
    end
  end
end
