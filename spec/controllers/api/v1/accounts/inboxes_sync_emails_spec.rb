require 'rails_helper'

RSpec.describe 'POST /api/v1/accounts/:account_id/inboxes/:id/sync_emails', type: :request do
  let(:account) { create(:account) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:unassigned_agent) { create(:user, account: account, role: :agent) }
  let(:email_channel) { create(:channel_email, :imap_email, account: account) }
  let(:email_inbox) { email_channel.inbox }

  before do
    email_inbox.inbox_members.find_or_create_by!(user: agent)
    email_inbox.inbox_members.where(user: unassigned_agent).delete_all
    Redis::Alfred.delete(format(Redis::Alfred::EMAIL_MANUAL_SYNC_RATE_LIMIT, inbox_id: email_inbox.id))
    Redis::Alfred.delete(format(Redis::Alfred::EMAIL_MESSAGE_MUTEX, inbox_id: email_inbox.id))
  end

  after do
    Redis::Alfred.delete(format(Redis::Alfred::EMAIL_MANUAL_SYNC_RATE_LIMIT, inbox_id: email_inbox.id))
    Redis::Alfred.delete(format(Redis::Alfred::EMAIL_MESSAGE_MUTEX, inbox_id: email_inbox.id))
  end

  it 'enqueues an IMAP sync on the existing queue for an administrator' do
    expect do
      post "/api/v1/accounts/#{account.id}/inboxes/#{email_inbox.id}/sync_emails",
           headers: admin.create_new_auth_token,
           as: :json
    end.to have_enqueued_job(Inboxes::FetchImapEmailsJob)
      .with(email_channel)
      .on_queue('scheduled_jobs')

    expect(response).to have_http_status(:accepted)
    body = response.parsed_body
    expect(body['status']).to eq('queued')
    expect(body['inbox_id']).to eq(email_inbox.id)
    expect(body['cooldown_seconds']).to eq(10)
  end

  it 'allows an assigned agent to trigger email sync' do
    expect do
      post "/api/v1/accounts/#{account.id}/inboxes/#{email_inbox.id}/sync_emails",
           headers: agent.create_new_auth_token,
           as: :json
    end.to have_enqueued_job(Inboxes::FetchImapEmailsJob)
      .with(email_channel)
      .on_queue('scheduled_jobs')

    expect(response).to have_http_status(:accepted)
    expect(response.parsed_body['status']).to eq('queued')
  end

  it 'rejects an unassigned agent without access to the inbox' do
    post "/api/v1/accounts/#{account.id}/inboxes/#{email_inbox.id}/sync_emails",
         headers: unassigned_agent.create_new_auth_token,
         as: :json

    expect(response).to have_http_status(:unauthorized)
  end

  it 'rate limits repeated calls within 10 seconds with 429 and retry_after' do
    auth_headers = admin.create_new_auth_token

    post "/api/v1/accounts/#{account.id}/inboxes/#{email_inbox.id}/sync_emails",
         headers: auth_headers,
         as: :json
    expect(response).to have_http_status(:accepted)

    expect do
      post "/api/v1/accounts/#{account.id}/inboxes/#{email_inbox.id}/sync_emails",
           headers: auth_headers,
           as: :json
    end.not_to have_enqueued_job(Inboxes::FetchImapEmailsJob)

    expect(response).to have_http_status(:too_many_requests)
    body = response.parsed_body
    expect(body['status']).to eq('rate_limited')
    expect(body['retry_after']).to be_between(1, 10)
  end

  it 'returns already_running without enqueuing a duplicate job when per-inbox mutex is active' do
    lock_key = format(Redis::Alfred::EMAIL_MESSAGE_MUTEX, inbox_id: email_inbox.id)
    lock_manager = Redis::LockManager.new
    expect(lock_manager.lock(lock_key, 1.minute)).to be true

    begin
      expect do
        post "/api/v1/accounts/#{account.id}/inboxes/#{email_inbox.id}/sync_emails",
             headers: admin.create_new_auth_token,
             as: :json
      end.not_to have_enqueued_job(Inboxes::FetchImapEmailsJob)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['status']).to eq('already_running')
    ensure
      lock_manager.unlock(lock_key)
    end
  end

  it 'returns 422 for non-email or IMAP-disabled inboxes' do
    auth_headers = admin.create_new_auth_token
    disabled_channel = create(:channel_email, account: account, imap_enabled: false)
    disabled_inbox = disabled_channel.inbox

    post "/api/v1/accounts/#{account.id}/inboxes/#{disabled_inbox.id}/sync_emails",
         headers: auth_headers,
         as: :json
    expect(response).to have_http_status(:unprocessable_content)

    web_inbox = create(:inbox, account: account)
    post "/api/v1/accounts/#{account.id}/inboxes/#{web_inbox.id}/sync_emails",
         headers: auth_headers,
         as: :json
    expect(response).to have_http_status(:unprocessable_content)
  end

  it 'returns 422 when the email channel requires reauthorization' do
    email_channel.prompt_reauthorization!

    post "/api/v1/accounts/#{account.id}/inboxes/#{email_inbox.id}/sync_emails",
         headers: admin.create_new_auth_token,
         as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['status']).to eq('reauthorization_required')
  end

  it 'returns 422 without enqueuing a job when the inbox is pending deletion' do
    email_inbox.mark_pending_deletion!

    expect do
      post "/api/v1/accounts/#{account.id}/inboxes/#{email_inbox.id}/sync_emails",
           headers: admin.create_new_auth_token,
           as: :json
    end.not_to have_enqueued_job(Inboxes::FetchImapEmailsJob)

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['status']).to eq('pending_deletion')
    expect(response.parsed_body['error']).to be_present
  end
end
