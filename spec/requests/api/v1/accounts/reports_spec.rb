# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Account Calls and Leads Reports API', type: :request do
  let(:account) { create(:account, reporting_timezone: 'Europe/Berlin') }
  let(:administrator) { create(:user, :administrator, account: account) }
  let(:headers) { administrator.create_new_auth_token }
  let(:calls_path) { "/api/v1/accounts/#{account.id}/reports/calls" }
  let(:leads_path) { "/api/v1/accounts/#{account.id}/reports/leads" }
  let(:date_params) { { from_date: '2026-03-29', to_date: '2026-03-29' } }

  it 'serves account-scoped reports without requiring the CRM deals feature' do
    get calls_path, params: date_params, headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('meta', 'timezone')).to eq('Europe/Berlin')
    expect(response.parsed_body.dig('payload', 'summary', 'logical_call_count')).to eq(0)
    expect(response.parsed_body.dig('payload', 'coverage', 'complete')).to be(true)

    get leads_path, params: date_params, headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'referrals', 'event_count')).to eq(0)
    expect(response.parsed_body.dig('payload', 'form_submissions', 'event_count')).to eq(0)
  end

  it 'rejects invalid report dates with a clear client error' do
    get calls_path,
        params: { from_date: '2026-02-30', to_date: '2026-03-01' },
        headers: headers,
        as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include(
      'code' => 'INVALID_REPORT_RANGE',
      'error' => 'from_date must be a valid date'
    )
  end

  it 'requires report permission for the calls endpoint' do
    agent = create(:user)
    create(:account_user, user: agent, account: account, role: :agent)
    expect(Reports::CallsQuery).not_to receive(:new)

    get calls_path, params: date_params, headers: agent.create_new_auth_token, as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it 'requires report permission for the leads endpoint' do
    agent = create(:user)
    create(:account_user, user: agent, account: account, role: :agent)
    expect(Reports::LeadsQuery).not_to receive(:new)

    get leads_path, params: date_params, headers: agent.create_new_auth_token, as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it 'still requires authentication before returning a report permission response' do
    get calls_path, params: date_params, as: :json

    expect(response).to have_http_status(:unauthorized)
  end

  it 'still rejects authenticated users who do not belong to the requested account' do
    agent = create(:user)
    create(:account_user, user: agent, account: account, role: :agent)
    foreign_account = create(:account)

    get "/api/v1/accounts/#{foreign_account.id}/reports/leads",
        params: date_params,
        headers: agent.create_new_auth_token,
        as: :json

    expect(response).to have_http_status(:unauthorized)
  end

  it 'filters V1 calls by inbox_id, includes conversation_display_id, and rejects non-scalar inbox_id' do
    inbox_a = create(:inbox, account: account, name: 'SIP Line A')
    inbox_b = create(:inbox, account: account, name: 'SIP Line B')
    started_at = Time.iso8601('2026-03-29T10:00:00Z')
    conv_a = create(:conversation, account: account, inbox: inbox_a)
    bind_a = create(:telephony_number_binding, account: account, inbox: inbox_a)
    bind_b = create(:telephony_number_binding, account: account, inbox: inbox_b)
    create(:telephony_call_session, account: account, inbox: inbox_a, number_binding: bind_a, conversation: conv_a,
                                    direction: 'inbound', status: 'completed', started_at: started_at, created_at: started_at,
                                    answered_at: started_at + 4.seconds, ended_at: started_at + 34.seconds, duration_seconds: 30)
    create(:telephony_call_session, account: account, inbox: inbox_b, number_binding: bind_b, created_at: started_at + 5.minutes,
                                    direction: 'inbound', status: 'no_answer', started_at: started_at + 5.minutes)

    get calls_path, params: date_params.merge(inbox_id: inbox_a.id), headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'summary', 'logical_call_count')).to eq(1)
    expect(response.parsed_body.dig('payload', 'diagnostics', 'summary', 'missed_calls_count')).to eq(0)
    expect(response.parsed_body.dig('payload', 'rows', 0, 'conversation_display_id')).to eq(conv_a.display_id)

    get calls_path, params: date_params.merge(inbox_id: [inbox_a.id]), headers: headers
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['code']).to eq('INVALID_REPORT_RANGE')
  end

  it 'filters V1 daily_response by inbox_id and rejects non-scalar inbox_id' do
    inbox_a = create(:inbox, account: account, name: 'WA Line A')
    inbox_b = create(:inbox, account: account, name: 'IG Line B')
    contact = create(:contact, account: account)
    started_at = Time.iso8601('2026-03-29T10:00:00Z')
    conv_a = nil
    travel_to(started_at) do
      conv_a = create(:conversation, account: account, inbox: inbox_a, contact: contact)
      create(:conversation, account: account, inbox: inbox_b, contact: contact)
    end
    ReportingEvent.create!(
      account: account, inbox: inbox_a, conversation: conv_a, name: 'first_response',
      value: 90, event_start_time: started_at, event_end_time: started_at + 90.seconds,
      created_at: started_at + 90.seconds, updated_at: started_at + 90.seconds
    )

    daily_path = "/api/v1/accounts/#{account.id}/reports/daily_response"
    get daily_path, params: date_params.merge(inbox_id: inbox_a.id), headers: headers, as: :json
    expect(response.parsed_body.dig('payload', 'summary')).to include('total' => 1, 'answered' => 1)

    get daily_path, params: date_params.merge(inbox_id: inbox_b.id), headers: headers, as: :json
    expect(response.parsed_body.dig('payload', 'summary')).to include('total' => 1, 'answered' => 0)

    get daily_path, params: date_params.merge(inbox_id: [inbox_a.id]), headers: headers
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['code']).to eq('INVALID_REPORT_RANGE')
  end

  it 'applies business_hours on V1 daily_response when workspace working hours are configured' do
    account.update!(
      workspace_timezone: 'UTC',
      workspace_working_hours: AccountWorkspaceWorkingHours::DEFAULT_SCHEDULE
    )
    inbox = create(:inbox, account: account)
    contact = create(:contact, account: account)
    started_at = Time.iso8601('2026-03-29T10:00:00Z')
    conv = travel_to(started_at) { create(:conversation, account: account, inbox: inbox, contact: contact) }
    ReportingEvent.create!(
      account: account, inbox: inbox, conversation: conv, name: 'first_response',
      value: 3600, value_in_business_hours: 120,
      event_start_time: started_at, event_end_time: started_at + 1.hour,
      created_at: started_at + 1.hour, updated_at: started_at + 1.hour
    )

    daily_path = "/api/v1/accounts/#{account.id}/reports/daily_response"
    get daily_path, params: date_params.merge(business_hours: true), headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'summary', 'avg_first_response_seconds')).to eq(120)

    get daily_path, params: date_params.merge(business_hours: false), headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'summary', 'avg_first_response_seconds')).to eq(3600)
  end
end
