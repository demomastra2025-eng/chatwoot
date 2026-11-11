require 'rails_helper'

RSpec.describe Captain::ShadowTraining::SupportWebhookJob do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 100 }) }
  let(:user) { create(:user, account: account) }
  let(:conversation) { create(:conversation, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:incoming) { create(:message, conversation: conversation, sender: conversation.contact, content: 'Цена услуги?') }
  let(:human) { create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Цена 15000') }
  let(:run) do
    Captain::ShadowTraining::CaptureService.call(human).tap do |row|
      row.update!(status: 'completed', comparison: { verdict: 'discrepancy', category: 'price' })
    end
  end

  before do
    assistant
    incoming
  end

  around do |example|
    with_modified_env(CAPTAIN_SHADOW_SUPPORT_WEBHOOK_URL: 'https://support.example.test/learning',
                      CAPTAIN_SHADOW_SUPPORT_WEBHOOK_SECRET: 'synthetic-secret') { example.run }
  end

  it 'sends signed metadata only and deduplicates a repeated delivery' do
    row = run
    expect(SafeFetch).to receive(:fetch).once do |_url, **options|
      payload = JSON.parse(options[:body])
      expect(payload).to include('account_id' => account.id, 'category' => 'price', 'review_required' => true)
      expect(payload.keys).not_to include('human_reply', 'shadow_reply', 'snapshot', 'contact')
      stamp = options[:headers]['X-OneLink-Timestamp']
      signature = OpenSSL::HMAC.hexdigest('SHA256', 'synthetic-secret', "#{stamp}.#{options[:body]}")
      expect(options[:headers]['X-OneLink-Signature']).to eq("sha256=#{signature}")
    end
    2.times { described_class.perform_now(row.id) }
    expect(row.reload.comparison['support_webhook_delivered_at']).to be_present
  end

  it 'compares the actual cached draft without generating an offline replacement' do
    row = run
    row.update!(status: 'queued', shadow_reply: 'Цена 15000', comparison: { source: 'background_draft' })
    expect(Llm::Runtime).not_to receive(:chat)
    allow(Captain::ShadowTraining::Decider).to receive(:decide).and_return('equivalent')
    Captain::ShadowTraining::RunJob.perform_now(row.id)
    expect(row.reload.comparison).to include('verdict' => 'equivalent')
    expect(row.candidates).to be_empty
  end

  it 'does not send equivalent replies' do
    run.update!(comparison: { verdict: 'equivalent' })
    expect(SafeFetch).not_to receive(:fetch)
    described_class.perform_now(run.id)
  end
end
