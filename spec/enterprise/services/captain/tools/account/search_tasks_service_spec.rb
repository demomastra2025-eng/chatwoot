require 'rails_helper'

RSpec.describe Captain::Tools::Account::SearchTasksService do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:service) { described_class.new(assistant, user: user) }
  let(:assignee) { create(:user, account: account) }
  let(:status) { create(:crm_task_status, account: account, name: 'In Progress') }
  let!(:task1) { create(:crm_task, account: account, title: 'Call the clinic', assignee: assignee, status: status, priority: 'high') }
  let!(:task2) do
    create(:crm_task, account: account, title: 'Prepare quote', description: 'Synthetic dev QA fixture', priority: 'low')
  end

  before do
    account.enable_features!('crm_tasks')
  end

  describe '#execute' do
    it 'returns normalized tasks with filters and total_count' do
      payload = JSON.parse(service.execute(query: 'clinic', assignee_id: assignee.id, limit: 1))

      expect(payload['filters']).to include('query' => 'clinic', 'assignee_id' => assignee.id)
      expect(payload['total_count']).to eq(1)
      expect(payload['tasks'].length).to eq(1)
      expect(payload['tasks'].first).to include(
        'id' => task1.id,
        'title' => 'Call the clinic',
        'priority' => 'high',
        'assignee_id' => assignee.id
      )
    end

    %w[completed cancelled].each do |lifecycle|
      it "serializes distinct #{lifecycle} actors without growing user queries" do
        actor_field = "#{lifecycle}_by"
        closed_status = create(:crm_task_status, account: account, category: lifecycle == 'completed' ? 'done' : 'cancelled')
        tasks = Array.new(5) do
          actor = create(:user, account: account)
          create(:crm_task, :account => account, :title => 'Actor regression', :status => closed_status,
                            **{ actor_field => actor })
        end
        service.execute(query: 'Actor regression', limit: 1)
        counts = (1..5).step(4).map do |limit|
          queries = []
          subscriber = lambda do |_name, _start, _finish, _id, event|
            queries << event[:sql] if event[:sql].match?(/SELECT.*FROM "users"/i)
          end
          payload = nil
          ActiveRecord::Base.uncached do
            ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') do
              payload = JSON.parse(service.execute(query: 'Actor regression', limit: limit))
            end
          end
          expect(payload.fetch('tasks').size).to eq(limit)
          payload.fetch('tasks').each do |record|
            actor = tasks.find { |task| task.id == record['id'] }.public_send(actor_field)
            expect(record[actor_field]).to eq('id' => actor.id, 'name' => actor.name, 'email' => actor.email)
            expect(record[lifecycle == 'completed' ? 'cancelled_by' : 'completed_by']).to be_nil
          end
          queries.size
        end
        expect(counts.last).to eq(counts.first)
        expect(counts.last).to be <= 2
      end
    end

    it 'ignores zero ID filter placeholders instead of filtering everything out' do
      payload = JSON.parse(service.execute(assignee_id: 0, deal_id: '0'))

      expect(payload['filters']).not_to include('assignee_id', 'deal_id')
      expect(payload['tasks'].map { |task| task['id'] }).to include(task1.id, task2.id)
    end

    it 'finds a task by description' do
      payload = JSON.parse(service.execute(query: 'Synthetic dev QA fixture'))

      expect(payload['total_count']).to eq(1)
      expect(payload['tasks'].first).to include('id' => task2.id, 'title' => 'Prepare quote')
    end

    it 'rejects unknown assignee and deal ids instead of returning a false empty success' do
      expect(service.execute(assignee_id: 2_147_483_647)).to include('Unknown assignee_id 2147483647 for this account')
      expect(service.execute(deal_id: 2_147_483_647)).to include('Unknown deal_id 2147483647 for this account')
    end
  end
end
