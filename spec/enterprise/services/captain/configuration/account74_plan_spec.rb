require 'rails_helper'

RSpec.describe Captain::Configuration::Account74Plan do
  let(:account) { create(:account, id: 74) }
  let(:manifest) { JSON.parse(Rails.root.join(described_class::MANIFEST_PATH).read) }
  let(:builder) { described_class.new(account: account, approve_label: true, approve_new_faq: true) }

  before do
    [307, 308].each do |id|
      create(:scheduling_resource, account: account, id: id, specialty: nil,
                                   custom_attributes: { 'medelement_schedule_published' => 1 })
    end
    [640, 447, 487].each { |id| create(:scheduling_service, account: account, id: id) }
    seed_text_baselines
    builder.instance_variable_set(:@manifest, manifest)
  end

  def seed_text_baselines
    manifest.fetch('replacements').each do |kind, records|
      records.each do |id, pairs|
        text = baseline_text(kind, id, pairs)
        if kind == 'assistant'
          create(:captain_assistant, account: account, id: id, description: text)
        else
          Captain::AssistantResponse.create!(account: account, id: id, question: "Catalog #{id}", answer: text)
        end
        manifest['fingerprints'][kind][id] = Digest::MD5.hexdigest(text)
      end
    end
  end

  def baseline_text(kind, id, pairs)
    text = pairs.map(&:first).join("\n")
    anchors = described_class::DERMATOLOGY_ANCHORS
    text += "\n#{anchors.fetch('85')}" if kind == 'assistant' && id == '85'
    text += "\n#{anchors.fetch('701')}" if kind == 'faq' && id == '701'
    text += "\n#{anchors.fetch('686_ru')}\n#{anchors.fetch('686_kk')}" if id == '686'
    text
  end

  it 'builds the entire batch while preserving 146 and adding both languages, prices and default compensation' do
    plan = builder.build
    description = plan.find { |entry| entry['kind'] == 'assistant' && entry['selector']['id'] == 85 }.dig('after', 'description')
    expect(description).to include(described_class::DERMATOLOGY_ANCHORS.fetch('85'), manifest.fetch('dermatology_ru'))
    answer = plan.find { |entry| entry['kind'] == 'faq' && entry['selector']['id'] == 686 }.dig('after', 'answer')
    expect(answer).to include(manifest.fetch('dermatology_ru'), manifest.fetch('dermatology_kk'), '307')
    prices = plan.select { |entry| entry['kind'] == 'price' }
    expect(prices.map { |entry| entry['after']['price'] }).to eq([4500, 12_000, 10_000])
    expect(prices.map { |entry| entry['after'].keys }).to all(eq(%w[price active]))
  end

  it 'requires separate label creation approval' do
    builder.instance_variable_set(:@approve_label, false)
    expect { builder.build }.to raise_error(Captain::Configuration::StagedRunner::Mismatch, 'Separate label approval required')
  end

  it 'aborts changed knowledge without writing any configuration' do
    Captain::Assistant.find(85).update!(description: 'Changed concurrently')
    expect { builder.build }.to raise_error(Captain::Configuration::StagedRunner::Mismatch)
    expect(Scheduling::ServicePrice.where(account_id: account.id)).to be_empty
  end
end
