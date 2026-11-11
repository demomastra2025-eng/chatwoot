FactoryBot.define do
  factory :captain_assistant, class: 'Captain::Assistant' do
    # Existing rows predate the canonical initializer. This fixture writes that
    # historical DB shape explicitly, without weakening production creation.
    trait :legacy do
      to_create { |assistant| assistant.save!(validate: false) }
    end

    after(:create) do |assistant|
      if RSpec.current_example&.metadata&.fetch(:captain_live_rollout, false)
        rollout = Captain::Rollout.for(assistant)
        rollout.update!(percentage: 100, stage_started_at: 10.years.ago)
        Captain::RolloutEnrollment.where(account_id: assistant.account_id).find_each do |enrollment|
          enrollment.update!(cohort: enrollment.cohort.merge(
            assistant.id.to_s => { selected: true, generation: rollout.generation, percentage: 100 }
          ))
        end
      end
    end

    sequence(:name) { |n| "Assistant #{n}" }
    description { 'Test description' }
    usage_mode { 'external_agent' }
    association :account
  end
end
