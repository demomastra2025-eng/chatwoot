# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Contacts Export Download Security', type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:account) { create(:account) }
  let(:other_account) { create(:account) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent) { create(:user, account: account, role: :agent) }

  before do
    account.contacts_export.attach(
      io: StringIO.new("id,name\n1,Patient\n"),
      filename: 'contacts.csv',
      content_type: 'text/csv'
    )
  end

  it 'downloads CSV with a valid signed expiring token and sets private no-store headers' do
    url = Contacts::ExportDownloadUrl.url_for(account: account, user: admin, blob: account.contacts_export.blob)

    get url

    expect(response).to have_http_status(:ok)
    expect(response.headers['Cache-Control']).to include('no-store')
    expect(response.body).to include('Patient')
  end

  it 'rejects expired signed export tokens with 410 Gone' do
    url = Contacts::ExportDownloadUrl.url_for(account: account, user: admin, blob: account.contacts_export.blob)

    travel Contacts::ExportDownloadUrl::TOKEN_TTL + 1.hour do
      get url
      expect(response).to have_http_status(:gone)
    end
  end

  it 'rejects a token if the admin is later demoted to agent' do
    url = Contacts::ExportDownloadUrl.url_for(account: account, user: admin, blob: account.contacts_export.blob)
    account.account_users.find_by!(user: admin).update!(role: :agent)

    get url

    expect(response).to have_http_status(:forbidden)
  end

  it 'rejects a token replayed against another account' do
    other_account.contacts_export.attach(
      io: StringIO.new("id,name\n2,Other\n"),
      filename: 'other.csv',
      content_type: 'text/csv'
    )
    token = Contacts::ExportDownloadUrl.token_for(account: account, user: admin, blob: account.contacts_export.blob)

    get "/api/v1/accounts/#{other_account.id}/contacts/download_export", params: { export_token: token }

    expect(response).to have_http_status(:gone)
  end

  it 'rejects unauthenticated requests without an export token' do
    get "/api/v1/accounts/#{account.id}/contacts/download_export"
    expect(response).to have_http_status(:unauthorized)
  end

  it 'allows authenticated administrators and blocks regular agents without a signed token' do
    get "/api/v1/accounts/#{account.id}/contacts/download_export", headers: admin.create_new_auth_token
    expect(response).to have_http_status(:ok)

    get "/api/v1/accounts/#{account.id}/contacts/download_export", headers: agent.create_new_auth_token
    expect(response).to have_http_status(:unauthorized)
  end
end
