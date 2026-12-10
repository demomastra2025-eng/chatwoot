# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'SuperAdmin MFA enforcement gate', type: :request do
  let(:super_admin) { create(:super_admin, password: 'Password123!') }

  it 'allows sign-in without MFA when ENFORCE_SUPER_ADMIN_MFA is not enabled' do
    ClimateControl.modify(ENFORCE_SUPER_ADMIN_MFA: 'false') do
      post '/super_admin/sign_in', params: { super_admin: { email: super_admin.email, password: 'Password123!' } }
      expect(response).to redirect_to(super_admin_root_path)
    end
  end

  it 'blocks sign-in without MFA when ENFORCE_SUPER_ADMIN_MFA is true' do
    ClimateControl.modify(ENFORCE_SUPER_ADMIN_MFA: 'true') do
      post '/super_admin/sign_in', params: { super_admin: { email: super_admin.email, password: 'Password123!' } }
      expect(response).to redirect_to(super_admin_session_path)
      expect(flash[:error]).to be_present
    end
  end

  it 'signs out an already-authenticated SuperAdmin without MFA once ENFORCE_SUPER_ADMIN_MFA is turned on' do
    sign_in(super_admin, scope: :super_admin)

    ClimateControl.modify(ENFORCE_SUPER_ADMIN_MFA: 'true') do
      get '/super_admin'
      expect(response).to redirect_to(super_admin_session_path)
    end
  end
end
