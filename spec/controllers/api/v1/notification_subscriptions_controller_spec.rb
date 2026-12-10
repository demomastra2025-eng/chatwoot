require 'rails_helper'

RSpec.describe 'Notifications Subscriptions API', type: :request do
  let(:account) { create(:account) }

  describe 'POST /api/v1/notification_subscriptions' do
    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        post '/api/v1/notification_subscriptions'

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:agent) { create(:user, account: account, role: :agent) }

      it 'creates a notification subscriptions' do
        post '/api/v1/notification_subscriptions',
             params: {
               notification_subscription: {
                 subscription_type: 'browser_push',
                 'subscription_attributes': {
                   endpoint: 'https://fcm.googleapis.com/fcm/send/test-endpoint',
                   p256dh: 'test',
                   auth: 'test'
                 }
               }
             },
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:success)
        json_response = response.parsed_body
        expect(json_response['subscription_type']).to eq('browser_push')
        expect(json_response['subscription_attributes']['auth']).to eq('test')
      end

      it 'returns existing notification subscription if subscription exists' do
        subscription = create(:notification_subscription, user: agent)
        post '/api/v1/notification_subscriptions',
             params: {
               notification_subscription: {
                 subscription_type: 'browser_push',
                 'subscription_attributes': {
                   endpoint: 'https://fcm.googleapis.com/fcm/send/test-endpoint',
                   p256dh: 'test',
                   auth: 'test'
                 }
               }
             },
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:success)
        json_response = response.parsed_body
        expect(json_response['id']).to eq(subscription.id)
      end

      it 'move notification subscription to user if its of another user' do
        subscription = create(:notification_subscription, user: create(:user))
        post '/api/v1/notification_subscriptions',
             params: {
               notification_subscription: {
                 subscription_type: 'browser_push',
                 'subscription_attributes': {
                   endpoint: 'https://fcm.googleapis.com/fcm/send/test-endpoint',
                   p256dh: 'test',
                   auth: 'test'
                 }
               }
             },
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:success)
        json_response = response.parsed_body
        expect(json_response['id']).to eq(subscription.id)
        expect(json_response['user_id']).to eq(agent.id)
      end
    end
  end

  describe 'DELETE /api/v1/notification_subscriptions' do
    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        delete '/api/v1/notification_subscriptions'

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:agent) { create(:user, account: account, role: :agent) }

      it 'delete existing notification subscription if subscription exists' do
        subscription = create(:notification_subscription, subscription_type: 'fcm', subscription_attributes: { push_token: 'bUvZo8AYGGmCMr' },
                                                          user: agent)
        delete '/api/v1/notification_subscriptions',
               params: {
                 push_token: subscription.subscription_attributes['push_token']
               },
               headers: agent.create_new_auth_token,
               as: :json

        expect(response).to have_http_status(:success)
        expect { subscription.reload }.to raise_exception(ActiveRecord::RecordNotFound)
      end

      it 'does not delete another user notification subscription with the same push token' do
        other_subscription = create(
          :notification_subscription,
          subscription_type: 'fcm',
          subscription_attributes: { push_token: 'p' },
          user: create(:user)
        )

        delete '/api/v1/notification_subscriptions',
               params: { push_token: 'p' },
               headers: agent.create_new_auth_token,
               as: :json

        expect(response).to have_http_status(:success)
        expect(other_subscription.reload).to be_present
      end

      it 'deletes current user browser_push subscription by endpoint' do
        own = create(:notification_subscription,
                     subscription_type: 'browser_push',
                     identifier: 'https://web.push.apple.com/own',
                     subscription_attributes: { endpoint: 'https://web.push.apple.com/own', p256dh: 'k', auth: 'a' },
                     user: agent)

        delete '/api/v1/notification_subscriptions',
               params: { endpoint: 'https://web.push.apple.com/own' },
               headers: agent.create_new_auth_token,
               as: :json

        expect(response).to have_http_status(:success)
        expect { own.reload }.to raise_exception(ActiveRecord::RecordNotFound)
      end

      it 'does not delete another user browser_push subscription by endpoint' do
        other = create(:notification_subscription,
                       subscription_type: 'browser_push',
                       identifier: 'https://web.push.apple.com/other',
                       subscription_attributes: { endpoint: 'https://web.push.apple.com/other', p256dh: 'k', auth: 'a' },
                       user: create(:user))

        delete '/api/v1/notification_subscriptions',
               params: { endpoint: 'https://web.push.apple.com/other' },
               headers: agent.create_new_auth_token,
               as: :json

        expect(response).to have_http_status(:success)
        expect(other.reload).to be_present
      end
    end
  end

  describe 'POST /api/v1/notification_subscriptions/test' do
    let(:agent) { create(:user, account: account, role: :agent) }

    it 'returns unauthorized for unauthenticated requests' do
      post '/api/v1/notification_subscriptions/test'
      expect(response).to have_http_status(:unauthorized)
    end

    it 'returns 422 when user has no matching browser push subscription' do
      post '/api/v1/notification_subscriptions/test',
           params: { endpoint: 'https://web.push.apple.com/missing' },
           headers: agent.create_new_auth_token,
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
    end

    it 'sends a test push to the current user browser subscription' do
      sub = create(:notification_subscription,
                   subscription_type: 'browser_push',
                   identifier: 'https://web.push.apple.com/device-1',
                   subscription_attributes: { endpoint: 'https://web.push.apple.com/device-1', p256dh: 'k', auth: 'a' },
                   user: agent)
      fake_service = instance_double(Notification::PushTestService, perform: [{ id: sub.id, status: :success, message: 'OK' }])
      allow(Notification::PushTestService).to receive(:new).with(user: agent, subscription_ids: [sub.id]).and_return(fake_service)

      post '/api/v1/notification_subscriptions/test',
           params: { endpoint: 'https://web.push.apple.com/device-1' },
           headers: agent.create_new_auth_token,
           as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq('sent' => true)
    end

    it 'rejects SSRF/invalid endpoints on create' do
      post '/api/v1/notification_subscriptions',
           params: {
             notification_subscription: {
               subscription_type: 'browser_push',
               subscription_attributes: { endpoint: 'http://169.254.169.254/latest/meta-data', p256dh: 'k', auth: 'a' }
             }
           },
           headers: agent.create_new_auth_token,
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
    end

    it 'rejects SSRF/invalid endpoints on test_push' do
      post '/api/v1/notification_subscriptions/test',
           params: { endpoint: 'https://evil.example.com/ssrf' },
           headers: agent.create_new_auth_token,
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body['sent']).to be(false)
    end

    it 'returns 422 when endpoint is omitted on test_push' do
      post '/api/v1/notification_subscriptions/test',
           headers: agent.create_new_auth_token,
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body['sent']).to be(false)
    end

    it 'returns 422 without leaking provider error details when push delivery fails' do
      create(:notification_subscription,
             subscription_type: 'browser_push',
             identifier: 'https://web.push.apple.com/device-fail',
             subscription_attributes: { endpoint: 'https://web.push.apple.com/device-fail', p256dh: 'k', auth: 'a' },
             user: agent)
      allow(WebPush).to receive(:payload_send).and_raise(StandardError, 'internal provider detail')

      post '/api/v1/notification_subscriptions/test',
           params: { endpoint: 'https://web.push.apple.com/device-fail' },
           headers: agent.create_new_auth_token,
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body['sent']).to be(false)
      expect(response.body).not_to include('internal provider detail')
    end
  end
end
