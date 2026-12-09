# frozen_string_literal: true

require 'rails_helper'
require 'rake'
require 'tempfile'

RSpec.describe 'captain:shadow_training candidate tasks' do # rubocop:disable RSpec/DescribeClass
  let(:account) { create(:account) }
  let(:conversation) { create(:conversation, account: account) }
  let(:user) { create(:user, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:run) do
    inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Private synthetic question')
    human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Private synthetic reply')
    Captain::ShadowTraining::Run.create!(
      account: account, assistant: assistant, conversation: conversation, user: user, inbound_message: inbound,
      human_message: human, human_reply: human.content, snapshot: { 'history' => [{ 'content' => inbound.content }] }
    )
  end
  let(:candidate) do
    run.candidates.create!(account: account, kind: 'regression', proposal: { 'private' => 'Private synthetic judgment' })
  end
  let(:regression) do
    {
      'id' => 'unpriced-service', 'severity' => 'P1', 'locale' => 'ru', 'process_version' => 'v1',
      'depends_on' => ['catalog'], 'scenario' => 'price',
      'provenance' => { 'kind' => 'prod_incident', 'refs' => ['a' * 64] },
      'turns' => [{ 'user' => 'Сколько стоит анализ?', 'tools' => [], 'rubric' => [],
                    'assertions' => [{ 'path' => '/response', 'op' => 'excludes', 'value' => 'бесплатно' }] }]
    }
  end
  let(:reviewed_bank) do
    {
      'schema_version' => 1, 'account_id' => account.id, 'assistant_id' => assistant.id, 'slug' => 'shadow',
      'version' => 1, 'process_version' => 'v1', 'cases' => [regression, regression.merge('id' => 'unmapped-case')]
    }
  end

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?('captain:shadow_training:close_candidate')
  end

  def invoke(name, env)
    task = Rake::Task["captain:shadow_training:#{name}"]
    task.reenable
    with_modified_env(env) { task.invoke }
  end

  def export(bank: reviewed_bank, format: 'json', include_pending: nil)
    Tempfile.create('reviewed-shadow-bank', Rails.root.join('tmp')) do |file|
      file.write(JSON.generate(bank))
      file.flush
      invoke('export_regressions', 'REVIEWED_BANK' => file.path, 'CASE_MAP' => JSON.generate(candidate.id.to_s => regression['id']),
                                   'FORMAT' => format, 'INCLUDE_PENDING' => include_pending)
    end
  end

  it 'closes within the selected account and keeps the reason, optional note and existing proposal on retries' do
    env = { 'ACCOUNT_ID' => account.id.to_s, 'CANDIDATE_ID' => candidate.id.to_s, 'STATUS' => 'resolved',
            'REASON' => 'Price guard verified', 'NOTE' => 'Reviewed' }
    expect { invoke('close_candidate', env.merge('ACCOUNT_ID' => (account.id + 1).to_s)) }.to raise_error(ActiveRecord::RecordNotFound)
    expect { invoke('close_candidate', env) }.to output(/resolved/).to_stdout
    expect { invoke('close_candidate', env) }.to output(/resolved/).to_stdout
    expect(candidate.reload.proposal).to include(
      'private' => 'Private synthetic judgment',
      'closure' => hash_including('reason' => 'Price guard verified', 'note' => 'Reviewed', 'closed_at' => be_present)
    )
    expect { invoke('close_candidate', env.merge('STATUS' => 'dismissed')) }.to raise_error(ArgumentError, /Only pending/)
  end

  it 'requires a reason and supports dismissing a pending candidate' do
    expect { candidate.close!(status: 'dismissed', reason: ' ') }.to raise_error(ArgumentError, /reason/)
    expect(candidate.close!(status: 'dismissed', reason: 'Duplicate finding')).to have_attributes(status: 'dismissed')
  end

  it 'selects reviewed cases for closed regressions and serializes the same case bank as JSON and YAML' do
    candidate.close!(status: 'resolved', reason: 'Private synthetic reason')
    expected = reviewed_bank.merge('cases' => [regression])

    expect { export }.to output("#{JSON.pretty_generate(expected)}\n").to_stdout
    expect { export(format: 'yaml') }.to output(YAML.dump(expected)).to_stdout
  end

  it 'exports selected pending cases only on request and rejects an assistant mismatch' do
    expect { export }.to raise_error(ActiveRecord::RecordNotFound)
    expect { export(include_pending: '1') }.to output(/unpriced-service/).to_stdout
    foreign_bank = reviewed_bank.merge('assistant_id' => assistant.id + 1)
    expect { export(bank: foreign_bank, include_pending: '1') }.to raise_error(ActiveRecord::RecordNotFound)
  end
end
