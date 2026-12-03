require 'rails_helper'

RSpec.describe GlobalConfig do
  describe '.mailer_sender' do
    it 'uses the configured brand and verified sender address' do
      allow(described_class).to receive(:get).with('BRAND_NAME', 'MAILER_SENDER_ADDRESS')
                                             .and_return('BRAND_NAME' => 'Example Service', 'MAILER_SENDER_ADDRESS' => 'accounts@example.test')
      with_modified_env MAILER_SENDER_EMAIL: nil do
        expect(described_class.mailer_sender).to eq('Example Service <accounts@example.test>')
      end
    end

    it 'retains the deployment sender domain when the database has no address config' do
      allow(described_class).to receive(:get).with('BRAND_NAME', 'MAILER_SENDER_ADDRESS')
                                             .and_return('BRAND_NAME' => 'Example Service')
      with_modified_env MAILER_SENDER_EMAIL: nil do
        sender = Mail::Address.new(described_class.mailer_sender)
        expect(sender.display_name).to eq('Example Service')
        defaults = YAML.safe_load(Rails.root.join('config/installation_config.yml').read)
        expect(sender.address).to eq(defaults.find { |entry| entry['name'] == 'MAILER_SENDER_ADDRESS' }.fetch('value'))
      end
    end

    it 'preserves the explicit sender override' do
      with_modified_env MAILER_SENDER_EMAIL: 'Verified <sender@example.test>' do
        expect(described_class.mailer_sender).to eq('Verified <sender@example.test>')
      end
    end
  end
end
