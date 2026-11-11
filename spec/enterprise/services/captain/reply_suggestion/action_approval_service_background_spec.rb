require 'rails_helper'

RSpec.describe Captain::ReplySuggestion::ActionApprovalService do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 100 }) }
  let(:user) { create(:user, account: account) }
  let(:conversation) { create(:conversation, account: account) }
  let(:actions) { described_class }
  let(:store) { Captain::ReplySuggestion::RequestStore }
  let(:request) do
    store.create!('account_id' => account.id, 'user_id' => user.id, 'conversation_id' => conversation.id,
                  'conversation_display_id' => conversation.display_id, 'background' => true)
  end

  def card(**attributes)
    { 'action_id' => SecureRandom.uuid, 'account_id' => account.id, 'conversation_id' => conversation.id,
      'status' => 'pending', 'tool_name' => 'create_appointment', 'booking_key' => 'same-booking',
      'suggestion_request_id' => request['id'] }.merge(attributes.stringify_keys)
  end

  def finish(outcome)
    job = Captain::ReplySuggestion::GenerateJob.new
    job.instance_variable_set(:@state, request)
    job.instance_variable_set(:@request_id, request['id'])
    job.instance_variable_set(:@event_published, true)
    job.send(:finish_run, outcome)
  end

  it 'keeps hidden replacements private until StartService delivers the checked draft' do
    old = card(kept_at: Time.current.iso8601, suggestion_request_id: 'previous')
    actions.store_record!(old)
    # Exercise the same card construction and proposal path as tool interception.
    allow(actions).to receive(:build_presentation).and_return({})
    control = Captain::ReplySuggestion::RunControl
    hidden = nil
    control.with(request_id: request['id'], deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30) do
      hidden = actions.send(:build_or_reuse_proposal, context: {}, state: {}, assistant: nil, account: account,
                                                      conversation: conversation, tool_id: 'create_appointment', arguments: { starts_at: 'new-time' },
                                                      booking_key: 'same-booking')
      actions.send(:proposal_result, hidden, {}, [])
    end
    expect(actions.fetch_record(old['action_id'])['status']).to eq('pending')
    expect(actions.pending_for(account_id: account.id, conversation_id: conversation.id).pluck('action_id')).to eq([old['action_id']])
    expect(actions.pending_for(account_id: account.id, conversation_id: conversation.id, request_id: request['id'])
      .pluck('action_id')).to include(hidden['action_id'])

    cached = request.merge('status' => 'draft', 'result' => { 'message' => 'New booking', 'pending_actions' => [hidden] })
    allow(Captain::ReplySuggestion::BackgroundDraft).to receive(:fresh).and_return(cached)
    task_service = instance_double(Captain::ReplySuggestionService, start_error_code: nil)
    allow(Captain::ReplySuggestionService).to receive(:new).and_return(task_service)
    result = Captain::ReplySuggestion::StartService.new(account: account, user: user, conversation: conversation,
                                                        conversation_display_id: conversation.display_id).perform
    expect(result.body[:cached]).to be(true)
    expect(result.body.dig(:result, 'suggestion_meta', 'superseded_action_ids')).to include(old['action_id'])
    expect(actions.fetch_record(old['action_id'])['status']).to eq('rejected')
    expect(actions.pending_for(account_id: account.id, conversation_id: conversation.id).pluck('action_id')).to eq([hidden['action_id']])
  end

  [Captain::ReplySuggestion::Outcome.failed('timeout'), Captain::ReplySuggestion::Outcome.cancelled,
   Captain::ReplySuggestion::Outcome.no_reply(reason: 'done', engine: 'agent')].each do |outcome|
    it "cleans hidden cards after #{outcome[:outcome]} even without the original run control" do
      hidden = card(background: true)
      actions.store_record!(hidden)
      finish(outcome)
      expect(actions.fetch_record(hidden['action_id'])['status']).to eq('rejected')
      expect(actions.pending_for(account_id: account.id, conversation_id: conversation.id)).to be_empty
      expect(Captain::Runtime::AgreedVisit.send(:pending_card?, account.id, conversation.id)).to be(false)
    end
  end

  it 'cleans cards when saving the background draft fails' do
    hidden = card(background: true)
    actions.store_record!(hidden)
    allow(Captain::ReplySuggestion::BackgroundDraft).to receive(:store).and_raise(Redis::BaseError)
    expect { finish(Captain::ReplySuggestion::Outcome.draft(message: 'Draft', engine: 'agent')) }.to raise_error(Redis::BaseError)
    expect(actions.fetch_record(hidden['action_id'])['status']).to eq('rejected')
  end

  it 'discards unused hidden cards when a text-only draft is saved' do
    hidden = card(background: true)
    actions.store_record!(hidden)
    finish(Captain::ReplySuggestion::Outcome.draft(message: 'Text without a booking', engine: 'agent'))
    expect(actions.fetch_record(hidden['action_id'])['status']).to eq('rejected')
  end

  it 'discards hidden cards when saving returns no cache entry' do
    hidden = card(background: true)
    actions.store_record!(hidden)
    allow(Captain::ReplySuggestion::BackgroundDraft).to receive(:store).and_return(nil)
    finish(Captain::ReplySuggestion::Outcome.draft(message: 'Draft', engine: 'agent'))
    expect(actions.fetch_record(hidden['action_id'])['status']).to eq('rejected')
  end

  describe '.activate_for_request! interleaving' do
    let(:account) { create(:account) }
    let(:user) { create(:user, account: account) }
    let(:conversation) { create(:conversation, account: account) }
    let(:request_id) { SecureRandom.uuid }
    let(:action_id) { SecureRandom.uuid }
    let(:actions) { described_class }

    def activate
      actions.activate_for_request!(account_id: account.id, conversation_id: conversation.id, request_id: request_id)
    end

    before do
      actions.store_record!({ 'action_id' => action_id, 'account_id' => account.id, 'conversation_id' => conversation.id,
                              'suggestion_request_id' => request_id, 'background' => true, 'status' => 'pending', 'tool_name' => 'create_task' })
    end

    %w[rejected approved executing].each do |status|
      it "preserves #{status} after another delivery and a manager decision overtake its snapshot" do
        manager = actions.new(account: account, user: user, conversation_display_id: conversation.display_id)
        allow(manager).to receive(:find_authorized_conversation!).and_return(conversation)
        allow(manager).to receive(:publish_approval_event)
        allow(manager).to receive(:resolve_execution_assistant!).and_return(instance_double(Captain::Assistant))
        allow(manager).to receive(:execute_approved_action!) do |record:, **|
          actions.store_record!(record.merge('status' => status))
        end
        interleaved = false
        allow(actions).to receive(:pending_records).and_wrap_original do |original, *args, **kwargs|
          snapshot = original.call(*args, **kwargs)
          unless interleaved
            interleaved = true
            activate
            status == 'rejected' ? manager.reject!(action_id: action_id) : manager.approve!(action_id: action_id)
          end
          snapshot
        end

        expect(activate['pending_actions']).to be_empty
        expect(actions.fetch_record(action_id)).to include('status' => status, 'background' => false)
      end
    end

    it 'uses the same action lock as manager decisions and leaves a busy card hidden' do
      actions.with_action_lock(action_id) do
        expect { activate }.to raise_error(described_class::InvalidStateError)
        expect(actions.fetch_record(action_id)).to include('status' => 'pending', 'background' => true)
      end
      expect(activate['pending_actions'].pluck('action_id')).to eq([action_id])
    end

    it 'rechecks ownership and request identity after reading the index' do
      allow(actions).to receive(:with_action_lock).and_wrap_original do |original, id, &block|
        actions.update_record!(actions.fetch_record(id).merge('suggestion_request_id' => 'another-request'))
        original.call(id, &block)
      end
      activate
      expect(actions.fetch_record(action_id)['background']).to be(true)
    end
  end
end
