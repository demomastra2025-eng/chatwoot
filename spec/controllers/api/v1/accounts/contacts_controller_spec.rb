require 'rails_helper'

RSpec.describe 'Contacts API', type: :request do
  let(:account) { create(:account) }
  let(:email_filter) do
    {
      attribute_key: 'email',
      filter_operator: 'contains',
      values: 'looped',
      query_operator: 'and',
      attribute_model: 'standard',
      custom_attribute_type: ''
    }
  end

  describe 'GET /api/v1/accounts/{account.id}/contacts' do
    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        get "/api/v1/accounts/#{account.id}/contacts"

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:admin) { create(:user, account: account, role: :administrator) }
      let!(:contact) { create(:contact, :with_email, account: account, additional_attributes: { company_name: 'Company 1', country_code: 'IN' }) }
      let!(:contact_1) do
        create(:contact, :with_email, account: account, additional_attributes: { company_name: 'Test Company 1', country_code: 'CA' })
      end
      let(:contact_2) do
        create(:contact, :with_email, account: account, additional_attributes: { company_name: 'Marvel Company', country_code: 'AL' })
      end
      let(:contact_3) do
        create(:contact, :with_email, account: account, additional_attributes: { company_name: nil, country_code: nil })
      end
      let!(:contact_4) do
        create(:contact, :with_email, account: account, additional_attributes: { company_name: nil, country_code: nil })
      end
      let!(:contact_inbox) { create(:contact_inbox, contact: contact) }

      it 'returns all resolved contacts along with contact inboxes' do
        create(
          :contact_channel_profile,
          contact_inbox: contact_inbox,
          display_name: 'Instagram Contact',
          username: 'insta_user'
        )

        get "/api/v1/accounts/#{account.id}/contacts",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response).to conform_schema(200)
        response_body = response.parsed_body
        contact_emails = response_body['payload'].pluck('email')
        contact_inboxes_source_ids = response_body['payload'].flat_map { |c| c['contact_inboxes'].pluck('source_id') }
        serialized_contact = response_body['payload'].find { |payload| payload['id'] == contact.id }

        expect(contact_emails).to include(contact.email)
        expect(contact_inboxes_source_ids).to include(contact_inbox.source_id)
        expect(serialized_contact['channel_profiles']).to include(
          hash_including('display_name' => 'Instagram Contact', 'username' => 'insta_user')
        )
        expect(serialized_contact['contact_inboxes'].first['channel_profile']).to include(
          'display_name' => 'Instagram Contact',
          'username' => 'insta_user'
        )
      end

      it 'returns all contacts without contact inboxes' do
        get "/api/v1/accounts/#{account.id}/contacts?include_contact_inboxes=false",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        response_body = response.parsed_body

        contact_emails = response_body['payload'].pluck('email')
        contact_inboxes = response_body['payload'].pluck('contact_inboxes').flatten.compact
        expect(contact_emails).to include(contact.email)
        expect(contact_inboxes).to eq([])
      end

      it 'returns lightweight RBAC-scoped channels summary when include_contact_inboxes=false' do
        assigned_inbox = create(:inbox, account: account, name: 'Assigned Channel')
        unassigned_inbox = create(:inbox, account: account, name: 'Private Channel')
        create(:contact_inbox, contact: contact, inbox: assigned_inbox)
        create(:contact_inbox, contact: contact, inbox: unassigned_inbox)

        agent = create(:user, account: account, role: :agent)
        InboxMember.where(user: agent).where.not(inbox_id: assigned_inbox.id).delete_all
        create(:inbox_member, inbox: assigned_inbox, user: agent)

        get "/api/v1/accounts/#{account.id}/contacts?include_contact_inboxes=false",
            headers: agent.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        serialized = response.parsed_body['payload'].find { |item| item['id'] == contact.id }
        expect(serialized['contact_inboxes']).to be_nil
        expect(serialized['channels']).to contain_exactly(
          a_hash_including(
            'id' => assigned_inbox.id,
            'name' => 'Assigned Channel',
            'channel_type' => assigned_inbox.channel_type
          )
        )
        expect(serialized['channels'].first.keys - %w[id name channel_type medium]).to eq([])
      end

      it 'includes lightweight channels summary on search endpoint when include_contact_inboxes=false' do
        inbox = create(:inbox, account: account, name: 'Searchable Inbox')
        create(:contact_inbox, contact: contact, inbox: inbox)

        get "/api/v1/accounts/#{account.id}/contacts/search",
            params: { q: contact.email, include_contact_inboxes: 'false' },
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        search_contact = response.parsed_body['payload'].find { |item| item['id'] == contact.id }
        expect(search_contact['contact_inboxes']).to be_nil
        expect(search_contact['channels']).to include(
          a_hash_including('id' => inbox.id, 'name' => 'Searchable Inbox', 'channel_type' => inbox.channel_type)
        )
      end

      it 'includes lightweight channels summary on filter endpoint when include_contact_inboxes=false' do
        inbox = create(:inbox, account: account, name: 'Filterable Inbox')
        create(:contact_inbox, contact: contact, inbox: inbox)

        post "/api/v1/accounts/#{account.id}/contacts/filter?include_contact_inboxes=false",
             params: {
               payload: [
                 {
                   attribute_key: 'email',
                   filter_operator: 'equal_to',
                   values: [contact.email],
                   attribute_model: 'standard'
                 }
               ]
             },
             headers: admin.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:success)
        filtered_contact = response.parsed_body['payload'].find { |item| item['id'] == contact.id }
        expect(filtered_contact['contact_inboxes']).to be_nil
        expect(filtered_contact['channels']).to include(
          a_hash_including('id' => inbox.id, 'name' => 'Filterable Inbox', 'channel_type' => inbox.channel_type)
        )
      end

      it 'allows custom-role users with contact_manage to list contacts' do
        custom_role = create(:custom_role, account: account, permissions: ['contact_manage'])
        custom_role_user = create(:user, account: account, role: :agent)
        custom_role_user.account_users.find_by(account: account).update!(custom_role: custom_role)

        get "/api/v1/accounts/#{account.id}/contacts?include_contact_inboxes=false",
            headers: custom_role_user.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response.parsed_body['payload'].pluck('email')).to include(contact.email)
      end

      it 'rejects custom-role users without contact_manage from contact runtime endpoints' do
        custom_role = create(:custom_role, account: account, permissions: [])
        custom_role_user = create(:user, account: account, role: :agent)
        custom_role_user.account_users.find_by(account: account).update!(custom_role: custom_role)

        get "/api/v1/accounts/#{account.id}/contacts?include_contact_inboxes=false",
            headers: custom_role_user.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:unauthorized)
      end

      it 'renders contacts when a contact inbox has no inbox' do
        contact_inbox.update_column(:inbox_id, nil)

        get "/api/v1/accounts/#{account.id}/contacts",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        serialized_contact = response.parsed_body['payload'].find { |payload| payload['id'] == contact.id }
        expect(serialized_contact['contact_inboxes'].first['inbox']).to be_nil
      end

      it 'returns limited information on inboxes' do
        get "/api/v1/accounts/#{account.id}/contacts?include_contact_inboxes=true",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        response_body = response.parsed_body

        contact_emails = response_body['payload'].pluck('email')
        contact_inboxes = response_body['payload'].pluck('contact_inboxes').flatten.compact
        expect(contact_emails).to include(contact.email)
        first_inbox = contact_inboxes[0]['inbox']
        expect(first_inbox).to be_a(Hash)
        expect(first_inbox).to include('id', 'channel_id', 'channel_type', 'name', 'avatar_url', 'provider')

        expect(first_inbox).not_to include('imap_login',
                                           'imap_password',
                                           'imap_address',
                                           'imap_port',
                                           'imap_enabled',
                                           'imap_enable_ssl')

        expect(first_inbox).not_to include('smtp_login',
                                           'smtp_password',
                                           'smtp_address',
                                           'smtp_port',
                                           'smtp_enabled',
                                           'smtp_domain')

        expect(first_inbox).not_to include('hmac_token', 'provider_config')
      end

      it 'returns all contacts with company name desc order' do
        get "/api/v1/accounts/#{account.id}/contacts?include_contact_inboxes=false&sort=-company",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        response_body = response.parsed_body
        expect(response_body['payload'].last['id']).to eq(contact_4.id)
        expect(response_body['payload'].last['email']).to eq(contact_4.email)
      end

      it 'returns all contacts with company name asc order with null values at last' do
        get "/api/v1/accounts/#{account.id}/contacts?include_contact_inboxes=false&sort=-company",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        response_body = response.parsed_body
        expect(response_body['payload'].first['email']).to eq(contact_1.email)
        expect(response_body['payload'].first['id']).to eq(contact_1.id)
        expect(response_body['payload'].last['email']).to eq(contact_4.email)
      end

      it 'returns all contacts with country name desc order with null values at last' do
        contact_from_albania = create(:contact, :with_email, account: account, additional_attributes: { country_code: 'AL', country: 'Albania' })
        get "/api/v1/accounts/#{account.id}/contacts?include_contact_inboxes=false&sort=country",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        response_body = response.parsed_body
        expect(response_body['payload'].first['email']).to eq(contact_from_albania.email)
        expect(response_body['payload'].first['id']).to eq(contact_from_albania.id)
        expect(response_body['payload'].last['email']).to eq(contact_4.email)
      end

      it 'returns last seen at' do
        create(:conversation, contact: contact, account: account, inbox: contact_inbox.inbox, contact_last_seen_at: Time.now.utc)
        get "/api/v1/accounts/#{account.id}/contacts",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        response_body = response.parsed_body
        expect(response_body['payload'].first['last_seen_at']).present?
      end

      it 'filters resolved contacts based on label filter' do
        contact_with_label1, contact_with_label2 = FactoryBot.create_list(:contact, 2, :with_email, account: account)
        contact_with_label1.update_labels(['label1'])
        contact_with_label2.update_labels(['label2'])

        get "/api/v1/accounts/#{account.id}/contacts",
            params: { labels: %w[label1 label2] },
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        response_body = response.parsed_body
        expect(response_body['meta']['count']).to eq(2)
        expect(response_body['payload'].pluck('email')).to include(contact_with_label1.email, contact_with_label2.email)
      end
    end
  end

  describe 'POST /api/v1/accounts/{account.id}/contacts/import' do
    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        post "/api/v1/accounts/#{account.id}/contacts/import"

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user with out permission' do
      let(:agent) { create(:user, account: account, role: :agent) }

      it 'returns unauthorized' do
        post "/api/v1/accounts/#{account.id}/contacts/import",
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:admin) { create(:user, account: account, role: :administrator) }

      it 'creates a data import' do
        file = fixture_file_upload(Rails.root.join('spec/assets/contacts.csv'), 'text/csv')
        post "/api/v1/accounts/#{account.id}/contacts/import",
             headers: admin.create_new_auth_token,
             params: { import_file: file }

        expect(response).to have_http_status(:success)
        expect(account.data_imports.count).to eq(1)
        expect(account.data_imports.first.import_file.attached?).to be(true)
      end
    end

    context 'when file is empty' do
      let(:admin) { create(:user, account: account, role: :administrator) }

      it 'returns Unprocessable Entity' do
        post "/api/v1/accounts/#{account.id}/contacts/import",
             headers: admin.create_new_auth_token

        json_response = response.parsed_body

        expect(response).to have_http_status(:unprocessable_content)
        expect(json_response['error']).to eq('File is blank')
      end
    end
  end

  describe 'POST /api/v1/accounts/{account.id}/contacts/export' do
    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        post "/api/v1/accounts/#{account.id}/contacts/export"

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user with out permission' do
      let(:agent) { create(:user, account: account, role: :agent) }

      it 'returns unauthorized' do
        post "/api/v1/accounts/#{account.id}/contacts/export",
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:admin) { create(:user, account: account, role: :administrator) }

      it 'enqueues a contact export job' do
        expect(Account::ContactsExportJob).to receive(:perform_later).with(account.id, admin.id, nil, { :payload => nil, :label => nil }).once

        post "/api/v1/accounts/#{account.id}/contacts/export",
             headers: admin.create_new_auth_token

        expect(response).to have_http_status(:success)
      end

      it 'enqueues a contact export job with sent_columns' do
        expect(Account::ContactsExportJob).to receive(:perform_later).with(account.id, admin.id, %w[phone_number email],
                                                                           { :payload => nil, :label => nil }).once

        post "/api/v1/accounts/#{account.id}/contacts/export",
             headers: admin.create_new_auth_token,
             params: { column_names: %w[phone_number email] }

        expect(response).to have_http_status(:success)
      end

      it 'enqueues a contact export job with payload' do
        expect(Account::ContactsExportJob).to receive(:perform_later).with(account.id, admin.id, nil,
                                                                           {
                                                                             :payload => [ActionController::Parameters.new(email_filter).permit!],
                                                                             :label => nil
                                                                           }).once

        post "/api/v1/accounts/#{account.id}/contacts/export",
             headers: admin.create_new_auth_token,
             params: { payload: [email_filter] }

        expect(response).to have_http_status(:success)
      end
    end
  end

  describe 'GET /api/v1/accounts/{account.id}/contacts/active' do
    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        get "/api/v1/accounts/#{account.id}/contacts/active"

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:admin) { create(:user, account: account, role: :administrator) }
      let!(:contact) { create(:contact, account: account) }

      it 'returns no contacts if no are online' do
        get "/api/v1/accounts/#{account.id}/contacts/active",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response.body).not_to include(contact.name)
      end

      it 'returns all contacts who are online' do
        allow(OnlineStatusTracker).to receive(:get_available_contact_ids).and_return([contact.id])

        get "/api/v1/accounts/#{account.id}/contacts/active",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response.body).to include(contact.name)
      end
    end
  end

  describe 'GET /api/v1/accounts/{account.id}/contacts/search' do
    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        get "/api/v1/accounts/#{account.id}/contacts/search"

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:admin) { create(:user, account: account, role: :administrator) }
      let!(:contact1) { create(:contact, :with_email, account: account) }
      let!(:contact2) { create(:contact, :with_email, name: 'testcontact', account: account, email: 'test@test.com') }

      it 'returns all resolved contacts with contact inboxes' do
        get "/api/v1/accounts/#{account.id}/contacts/search",
            params: { q: contact2.email },
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response).to conform_schema(200)
        expect(response.body).to include(contact2.email)
        expect(response.body).not_to include(contact1.email)
      end

      it 'matches the contact ignoring the case in email' do
        get "/api/v1/accounts/#{account.id}/contacts/search",
            params: { q: 'Test@Test.com' },
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response.body).to include(contact2.email)
        expect(response.body).not_to include(contact1.email)
      end

      it 'matches the contact ignoring the case in name' do
        get "/api/v1/accounts/#{account.id}/contacts/search",
            params: { q: 'TestContact' },
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response.body).to include(contact2.email)
        expect(response.body).not_to include(contact1.email)
      end

      it 'matches the resolved contact respecting the identifier character casing' do
        contact_normal = create(:contact, name: 'testcontact', account: account, identifier: 'testidentifer')
        contact_special = create(:contact, name: 'testcontact', account: account, identifier: 'TestIdentifier')
        get "/api/v1/accounts/#{account.id}/contacts/search",
            params: { q: 'TestIdentifier' },
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response.body).to include(contact_special.identifier)
        expect(response.body).not_to include(contact_normal.identifier)
      end

      it 'matches the contact ignoring spaces in phone number' do
        phone_contact = create(
          :contact,
          :with_email,
          account: account,
          phone_number: '+77001234567'
        )

        get "/api/v1/accounts/#{account.id}/contacts/search",
            params: { q: '+7 700 123 45 67' },
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response.body).to include(phone_contact.email)
        expect(response.body).not_to include(contact1.email)
      end

      it 'matches a contact without phone or email so channel-backed contacts can be selected' do
        telegram_only_contact = create(
          :contact,
          account: account,
          name: 'Telegram Only Lead',
          email: nil,
          phone_number: nil,
          identifier: 'telegram_personal:4242'
        )

        get "/api/v1/accounts/#{account.id}/contacts/search",
            params: { q: 'Telegram Only' },
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        response_body = response.parsed_body
        expect(response_body['payload'].pluck('id')).to include(telegram_only_contact.id)
      end

      it 'returns has_more as false when results fit in one page' do
        get "/api/v1/accounts/#{account.id}/contacts/search",
            params: { q: contact2.email },
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        response_body = response.parsed_body
        expect(response_body['meta']['has_more']).to be(false)
        expect(response_body['meta']['count']).to eq(1)
      end

      it 'returns has_more as true when there are more results' do
        # Create 16 contacts (more than RESULTS_PER_PAGE which is 15)
        create_list(:contact, 16, account: account, name: 'searchable_contact')

        get "/api/v1/accounts/#{account.id}/contacts/search",
            params: { q: 'searchable_contact' },
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        response_body = response.parsed_body
        expect(response_body['meta']['has_more']).to be(true)
        expect(response_body['meta']['count']).to eq(15)
        expect(response_body['payload'].length).to eq(15)
      end

      it 'returns has_more as false on the last page' do
        # Create 16 contacts
        create_list(:contact, 16, account: account, name: 'searchable_contact')

        get "/api/v1/accounts/#{account.id}/contacts/search",
            params: { q: 'searchable_contact', page: 2 },
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        response_body = response.parsed_body
        expect(response_body['meta']['has_more']).to be(false)
        expect(response_body['meta']['count']).to eq(1)
        expect(response_body['payload'].length).to eq(1)
      end
    end
  end

  describe 'GET /api/v1/accounts/{account.id}/contacts/filter' do
    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        get "/api/v1/accounts/#{account.id}/contacts/filter"

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:admin) { create(:user, account: account, role: :administrator) }
      let!(:contact1) { create(:contact, :with_email, account: account, additional_attributes: { country_code: 'US' }) }
      let!(:contact2) do
        create(:contact, :with_email, name: 'testcontact', account: account, email: 'test@test.com', additional_attributes: { country_code: 'US' })
      end

      it 'returns all contacts when query is empty' do
        post "/api/v1/accounts/#{account.id}/contacts/filter",
             params: { payload: [
               attribute_key: 'country_code',
               filter_operator: 'equal_to',
               values: ['US']
             ] },
             headers: admin.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:success)
        expect(response).to conform_schema(200)
        expect(response.body).to include(contact2.email)
        expect(response.body).to include(contact1.email)
      end

      it 'returns error the query operator is invalid' do
        post "/api/v1/accounts/#{account.id}/contacts/filter",
             params: { payload: [
               attribute_key: 'country_code',
               filter_operator: 'eq',
               values: ['US']
             ] },
             headers: admin.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include('Invalid operator. The allowed operators for country_code are [equal_to,not_equal_to]')
      end

      it 'returns error the query value is invalid' do
        post "/api/v1/accounts/#{account.id}/contacts/filter",
             params: { payload: [
               attribute_key: 'country_code',
               filter_operator: 'equal_to',
               values: []
             ] },
             headers: admin.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include('Invalid value. The values provided for country_code are invalid"')
      end
    end
  end

  describe 'GET /api/v1/accounts/{account.id}/contacts/:id' do
    let!(:contact) { create(:contact, account: account) }

    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}"

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:admin) { create(:user, account: account, role: :administrator) }

      it 'shows the contact' do
        get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response).to conform_schema(200)
        expect(response.body).to include(contact.name)
      end
    end
  end

  describe 'GET /api/v1/accounts/{account.id}/contacts/:id/contactable_inboxes' do
    let!(:contact) { create(:contact, account: account) }

    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/contactable_inboxes"

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:agent) { create(:user, account: account, role: :agent) }
      let!(:twilio_sms) { create(:channel_twilio_sms, account: account) }
      let!(:twilio_sms_inbox) { create(:inbox, channel: twilio_sms, account: account) }
      let!(:twilio_whatsapp) { create(:channel_twilio_sms, medium: :whatsapp, account: account) }
      let!(:twilio_whatsapp_inbox) { create(:inbox, channel: twilio_whatsapp, account: account) }

      it 'shows the contactable inboxes which the user has access to' do
        create(:inbox_member, user: agent, inbox: twilio_whatsapp_inbox)
        InboxMember.where(user: agent, inbox: twilio_sms_inbox).delete_all

        inbox_service = double
        allow(Contacts::ContactableInboxesService).to receive(:new).and_return(inbox_service)
        allow(inbox_service).to receive(:get).and_return([
                                                           { source_id: '1123', inbox: twilio_sms_inbox },
                                                           { source_id: '1123', inbox: twilio_whatsapp_inbox }
                                                         ])
        expect(inbox_service).to receive(:get)
        get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/contactable_inboxes",
            headers: agent.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        # only the inboxes which agent has access to are shown
        expect(response.parsed_body['payload'].pluck('inbox').pluck('id')).to eq([twilio_whatsapp_inbox.id])
      end

      it 'serializes WhatsApp reply-window metadata' do
        whatsapp_inbox = create(
          :channel_whatsapp,
          account: account,
          sync_templates: false,
          validate_provider_config: false
        ).inbox
        create(:inbox_member, user: agent, inbox: whatsapp_inbox)
        reply_window_closes_at = 23.hours.from_now.change(usec: 0)
        inbox_service = instance_double(Contacts::ContactableInboxesService)
        allow(Contacts::ContactableInboxesService).to receive(:new).and_return(inbox_service)
        allow(inbox_service).to receive(:get).and_return(
          [
            {
              source_id: '15551234567',
              inbox: whatsapp_inbox,
              contact_inbox_id: 44,
              active_conversation_id: 123,
              reply_window_open: true,
              reply_window_closes_at: reply_window_closes_at,
              allowed_content_kinds: %w[free_text channel_template]
            }
          ]
        )

        get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/contactable_inboxes",
            headers: agent.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response.parsed_body['payload']).to contain_exactly(
          hash_including(
            'source_id' => '15551234567',
            'contact_inbox_id' => 44,
            'active_conversation_id' => 123,
            'reply_window_open' => true,
            'reply_window_closes_at' => reply_window_closes_at.iso8601,
            'allowed_content_kinds' => %w[free_text channel_template]
          )
        )
      end

      it 'returns whatsapp web inboxes via the native service flow' do
        with_modified_env(
          'EVOLUTION_API_URL' => 'https://evolution.example.com',
          'EVOLUTION_API_KEY' => 'test-api-key',
          'FRONTEND_URL' => 'https://app.example.com'
        ) do
          account.update!(limits: { non_web_inboxes: ChatwootApp.max_limit })
          whatsapp_web_channel = create(:channel_whatsapp_web, account: account)
          whatsapp_web_inbox = whatsapp_web_channel.inbox
          create(:inbox_member, user: agent, inbox: whatsapp_web_inbox)
          contact.update!(phone_number: '+15551234567')

          get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/contactable_inboxes",
              headers: agent.create_new_auth_token,
              as: :json

          expect(response).to have_http_status(:success)
          expect(response.parsed_body['payload']).to include(
            {
              'source_id' => '15551234567',
              'inbox' => hash_including('id' => whatsapp_web_inbox.id)
            }
          )
        end
      end
    end
  end

  describe 'POST /api/v1/accounts/{account.id}/contacts' do
    let(:custom_attributes) { { test: 'test', test1: 'test1' } }
    let(:valid_params) { { name: 'test', custom_attributes: custom_attributes } }

    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        expect { post "/api/v1/accounts/#{account.id}/contacts", params: valid_params }.not_to change(Contact, :count)

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:admin) { create(:user, account: account, role: :administrator) }
      let(:inbox) { create(:inbox, account: account) }

      it 'creates the contact' do
        expect do
          post "/api/v1/accounts/#{account.id}/contacts", headers: admin.create_new_auth_token,
                                                          params: valid_params
        end.to change(Contact, :count).by(1)

        expect(response).to have_http_status(:success)

        # custom attributes are updated
        json_response = response.parsed_body
        expect(json_response['payload']['contact']['custom_attributes']).to eq({ 'test' => 'test', 'test1' => 'test1' })
        contact = Contact.find(json_response.dig('payload', 'contact', 'id'))
        expect(EventDispatcherJob).to have_been_enqueued.with(
          'contact.created',
          anything,
          hash_including(contact: contact, performed_by: admin)
        )
      end

      it 'does not create the contact' do
        valid_params[:name] = 'test' * 999

        post "/api/v1/accounts/#{account.id}/contacts", headers: admin.create_new_auth_token,
                                                        params: valid_params

        expect(response).to have_http_status(:unprocessable_content)

        json_response = response.parsed_body
        expect(json_response['message']).to eq('Name is too long (maximum is 255 characters)')
      end

      it 'rejects a non-existent birth date custom attribute without creating the contact' do
        auth = admin.create_new_auth_token
        %w[2026-02-30 2026-04-31 1990-13-40].each do |value|
          expect do
            post "/api/v1/accounts/#{account.id}/contacts", headers: auth,
                                                            params: { name: 'Patient', custom_attributes: { birth_date: value } }, as: :json
          end.not_to change(Contact, :count)

          expect(response).to have_http_status(:unprocessable_content), value
          expect(response.parsed_body).to include('code' => 'INVALID_BIRTH_DATE')
          expect(response.parsed_body['error']).to include('custom_attributes.birth_date')
        end
      end

      it 'accepts an existing birth date, also with the dashboard time part' do
        auth = admin.create_new_auth_token
        ['1990-03-05', '1990-03-05T00:00:00.000Z'].each do |value|
          post "/api/v1/accounts/#{account.id}/contacts", headers: auth,
                                                          params: { name: "Patient #{value}", custom_attributes: { birth_date: value } }, as: :json

          expect(response).to have_http_status(:success), value
          expect(response.parsed_body.dig('payload', 'contact', 'custom_attributes', 'birth_date')).to eq(value)
        end
      end

      it 'creates the contact inbox when inbox id is passed' do
        expect do
          post "/api/v1/accounts/#{account.id}/contacts", headers: admin.create_new_auth_token,
                                                          params: valid_params.merge({ inbox_id: inbox.id })
        end.to change(ContactInbox, :count).by(1)

        expect(response).to have_http_status(:success)
      end
    end
  end

  describe 'PATCH /api/v1/accounts/{account.id}/contacts/:id' do
    let(:custom_attributes) { { test: 'test', test1: 'test1' } }
    let(:additional_attributes) { { attr1: 'attr1', attr2: 'attr2' } }
    let!(:contact) { create(:contact, account: account, custom_attributes: custom_attributes, additional_attributes: additional_attributes) }
    let(:valid_params) do
      { name: 'Test Blub', custom_attributes: { test: 'new test', test2: 'test2' }, additional_attributes: { attr2: 'new attr2', attr3: 'attr3' } }
    end

    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        put "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
            params: valid_params

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:admin) { create(:user, account: account, role: :administrator) }

      it 'updates the contact' do
        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              headers: admin.create_new_auth_token,
              params: valid_params,
              as: :json

        expect(response).to have_http_status(:success)
        expect(response).to conform_schema(200)
        expect(contact.reload.name).to eq('Test Blub')
        expect(EventDispatcherJob).to have_been_enqueued.with(
          'contact.updated',
          anything,
          hash_including(
            contact: contact,
            performed_by: admin,
            medelement_outbound_snapshot: hash_including('name' => 'Test Blub')
          )
        )
        # custom attributes are merged properly without overwriting existing ones
        expect(contact.custom_attributes).to eq({ 'test' => 'new test', 'test1' => 'test1', 'test2' => 'test2' })
        expect(contact.additional_attributes).to eq(
          {
            'attr1' => 'attr1',
            'attr2' => 'new attr2',
            'attr3' => 'attr3',
            'display_preferences' => {
              'primary_name_source' => {
                'kind' => 'manual'
              }
            }
          }
        )
      end

      it 'rejects changes to provider-derived contact attributes' do
        contact.update!(
          custom_attributes: contact.custom_attributes.merge(
            'medelement_patient_code' => 'patient-1',
            'secondary_phones' => ['+770****0001']
          )
        )

        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              headers: admin.create_new_auth_token,
              params: { custom_attributes: { secondary_phones: ['+770****0002'] } },
              as: :json

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body['code']).to eq('VALIDATION_ERROR')
        expect(contact.reload.custom_attributes['secondary_phones']).to eq(['+770****0001'])
      end

      it 'rejects a non-existent birth date custom attribute and leaves the contact unchanged' do
        contact.update!(custom_attributes: contact.custom_attributes.merge('birth_date' => '1994-07-20'))
        before_update = contact.reload.attributes
        auth = admin.create_new_auth_token

        # A time part is range-checked and needs the T: a card must stay readable when it is copied into a booking.
        (%w[2026-02-30 2026-04-31 1990-13-40 1990-05-01T25:99:00Z 1990-05-01T00:00:00+99:99] + ['1990-05-01 00:00:00']).each do |value|
          patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
                headers: auth,
                params: { name: 'Changed', custom_attributes: { birth_date: value, test2: 'x' } },
                as: :json

          expect(response).to have_http_status(:unprocessable_content), value
          expect(response.parsed_body).to include('code' => 'INVALID_BIRTH_DATE')
          expect(response.parsed_body['details']).to include('field' => 'custom_attributes.birth_date')
          expect(contact.reload.attributes).to eq(before_update)
        end
      end

      it 'lets a legacy contact keep the birth date it already holds while other attributes change' do
        contact.update!(custom_attributes: contact.custom_attributes.merge('birth_date' => '1990-02-30'))
        auth = admin.create_new_auth_token

        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              headers: auth, params: { custom_attributes: { birth_date: '1990-02-30', test2: 'x' } }, as: :json
        expect(response).to have_http_status(:success), response.body
        expect(contact.reload.custom_attributes).to include('birth_date' => '1990-02-30', 'test2' => 'x')

        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              headers: auth, params: { custom_attributes: { birth_date: '1990-02-31' } }, as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(contact.reload.custom_attributes['birth_date']).to eq('1990-02-30')
      end

      it 'saves an existing birth date custom attribute' do
        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              headers: admin.create_new_auth_token,
              params: { custom_attributes: { birth_date: '2024-02-29' } },
              as: :json

        expect(response).to have_http_status(:success)
        expect(contact.reload.custom_attributes['birth_date']).to eq('2024-02-29')
      end

      it 'updates the contact owner and serializes it' do
        owner = create(:user, account: account, role: :agent)

        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              headers: admin.create_new_auth_token,
              params: { owner_id: owner.id },
              as: :json

        expect(response).to have_http_status(:success)
        expect(contact.reload.owner).to eq(owner)
        expect(response.parsed_body.dig('payload', 'owner_id')).to eq(owner.id)
        expect(response.parsed_body.dig('payload', 'owner', 'id')).to eq(owner.id)
      end

      it 'marks manual name edits as the primary name source' do
        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              headers: admin.create_new_auth_token,
              params: { name: 'Manual Alias' },
              as: :json

        expect(response).to have_http_status(:success)
        expect(contact.reload.additional_attributes.dig('display_preferences', 'primary_name_source')).to eq(
          'kind' => 'manual'
        )
        expect(response.parsed_body.dig('payload', 'primary_name_source')).to eq(
          'kind' => 'manual'
        )
      end

      it 'marks a name-only edit as manual when a channel was previously selected' do
        inbox = create(:inbox, account: account)
        source = create(:contact_inbox, contact: contact, inbox: inbox)
        create(:contact_channel_profile, contact_inbox: source, display_name: contact.name)
        contact.update!(additional_attributes: contact.merge_display_source(
          additional_attributes: contact.additional_attributes,
          key: Contact::PRIMARY_NAME_SOURCE_KEY,
          source: contact.display_source_for_contact_inbox(source)
        ))

        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              headers: admin.create_new_auth_token, params: { name: 'Manual Alias' }, as: :json

        expect(response).to have_http_status(:success)
        expect(contact.reload.primary_name_source).to eq('kind' => 'manual')
      end

      it 'preserves an explicit channel selection submitted with its name' do
        inbox = create(:inbox, account: account)
        source = create(:contact_inbox, contact: contact, inbox: inbox)
        create(:contact_channel_profile, contact_inbox: source, display_name: 'Selected Channel')
        selected_source = contact.display_source_for_contact_inbox(source)

        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              headers: admin.create_new_auth_token,
              params: { name: 'Selected Channel', additional_attributes: { display_preferences: { primary_name_source: selected_source } } },
              as: :json

        expect(response).to have_http_status(:success)
        expect(contact.reload.primary_name_source).to eq(selected_source)
      end

      it 'keeps explicitly submitted source metadata authoritative rather than guessing intent from a changed name' do
        inbox = create(:inbox, account: account)
        source = create(:contact_inbox, contact: contact, inbox: inbox)
        create(:contact_channel_profile, contact_inbox: source, display_name: contact.name)
        attributes = contact.merge_display_source(
          additional_attributes: contact.additional_attributes,
          key: Contact::PRIMARY_NAME_SOURCE_KEY,
          source: contact.display_source_for_contact_inbox(source)
        )
        contact.update!(additional_attributes: attributes)

        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              headers: admin.create_new_auth_token,
              params: { name: '15550000011', additional_attributes: attributes }, as: :json

        expect(response).to have_http_status(:success)
        expect(contact.reload.primary_name_source).to eq(attributes.dig('display_preferences', 'primary_name_source'))
      end

      it 'prevents the update of contact of another account' do
        other_account = create(:account)
        other_contact = create(:contact, account: other_account)

        patch "/api/v1/accounts/#{account.id}/contacts/#{other_contact.id}",
              headers: admin.create_new_auth_token,
              params: valid_params,
              as: :json

        expect(response).to have_http_status(:not_found)
      end

      it 'prevents updating with an existing email' do
        other_contact = create(:contact, account: account, email: 'test1@example.com')

        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              headers: admin.create_new_auth_token,
              params: valid_params.merge({ email: other_contact.email }),
              as: :json

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body['attributes']).to include('email')
      end

      it 'prevents updating with an existing phone number' do
        other_contact = create(:contact, account: account, phone_number: '+12000000')

        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              headers: admin.create_new_auth_token,
              params: valid_params.merge({ phone_number: other_contact.phone_number }),
              as: :json

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body['attributes']).to include('phone_number')
      end

      it 'updates avatar' do
        # no avatar before upload
        expect(contact.avatar.attached?).to be(false)
        file = fixture_file_upload(Rails.root.join('spec/assets/avatar.png'), 'image/png')
        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              params: valid_params.merge(avatar: file),
              headers: admin.create_new_auth_token

        expect(response).to have_http_status(:success)
        contact.reload
        expect(contact.avatar.attached?).to be(true)
        expect(contact.additional_attributes.dig('display_preferences', 'primary_avatar_source')).to eq(
          'kind' => 'contact_avatar'
        )
      end

      it 'updated avatar with avatar_url' do
        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              params: valid_params.merge(avatar_url: 'http://example.com/avatar.png'),
              headers: admin.create_new_auth_token
        expect(response).to have_http_status(:success)
        expect(Avatar::AvatarFromUrlJob).to have_been_enqueued.with(contact, 'http://example.com/avatar.png')
      end

      it 'returns the selected channel profile avatar as the contact thumbnail' do
        inbox = create(:inbox, account: account)
        contact_inbox = create(:contact_inbox, contact: contact, inbox: inbox)
        create(
          :contact_channel_profile,
          contact_inbox: contact_inbox,
          contact: contact,
          inbox: inbox,
          account: account,
          provider: 'whatsapp_web',
          avatar_url: 'https://cdn.example.com/selected-avatar.jpg'
        )

        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              headers: admin.create_new_auth_token,
              params: {
                additional_attributes: {
                  display_preferences: {
                    primary_avatar_source: contact.display_source_for_contact_inbox(contact_inbox)
                  }
                }
              },
              as: :json

        expect(response).to have_http_status(:success)
        expect(contact.reload.additional_attributes.dig('display_preferences', 'primary_avatar_source')).to include(
          'kind' => 'channel_profile',
          'contact_inbox_id' => contact_inbox.id
        )
        expect(response.parsed_body.dig('payload', 'thumbnail')).to eq('https://cdn.example.com/selected-avatar.jpg')
        expect(response.parsed_body.dig('payload', 'primary_avatar_source')).to include(
          'kind' => 'channel_profile',
          'contact_inbox_id' => contact_inbox.id
        )
      end

      it 'allows blocking of contact' do
        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              params: { blocked: true },
              headers: admin.create_new_auth_token,
              as: :json

        expect(response).to have_http_status(:success)
        expect(contact.reload.blocked).to be(true)
      end

      it 'allows unblocking of contact' do
        contact.update(blocked: true)
        patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
              params: { blocked: false },
              headers: admin.create_new_auth_token,
              as: :json

        expect(response).to have_http_status(:success)
        expect(contact.reload.blocked).to be(false)
      end
    end
  end

  describe 'DELETE /api/v1/accounts/{account.id}/contacts/:id', :contact_delete do
    let(:inbox) { create(:inbox, account: account) }
    let(:contact) { create(:contact, account: account) }
    let(:contact_inbox) { create(:contact_inbox, contact: contact, inbox: inbox) }
    let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox) }

    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        delete "/api/v1/accounts/#{account.id}/contacts/#{contact.id}"

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:admin) { create(:user, account: account, role: :administrator) }
      let(:agent) { create(:user, account: account, role: :agent) }

      it 'deletes the contact for administrator user' do
        allow(OnlineStatusTracker).to receive(:get_presence).and_return(false)
        delete "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
               headers: admin.create_new_auth_token

        expect(contact.conversations).to be_empty
        expect(contact.inboxes).to be_empty
        expect(contact.contact_inboxes).to be_empty
        expect(contact.csat_survey_responses).to be_empty
        expect { contact.reload }.to raise_error(ActiveRecord::RecordNotFound)
        expect(response).to have_http_status(:success)
      end

      it 'does not delete the contact if online' do
        allow(OnlineStatusTracker).to receive(:get_presence).and_return(true)

        delete "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
               headers: admin.create_new_auth_token

        expect(response).to have_http_status(:unprocessable_content)
      end

      it 'returns unauthorized for agent user' do
        delete "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
               headers: agent.create_new_auth_token

        expect(response).to have_http_status(:unauthorized)
      end
    end
  end

  describe 'POST /api/v1/accounts/{account.id}/contacts/:id/destroy_custom_attributes' do
    let(:custom_attributes) { { test: 'test', test1: 'test1' } }
    let!(:contact) { create(:contact, account: account, custom_attributes: custom_attributes) }
    let(:valid_params) { { custom_attributes: ['test'] } }

    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        post "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/destroy_custom_attributes",
             params: valid_params

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:admin) { create(:user, account: account, role: :administrator) }

      it 'delete the custom attribute' do
        post "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/destroy_custom_attributes",
             headers: admin.create_new_auth_token,
             params: valid_params,
             as: :json

        expect(response).to have_http_status(:success)
        expect(contact.reload.custom_attributes).to eq({ 'test1' => 'test1' })
        expect(EventDispatcherJob).to have_been_enqueued.with(
          'contact.updated',
          anything,
          hash_including(contact: contact, performed_by: admin)
        )
      end

      it 'deletes multiple custom attributes when requested' do
        post "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/destroy_custom_attributes",
             headers: admin.create_new_auth_token,
             params: { custom_attributes: %w[test test1] },
             as: :json

        expect(response).to have_http_status(:success)
        expect(contact.reload.custom_attributes).to eq({})
      end

      %w[medelement_patient_code address secondary_phones phone_conflict_comment].each do |managed_key|
        it "rejects deleting provider-managed #{managed_key}" do
          contact.update!(
            custom_attributes: {
              'medelement_patient_code' => 'patient-1',
              managed_key => 'provider value'
            }
          )

          post "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/destroy_custom_attributes",
               headers: admin.create_new_auth_token,
               params: { custom_attributes: [managed_key] },
               as: :json

          expect(response).to have_http_status(:unprocessable_content)
          expect(response.parsed_body['code']).to eq('VALIDATION_ERROR')
          expect(contact.reload.custom_attributes[managed_key]).to eq('provider value')
        end
      end
    end
  end

  describe 'server-owned client language attributes protection' do
    let(:agent) { create(:user, account: account, role: :agent) }

    it 'strips server-owned client_language keys on POST /contacts' do
      post "/api/v1/accounts/#{account.id}/contacts",
           headers: agent.create_new_auth_token,
           params: {
             name: 'Language Protected Contact',
             additional_attributes: { company_name: 'OneLink Clinic', client_language: 'en', client_language_source: 'manual' }
           },
           as: :json

      expect(response).to have_http_status(:success)
      created = account.contacts.find(response.parsed_body.dig('payload', 'contact', 'id'))
      expect(created.additional_attributes['company_name']).to eq('OneLink Clinic')
      expect(created.additional_attributes.keys & Contact::SERVER_OWNED_CLIENT_LANGUAGE_KEYS).to be_empty
    end

    it 'strips server-owned client_language keys on PATCH /contacts/:id' do
      existing = create(
        :contact,
        account: account,
        additional_attributes: {
          'client_language' => 'kk',
          'client_language_source' => 'ai',
          'client_language_breakdown' => [{ 'code' => 'kk', 'percentage' => 70 }, { 'code' => 'ru', 'percentage' => 30 }]
        }
      )

      patch "/api/v1/accounts/#{account.id}/contacts/#{existing.id}",
            headers: agent.create_new_auth_token,
            params: { additional_attributes: { description: 'VIP patient', client_language: 'en', client_language_breakdown: [] } },
            as: :json

      expect(response).to have_http_status(:success)
      expect(existing.reload.additional_attributes['description']).to eq('VIP patient')
      expect(existing.client_language).to eq('kk')
      expect(existing.client_language_breakdown).to eq([{ 'code' => 'kk', 'percentage' => 70 }, { 'code' => 'ru', 'percentage' => 30 }])
    end
  end

  describe 'dedicated captain_contact_memories isolation boundary' do
    let(:operator) { create(:user, account: account, role: :agent) }
    let(:channel_a_inbox) { create(:inbox, account: account, name: 'Channel A') }
    let(:channel_b_inbox) { create(:inbox, account: account, name: 'Channel B') }
    let(:contact) { create(:contact, account: account, name: 'Patient H1', additional_attributes: { 'city' => 'Almaty' }) }

    before do
      InboxMember.where(user: operator).delete_all
      create(:inbox_member, user: operator, inbox: channel_a_inbox)
      conv_b = create(:conversation, account: account, inbox: channel_b_inbox, contact: contact)
      msg_b = create(:message, account: account, inbox: channel_b_inbox, conversation: conv_b, message_type: :incoming,
                               content: 'У меня аллергия на секретный_латекс_B')
      Captain::Memory::CustomerProfileStore.sync_from_messages!(
        contact, messages: [msg_b], now: Time.current, account: account, conversation: conv_b
      )
    end

    it 'never leaks captain_contact_memories facts into GET /contacts/:id, push_event_data, webhook_data, or as_json' do
      get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}", headers: operator.create_new_auth_token, as: :json

      expect(response).to have_http_status(:success)
      additional = response.parsed_body.dig('payload', 'additional_attributes')
      expect(additional).to include('city' => 'Almaty')
      expect(response.body).not_to include('captain_memory', 'секретный_латекс_B', 'Секретный_латекс_B')
      contact.reload
      serialized_attrs = [
        contact.additional_attributes, contact.custom_attributes,
        contact.push_event_data[:additional_attributes], contact.webhook_data[:additional_attributes],
        contact.as_json['additional_attributes']
      ]
      expect(serialized_attrs).to all(satisfy { |attrs| !attrs.to_h.key?('captain_memory') })
    end

    it 'keeps captain_contact_memories intact when PATCH /contacts/:id updates additional_attributes or custom_attributes' do
      stored_before = contact.captain_contact_memory.reload.profile
      expect(stored_before['facts']).to have_key('allergies')

      patch "/api/v1/accounts/#{account.id}/contacts/#{contact.id}",
            headers: operator.create_new_auth_token,
            params: {
              additional_attributes: {
                description: 'Updated via API',
                captain_memory: { version: 99, facts: { injected: { value: 'hacked' } } }
              },
              custom_attributes: {
                captain_memory: { facts: { injected: { value: 'hacked' } } }
              }
            },
            as: :json

      expect(response).to have_http_status(:success)
      expect(contact.reload.additional_attributes['description']).to eq('Updated via API')
      expect(contact.captain_contact_memory.reload.profile).to eq(stored_before)
      expect(Captain::Memory::CustomerProfileStore.active_facts(contact)).not_to have_key('injected')
    end

    it 'never populates captain_contact_memories from client-supplied attributes on POST /contacts' do
      post "/api/v1/accounts/#{account.id}/contacts",
           headers: operator.create_new_auth_token,
           params: {
             name: 'Client Injected Memory',
             additional_attributes: { city: 'Astana', captain_memory: { facts: { allergies: { value: 'Fake' } } } }
           },
           as: :json

      expect(response).to have_http_status(:success)
      created = account.contacts.find(response.parsed_body.dig('payload', 'contact', 'id'))
      expect(created.captain_contact_memory).to be_nil
      expect(Captain::Memory::CustomerProfileStore.active_facts(created)).to eq({})
    end
  end

  describe 'DELETE /api/v1/accounts/{account.id}/contacts/:id/avatar' do
    let(:contact) { create(:contact, account: account) }
    let(:agent) { create(:user, account: account, role: :agent) }

    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        delete "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/avatar"

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      before do
        create(:contact, account: account)
        contact.avatar.attach(io: Rails.root.join('spec/assets/avatar.png').open, filename: 'avatar.png', content_type: 'image/png')
      end

      it 'delete contact avatar' do
        delete "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/avatar",
               headers: agent.create_new_auth_token,
               as: :json

        expect { contact.avatar.attachment.reload }.to raise_error(ActiveRecord::RecordNotFound)
        expect(response).to have_http_status(:success)
      end
    end
  end
end
