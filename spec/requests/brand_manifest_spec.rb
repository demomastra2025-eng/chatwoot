require 'rails_helper'

RSpec.describe 'Installation manifest' do
  it 'serves the configured installation name without changing PWA assets' do
    allow(GlobalConfig).to receive(:get).with('INSTALLATION_NAME').and_return('INSTALLATION_NAME' => 'Example Service')
    get '/manifest.json'
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('application/json')
    expect(response.parsed_body).to include('name' => 'Example Service', 'short_name' => 'Example Service', 'start_url' => '/')
    expect(response.parsed_body['icons'].size).to eq(6)
  end
end
