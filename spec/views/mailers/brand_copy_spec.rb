require 'rails_helper'

RSpec.describe 'Branded mail copy' do
  let(:brand_config) { { 'BRAND_NAME' => 'Example Service' } }

  paths = Dir[Rails.root.join('app/views/mailers/**/*.liquid')].select do |path|
    File.read(path).include?("global_config.BRAND_NAME | default: 'Customer Support'")
  end

  it 'audits all seven liquid templates' do
    expect(paths.size).to eq(7)
  end

  [{ 'MAILER_SUPPORT_EMAIL' => 'help&care@example.test' }, { 'MAILER_SUPPORT_EMAIL' => '' }, {}].each do |support_config|
    it "renders confirmation copy without legacy brands with #{support_config.inspect}" do
      assign(:resource, build_stubbed(:user, name: 'Example User', confirmed_at: nil))
      view.extend(ApplicationMailer._helpers)
      allow(view).to receive(:global_config).and_return(brand_config.merge(support_config))
      render template: 'devise/mailer/confirmation_instructions'
      expect(rendered).to include('Example Service')
      expect(rendered).not_to match(/one-?link|chatwoot/i)
    end

    paths.each do |path|
      it "interpolates the alternate brand in #{File.basename(path)}" do
        rendered = Liquid::Template.parse(File.read(path)).render(
          'global_config' => brand_config.merge(support_config), 'meta' => {}
        )
        expect(rendered).to include('Example Service')
        expect(rendered).not_to match(/one-?link|chatwoot/i)
        next unless File.basename(path) == 'account_deletion_for_inactivity.liquid'

        if support_config['MAILER_SUPPORT_EMAIL'].present?
          expect(rendered).to include('mailto:help&amp;care@example.test', '>help&amp;care@example.test</a>.')
        else
          expect(rendered).not_to include('If you have any questions', 'reach us at', 'mailto:', '<p>.</p>')
        end
      end
    end
  end
end
