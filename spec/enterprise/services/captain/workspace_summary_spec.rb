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

    it 'transfers only pending conversations of the account to open on disable and reports real transition data' do
      booking_agent
      text_inbox = create(:inbox, account: account)
      create(:captain_inbox, inbox: text_inbox, ai_enabled: true)
      disabled_text_inbox = create(:inbox, account: account)
      create(:captain_inbox, inbox: disabled_text_inbox, ai_enabled: false)
      voice_inbox = create(:channel_voice, :sipuni, account: account).inbox
      create(:captain_inbox, inbox: voice_inbox, captain_assistant: booking_agent)

      pending_one = create(:conversation, account: account, inbox: text_inbox, status: :pending)
      pending_two = create(:conversation, account: account, inbox: text_inbox, status: :pending)
      open_conv = create(:conversation, account: account, inbox: text_inbox).tap { |conv| conv.update!(status: :open) }
      resolved_conv = create(:conversation, account: account, inbox: text_inbox).tap { |conv| conv.update!(status: :resolved) }
      snoozed_conv = create(:conversation, account: account, inbox: text_inbox).tap { |conv| conv.update!(status: :snoozed) }
      other_pending = create(:conversation, status: :pending)

      result = described_class.new(account).set_active!(false)

      statuses = [pending_one, pending_two, open_conv, resolved_conv, snoozed_conv, other_pending].map { |conv| conv.reload.status }
      expect(statuses).to eq(%w[open open open resolved snoozed pending])
      expect(result).to include(
        active: false,
        routing_ai_enabled: false,
        reply_time_mode: 'always',
        agents_count: 1,
        accuracy: 0,
        evaluated: 0,
        counters: { success: 0, booking: 0, takeover: 0 }
      )
      expect(result[:transition]).to eq(
        action: 'disabled',
        transferred_conversations_count: 2,
        active_channels_count: 2,
        reply_time_mode: 'always',
        steps: [
          { key: 'stop_agent', status: 'completed' },
          { key: 'transfer_conversations', status: 'completed', count: 2 },
          { key: 'handoff_channels', status: 'completed', count: 2 },
          { key: 'agent_disabled', status: 'completed' }
        ]
      )
    end

    it 'is idempotent on repeat disable and reports zero transferred conversations' do
      booking_agent
      inbox = create(:inbox, account: account)
      create(:captain_inbox, inbox: inbox, ai_enabled: true)
      pending_conv = create(:conversation, account: account, inbox: inbox, status: :pending)

      first = described_class.new(account).set_active!(false)
      expect(first[:transition][:transferred_conversations_count]).to eq(1)
      expect(pending_conv.reload.status).to eq('open')

      second = described_class.new(account.reload).set_active!(false)
      expect(second[:active]).to be(false)
      expect(second[:transition][:action]).to eq('disabled')
      expect(second[:transition][:transferred_conversations_count]).to eq(0)
      expect(second[:transition][:steps][1]).to eq(key: 'transfer_conversations', status: 'completed', count: 0)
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

    it 'skips orphaned, deleting-inbox, and failing pending conversations while handing off valid ones' do
      booking_agent
      inbox = create(:inbox, account: account)
      deleting_inbox = create(:inbox, account: account)
      valid_pending = create(:conversation, account: account, inbox: inbox, status: :pending)
      orphaned_pending = create(:conversation, account: account, inbox: inbox, status: :pending)
      deleting_pending = create(:conversation, account: account, inbox: deleting_inbox, status: :pending)
      failing_pending = create(:conversation, account: account, inbox: inbox, status: :pending)

      orphaned_pending.update_columns(contact_inbox_id: nil) # rubocop:disable Rails/SkipsModelValidations
      deleting_inbox.update_columns(deleting_at: Time.current) # rubocop:disable Rails/SkipsModelValidations

      failing_service = instance_double(Captain::Conversation::ControlService)
      allow(failing_service).to receive(:handoff!).and_raise(ActiveRecord::RecordInvalid, failing_pending)
      allow(Captain::Conversation::ControlService).to receive(:new).and_call_original
      allow(Captain::Conversation::ControlService).to receive(:new).with(failing_pending, anything).and_return(failing_service)
      allow(Rails.logger).to receive(:warn)

      result = described_class.new(account).set_active!(false)

      expect(result[:active]).to be(false)
      expect(result[:transition][:transferred_conversations_count]).to eq(1)
      expect(valid_pending.reload.status).to eq('open')
      expect(orphaned_pending.reload.status).to eq('pending')
      expect(deleting_pending.reload.status).to eq('pending')
      expect(failing_pending.reload.status).to eq('pending')
      expect(Rails.logger).to have_received(:warn).with(/conversation=#{failing_pending.id}/)
    end
  end
end
