require 'rails_helper'
require 'timeout'

RSpec.describe Captain::RolloutRuntime, type: :service do
  self.use_transactional_tests = false

  let(:account) { create(:account) }
  let(:assistant) { create(:captain_assistant, :legacy, account: account) }
  let(:first) { create(:conversation, account: account) }
  let!(:second) { create(:conversation, account: account) }
  let(:job) do
    Captain::Conversation::ResponseBuilderJob.new.tap do |instance|
      instance.instance_variable_set(:@conversation, first.reload)
      instance.instance_variable_set(:@response, {})
      allow(instance).to receive_messages(response_assistant: assistant, channel_graph: instance_double(Captain::AgentGraph, find: assistant))
      allow(instance).to receive(:ensure_response_fence_current!)
    end
  end

  before do
    rollout = Captain::Rollout.for(assistant)
    rollout.update!(percentage: 100)
    Captain::RolloutEnrollment.create!(account_id: account.id, conversation_id: first.id,
                                       cohort: { assistant.id.to_s => { selected: true, generation: rollout.generation, percentage: 100 } })
    job
  end

  it 'serializes response accounting and a provider boundary for different conversations without deadlocking' do
    writer_locked = Queue.new
    sender_started = Queue.new
    release_writer = Queue.new
    errors = Queue.new
    completed = Queue.new

    writer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        job.send(:with_response_persistence_lock, stage: 'response_persistence') do
          writer_locked << connection.select_value('SELECT pg_backend_pid()')
          Timeout.timeout(10) { release_writer.pop }
          account.increment_response_usage
          completed << :writer
        end
      end
    rescue StandardError => e
      errors << e
    end
    writer_pid = Timeout.timeout(10) { writer_locked.pop }
    sender = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        sender_started << connection.select_value('SELECT pg_backend_pid()')
        described_class.with_execution_boundary(second.reload, [assistant]) { completed << :sender }
      end
    rescue StandardError => e
      errors << e
    end
    sender_pid = Timeout.timeout(10) { sender_started.pop }
    # Wait for a real row-lock conflict, not a scheduling delay or a stubbed lock.
    Timeout.timeout(10) do
      loop do
        break if ActiveRecord::Base.connection.select_value("SELECT #{writer_pid} = ANY(pg_blocking_pids(#{sender_pid}))")

        sleep 0.01
      end
    end
    release_writer << true
    Timeout.timeout(15) { [writer, sender].each(&:join) }
    found = []
    found << errors.pop until errors.empty?
    expect(found.map { |error| [error.class.name, error.message] }).to eq([])
    expect(Array.new(2) { completed.pop }).to contain_exactly(:writer, :sender)
    expect(account.reload.custom_attributes['captain_responses_usage']).to eq(1)
  ensure
    release_writer << true if release_writer
    [writer, sender].compact.each do |thread|
      thread.kill if thread.alive?
      thread.join
    end
  end
end
