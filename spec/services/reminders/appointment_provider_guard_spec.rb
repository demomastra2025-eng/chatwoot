require 'rails_helper'

RSpec.describe Reminders::AppointmentProviderGuard do
  let(:conversation) { create(:conversation) }
  let(:account) { conversation.account }
  let!(:contact_inbox) do
    create(:contact_inbox, contact: conversation.contact, inbox: conversation.inbox).tap do |record|
      conversation.update!(contact_inbox: record)
    end
  end
  let(:appointment) { create(:scheduling_appointment, account: account, conversation: conversation) }
  let(:reminder) do
    create(
      :reminder,
      account: account,
      conversation: conversation,
      touch_conversation: conversation,
      remindable: appointment,
      target_conversation: conversation,
      target_contact_inbox: contact_inbox,
      status: :processing,
      scheduled_at: 1.minute.ago,
      processing_started_at: Time.current
    ).tap do |record|
      # rubocop:disable Rails/SkipsModelValidations
      record.update_columns(
        target_conversation_id: conversation.id,
        target_contact_inbox_id: contact_inbox.id
      )
      # rubocop:enable Rails/SkipsModelValidations
    end
  end
  let(:verifier) { instance_double(Integrations::Medelement::AppointmentFreshnessVerifier) }

  before do
    account.enable_features!('scheduling')
    allow(Integrations::Medelement::AppointmentFreshnessVerifier).to receive(:new).and_return(verifier)
  end

  it 'defers an appointment-created notification until its exact create command succeeds' do
    resource = appointment.resource
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_specialist_code' => 'specialist-1'))
    appointment.update!(custom_attributes: appointment.custom_attributes.merge(
      Integrations::Medelement::AppointmentProviderStatus::ATTRIBUTE_KEY => 'pending'
    ))
    rule = create(:automation_rule, account: account, event_name: 'appointment_created', conditions: [],
                                    actions: [{ action_name: 'create_touch', action_params: { body: 'Запись подтверждена' } }])
    reminder.mark_automation_provenance!(rule)

    expect(described_class.new(reminder: reminder, phase: :delivery).perform).to eq(described_class::STOP)
    expect(reminder.reload).to be_pending
    expect(reminder.last_error).to eq('provider_create_not_succeeded')
    expect(Integrations::Medelement::AppointmentFreshnessVerifier).not_to have_received(:new)
  end

  it 'defers a reminder when provider freshness is not proven' do
    checked_at = Time.current
    reminder.update!(metadata: reminder.metadata.to_h.merge(Reminder::PROCESSING_CLAIM_KEY => 'stale-claim'))
    allow(verifier).to receive(:perform).and_return(
      Integrations::Medelement::AppointmentFreshnessVerifier::Result.new(
        status: 'blocked',
        reason: 'provider_unavailable',
        checked_at: checked_at,
        command_id: 12,
        command_status: 'provider_status_unknown'
      )
    )

    expect(described_class.new(reminder: reminder, phase: :materialization).perform).to eq(described_class::STOP)

    expect(reminder.reload.status).to eq('pending')
    expect(reminder.scheduled_at).to be_within(2.seconds).of(5.minutes.from_now)
    expect(reminder.processing_started_at).to be_nil
    expect(reminder.processing_claim_token).to be_nil
    expect(reminder.last_error).to eq('provider_unavailable')
    expect(reminder.metadata.fetch(described_class::METADATA_KEY)).to include(
      'phase' => 'materialization',
      'provider_command_id' => 12,
      'provider_command_status' => 'provider_status_unknown'
    )
  end

  it 'cancels a reminder when the provider reception was removed' do
    reminder.update!(metadata: reminder.metadata.to_h.merge(Reminder::PROCESSING_CLAIM_KEY => 'stale-claim'))
    allow(verifier).to receive(:perform).and_return(
      Integrations::Medelement::AppointmentFreshnessVerifier::Result.new(
        status: 'cancelled',
        reason: 'provider_reception_cancelled',
        checked_at: Time.current,
        command_id: 13,
        command_status: 'succeeded'
      )
    )

    expect(described_class.new(reminder: reminder, phase: :delivery).perform).to eq(described_class::STOP)

    expect(reminder.reload).to be_cancelled
    expect(reminder.cancelled_at).to be_present
    expect(reminder.processing_claim_token).to be_nil
    expect(reminder.last_error).to eq('provider_reception_cancelled')
  end

  context 'with an appointment_cancelled automation notification' do
    let(:command) do
      instance_double(
        Integrations::Medelement::ProviderCommand,
        id: 77,
        succeeded?: true,
        terminal?: true,
        logical_status: 'succeeded',
        request_snapshot_valid?: true,
        confirmation_matches_request_snapshot?: true,
        provider_reception_code: 'reception-1',
        request_snapshot: { 'provider_reception_code' => 'reception-1' }
      )
    end

    before do
      rule = create(
        :automation_rule,
        account: account,
        event_name: 'appointment_cancelled',
        conditions: [{ attribute_key: 'status', filter_operator: 'equal_to', values: ['cancelled'], query_operator: nil }],
        actions: [{ action_name: 'send_webhook_event', action_params: ['https://example.com/hooks/appointments'] }]
      )
      reminder.mark_automation_provenance!(rule)
      appointment.update!(
        status: 'cancelled',
        source: 'medelement',
        external_ref: 'medelement:reception:reception-1',
        custom_attributes: {
          'medelement_reception_code' => 'reception-1',
          Integrations::Medelement::AppointmentProviderStatus::CANCELLATION_COMMAND_ID_KEY => command.id
        }
      )
      allow(Integrations::Medelement::ProviderCommand).to receive(:find_by).and_return(command)
    end

    it 'allows delivery after the exact remove command succeeded' do
      expect(Integrations::Medelement::AppointmentFreshnessVerifier).not_to receive(:new)

      guard = described_class.new(reminder: reminder, phase: :delivery)
      expect(guard.verify).to be_nil
      expect(guard.perform).to eq(described_class::CONTINUE)

      expect(Integrations::Medelement::ProviderCommand).to have_received(:find_by).with(
        id: command.id,
        account_id: account.id,
        appointment_id: appointment.id,
        operation: 'remove_reception'
      )
      expect(reminder.reload).to be_processing
    end

    it 'defers while the correlated command is still pending' do
      allow(command).to receive_messages(succeeded?: false, terminal?: false, logical_status: 'processing')

      expect(described_class.new(reminder: reminder, phase: :materialization).perform).to eq(described_class::STOP)

      expect(reminder.reload).to be_pending
      expect(reminder.last_error).to eq('provider_command_processing')
    end

    it 'defers when the current command binding is not visible yet' do
      appointment.update!(
        custom_attributes: appointment.custom_attributes.except(
          Integrations::Medelement::AppointmentProviderStatus::CANCELLATION_COMMAND_ID_KEY
        )
      )

      expect(described_class.new(reminder: reminder, phase: :materialization).perform).to eq(described_class::STOP)

      expect(reminder.reload).to be_pending
      expect(reminder.last_error).to eq('provider_remove_command_missing')
    end

    it 'suppresses delivery after a terminal provider failure' do
      allow(command).to receive_messages(succeeded?: false, terminal?: true, logical_status: 'failed')

      expect(described_class.new(reminder: reminder, phase: :delivery).perform).to eq(described_class::STOP)

      expect(reminder.reload).to be_cancelled
      expect(reminder.last_error).to eq('provider_command_failed')
    end

    it 'fails closed when the persisted provider binding is no longer valid' do
      allow(command).to receive(:request_snapshot_valid?).and_return(false)

      expect(described_class.new(reminder: reminder, phase: :delivery).perform).to eq(described_class::STOP)

      expect(reminder.reload).to be_cancelled
      expect(reminder.last_error).to eq('provider_remove_command_mismatch')
    end

    it 'delivers the notification of a cancellation made only in OneLink instead of waiting for a removal forever' do
      appointment.update!(
        custom_attributes: appointment.custom_attributes
          .except(Integrations::Medelement::AppointmentProviderStatus::CANCELLATION_COMMAND_ID_KEY)
          .merge(Integrations::Medelement::LocalCancellation::MARKER_KEY => { 'reception_code' => 'reception-1' })
      )

      expect(described_class.new(reminder: reminder, phase: :delivery).perform).to eq(described_class::CONTINUE)
      expect(Integrations::Medelement::ProviderCommand).not_to have_received(:find_by)
    end
  end

  it 'applies a supplied verification without calling the provider under the caller lock' do
    verification = Integrations::Medelement::AppointmentFreshnessVerifier::Result.new(
      status: 'fresh',
      reason: nil,
      checked_at: Time.current,
      command_id: nil,
      command_status: nil
    )

    expect(verifier).not_to receive(:perform)

    expect(described_class.new(reminder: reminder, phase: :delivery).perform(verification: verification)).to eq(described_class::CONTINUE)
  end

  it 'lets a local cancellation committed after verification override a supplied fresh result' do
    verification = Integrations::Medelement::AppointmentFreshnessVerifier::Result.new(
      status: 'fresh',
      reason: nil,
      checked_at: 1.second.ago,
      command_id: nil,
      command_status: nil
    )
    appointment.update!(status: :cancelled)

    expect(verifier).not_to receive(:perform)

    expect(described_class.new(reminder: reminder, phase: :delivery).perform(verification: verification)).to eq(described_class::STOP)
    expect(reminder.reload).to be_cancelled
    expect(reminder.last_error).to eq('local_appointment_cancelled')
  end

  describe '.allow_current_delivery?' do
    it 'allows a current appointment message and blocks a rescheduled snapshot' do
      starts_at = 2.hours.from_now.change(usec: 0)
      appointment.update!(starts_at: starts_at, ends_at: starts_at + 30.minutes)
      snapshot = described_class.start_snapshot([appointment])
      message = create(:message, account: account, conversation: conversation, message_type: :outgoing,
                                 additional_attributes: { 'touch_id' => reminder.id, described_class::START_SNAPSHOT_KEY => snapshot })
      reminder.mark_delivery_materialized!(message.id)

      expect(described_class.allow_current_delivery?(message)).to be(true)

      appointment.update!(starts_at: starts_at + 1.hour, ends_at: starts_at + 90.minutes)
      expect(described_class.allow_current_delivery?(message)).to be(false)
      expect(message.reload).to have_attributes(status: 'failed', external_error: described_class::STALE_SNAPSHOT_REASON)
      expect(reminder.reload).to be_cancelled
    end
  end
end
