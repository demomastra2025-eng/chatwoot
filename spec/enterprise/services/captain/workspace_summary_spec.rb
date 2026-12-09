require 'rails_helper'

RSpec.describe Captain::WorkspaceSummary do
  let(:account) { create(:account) }
  let(:booking_agent) { create(:captain_assistant, account: account, name: 'Запись', created_at: 2.days.ago) }
  let(:price_agent) { create(:captain_assistant, account: account, name: 'Цены', created_at: 1.day.ago) }
  let(:internal) { create(:captain_assistant, account: account, usage_mode: 'internal_assistant') }

  def record(assistant, conversation_id, kind, generation: 0)
    Captain::RolloutEvidence.create!(account_id: account.id, assistant_id: assistant.id, conversation_id: conversation_id,
                                     source_key: "#{assistant.id}:#{conversation_id}:#{kind}:#{SecureRandom.hex(2)}", kind: kind,
                                     generation: generation)
  end

  describe '#value' do
    it 'reports the empty workspace as collecting statistics' do
      booking_agent
      value = described_class.new(account).value

      expect(value).to include(active: true, agents_count: 1, accuracy: 0, evaluated: 0, pause: nil,
                               counters: { success: 0, booking: 0, takeover: 0 })
      expect(value).not_to have_key(:rollouts)
    end

    it 'weighs the accuracy by the evaluated dialogs of every role and sums the counters' do
      # Role 1: 4 evaluated dialogs, 3 clean (75%). Role 2: 2 evaluated dialogs (a success and a takeover), 1 clean (50%).
      # Weighted: 4 clean of 6 evaluated = 66%, not the average of 75% and 50% (62%).
      record(booking_agent, 1, 'exemplar')
      record(booking_agent, 2, 'success')
      record(booking_agent, 3, 'equivalent')
      record(booking_agent, 4, 'success')
      record(booking_agent, 4, 'error') # the same dialog is evaluated once and is not clean
      record(price_agent, 5, 'success')
      record(booking_agent, 6, 'booking')
      record(price_agent, 7, 'booking')
      record(price_agent, 8, 'takeover')
      record(internal, 9, 'success') # an internal assistant is not a role of the clinic's agent

      value = described_class.new(account).value

      expect(value).to include(evaluated: 6, accuracy: 66, agents_count: 2)
      expect(value[:counters]).to eq(success: 3, booking: 2, takeover: 1)
    end

    it 'never counts the evidence of another account' do
      other = create(:captain_assistant)
      Captain::RolloutEvidence.create!(account_id: other.account_id, assistant_id: other.id, conversation_id: 1,
                                       source_key: 'other', kind: 'success')
      booking_agent

      expect(described_class.new(account).value).to include(evaluated: 0, counters: { success: 0, booking: 0, takeover: 0 })
    end

    it 'shows one banner for the latest safety pause among the roles' do
      Captain::RolloutService.new(booking_agent).pause!(reason: 'critical_errors')
      travel_to(1.minute.from_now) { Captain::RolloutService.new(price_agent).pause!(reason: 'takeover_series') }

      pause = described_class.new(account).value[:pause]

      expect(pause).to include(reason: 'takeover_series', roles_count: 2)
      expect(pause[:at]).to be_present
    end

    it 'has no banner when a pause was lifted' do
      Captain::Rollout.for(booking_agent).update!(percentage: 10, pause: { 'history' => [{ 'reason' => 'manager_pause' }] })

      expect(described_class.new(account).value[:pause]).to be_nil
    end

    it 'is paused when every role is off' do
      booking_agent.update!(active: false)
      price_agent.update!(active: false)

      expect(described_class.new(account).value[:active]).to be(false)
    end

    it 'is paused when legacy account routing.ai_enabled is false even if roles are active' do
      booking_agent.update!(active: true)
      Captain::AccountSettings.new(account).update!('routing' => { 'ai_enabled' => false })

      value = described_class.new(account.reload).value
      expect(value[:active]).to be(false)
      expect(value[:routing_ai_enabled]).to be(false)
    end

    it 'adds the per-role rollout rows for the platform team only' do
      record(booking_agent, 1, 'success')
      record(booking_agent, 2, 'critical')
      Captain::Rollout.for(booking_agent).update!(percentage: 30)
      price_agent

      rows = described_class.new(account, platform: true).value[:rollouts]

      expect(rows).to eq([
                           { assistant_id: booking_agent.id, percentage: 30, evaluated: 2, accuracy: 50, open_critical: 1, paused: false },
                           { assistant_id: price_agent.id, percentage: 0, evaluated: 0, accuracy: 0, open_critical: 0, paused: false }
                         ])
    end
  end

  describe '#set_active!' do
    it 'switches every external role together and leaves internal assistants alone' do
      booking_agent
      price_agent.update!(active: false)
      internal

      value = described_class.new(account).set_active!(false)

      expect(value[:active]).to be(false)
      expect([booking_agent.reload.active?, price_agent.reload.active?]).to eq([false, false])
      expect(internal.reload.active?).to be(true)

      expect(described_class.new(account).set_active!(true)[:active]).to be(true)
      expect([booking_agent.reload.active?, price_agent.reload.active?]).to eq([true, true])
    end

    it 'touches the roles of this account only' do
      other = create(:captain_assistant)
      booking_agent

      described_class.new(account).set_active!(false)

      expect(other.reload.active?).to be(true)
    end

    it 'keeps captain_agent_settings.routing.ai_enabled aligned with the single workspace switch' do
      booking_agent.update!(active: true)
      Captain::AccountSettings.new(account).update!('routing' => { 'ai_enabled' => false })

      re_enabled = described_class.new(account.reload).set_active!(true)
      expect(re_enabled[:active]).to be(true)
      expect(re_enabled[:routing_ai_enabled]).to be(true)
      expect(account.reload.captain_ai_enabled?).to be(true)

      paused = described_class.new(account).set_active!(false)
      expect(paused[:active]).to be(false)
      expect(paused[:routing_ai_enabled]).to be(false)
      expect(account.reload.captain_ai_enabled?).to be(false)
    end

    it 'persists AI off and queues the pending conversation handoff' do
      booking_agent
      actor = create(:user, account: account, role: :administrator)
      inbox = create(:inbox, account: account)
      create(:captain_inbox, inbox: inbox, ai_enabled: true)
      pending = create(:conversation, account: account, inbox: inbox, status: :pending)

      result = nil
      expect do
        result = described_class.new(account).set_active!(false, actor_user_id: actor.id)
      end.to have_enqueued_job(Captain::WorkspaceHandoffPendingJob).with(account.id, actor.id).on_queue('default')

      expect(account.reload.captain_ai_enabled?).to be(false)
      expect(pending.reload).to be_pending
      expect(result).to include(active: false, routing_ai_enabled: false, agents_count: 1)
      expect(result[:transition]).to include(action: 'disabled', transferred_conversations_count: nil, active_channels_count: 1)
      expect(result.dig(:transition, :steps)).to include(key: 'transfer_conversations', status: 'queued')
    end

    it 'leaves existing open operator conversations untouched on enable and reports zero transferred' do
      booking_agent.update!(active: false)
      Captain::AccountSettings.new(account).sync_ai_enabled!(false)
      inbox = create(:inbox, account: account)
      create(:captain_inbox, inbox: inbox, ai_enabled: true)
      open_conv = create(:conversation, account: account, inbox: inbox, status: :open)
      resolved_conv = create(:conversation, account: account, inbox: inbox, status: :resolved)

      result = described_class.new(account.reload).set_active!(true)

      expect(open_conv.reload.status).to eq('open')
      expect(resolved_conv.reload.status).to eq('resolved')
      expect(result[:active]).to be(true)
      expect(result[:routing_ai_enabled]).to be(true)
      expect(result[:transition]).to eq(
        action: 'enabled',
        transferred_conversations_count: 0,
        active_channels_count: 1,
        reply_time_mode: 'always',
        steps: [
          { key: 'check_channels', status: 'completed', count: 1, reply_time_mode: 'always' },
          { key: 'start_agent', status: 'completed' },
          { key: 'enable_intake', status: 'completed' },
          { key: 'agent_enabled', status: 'completed' }
        ]
      )
    end

    it 'queues no handoff when an enclosing transaction rolls back' do
      booking_agent
      expect do
        account.transaction(requires_new: true) do
          described_class.new(account).set_active!(false)
          raise ActiveRecord::Rollback
        end
      end.not_to have_enqueued_job(Captain::WorkspaceHandoffPendingJob)

      expect(account.reload.captain_ai_enabled?).to be(true)
    end
  end
end
