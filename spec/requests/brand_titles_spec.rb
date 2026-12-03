require 'rails_helper'

RSpec.describe 'Installation page titles' do
  before do
    allow(ViteRuby.instance.manifest).to receive(:resolve_entries).and_return(scripts: [], imports: [], stylesheets: [])
    allow(GlobalConfig).to receive(:get).and_wrap_original do |original, *keys|
      original.call(*keys).merge('INSTALLATION_NAME' => 'Example Service')
    end
  end

  it 'uses the configured brand in legal page titles' do
    get '/legal/en/privacy'
    expect(response).to have_http_status(:ok)
    expect(Nokogiri::HTML(response.body).at('title').text).to include('Example Service')
  end

  it 'uses the configured brand in widget titles' do
    widget = create(:channel_widget)
    get widget_url(website_token: widget.website_token)
    expect(response).to have_http_status(:ok)
    expect(Nokogiri::HTML(response.body).at('title').text).to eq('Example Service')
  end

  it 'uses the configured brand in superadmin titles' do
    sign_in(create(:super_admin), scope: :super_admin)
    get '/super_admin/accounts'
    expect(response).to have_http_status(:ok)
    expect(Nokogiri::HTML(response.body).at('title').text).to include('Example Service Admin')
  end

  it 'uses the configured brand in dashboard titles' do
    get '/'
    expect(response).to have_http_status(:ok)
    expect(Nokogiri::HTML(response.body).at('title').text).to eq('Example Service')
  end
end
