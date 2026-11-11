# frozen_string_literal: true

FactoryBot.define do
  factory :conversation do
    status { 'open' }
    agent_last_seen_at { Time.current }
    identifier { SecureRandom.hex }

    after(:build) do |conversation|
      conversation.account ||= conversation.inbox&.account || conversation.contact&.account || create(:account)
      conversation.inbox ||= create(
        :inbox,
        account: conversation.account,
        channel: create(:channel_widget, account: conversation.account)
      )
      conversation.contact ||= create(:contact, :with_email, account: conversation.account)
      conversation.contact_inbox ||= create(:contact_inbox, contact: conversation.contact, inbox: conversation.inbox)
    end

    # These older runtime specs start with an explicitly approved live cohort.
    after(:create) do |conversation|
      if RSpec.current_example&.metadata&.fetch(:captain_live_rollout, false)
        cohort = Captain::Assistant.where(account_id: conversation.account_id).to_h do |assistant|
          rollout = Captain::Rollout.for(assistant)
          [assistant.id.to_s, { selected: true, generation: rollout.generation, percentage: 100 }]
        end
        Captain::RolloutEnrollment.create!(account_id: conversation.account_id, conversation_id: conversation.id, cohort: cohort)
      end
    end

    trait :with_team do
      after(:build) do |conversation|
        conversation.team ||= create(:team, account: conversation.account)
      end
    end

    trait :with_assignee do
      after(:build) do |conversation|
        conversation.assignee ||= create(:user, account: conversation.account, role: :agent)
      end
    end
  end
end
