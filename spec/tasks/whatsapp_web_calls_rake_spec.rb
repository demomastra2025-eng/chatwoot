require 'rails_helper'
require 'rake'

RSpec.describe 'whatsapp_web:cleanup_stuck_calls rake task' do # rubocop:disable RSpec/DescribeClass
  around do |example|
    with_modified_env(
      'EVOLUTION_API_URL' => 'https://evolution.example.com',
      'EVOLUTION_API_KEY' => 'test-api-key',
      'FRONTEND_URL' => 'https://app.example.com'
    ) do
      example.run
    end
  end

  let(:task) { Rake::Task['whatsapp_web:cleanup_stuck_calls'] }
  let(:channel) { create(:channel_whatsapp_web) }

  before do
    Rails.application.load_tasks unless Rake::Task.tasks.any? { |candidate| candidate.name == 'whatsapp_web:cleanup_stuck_calls' }
    task.reenable
  end

  def create_stuck_ringing_call
    started = 95.minutes.ago
    conv = create(
      :conversation,
      account: channel.account, inbox: channel.inbox,
      additional_attributes: {
        'call_provider' => 'whatsapp_web', 'call_status' => 'ringing',
        'call_source_id' => 'rake-call-1', 'meta' => { 'initiated_at' => started.to_i }
      }
    )
    create(
      :message,
      account: channel.account, inbox: channel.inbox, conversation: conv,
      message_type: :incoming, content: 'WhatsApp Call', content_type: :voice_call,
      source_id: 'rake-call-1', created_at: started,
      content_attributes: { data: { 'call_sid' => 'rake-call-1', 'status' => 'ringing',
                                    'provider' => 'whatsapp_web', 'meta' => { 'ringing_at' => started.to_i } } }
    )
    conv
  end

  it 'runs in dry_run mode by default and does not mutate stuck calls' do
    conversation = create_stuck_ringing_call

    output = nil
    with_modified_env('APPLY' => nil, 'DRY_RUN' => nil) do
      output = capture_stdout { task.invoke }
    end

    parsed = JSON.parse(output)
    expect(parsed).to include('mode' => 'dry_run', 'conversations_transitioned' => 1, 'messages_transitioned' => 1)
    expect(conversation.reload.additional_attributes['call_status']).to eq('ringing')
  end

  it 'applies cleanup only when APPLY=1 and DRY_RUN is not forced' do
    conversation = create_stuck_ringing_call

    output = nil
    with_modified_env('APPLY' => '1', 'DRY_RUN' => nil) do
      output = capture_stdout { task.invoke }
    end

    parsed = JSON.parse(output)
    expect(parsed).to include('mode' => 'apply', 'conversations_transitioned' => 1)
    expect(conversation.reload.additional_attributes['call_status']).to eq('no-answer')
  end

  def capture_stdout
    buffer = StringIO.new
    original = $stdout
    $stdout = buffer
    yield
    buffer.string
  ensure
    $stdout = original
  end
end
