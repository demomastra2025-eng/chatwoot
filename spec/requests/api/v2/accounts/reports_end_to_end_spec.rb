# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'End-to-end reports v2 API', type: :request do
  let(:account) { create(:account, reporting_timezone: 'Asia/Almaty') }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:admin_headers) { admin.create_new_auth_token }
  let(:now) { Time.utc(2026, 10, 15, 10, 0, 0) }
  let(:endpoint) { "/api/v2/accounts/#{account.id}/reports/end_to_end" }

  around { |example| travel_to(now) { example.run } }

  describe 'GET /api/v2/accounts/:account_id/reports/end_to_end' do
    it 'rejects unauthenticated requests with 401' do
      get endpoint, as: :json

      expect(response).to have_http_status(:unauthorized)
    end

    it 'blocks standard agents without report permissions via authorize :report, :view?' do
      expect(Reports::EndToEndQuery).not_to receive(:new)

      get endpoint, headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unauthorized)
    end

    it 'forbids admins belonging only to another account' do
      foreign_account = create(:account)
      foreign_admin = create(:user, account: foreign_account, role: :administrator)

      get endpoint, headers: foreign_admin.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unauthorized).or have_http_status(:forbidden).or have_http_status(:not_found)
    end

    it 'allows custom role agents granted report_manage' do
      role = create(:custom_role, account: account, permissions: ['report_manage'])
      agent.account_users.find_by!(account: account).update!(custom_role: role)

      get endpoint, params: { from_date: '2026-10-10', to_date: '2026-10-15' },
                    headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.keys).to contain_exactly(
        'meta', 'summary', 'source_attribution', 'clinic_breakdown',
        'crm_diagnostics', 'team_end_to_end', 'calls_diagnostics', 'ai_benefit'
      )
    end

    it 'returns 422 INVALID_REPORT_RANGE for invalid date ranges and non-scalar filters' do
      get endpoint, params: { from_date: '2026-10-16', to_date: '2026-10-10' },
                    headers: admin_headers, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include('code' => 'INVALID_REPORT_RANGE')

      get endpoint, params: { from_date: '2025-01-01', to_date: '2026-10-15' },
                    headers: admin_headers, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include('code' => 'INVALID_REPORT_RANGE')
    end

    it 'returns 422 INVALID_REPORT_AGENT when assistant_id belongs to another account' do
      foreign_account = create(:account)
      foreign_assistant = create(:captain_assistant, account: foreign_account)

      get endpoint, params: { assistant_id: foreign_assistant.id },
                    headers: admin_headers, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include('code' => 'INVALID_REPORT_AGENT')
    end

    it 'exports CSV with formula-injection protection via csv=true and end_to_end_csv' do
      inbox = create(:inbox, account: account, name: '=cmd|\' /C calc\'!A0')
      contact = create(:contact, account: account)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact)
      create(:message, account: account, inbox: inbox, conversation: conv, sender: contact,
                       message_type: :incoming, created_at: Time.utc(2026, 10, 12, 8))

      get "/api/v2/accounts/#{account.id}/reports/end_to_end_csv",
          params: { from_date: '2026-10-10', to_date: '2026-10-15', section: 'source_attribution' },
          headers: admin_headers

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq('text/csv')
      expect(response.headers['Content-Disposition']).to include('end_to_end_report_2026-10-10_2026-10-15.csv')
      expect(response.body).to include('# source_attribution')
      expect(response.body).not_to match(/(?:^|,)=cmd/)
    end

    it 'returns 422 INVALID_REPORT_RANGE for an unsupported CSV section' do
      get endpoint, params: { csv: 'true', section: 'unknown_tab' },
                    headers: admin_headers

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include('code' => 'INVALID_REPORT_RANGE')
    end

    { 'end_to_end' => :with_sales_comparison, 'end_to_end_csv' => :to_csv }.each do |action, query_method|
      it "returns 503 JSON when #{action} times out" do
        query = instance_double(Reports::EndToEndQuery)
        allow(Reports::EndToEndQuery).to receive(:new).and_return(query)
        allow(query).to receive(query_method).and_raise(ActiveRecord::QueryCanceled)

        get "/api/v2/accounts/#{account.id}/reports/#{action}", headers: admin_headers

        expect(response).to have_http_status(:service_unavailable)
        expect(response.media_type).to eq('application/json')
        expect(response.parsed_body).to include('error' => 'report_timeout', 'message' => a_string_matching(/shorter date range/))
      end
    end

    it 'returns the prior sales metrics with the current report while keeping the channel filter' do
      inbox = create(:inbox, account: account)
      other_inbox = create(:inbox, account: account)
      [inbox, other_inbox].each do |channel|
        conversation = create(:conversation, account: account, inbox: channel)
        create(:message, account: account, inbox: channel, conversation: conversation, sender: conversation.contact,
                         message_type: :incoming, created_at: Time.utc(2026, 10, 5, 8))
      end

      get endpoint, params: { from_date: '2026-10-10', to_date: '2026-10-15', inbox_id: inbox.id,
                              previous_from_date: '2026-10-04', previous_to_date: '2026-10-09' }, headers: admin_headers, as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig('summary', 'leads_count')).to eq(0)
      previous = response.parsed_body.fetch('comparison')
      expect(previous.fetch('summary')).to include('leads_count' => 1)
      expect(previous.dig('clinic_breakdown', 'attendance')).to include('total_appointments' => 0, 'completed_count' => 0, 'revenue_kzt' => 0)
    end
  end
end
