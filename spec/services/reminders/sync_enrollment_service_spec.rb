require 'rails_helper'

RSpec.describe Reminders::SyncEnrollmentService do
  let(:account) { create(:account) }
  let(:appointment) do
    create(
      :scheduling_appointment,
      account: account,
      starts_at: 2.days.from_now,
      ends_at: 2.days.from_now + 30.minutes
    )
  end
  let(:reminder_group) { create(:reminder_group, account: account) }
  let(:enrollment) do
    account.enable_features!('deferred_touch_materialization')
    Reminders::EnrollGroupService.new(
      account: account,
      reminder_group: reminder_group,
      remindable: appointment,
      actor: nil
    ).perform
  end

  it 'moves the next trigger when the appointment moves' do
    original_due_at = enrollment.next_due_at

    appointment.update!(starts_at: appointment.starts_at + 2.hours, ends_at: appointment.ends_at + 2.hours)

    expect(enrollment.reload.next_due_at).to be_within(2.seconds).of(original_due_at + 2.hours)
    expect(account.reminders.where(remindable: appointment)).to be_empty
  end

  it 'cancels the enrollment when the appointment is cancelled' do
    enrollment

    appointment.update!(status: 'cancelled')

    expect(enrollment.reload).to be_cancelled
  end

  it 'cancels a feature-paused enrollment when the appointment becomes terminal' do
    enrollment.update!(
      status: 'paused',
      metadata: enrollment.metadata.merge('paused_reason' => Reminders::DeferredMaterializationPolicy::FEATURE_NAME)
    )

    appointment.update!(status: 'cancelled')

    expect(enrollment.reload).to be_cancelled
  end

  it 'retains a cancelled audit enrollment after the appointment is destroyed' do
    enrollment

    appointment.destroy!

    expect(enrollment.reload).to be_cancelled
    expect(enrollment.remindable).to be_nil
  end

  it 'retains a cancelled audit enrollment after a deal is destroyed' do
    deal = create(:crm_deal, account: account, expected_close_on: 2.days.from_now.to_date)
    deal_group = create(
      :reminder_group,
      account: account,
      entity_kinds: ['deal'],
      touches: [
        {
          action_type: 'send_message',
          content_kind: 'free_text',
          text_mode: 'static',
          timing_mode: 'relative',
          relative_anchor: 'deal.expected_close_on',
          relative_offset_seconds: 0,
          timezone: 'UTC',
          body: 'Deal reminder'
        }
      ]
    )
    account.enable_features!('deferred_touch_materialization')
    deal_enrollment = Reminders::EnrollGroupService.new(
      account: account,
      reminder_group: deal_group,
      remindable: deal,
      actor: nil
    ).perform

    deal.destroy!

    expect(deal_enrollment.reload).to be_cancelled
    expect(deal_enrollment.remindable).to be_nil
  end

  it 'clears the activation terminal exemption after reopening the appointment' do
    appointment = create(:scheduling_appointment, status: 'completed')
    enrollment = create(
      :touch_plan_enrollment,
      account: appointment.account,
      remindable: appointment,
      status: 'active',
      metadata: { 'allow_terminal_at_activation' => true }
    )

    described_class.new(remindable: appointment).perform
    expect(enrollment.reload).to be_active

    appointment.update!(status: 'scheduled')
    expect(enrollment.reload.metadata).not_to have_key('allow_terminal_at_activation')

    appointment.update!(status: 'completed')
    expect(enrollment.reload).to be_cancelled
  end

  describe 'inside a MedElement reconciliation' do
    it 'does not move the next trigger of a running touch', :aggregate_failures do
      original_due_at = enrollment.next_due_at

      Current.with_medelement_reconciliation do
        appointment.update!(starts_at: appointment.starts_at + 2.hours, ends_at: appointment.ends_at + 2.hours)
      end

      expect(enrollment.reload).to be_active
      expect(enrollment.next_due_at).to be_within(2.seconds).of(original_due_at)
    end

    it 'still closes the touches of a visit that is over' do
      enrollment

      Current.with_medelement_reconciliation { appointment.update!(status: 'completed') }

      expect(enrollment.reload).to be_cancelled
    end
  end

  describe 'corrupted enrollment isolation' do
    it 'isolates corrupted open enrollments while syncing valid sibling enrollments without logging PII', :aggregate_failures do
      corrupted_enrollment = enrollment
      other_group = create(:reminder_group, account: account)
      valid_enrollment = Reminders::EnrollGroupService.new(
        account: account,
        reminder_group: other_group,
        remindable: appointment,
        actor: nil
      ).perform
      original_corrupted_due_at = corrupted_enrollment.next_due_at
      original_valid_due_at = valid_enrollment.next_due_at
      # rubocop:disable Rails/SkipsModelValidations -- Simulates corrupted legacy enrollment with blank plan_digest.
      corrupted_enrollment.update_columns(plan_digest: '')
      # rubocop:enable Rails/SkipsModelValidations
      warnings = []
      allow(Rails.logger).to receive(:warn) { |message| warnings << message.to_s }

      expect do
        appointment.update!(starts_at: appointment.starts_at + 2.hours, ends_at: appointment.ends_at + 2.hours)
      end.not_to raise_error

      expect(valid_enrollment.reload.next_due_at).to be_within(2.seconds).of(original_valid_due_at + 2.hours)
      expect(corrupted_enrollment.reload.next_due_at).to be_within(2.seconds).of(original_corrupted_due_at)
      expect(warnings).to include(
        "[Reminders::SyncEnrollmentService] Skipped invalid TouchPlanEnrollment id=#{corrupted_enrollment.id} " \
        "enrollment_id=#{corrupted_enrollment.id} remindable=Scheduling::Appointment##{appointment.id} " \
        "account_id=#{account.id}: plan_digest"
      )
      expect(warnings.join("\n")).not_to include(appointment.client_name, "can't be blank")
    end

    it 'isolates corrupted enrollments during terminal cancellation and destroy while cancelling valid siblings', :aggregate_failures do
      corrupted_enrollment = enrollment
      other_group = create(:reminder_group, account: account)
      valid_enrollment = Reminders::EnrollGroupService.new(
        account: account,
        reminder_group: other_group,
        remindable: appointment,
        actor: nil
      ).perform
      # rubocop:disable Rails/SkipsModelValidations -- Simulates corrupted legacy enrollment with blank plan_digest.
      corrupted_enrollment.update_columns(plan_digest: '')
      # rubocop:enable Rails/SkipsModelValidations
      warnings = []
      allow(Rails.logger).to receive(:warn) { |message| warnings << message.to_s }

      expect { appointment.update!(status: 'cancelled') }.not_to raise_error
      expect(valid_enrollment.reload).to be_cancelled
      expect(corrupted_enrollment.reload).to be_active
      expect(warnings).to include(
        "[Reminders::SyncEnrollmentService] Skipped invalid TouchPlanEnrollment id=#{corrupted_enrollment.id} " \
        "enrollment_id=#{corrupted_enrollment.id} remindable=Scheduling::Appointment##{appointment.id} " \
        "account_id=#{account.id}: plan_digest"
      )

      expect { appointment.destroy! }.not_to raise_error
      expect(Scheduling::Appointment.exists?(appointment.id)).to be(false)
    end

    it 'does not swallow ActiveRecord::RecordNotUnique errors' do
      enrollment
      schedule_double = instance_double(Reminders::EnrollmentScheduleService)
      allow(Reminders::EnrollmentScheduleService).to receive(:new).and_return(schedule_double)
      allow(schedule_double).to receive(:refresh_next_due!).and_raise(ActiveRecord::RecordNotUnique, 'duplicate key')

      expect { described_class.new(remindable: appointment).perform }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    it 'does not swallow ActiveRecord::RecordNotUnique errors during terminal cancellation' do
      enrollment
      allow_any_instance_of(TouchPlanEnrollment).to receive(:cancel!).and_raise(ActiveRecord::RecordNotUnique, 'duplicate key') # rubocop:disable RSpec/AnyInstance

      expect do
        described_class.new(remindable: appointment).cancel_before_destroy!
      end.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end
end
