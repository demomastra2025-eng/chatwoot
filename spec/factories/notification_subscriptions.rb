# frozen_string_literal: true

FactoryBot.define do
  factory :notification_subscription do
    user
    identifier { 'https://fcm.googleapis.com/fcm/send/test-endpoint' }
    subscription_type { 'browser_push' }
    subscription_attributes { { endpoint: 'https://fcm.googleapis.com/fcm/send/test-endpoint', auth: 'test' } }

    trait :browser_push do
      subscription_type { 'browser_push' }
    end

    trait :fcm do
      subscription_type { 'fcm' }
    end
  end
end
