require 'rails_helper'

RSpec.describe Captain::Tools::Account::GetTaskService do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:service) { described_class.new(assistant, user: user) }

  before do
    account.enable_features!('crm_tasks')
  end

  it 'returns a normalized task payload' do
    status = create(:crm_task_status, account: account, name: 'Todo')
    task = create(:crm_task, account: account, title: 'Call client', description: 'Follow up', status: status)

    payload = JSON.parse(service.execute(task_id: task.id))

    expect(payload['task']).to include(
      'id' => task.id,
      'title' => 'Call client',
      'description' => 'Follow up',
      'status_id' => status.id
    )
  end

  %w[completed cancelled].each do |lifecycle|
    it "returns the #{lifecycle} actor" do
      actor = create(:user, account: account)
      task = create(:crm_task, :account => account, **{ "#{lifecycle}_by" => actor })

      payload = JSON.parse(service.execute(task_id: task.id))

      expect(payload['task']["#{lifecycle}_by"]).to eq('id' => actor.id, 'name' => actor.name, 'email' => actor.email)
      expect(payload['task'][lifecycle == 'completed' ? 'cancelled_by' : 'completed_by']).to be_nil
    end
  end

  it 'returns a structured failure when the task is missing' do
    expect(service.execute(task_id: 999)).to eq('ERROR: Task not found')
  end
end
