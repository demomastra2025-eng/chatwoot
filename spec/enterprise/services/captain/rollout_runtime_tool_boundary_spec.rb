require 'rails_helper'
require 'timeout'

RSpec.describe Captain::RolloutRuntime, type: :service do
  self.use_transactional_tests = false

  let(:account) { create(:account) }
  let(:assistant) { create(:captain_assistant, :legacy, account: account) }
  let(:conversation) { create(:conversation, account: account, status: :pending) }
  let(:context) do
    { state: { account_id: account.id, assistant_id: assistant.id, conversation: { id: conversation.id },
               captain_response_fence: { control_generation: conversation.current_captain_control_generation } } }
  end

  before do
    account.enable_features!('captain_integration')
    create(:captain_inbox, inbox: conversation.inbox)
    rollout = Captain::Rollout.for(assistant)
    rollout.update!(percentage: 100)
    Captain::RolloutEnrollment.create!(account_id: account.id, conversation_id: conversation.id,
                                       cohort: { assistant.id.to_s => { selected: true, generation: rollout.generation, percentage: 100 } })
  end

  it 'rechecks a completed concurrent pause inside ToolWrapper immediately before mutation' do
    tool = instance_double(Captain::Runtime::Tool)
    wrapper = Captain::Runtime::ToolWrapper.allocate
    wrapper.instance_variable_set(:@tool, tool)
    allow(wrapper).to receive_messages(mutating_tool?: true, context_wrapper_context: context)
    tool_context = Captain::Runtime::ToolContext.new(run_context: Captain::Runtime::RunContext.new(context))
    Captain::Conversation::RunFenceService.new(assistant: assistant, state: context[:state]).ensure_current!
    allow(Captain::Playground::ExecutionBoundary).to receive(:execute) do |*_args, &block|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Captain::RolloutService.new(assistant).pause!(reason: 'manager_pause')
        end
      end.value
      block.call
    end
    expect(tool).not_to receive(:execute)
    expect { wrapper.send(:execute_tool, tool_context, {}) }
      .to raise_error(Captain::Conversation::ControlGenerationStaleError, 'rollout_not_live')
  end

  it 'releases DB locks and closes transactions before executing external mutating tool I/O' do
    tx_during_io = nil
    concurrent_result = nil
    described_class.with_tool_boundary(context) do
      tx_during_io = ActiveRecord::Base.connection.open_transactions
      concurrent_result = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          connection.execute("SET lock_timeout = '500ms'")
          begin
            account.with_lock { :account_lock_acquired }
            Captain::RolloutService.new(assistant).pause!(reason: 'manager_pause')
            :ok
          ensure
            connection.execute("SET lock_timeout = '0'")
          end
        end
      end.value
    end
    expect(tx_during_io).to eq(0)
    expect(concurrent_result).to eq(:ok)
    expect(Captain::Rollout.for(assistant).percentage).to eq(0)
  end

  it 'releases DB locks and closes transactions before executing external provider dispatch I/O' do
    message = create(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                               sender: assistant, private: false, message_type: :outgoing)
    tx_during_io = nil
    concurrent_result = nil
    described_class.with_message_boundary(message) do
      tx_during_io = ActiveRecord::Base.connection.open_transactions
      concurrent_result = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          connection.execute("SET lock_timeout = '500ms'")
          begin
            account.with_lock { :account_lock_acquired }
            Captain::RolloutService.new(assistant).pause!(reason: 'manager_pause')
            :ok
          ensure
            connection.execute("SET lock_timeout = '0'")
          end
        end
      end.value
    end
    expect(tx_during_io).to eq(0)
    expect(concurrent_result).to eq(:ok)
    expect(Captain::Rollout.for(assistant).percentage).to eq(0)
  end
end
