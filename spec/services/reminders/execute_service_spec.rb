require 'rails_helper'

RSpec.describe Reminders::ExecuteService do
  describe '#perform' do
    context 'when a separate patient card shares the communication owner number' do
      let(:account) { create(:account, limits: { non_web_inboxes: 10 }) }
      let(:inbox) { create(:channel_whatsapp_web, account: account).inbox }
      let(:owner) { create(:contact, account: account, name: 'Owner', phone_number: '+77000000001') }
      let(:owner_contact_inbox) { create(:contact_inbox, contact: owner, inbox: inbox, source_id: '77000000001') }
      let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: owner, contact_inbox: owner_contact_inbox) }
      let(:patient) { create(:contact, account: account, name: 'Relative', phone_number: nil) }
      let(:appointment) do
        create(:scheduling_appointment, account: account, contact: owner, patient_contact: patient, conversation: conversation,
                                        client_name: 'Relative Patient', starts_at: 2.days.from_now, ends_at: 2.days.from_now + 30.minutes)
      end

      before { account.enable_features!('scheduling') }

      def scheduled_touch(body = '[Пациент](field://appointment.client_name) [Время](field://appointment.start_time)')
        create(:reminder, account: account, touch_conversation: conversation, conversation: conversation,
                          remindable: appointment, status: :processing, body: body)
      end

      def visit_time
        appointment.reload.starts_at.in_time_zone(appointment.resource.timezone).strftime('%H:%M')
      end

      def touch_messages(touch)
        Message.outgoing.where(account_id: account.id).where("additional_attributes ->> 'touch_id' = ?", touch.id.to_s)
      end

      it 'uses the shared owner route with the relative name and visit time while the card has no own primary' do
        touch = scheduled_touch

        described_class.new(reminder: touch).perform

        message = touch_messages(touch).sole
        expect(touch.reload).to be_completed
        expect(touch).to have_attributes(target_contact_id: owner.id, target_conversation_id: conversation.id)
        expect(message.conversation_id).to eq(conversation.id)
        expect(message.content).to include('Relative Patient', visit_time)
        expect(patient.contact_inboxes).to be_empty
      end

      it 'sends an already scheduled touch to the patient own primary number once the card gets one', :aggregate_failures do
        touch = scheduled_touch
        expect(touch.target_contact_id).to eq(owner.id)
        patient.update!(phone_number: '+77000000002')
        appointment.update!(starts_at: appointment.starts_at + 1.hour, ends_at: appointment.ends_at + 1.hour)

        expect { described_class.new(reminder: touch).perform }.not_to(change { conversation.messages.outgoing.count })

        own_contact_inbox = patient.contact_inboxes.find_by!(inbox: inbox, source_id: '77000000002')
        message = touch_messages(touch).sole
        expect(touch.reload).to have_attributes(status: 'completed', target_contact_id: patient.id, target_inbox_id: inbox.id,
                                                target_contact_inbox_id: own_contact_inbox.id, target_conversation_id: message.conversation_id)
        expect(message.conversation).to have_attributes(contact_id: patient.id, inbox_id: inbox.id, contact_inbox_id: own_contact_inbox.id)
        expect(message.conversation).to be_resolved
        expect(message.conversation.additional_attributes).to include('outbound_automated' => true)
        expect(message.content).to include('Relative Patient', visit_time)
        expect(ContactInbox.where(inbox: inbox, contact: patient, source_id: owner_contact_inbox.source_id)).to be_empty
        expect(appointment.reload).to have_attributes(contact_id: owner.id, conversation_id: conversation.id, patient_contact_id: patient.id)
      end

      it 'moves back to the shared owner route only after the own primary number is removed' do
        patient.update!(phone_number: '+77000000002')
        first = scheduled_touch('First visit reminder')
        second = scheduled_touch('Second visit reminder')
        expect(second.target_contact_id).to eq(patient.id)

        described_class.new(reminder: first).perform
        expect(touch_messages(first).sole.conversation.contact_id).to eq(patient.id)

        patient.update!(phone_number: nil)
        described_class.new(reminder: second).perform

        expect(second.reload).to have_attributes(target_contact_id: owner.id, target_conversation_id: conversation.id)
        expect(touch_messages(second).sole.conversation_id).to eq(conversation.id)
      end

      it 're-queues instead of sending on a stale route when the own number disappears during resolution' do
        touch = scheduled_touch
        patient.update!(phone_number: '+77000000002')
        allow(Reminders::ConversationResolver).to receive(:new).and_wrap_original do |original, **kwargs|
          resolver = original.call(**kwargs)
          allow(resolver).to(receive(:perform).and_wrap_original { |perform| perform.call.tap { patient.update!(phone_number: nil) } })
          resolver
        end

        expect { described_class.new(reminder: touch).perform }.not_to(change { Message.outgoing.count })

        expect(touch.reload).to be_pending
        expect(touch).to have_attributes(target_contact_id: owner.id, target_conversation_id: conversation.id)
      end

      it 'routes deferred and materialized plan steps to the own primary number at send time' do
        account.enable_features!('deferred_touch_materialization')
        plan = create(:reminder_group, account: account, entity_kinds: ['appointment'], touches: [
                        { entity_kind: 'appointment', body: 'Plan visit reminder', timing_mode: 'relative', target_inbox_id: inbox.id,
                          relative_anchor: 'appointment.starts_at', relative_offset_seconds: -1.day.to_i, timezone: 'UTC' }
                      ])
        enrollment = Reminders::EnrollGroupService.new(account: account, reminder_group: plan, remindable: appointment, actor: nil).perform
        due_at = enrollment.next_due_at
        patient.update!(phone_number: '+77000000002')

        travel_to(due_at + 1.minute) do
          touch = Reminders::MaterializeEnrollmentStepService.new(enrollment: enrollment, now: Time.current).perform.reminder
          expect(touch).to have_attributes(target_contact_id: patient.id, target_inbox_id: inbox.id, conversation_id: nil)
          described_class.new(reminder: touch, processing_claim: touch.mark_processing!).perform
          expect(conversation.messages.outgoing).to be_empty
          # A plan step whose first conversation was just opened is re-queued once by the live plan refresh (as for any
          # contact); the next scheduler claim delivers it, still on the patient's own number.
          described_class.new(reminder: touch, processing_claim: touch.mark_processing!).perform if touch.reload.pending?

          expect(touch.reload).to be_completed
          expect(touch_messages(touch).sole.conversation).to have_attributes(contact_id: patient.id, inbox_id: inbox.id)
          expect(conversation.messages.outgoing).to be_empty
        end
      end

      it 'materializes a plan step for a card whose number is another contact chat as a draft that needs reassignment' do
        account.enable_features!('deferred_touch_materialization')
        plan = create(:reminder_group, account: account, entity_kinds: ['appointment'], touches: [
                        { entity_kind: 'appointment', body: 'Plan visit reminder', timing_mode: 'relative', target_inbox_id: inbox.id,
                          relative_anchor: 'appointment.starts_at', relative_offset_seconds: -1.day.to_i, timezone: 'UTC' }
                      ])
        enrollment = Reminders::EnrollGroupService.new(account: account, reminder_group: plan, remindable: appointment, actor: nil).perform
        due_at = enrollment.next_due_at
        stranger = create(:contact, account: account, name: 'Stranger', phone_number: nil)
        stranger_contact_inbox = create(:contact_inbox, contact: stranger, inbox: inbox, source_id: '77000000009')
        patient.update!(phone_number: '+77000000009')

        travel_to(due_at + 1.minute) do
          claim = nil
          expect { claim = Reminders::MaterializeEnrollmentStepService.new(enrollment: enrollment, now: Time.current).perform }.not_to raise_error

          expect(claim).to have_attributes(status: 'materialized')
          expect(claim.reminder.reload).to have_attributes(status: 'draft', target_contact_id: patient.id, target_contact_inbox_id: nil)
          expect(claim.reminder).to be_route_reassignment_required
        end
        expect(stranger_contact_inbox.reload).to have_attributes(contact_id: stranger.id, source_id: '77000000009')
        expect(patient.contact_inboxes).to be_empty
      end

      it 'fails visibly on the own number without re-sending over the shared route' do
        cloud_inbox = create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', sync_templates: false,
                                                validate_provider_config: false).inbox
        cloud_owner_inbox = create(:contact_inbox, contact: owner, inbox: cloud_inbox, source_id: '77000000001')
        cloud_conversation = create(:conversation, account: account, inbox: cloud_inbox, contact: owner, contact_inbox: cloud_owner_inbox)
        create(:message, account: account, inbox: cloud_inbox, conversation: cloud_conversation, message_type: :incoming)
        appointment.update!(conversation: cloud_conversation)
        touch = create(:reminder, account: account, touch_conversation: cloud_conversation, conversation: cloud_conversation,
                                  remindable: appointment, status: :processing, body: 'Free text visit reminder')
        patient.update!(phone_number: '+77000000002')

        expect { described_class.new(reminder: touch).perform }
          .to raise_error(Reminders::UndeliverableTargetError, /approved channel_template/)
        expect(touch.reload).to be_failed
        expect(touch.last_error).to include(described_class::ROUTE_CHANGE_FAILED, "contact ##{patient.id}")
        expect(touch.last_error).to match(/approved channel_template/)
        expect { described_class.new(reminder: touch).perform }.not_to(change { touch_messages(touch).count })
        expect(touch_messages(touch)).to be_empty
        expect(cloud_conversation.messages.outgoing).to be_empty
      end

      context 'with a Captain wakeup touch on the appointment' do
        let(:assistant) { create(:captain_assistant, account: account) }

        before do
          allow_any_instance_of(Reminders::CaptainGeneratedMessageService) # rubocop:disable RSpec/AnyInstance
            .to receive(:perform).and_return(content: 'Captain wakeup message', assistant: assistant, captain_trace: {})
        end

        def wakeup_touch
          create(:reminder, account: account, touch_conversation: conversation, conversation: conversation, remindable: appointment,
                            status: :processing, action_type: :ai_agent_wakeup, metadata: { 'captain_assistant_id' => assistant.id })
        end

        it 'wakes up in the patient own conversation when the card gets its own number after scheduling' do
          touch = wakeup_touch
          expect(touch.target_contact_id).to eq(owner.id)
          patient.update!(phone_number: '+77000000002')

          described_class.new(reminder: touch).perform

          own_contact_inbox = patient.contact_inboxes.find_by!(inbox: inbox, source_id: '77000000002')
          message = touch_messages(touch).sole
          expect(message).to have_attributes(content: 'Captain wakeup message', sender: assistant)
          expect(message.conversation).to have_attributes(contact_id: patient.id, inbox_id: inbox.id, contact_inbox_id: own_contact_inbox.id)
          # An AI wakeup is a deliberate takeover: the conversation made for it is moved to pending, never left open.
          expect(message.conversation).to be_pending
          expect(touch.reload).to have_attributes(status: 'completed', target_contact_id: patient.id, target_contact_inbox_id: own_contact_inbox.id,
                                                  target_conversation_id: message.conversation_id)
          expect(conversation.messages.outgoing).to be_empty
        end

        it 'reuses the patient open own-number conversation for the wakeup' do
          touch = wakeup_touch
          patient.update!(phone_number: '+77000000002')
          own_contact_inbox = create(:contact_inbox, contact: patient, inbox: inbox, source_id: '77000000002')
          own_conversation = create(:conversation, account: account, inbox: inbox, contact: patient, contact_inbox: own_contact_inbox,
                                                   status: :open)

          described_class.new(reminder: touch).perform

          expect(touch_messages(touch).sole.conversation_id).to eq(own_conversation.id)
          expect(touch.reload).to have_attributes(status: 'completed', target_conversation_id: own_conversation.id,
                                                  target_contact_inbox_id: own_contact_inbox.id)
          expect(conversation.messages.outgoing).to be_empty
        end

        it 'keeps waking up on the shared owner conversation while the card has no number' do
          touch = wakeup_touch

          described_class.new(reminder: touch).perform

          expect(touch.reload).to have_attributes(status: 'completed', target_contact_id: owner.id, target_conversation_id: conversation.id)
          expect(touch_messages(touch).sole.conversation_id).to eq(conversation.id)
          expect(patient.contact_inboxes).to be_empty
        end
      end

      def delivered_route(touch)
        touch.reload.slice(:status, :target_contact_id, :target_inbox_id, :target_contact_inbox_id, :target_conversation_id, :conversation_id)
      end

      it 'keeps the shared route of a sent touch when the card gets its own number before a late delivery receipt' do
        touch = scheduled_touch
        described_class.new(reminder: touch).perform
        message = touch_messages(touch).sole
        sent_route = delivered_route(touch)
        expect(sent_route).to include('status' => 'completed', 'target_contact_id' => owner.id, 'target_conversation_id' => conversation.id)

        patient.update!(phone_number: '+77000000002')
        touch.reload.record_delivery_status!(message_id: message.id, stage: 'delivered')

        expect(touch.reload.delivery_stage).to eq('delivered')
        expect(delivered_route(touch)).to eq(sent_route)
        expect(message.reload.conversation_id).to eq(touch.target_conversation_id)
      end

      it 'keeps the own-number route of a sent touch when that number is removed before a read receipt' do
        patient.update!(phone_number: '+77000000002')
        touch = scheduled_touch
        described_class.new(reminder: touch).perform
        message = touch_messages(touch).sole
        sent_route = delivered_route(touch)
        expect(sent_route).to include('status' => 'completed', 'target_contact_id' => patient.id,
                                      'target_conversation_id' => message.conversation_id)

        patient.update!(phone_number: nil)
        touch.reload.record_delivery_status!(message_id: message.id, stage: 'read')

        expect(touch.reload.delivery_stage).to eq('read')
        expect(delivered_route(touch)).to eq(sent_route)
      end

      it 'keeps the route of a sent touch when a provider failure receipt arrives after the card got its own number' do
        touch = scheduled_touch
        described_class.new(reminder: touch).perform
        message = touch_messages(touch).sole
        sent_route = delivered_route(touch)

        patient.update!(phone_number: '+77000000002')
        touch.reload.record_delivery_status!(message_id: message.id, stage: 'failed', error: 'Provider delivery failed')

        expect(touch.reload).to have_attributes(status: 'failed', last_error: 'Provider delivery failed')
        expect(delivered_route(touch)).to eq(sent_route.merge('status' => 'failed'))
        expect(conversation.messages.outgoing.where(id: message.id)).to exist
      end

      it 'stays on the shared route when the card number is the owner chat identity behind another phone field' do
        family_contact_inbox = create(:contact_inbox, contact: owner, inbox: inbox, source_id: '77000000009')
        create(:conversation, account: account, inbox: inbox, contact: owner, contact_inbox: family_contact_inbox)
        patient.update!(phone_number: '+77000000009')
        touch = scheduled_touch

        described_class.new(reminder: touch).perform

        expect(touch.reload).to have_attributes(status: 'completed', target_contact_id: owner.id, target_conversation_id: conversation.id)
        expect(touch_messages(touch).sole.conversation_id).to eq(conversation.id)
        expect(family_contact_inbox.reload).to have_attributes(contact_id: owner.id, source_id: '77000000009')
        expect(patient.contact_inboxes).to be_empty
      end

      it 'stays on the shared route on an official WhatsApp inbox where the owner chats from the card number' do
        cloud_inbox = create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', sync_templates: false,
                                                validate_provider_config: false).inbox
        cloud_owner_inbox = create(:contact_inbox, contact: owner, inbox: cloud_inbox, source_id: '77000000009')
        cloud_conversation = create(:conversation, account: account, inbox: cloud_inbox, contact: owner, contact_inbox: cloud_owner_inbox)
        create(:message, account: account, inbox: cloud_inbox, conversation: cloud_conversation, message_type: :incoming)
        # The owner has written from his own number too: the touch goes to that number, whose window is what lets free text through.
        cloud_own_number = create(:contact_inbox, contact: owner, inbox: cloud_inbox, source_id: '77000000001')
        own_conversation = create(:conversation, account: account, inbox: cloud_inbox, contact: owner, contact_inbox: cloud_own_number)
        create(:message, account: account, inbox: cloud_inbox, conversation: own_conversation, message_type: :incoming)
        appointment.update!(conversation: cloud_conversation)
        patient.update!(phone_number: '+77000000009')
        touch = create(:reminder, account: account, touch_conversation: cloud_conversation, conversation: cloud_conversation,
                                  remindable: appointment, status: :processing, body: 'Free text visit reminder')

        described_class.new(reminder: touch).perform

        # The shared owner route addresses the owner's current identity in this inbox, as for any owner touch.
        message = touch_messages(touch).sole
        expect(touch.reload).to have_attributes(status: 'completed', target_contact_id: owner.id, target_conversation_id: message.conversation_id)
        expect(message.conversation).to have_attributes(contact_id: owner.id, inbox_id: cloud_inbox.id)
        expect(cloud_owner_inbox.reload).to have_attributes(contact_id: owner.id, source_id: '77000000009')
        expect(ContactInbox.where(inbox: cloud_inbox, source_id: '77000000009').pluck(:contact_id)).to eq([owner.id])
        expect(patient.contact_inboxes).to be_empty
      end

      it 'fails visibly when the card number is already another contact chat in the inbox and never takes it over' do
        stranger = create(:contact, account: account, name: 'Stranger', phone_number: nil)
        stranger_contact_inbox = create(:contact_inbox, contact: stranger, inbox: inbox, source_id: '77000000009')
        touch = scheduled_touch
        patient.update!(phone_number: '+77000000009')

        expect { described_class.new(reminder: touch).perform }
          .to raise_error(Reminders::UndeliverableTargetError, Reminders::ConversationResolver::PATIENT_NUMBER_TAKEN)

        expect(touch.reload).to have_attributes(status: 'failed', target_contact_id: patient.id,
                                                last_error: Reminders::ConversationResolver::PATIENT_NUMBER_TAKEN)
        expect(stranger_contact_inbox.reload).to have_attributes(contact_id: stranger.id, source_id: '77000000009')
        expect(patient.contact_inboxes).to be_empty
        expect(touch_messages(touch)).to be_empty
        expect(conversation.messages.outgoing).to be_empty
      end
    end

    context 'when an on-time automation reminder waits for MedElement' do
      let(:conversation) { create(:conversation, status: :open) }
      let(:account) { conversation.account }
      let(:contact_inbox) do
        create(:contact_inbox, contact: conversation.contact, inbox: conversation.inbox).tap do |record|
          conversation.update!(contact_inbox: record)
        end
      end
      let(:appointment) do
        create(:scheduling_appointment, account: account, contact: conversation.contact, conversation: conversation,
                                        starts_at: 2.hours.from_now, ends_at: 150.minutes.from_now)
      end
      let(:retry_reminder) do
        create(:reminder, account: account, conversation: conversation, touch_conversation: conversation,
                          remindable: appointment, timing_mode: :relative, relative_anchor: 'appointment.starts_at',
                          relative_offset_seconds: -2.hours.to_i, status: :pending, body: 'Visit reminder',
                          metadata: { 'touch_source' => 'automation' })
      end
      let(:verifier) { instance_double(Integrations::Medelement::AppointmentFreshnessVerifier) }

      before do
        contact_inbox
        account.enable_features!('scheduling')
        allow(Integrations::Medelement::AppointmentFreshnessVerifier).to receive(:new).and_return(verifier)
        allow(verifier).to receive(:perform) do
          Integrations::Medelement::AppointmentFreshnessVerifier::Result.new(
            status: 'blocked', reason: 'provider_unavailable', checked_at: Time.current, command_id: nil, command_status: nil
          )
        end
      end

      def execute_due_retry
        Reminders::ProcessPendingRemindersJob.perform_now
        retry_reminder.reload
        Reminders::ExecuteReminderJob.perform_now(retry_reminder.id, retry_reminder.processing_claim_token)
      end

      def provider_recovers
        allow(verifier).to receive(:perform) do
          Integrations::Medelement::AppointmentFreshnessVerifier::Result.new(
            status: 'fresh', reason: nil, checked_at: Time.current, command_id: nil, command_status: nil
          )
        end
      end

      it 'rechecks freshness after repeated busy responses and sends exactly once beyond original grace' do
        freeze_time do
          retry_reminder
          execute_due_retry
          expect(retry_reminder.reload).to be_pending
          expect(conversation.messages.outgoing).to be_empty
          expect(retry_reminder.scheduled_at).to eq(5.minutes.from_now)
          travel 6.minutes
          execute_due_retry
          expect(retry_reminder.reload).to be_pending
          travel 6.minutes
          provider_recovers
          execute_due_retry
          expect(retry_reminder.reload).to be_completed
          message = conversation.messages.outgoing.sole
          claim = retry_reminder.processing_claim_token
          allow(SendReplyJob).to receive(:perform_now)
          2.times { Reminders::DeliverMaterializedMessageJob.perform_now(retry_reminder.id, message.id, claim) }
          expect(SendReplyJob).to have_received(:perform_now).with(message.id).once
          Reminders::ExecuteReminderJob.perform_now(retry_reminder.id, retry_reminder.processing_claim_token)
          execute_due_retry
          expect(conversation.messages.outgoing.pluck(:id)).to eq([message.id])
        end
      end

      context 'with an existing manual schedule override' do
        let(:retry_reminder) do
          super().tap { |touch| touch.update!(manual_schedule_override: true, scheduled_at: Time.current) }
        end

        it 'rechecks freshness after repeated busy responses and sends exactly once beyond original grace' do
          freeze_time do
            retry_reminder
            execute_due_retry
            expect(retry_reminder.reload).to be_pending
            expect(conversation.messages.outgoing).to be_empty
            expect(retry_reminder.scheduled_at).to eq(5.minutes.from_now)
            travel 6.minutes
            execute_due_retry
            expect(retry_reminder.reload).to be_pending
            travel 6.minutes
            provider_recovers
            execute_due_retry
            expect(retry_reminder.reload).to be_completed
            message = conversation.messages.outgoing.sole
            claim = retry_reminder.processing_claim_token
            allow(SendReplyJob).to receive(:perform_now)
            2.times { Reminders::DeliverMaterializedMessageJob.perform_now(retry_reminder.id, message.id, claim) }
            expect(SendReplyJob).to have_received(:perform_now).with(message.id).once
            Reminders::ExecuteReminderJob.perform_now(retry_reminder.id, retry_reminder.processing_claim_token)
            execute_due_retry
            expect(conversation.messages.outgoing.pluck(:id)).to eq([message.id])
          end
        end

        %w[scheduled_at relative_offset_seconds].each do |field|
          it "invalidates provider retry eligibility after a manual #{field} edit" do
            freeze_time do
              execute_due_retry
              expect(retry_reminder.reload).to be_pending
              travel 6.minutes
              value = field == 'scheduled_at' ? Time.current : -3.hours.to_i
              retry_reminder.update!(field => value)
              provider_recovers
              allow(SendReplyJob).to receive(:perform_now)

              execute_due_retry

              expect(retry_reminder.reload).to be_cancelled
              expect(retry_reminder.last_error).to eq(Reminders::MissedAutomationTouchPolicy::CANCEL_REASON)
              expect(conversation.messages.outgoing).to be_empty
              expect(SendReplyJob).not_to have_received(:perform_now)
            end
          end
        end
      end

      it 'retries delivery of the same materialized message without a new execution claim' do
        freeze_time do
          retry_reminder
          provider_recovers
          execute_due_retry
          message = conversation.messages.outgoing.sole
          claim = retry_reminder.processing_claim_token
          allow(verifier).to receive(:perform) do
            Integrations::Medelement::AppointmentFreshnessVerifier::Result.new(
              status: 'blocked', reason: 'provider_unavailable', checked_at: Time.current, command_id: nil, command_status: nil
            )
          end
          Reminders::DeliverMaterializedMessageJob.perform_now(retry_reminder.id, message.id, claim)
          expect(retry_reminder.reload).to be_completed
          expect(retry_reminder.processing_claim_token).to eq(claim)
          expect(enqueued_jobs).to include(hash_including(job: Reminders::DeliverMaterializedMessageJob,
                                                          args: [retry_reminder.id, message.id, claim], at: 5.minutes.from_now.to_f))
          travel 6.minutes
          provider_recovers
          allow(SendReplyJob).to receive(:perform_now)
          Reminders::DeliverMaterializedMessageJob.perform_now(retry_reminder.id, message.id, claim)
          Reminders::DeliverMaterializedMessageJob.perform_now(retry_reminder.id, message.id, claim)
          execute_due_retry
          expect(conversation.messages.outgoing.pluck(:id)).to eq([message.id])
          expect(SendReplyJob).to have_received(:perform_now).with(message.id).once
          expect(retry_reminder.reload.last_error).to be_nil
        end
      end

      %w[completed no_show cancelled started moved].each do |change|
        it "does not dispatch an already materialized retry after the visit is #{change}" do
          freeze_time do
            retry_reminder
            provider_recovers
            execute_due_retry
            message = conversation.messages.outgoing.sole
            claim = retry_reminder.processing_claim_token
            allow(verifier).to receive(:perform) do
              Integrations::Medelement::AppointmentFreshnessVerifier::Result.new(
                status: 'blocked', reason: 'provider_unavailable', checked_at: Time.current, command_id: nil, command_status: nil
              )
            end
            Reminders::DeliverMaterializedMessageJob.perform_now(retry_reminder.id, message.id, claim)
            case change
            when 'started' then travel 2.hours
            when 'moved' then appointment.update!(starts_at: 3.hours.from_now, ends_at: 210.minutes.from_now)
            else appointment.update!(status: change)
            end
            travel 6.minutes
            provider_recovers
            allow(SendReplyJob).to receive(:perform_now)
            Reminders::DeliverMaterializedMessageJob.perform_now(retry_reminder.id, message.id, claim)
            execute_due_retry
            expect(retry_reminder.reload).to be_cancelled
            expect(SendReplyJob).not_to have_received(:perform_now)
            expect(conversation.messages.outgoing.pluck(:id)).to eq([message.id])
          end
        end
      end

      it 'ignores client-supplied provider retry metadata' do
        retry_reminder.update!(metadata: retry_reminder.metadata.merge('appointment_provider_retry' => { 'snapshot' => 'forged' }))
        expect(retry_reminder.reload.metadata).not_to have_key('appointment_provider_retry')
      end

      it 'preserves the server retry marker against client edits but invalidates it on a schedule edit' do
        freeze_time do
          retry_reminder
          execute_due_retry
          marker = retry_reminder.reload.metadata.fetch('appointment_provider_retry')
          retry_reminder.update!(metadata: retry_reminder.metadata.merge('appointment_provider_retry' => { 'snapshot' => 'forged' }),
                                 relative_offset_seconds: -3.hours.to_i)
          expect(retry_reminder.reload.metadata.fetch('appointment_provider_retry')).to eq(marker)
          travel 6.minutes
          provider_recovers
          execute_due_retry
          expect(retry_reminder.reload.last_error).to eq(Reminders::MissedAutomationTouchPolicy::CANCEL_REASON)
          expect(conversation.messages.outgoing).to be_empty
        end
      end

      it 'preserves the original grace limit for end-anchored automation retries' do
        freeze_time do
          retry_reminder.update!(relative_anchor: 'appointment.ends_at', relative_offset_seconds: -150.minutes.to_i)
          execute_due_retry
          expect(retry_reminder.reload).to be_pending
          travel 6.minutes
          provider_recovers
          execute_due_retry
          expect(retry_reminder.reload.last_error).to eq(Reminders::MissedAutomationTouchPolicy::CANCEL_REASON)
          expect(conversation.messages.outgoing).to be_empty
        end
      end

      it 'keeps the original grace limit at delivery for an end-anchored automation' do
        freeze_time do
          retry_reminder.update!(relative_anchor: 'appointment.ends_at', relative_offset_seconds: -150.minutes.to_i)
          provider_recovers
          execute_due_retry
          message = conversation.messages.outgoing.sole
          claim = retry_reminder.processing_claim_token
          allow(verifier).to receive(:perform) do
            Integrations::Medelement::AppointmentFreshnessVerifier::Result.new(
              status: 'blocked', reason: 'provider_unavailable', checked_at: Time.current, command_id: nil, command_status: nil
            )
          end
          Reminders::DeliverMaterializedMessageJob.perform_now(retry_reminder.id, message.id, claim)
          travel 6.minutes
          provider_recovers
          allow(SendReplyJob).to receive(:perform_now)
          Reminders::DeliverMaterializedMessageJob.perform_now(retry_reminder.id, message.id, claim)
          expect(retry_reminder.reload.last_error).to eq(Reminders::MissedAutomationTouchPolicy::CANCEL_REASON)
          expect(SendReplyJob).not_to have_received(:perform_now)
          expect(conversation.messages.outgoing.count).to eq(1)
        end
      end

      it 'still cancels a genuinely late first attempt' do
        freeze_time do
          retry_reminder
          travel 6.minutes
          provider_recovers
          execute_due_retry
          expect(retry_reminder.reload.last_error).to eq(Reminders::MissedAutomationTouchPolicy::CANCEL_REASON)
          expect(conversation.messages.outgoing).to be_empty
          expect(verifier).not_to have_received(:perform)
        end
      end

      %w[completed no_show cancelled].each do |status|
        it "cancels the retry if the appointment becomes #{status}" do
          freeze_time do
            retry_reminder
            execute_due_retry
            appointment.update!(status: status)
            travel 6.minutes
            provider_recovers
            execute_due_retry
            expect(retry_reminder.reload.last_error).to eq(Reminders::MissedAutomationTouchPolicy::CLOSED_REASON)
            expect(conversation.messages.outgoing).to be_empty
          end
        end
      end

      it 'stops retrying when the visit starts' do
        freeze_time do
          retry_reminder
          execute_due_retry
          travel 2.hours
          provider_recovers
          execute_due_retry
          expect(retry_reminder.reload).to be_cancelled
          expect(conversation.messages.outgoing).to be_empty
        end
      end

      it 'uses the new due time after a move instead of delivering the old retry' do
        freeze_time do
          retry_reminder
          execute_due_retry
          appointment.update!(starts_at: 3.hours.from_now, ends_at: 210.minutes.from_now)
          travel 6.minutes
          provider_recovers
          execute_due_retry
          expect(retry_reminder.reload).to be_pending
          expect(retry_reminder.scheduled_at).to eq(54.minutes.from_now)
          expect(conversation.messages.outgoing).to be_empty
          travel 54.minutes
          execute_due_retry
          expect(retry_reminder.reload).to be_completed
          expect(conversation.messages.outgoing.count).to eq(1)
        end
      end

      it 'rejects an old retry after a move to an already missed schedule' do
        freeze_time do
          retry_reminder
          execute_due_retry
          appointment.update!(starts_at: 1.hour.from_now, ends_at: 90.minutes.from_now)
          travel 6.minutes
          provider_recovers
          execute_due_retry
          expect(retry_reminder.reload.last_error).to eq(Reminders::MissedAutomationTouchPolicy::CANCEL_REASON)
          expect(conversation.messages.outgoing).to be_empty
        end
      end
    end

    it 'runs the appointment provider guard before message materialization' do
      conversation = create(:conversation)
      appointment = create(:scheduling_appointment, account: conversation.account, conversation: conversation)
      touch = create(
        :reminder,
        account: conversation.account,
        conversation: conversation,
        remindable: appointment,
        status: :processing,
        body: 'Provider-guarded reminder'
      )
      guard = instance_double(Reminders::AppointmentProviderGuard, perform: Reminders::AppointmentProviderGuard::STOP)
      allow(Reminders::AppointmentProviderGuard).to receive(:new)
        .with(reminder: touch, phase: :materialization)
        .and_return(guard)

      expect do
        described_class.new(reminder: touch).perform
      end.not_to(change { conversation.messages.outgoing.count })
    end

    it 'rechecks provider freshness immediately before materialization' do
      conversation = create(:conversation, status: :open)
      appointment = create(:scheduling_appointment, account: conversation.account, conversation: conversation)
      touch = create(
        :reminder,
        account: conversation.account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: appointment,
        timing_mode: :absolute,
        status: :processing,
        body: 'Provider-guarded reminder'
      )
      early_guard = instance_double(Reminders::AppointmentProviderGuard)
      final_guard = instance_double(Reminders::AppointmentProviderGuard)
      conversation_resolver = instance_double(Reminders::ConversationResolver, perform: conversation)
      allow(Reminders::ConversationResolver).to receive(:new).with(reminder: touch).and_return(conversation_resolver)
      allow(Reminders::AppointmentProviderGuard).to receive(:new).and_return(early_guard, final_guard)
      allow(early_guard).to receive(:perform).and_return(Reminders::AppointmentProviderGuard::CONTINUE)
      allow(final_guard).to receive(:perform).and_return(Reminders::AppointmentProviderGuard::STOP)

      expect do
        described_class.new(reminder: touch).perform
      end.not_to(change { conversation.messages.outgoing.count })

      expect(early_guard).to have_received(:perform).once
      expect(final_guard).to have_received(:perform).once
    end

    it 'cancels a missed MedElement appointment reminder before creating a WhatsApp route' do
      zone = Time.find_zone!('Asia/Almaty')

      travel_to zone.parse('2026-08-22 15:30') do
        account = create(:account, limits: { non_web_inboxes: 10 })
        channel = create(
          :channel_whatsapp,
          account: account,
          provider: 'whatsapp_cloud',
          sync_templates: false,
          validate_provider_config: false
        )
        contact = create(:contact, account: account, phone_number: '+77001234567')
        appointment = create(
          :scheduling_appointment,
          account: account,
          contact: contact,
          conversation: nil,
          source: 'medelement',
          starts_at: zone.parse('2026-08-22 10:40'),
          ends_at: zone.parse('2026-08-22 11:10')
        )
        allow(Outbound::DeliveryPolicy).to receive(:ensure!).and_return(nil)
        reminder = account.reminders.create!(
          remindable: appointment,
          target_inbox: channel.inbox,
          target_contact: contact,
          action_type: 'send_message',
          content_kind: 'free_text',
          text_mode: 'static',
          timing_mode: 'relative',
          relative_anchor: 'appointment.starts_at',
          relative_offset_seconds: -2.hours.to_i,
          timezone: 'Asia/Almaty',
          scheduled_at: nil,
          repeat_mode: 'once',
          status: 'processing',
          processing_started_at: Time.current,
          body: 'Напоминание о приёме',
          metadata: { 'touch_source' => 'automation' }
        )

        expect(reminder.scheduled_at.to_i).to eq(zone.parse('2026-08-22 08:40').to_i)
        expect do
          described_class.new(reminder: reminder).perform
        end.not_to(change { channel.inbox.contact_inboxes.count })

        expect(reminder.reload).to be_cancelled
        expect(reminder.last_error).to eq('missed_due_to_late_automation_event')
        expect(appointment.reload.conversation).to be_nil
      end
    end

    it 'cancels a reschedule notice for a visit that has already started instead of sending it' do
      account = create(:account)
      account.enable_features!('scheduling')
      conversation = create(:conversation, account: account)
      appointment = create(:scheduling_appointment, account: account, contact: conversation.contact, conversation: conversation,
                                                    starts_at: 10.minutes.ago, ends_at: 20.minutes.from_now)
      rule = build(:automation_rule, account: account, event_name: 'appointment_rescheduled', conditions: [], actions: [])
      rule.save!(validate: false)
      touch = create(:reminder, account: account, touch_conversation: conversation, remindable: appointment,
                                status: :processing, body: 'Запись перенесена',
                                metadata: { 'touch_source' => 'automation' })
      touch.mark_automation_provenance!(rule)

      expect do
        described_class.new(reminder: touch).perform
      end.not_to(change { conversation.messages.outgoing.count })

      expect(touch.reload).to be_cancelled
      expect(touch.last_error).to eq(Reminders::StaleAppointmentNoticePolicy::STARTED_REASON)
      expect(touch.metadata).to include('cancelled_via' => Reminders::StaleAppointmentNoticePolicy::CANCELLED_VIA)
    end

    it 'cancels a booking confirmation when the linked visit moves to the past before the execution lock' do
      conversation = create(:conversation)
      appointment = create(:scheduling_appointment, account: conversation.account, contact: conversation.contact,
                                                    conversation: conversation, starts_at: 2.days.from_now, ends_at: 2.days.from_now + 30.minutes)
      rule = build(:automation_rule, account: conversation.account, event_name: 'appointment_created', conditions: [], actions: [])
      rule.save!(validate: false)
      touch = create(:reminder, account: conversation.account, touch_conversation: conversation,
                                remindable: appointment, status: :processing, body: 'Запись создана')
      touch.mark_automation_provenance!(rule)

      allow(Reminders::ExecutionLockService).to receive(:new).and_wrap_original do |original, **args|
        # Simulate a committed provider update immediately before the execution takes the row lock.
        appointment.update_columns(starts_at: 2.hours.ago, ends_at: 1.hour.ago) # rubocop:disable Rails/SkipsModelValidations
        original.call(**args)
      end

      expect do
        described_class.new(reminder: touch).perform
      end.not_to(change { conversation.messages.outgoing.count })

      expect(touch.reload).to have_attributes(status: 'cancelled', last_error: Reminders::StaleAppointmentNoticePolicy::STARTED_REASON)
    end

    it 'blocks delivery when the visit moves to a different future time after rendering' do
      conversation = create(:conversation)
      conversation.account.enable_features!('scheduling')
      starts_at = 2.days.from_now
      appointment = create(:scheduling_appointment, account: conversation.account, contact: conversation.contact,
                                                    conversation: conversation, starts_at: starts_at, ends_at: starts_at + 30.minutes)
      touch = create(:reminder, account: conversation.account, touch_conversation: conversation,
                                remindable: appointment, status: :pending, body: 'Визит в [Время](field://appointment.start_time)')
      claim = touch.mark_processing!
      message = described_class.new(reminder: touch, processing_claim: claim).perform

      expect(message.additional_attributes[Reminders::AppointmentProviderGuard::START_SNAPSHOT_KEY])
        .to eq(appointment.id.to_s => appointment.starts_at.utc.iso8601(6))
      expect(message.content).to include(appointment.starts_at.in_time_zone(appointment.resource.timezone).strftime('%H:%M'))
      appointment.update!(starts_at: starts_at + 1.hour, ends_at: starts_at + 90.minutes)
      expect(Messages::SendEmailNotificationService).not_to receive(:new)

      Reminders::DeliverMaterializedMessageJob.perform_now(touch.id, message.id, claim)

      reason = Reminders::AppointmentProviderGuard::STALE_SNAPSHOT_REASON
      expect(message.reload).to have_attributes(status: 'failed', external_error: reason)
      expect(touch.reload).to have_attributes(status: 'cancelled', last_error: reason)
    end

    it 'materializes a touch into a normal outgoing message' do
      conversation = create(:conversation)
      touch = create(
        :reminder,
        account: conversation.account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        body: 'Hello {{contact.name}}'
      )

      expect do
        described_class.new(reminder: touch).perform
      end.to change { conversation.messages.outgoing.count }.by(1)

      expect(touch.reload).to be_completed
      message = conversation.messages.outgoing.last
      expect(message.additional_attributes['touch_id']).to eq(touch.id)
      expect(message.additional_attributes).not_to include('automation_rule_id', 'touch_origin')
      expect(message.content).to include(conversation.contact.name)
    end

    it 'retargets every conversation reference before completing a post-delivery action touch' do
      original_conversation = create(:conversation, status: :resolved)
      replacement_conversation = create(
        :conversation,
        account: original_conversation.account,
        inbox: original_conversation.inbox,
        contact: original_conversation.contact,
        contact_inbox: original_conversation.contact_inbox,
        status: :open
      )
      touch = create(
        :reminder,
        account: original_conversation.account,
        conversation: original_conversation,
        target_conversation: original_conversation,
        remindable: original_conversation,
        status: :processing,
        body: 'Follow up in the active conversation',
        post_delivery_action: Reminder::POST_DELIVERY_ACTION_RESOLVE_CONVERSATION
      )

      expect do
        described_class.new(reminder: touch).perform
      end.to change { replacement_conversation.messages.outgoing.count }.by(1)

      touch.reload
      expect(touch).to be_completed
      expect(touch.conversation).to eq(replacement_conversation)
      expect(touch.target_conversation).to eq(replacement_conversation)
      expect(touch.remindable).to eq(replacement_conversation)
    end

    it 'adds trusted automation provenance only for an automation reminder' do
      conversation = create(:conversation)
      rule = create(:automation_rule, account: conversation.account)
      touch = create(
        :reminder,
        account: conversation.account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        body: 'Automated follow-up'
      )
      touch.mark_automation_provenance!(rule)

      described_class.new(reminder: touch).perform

      message = conversation.messages.outgoing.last
      expect(message.additional_attributes).to include(
        'automation_rule_id' => rule.id,
        'touch_origin' => 'automation'
      )
      expect(message.content_attributes).to include(
        'automation_rule_id' => rule.id
      )
    end

    it 'materializes an agent touch using Captain-generated content' do
      conversation = create(:conversation)
      assistant = create(:captain_assistant, account: conversation.account)
      touch = create(
        :reminder,
        account: conversation.account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        text_mode: :agent,
        body: nil,
        instructions: 'Write a short follow-up reminder',
        metadata: { 'captain_assistant_id' => assistant.id }
      )

      allow_any_instance_of(Reminders::CaptainGeneratedMessageService)
        .to receive(:perform)
        .and_return(
          content: 'Generated follow-up',
          assistant: assistant,
          captain_trace: { 'steps' => [] }
        )

      described_class.new(reminder: touch).perform

      message = conversation.messages.outgoing.last
      expect(touch.reload).to be_completed
      expect(message.content).to eq('Generated follow-up')
      expect(message.additional_attributes['captain_trace']).to eq({ 'steps' => [] })
      expect(message.sender).to eq(assistant)
    end

    it 'does not materialize an agent touch when an incoming reply cancels it during Captain generation' do
      conversation = create(:conversation)
      assistant = create(:captain_assistant, account: conversation.account)
      touch = create(
        :reminder,
        account: conversation.account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        text_mode: :agent,
        body: nil,
        instructions: 'Write a short follow-up reminder',
        auto_cancel_on_incoming: true,
        metadata: {
          'captain_assistant_id' => assistant.id,
          'auto_cancel_on_incoming_explicit' => true
        }
      )

      generator = instance_double(Reminders::CaptainGeneratedMessageService)
      allow(Reminders::CaptainGeneratedMessageService).to receive(:new).and_return(generator)
      allow(generator).to receive(:perform) do
        incoming = create(
          :message,
          account: conversation.account,
          inbox: conversation.inbox,
          conversation: conversation,
          sender: conversation.contact,
          message_type: :incoming,
          private: false
        )
        Reminders::AutoCancelOnIncomingService.new(message: incoming).perform
        { content: 'Generated too late', assistant: assistant, captain_trace: {} }
      end

      expect do
        described_class.new(reminder: touch).perform
      end.not_to(change { conversation.messages.outgoing.count })

      expect(touch.reload).to be_cancelled
      expect(touch.last_error).to eq(Reminders::AutoCancelOnIncomingService::CANCELLED_AFTER_INCOMING_REPLY)
    end

    it 'does not transition a wakeup conversation after an incoming reply cancels the touch during generation' do
      conversation = create(:conversation, status: :open)
      assistant = create(:captain_assistant, account: conversation.account)
      touch = create(
        :reminder,
        account: conversation.account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        action_type: :ai_agent_wakeup,
        auto_cancel_on_incoming: true,
        metadata: {
          'captain_assistant_id' => assistant.id,
          'auto_cancel_on_incoming_explicit' => true
        }
      )
      generator = instance_double(Reminders::CaptainGeneratedMessageService)
      allow(Reminders::CaptainGeneratedMessageService).to receive(:new).and_return(generator)
      allow(generator).to receive(:perform) do
        incoming = create(
          :message,
          account: conversation.account,
          inbox: conversation.inbox,
          conversation: conversation,
          sender: conversation.contact,
          message_type: :incoming,
          private: false
        )
        Reminders::AutoCancelOnIncomingService.new(message: incoming).perform
        { content: 'Generated too late', assistant: assistant, captain_trace: {} }
      end

      expect do
        described_class.new(reminder: touch).perform
      end.not_to(change { conversation.messages.outgoing.count })

      expect(touch.reload).to be_cancelled
      expect(conversation.reload).to be_open
    end

    it 'does not mark a reminder failed after a concurrent reschedule wins during generation' do
      conversation = create(:conversation)
      assistant = create(:captain_assistant, account: conversation.account)
      touch = create(
        :reminder,
        account: conversation.account,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        text_mode: :agent,
        instructions: 'Generate a follow-up',
        metadata: { 'captain_assistant_id' => assistant.id }
      )
      generator = instance_double(Reminders::CaptainGeneratedMessageService)
      allow(Reminders::CaptainGeneratedMessageService).to receive(:new).and_return(generator)
      allow(generator).to receive(:perform) do
        Reminder.where(id: touch.id).update_all(
          status: Reminder.statuses[:pending],
          processing_started_at: nil,
          updated_at: 1.second.from_now
        )
        raise 'generation failed after reschedule'
      end

      expect do
        described_class.new(reminder: touch).perform
      end.to raise_error(RuntimeError, 'generation failed after reschedule')

      expect(touch.reload).to be_pending
      expect(touch.last_error).to be_nil
    end

    it 'preserves the original failure when the failed operation leaves dirty attributes' do
      conversation = create(:conversation)
      assistant = create(:captain_assistant, account: conversation.account)
      touch = create(
        :reminder,
        account: conversation.account,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        text_mode: :agent,
        instructions: 'Generate a follow-up',
        metadata: { 'captain_assistant_id' => assistant.id }
      )
      generator = instance_double(Reminders::CaptainGeneratedMessageService)
      allow(Reminders::CaptainGeneratedMessageService).to receive(:new).and_return(generator)
      allow(generator).to receive(:perform) do
        touch.assign_attributes(body: 'Unsaved partial result')
        raise 'generation failed with dirty attributes'
      end

      expect do
        described_class.new(reminder: touch).perform
      end.to raise_error(RuntimeError, 'generation failed with dirty attributes')

      expect(touch.reload).to be_failed
      expect(touch.last_error).to eq('generation failed with dirty attributes')
      expect(touch.body).not_to eq('Unsaved partial result')
    end

    it 'does not send a stale generated payload after the processing reminder is edited concurrently' do
      conversation = create(:conversation)
      assistant = create(:captain_assistant, account: conversation.account)
      touch = create(
        :reminder,
        account: conversation.account,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        text_mode: :agent,
        instructions: 'Generate the original follow-up',
        metadata: { 'captain_assistant_id' => assistant.id }
      )
      generator = instance_double(Reminders::CaptainGeneratedMessageService)
      allow(Reminders::CaptainGeneratedMessageService).to receive(:new).and_return(generator)
      allow(generator).to receive(:perform) do
        Reminder.where(id: touch.id).update_all(
          instructions: 'Generate the edited follow-up instead',
          updated_at: 1.second.from_now
        )
        { content: 'Stale generated content', assistant: assistant, captain_trace: {} }
      end

      expect do
        described_class.new(reminder: touch).perform
      end.not_to(change { conversation.messages.outgoing.count })

      expect(touch.reload).to be_pending
      expect(touch.processing_started_at).to be_nil
    end

    it 'does not reset a newer processing claim when an older worker finishes generation' do
      conversation = create(:conversation)
      assistant = create(:captain_assistant, account: conversation.account)
      touch = create(
        :reminder,
        account: conversation.account,
        conversation: conversation,
        remindable: conversation,
        status: :pending,
        text_mode: :agent,
        instructions: 'Generate the original follow-up',
        metadata: { 'captain_assistant_id' => assistant.id }
      )
      touch.mark_processing!
      newer_claim = 1.second.from_now
      generator = instance_double(Reminders::CaptainGeneratedMessageService)
      allow(Reminders::CaptainGeneratedMessageService).to receive(:new).and_return(generator)
      allow(generator).to receive(:perform) do
        Reminder.where(id: touch.id).update_all(
          status: Reminder.statuses[:processing],
          processing_started_at: newer_claim,
          metadata: touch.metadata.merge('processing_claim_token' => 'newer-claim'),
          updated_at: newer_claim
        )
        { content: 'Old worker content', assistant: assistant, captain_trace: {} }
      end

      expect do
        described_class.new(reminder: touch).perform
      end.not_to(change { conversation.messages.outgoing.count })

      touch.reload
      expect(touch).to be_processing
      expect(touch.processing_claim_token).to eq('newer-claim')
      expect(touch.processing_started_at).to be_within(1.second).of(newer_claim)
    end

    it 'resumes an already materialized message without creating a duplicate' do
      conversation = create(:conversation)
      touch = create(
        :reminder,
        account: conversation.account,
        conversation: conversation,
        remindable: conversation,
        status: :pending,
        body: 'Resume this message'
      )
      active_claim = touch.mark_processing!
      message = create(
        :message,
        account: conversation.account,
        inbox: conversation.inbox,
        conversation: conversation,
        message_type: :outgoing,
        skip_send_reply: true,
        additional_attributes: { 'touch_id' => touch.id, 'touch_source' => 'touch' }
      )
      touch.mark_delivery_materialized!(message.id)
      allow(Reminders::MessageMaterializer).to receive(:new).and_call_original
      expect(Reminders::DeliverMaterializedMessageJob)
        .to receive(:perform_later)
        .with(touch.id, message.id, active_claim)
        .once
        .and_call_original

      expect do
        described_class.new(reminder: touch, processing_claim: active_claim).perform
      end.not_to(change { conversation.messages.outgoing.count })

      expect(Reminders::MessageMaterializer).not_to have_received(:new)
      expect(touch.reload).to be_completed
    end

    it 'resumes under the final lock when another worker materialized the same claim' do
      conversation = create(:conversation)
      touch = create(
        :reminder,
        account: conversation.account,
        conversation: conversation,
        remindable: conversation,
        status: :pending,
        body: 'Parallel same-claim message'
      )
      active_claim = touch.mark_processing!
      second_worker = described_class.new(reminder: touch, processing_claim: active_claim)
      message = create(
        :message,
        account: conversation.account,
        inbox: conversation.inbox,
        conversation: conversation,
        message_type: :outgoing,
        skip_send_reply: true,
        additional_attributes: { 'touch_id' => touch.id, 'touch_source' => 'touch' }
      )
      touch.mark_delivery_materialized!(message.id)
      allow(Reminders::MessageMaterializer).to receive(:new).and_call_original

      expect do
        second_worker.perform
      end.not_to(change { conversation.messages.outgoing.count })

      expect(Reminders::MessageMaterializer).not_to have_received(:new)
      expect(touch.reload).to be_completed
    end

    it 'marks the touch failed when delivery enqueue fails after message materialization' do
      conversation = create(:conversation)
      touch = create(
        :reminder,
        account: conversation.account,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        body: 'Queue this message'
      )
      allow(Reminders::DeliverMaterializedMessageJob).to receive(:perform_later).and_raise(StandardError, 'redis unavailable')
      allow(SendReplyJob).to receive(:perform_later).and_call_original

      expect do
        described_class.new(reminder: touch).perform
      end.to raise_error(StandardError, 'redis unavailable')

      expect(touch.reload).to be_failed
      expect(touch).not_to be_completed
      expect(conversation.messages.outgoing.count).to eq(1)
      expect(touch.metadata['delivery_materialized_message_id']).to eq(conversation.messages.outgoing.last.id)
      expect(SendReplyJob).not_to have_received(:perform_later)
    end

    it 'sends an agent touch from the Captain assistant, not the human message_sender' do
      conversation = create(:conversation)
      assistant = create(:captain_assistant, account: conversation.account)
      human = create(:user, account: conversation.account)
      touch = create(
        :reminder,
        account: conversation.account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        text_mode: :agent,
        body: nil,
        instructions: 'Write a short follow-up reminder',
        owner: human,
        metadata: { 'captain_assistant_id' => assistant.id }
      )

      allow_any_instance_of(Reminders::CaptainGeneratedMessageService)
        .to receive(:perform)
        .and_return(content: 'Generated follow-up', assistant: assistant, captain_trace: {})

      described_class.new(reminder: touch).perform

      message = conversation.messages.outgoing.last
      expect(message.sender).to eq(assistant)
      expect(message.sender).not_to eq(human)
    end

    it 'sends a non-agent touch from the human message_sender' do
      conversation = create(:conversation)
      touch = create(
        :reminder,
        account: conversation.account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        body: 'Plain reminder'
      )

      described_class.new(reminder: touch).perform

      message = conversation.messages.outgoing.last
      expect(message.sender).to eq(touch.reload.message_sender)
    end

    it 'wakes up Captain and creates an assistant message for ai_agent_wakeup touches' do
      conversation = create(:conversation, status: :open)
      assistant = create(:captain_assistant, account: conversation.account)
      touch = create(
        :reminder,
        account: conversation.account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        action_type: :ai_agent_wakeup,
        metadata: { 'captain_assistant_id' => assistant.id }
      )

      allow_any_instance_of(Reminders::CaptainGeneratedMessageService)
        .to receive(:perform)
        .and_return(
          content: 'Captain wakeup message',
          assistant: assistant,
          captain_trace: { 'steps' => ['generated'] }
        )

      described_class.new(reminder: touch).perform

      message = conversation.messages.outgoing.last
      expect(touch.reload).to be_completed
      expect(conversation.reload).to be_pending
      expect(message.sender).to eq(assistant)
      expect(message.content).to eq('Captain wakeup message')
    end

    it 'creates the next recurring touch after successful execution' do
      conversation = create(:conversation)
      scheduled_at = Time.zone.parse('2026-04-13 13:00:00 UTC')
      touch = create(
        :reminder,
        account: conversation.account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        scheduled_at: scheduled_at,
        repeat_mode: :weekly,
        repeat_until_at: scheduled_at + 1.month,
        body: 'Weekly check-in'
      )

      expect do
        described_class.new(reminder: touch).perform
      end.to change { conversation.account.reminders.count }.by(1)

      next_touch = conversation.account.reminders.where.not(id: touch.id).order(:created_at).last

      expect(touch.reload).to be_completed
      expect(next_touch).to be_present
      expect(next_touch).to be_pending
      expect(next_touch.repeat_mode).to eq('weekly')
      expect(next_touch.scheduled_at.to_i).to eq((scheduled_at + 1.week).to_i)
    end

    it 'delivers a personal reminder through telegram personal using the shared target resolution path' do
      account = create(:account)
      inbox = create(:channel_telegram_personal, account: account).inbox
      contact = create(
        :contact,
        account: account,
        additional_attributes: { 'social_telegram_user_id' => 4242 }
      )
      touch = Reminder.create!(
        account: account,
        creator: create(:user, account: account, role: :administrator),
        owner: account.administrators.first,
        status: :processing,
        body: 'Telegram follow-up',
        target_inbox: inbox,
        target_contact: contact,
        conversation: nil,
        remindable: nil,
        target_conversation: nil,
        target_contact_inbox: nil
      )

      expect do
        described_class.new(reminder: touch).perform
      end.to change { inbox.messages.outgoing.count }.by(1)

      expect(touch.reload).to be_completed
      expect(touch.target_conversation).to be_present
      expect(touch.target_contact_inbox).to be_present
      expect(touch.target_conversation.contact).to eq(contact)
      expect(touch.target_conversation.contact_inbox.source_id).to eq('4242')
    end

    it 'fails at execution time when a WhatsApp free_text touch no longer has an open reply window' do
      account = create(:account)
      whatsapp_channel = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false)
      inbox = whatsapp_channel.inbox
      contact = create(:contact, :with_phone_number, account: account)
      contact_inbox = create(:contact_inbox, contact: contact, inbox: inbox, source_id: contact.phone_number.delete('+'))
      conversation = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)

      touch = nil
      travel_to(Time.zone.parse('2026-05-05 10:00:00 UTC')) do
        create(:message, account: account, inbox: inbox, conversation: conversation, message_type: 'incoming')
        touch = create(
          :reminder,
          account: account,
          touch_conversation: conversation,
          conversation: conversation,
          remindable: conversation,
          status: :pending,
          scheduled_at: 1.hour.from_now,
          body: 'This should not be sent outside the window'
        )
      end

      travel_to(Time.zone.parse('2026-05-06 11:01:00 UTC')) do
        touch.update_columns(status: Reminder.statuses[:processing], scheduled_at: Time.current, updated_at: Time.current)

        expect do
          described_class.new(reminder: touch).perform
        end.to raise_error(ArgumentError, /approved channel_template/)

        expect(touch.reload).to be_failed
        expect(conversation.messages.outgoing.count).to eq(0)
      end
    end

    it 'reschedules a due touch into the first 30 minutes of the next inbox working window' do
      travel_to(Time.zone.parse('2026-05-02 23:00:00 UTC')) do
        account = create(:account)
        account.update!(workspace_timezone: 'UTC', workspace_working_hours: AccountWorkspaceWorkingHours::DEFAULT_SCHEDULE.deep_dup)
        inbox = create(:inbox, account: account, timezone: 'UTC', working_hours_enabled: true)
        contact = create(:contact, account: account)
        contact_inbox = create(:contact_inbox, contact: contact, inbox: inbox)
        conversation = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
        touch = create(
          :reminder,
          account: account,
          touch_conversation: conversation,
          conversation: conversation,
          remindable: conversation,
          status: :processing,
          scheduled_at: 5.minutes.ago,
          body: 'Wait for business hours'
        )

        expect do
          described_class.new(reminder: touch).perform
        end.not_to(change { conversation.messages.outgoing.count })

        touch.reload
        expect(touch).to be_pending
        expect(touch.scheduled_at).to be_between(
          Time.zone.parse('2026-05-04 09:00:00 UTC'),
          Time.zone.parse('2026-05-04 09:30:00 UTC')
        ).inclusive
        expect(touch.metadata).to include('rescheduled_by_working_hours' => true, 'working_hours_reschedule_reason' => 'outside_working_hours')
      end
    end

    it 'cancels an automation touch instead of sending or rescheduling when a same-contact campaign is blocking' do
      account = create(:account)
      inbox = create(:inbox, account: account, working_hours_enabled: false)
      contact = create(:contact, account: account)
      contact_inbox = create(:contact_inbox, contact: contact, inbox: inbox)
      conversation = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      campaign = create(:campaign, account: account, inbox: inbox)
      create(:campaign_delivery, campaign: campaign, account: account, inbox: inbox, contact: contact, status: :pending)
      touch = create(
        :reminder,
        account: account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        body: 'Automation follow-up',
        metadata: { 'touch_source' => 'automation', 'automation_rule_id' => 123 }
      )

      expect do
        described_class.new(reminder: touch).perform
      end.not_to(change { conversation.messages.outgoing.count })

      expect(touch.reload).to be_cancelled
      expect(touch.last_error).to eq('отменен из-за рассылки')
      expect(touch.metadata).to include('cancelled_via' => 'campaign_conflict_policy', 'campaign_conflict_campaign_id' => campaign.id)
    end

    it 'executes a WhatsApp channel_template touch and stores template delivery metadata' do
      account = create(:account)
      whatsapp_channel = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false)
      inbox = whatsapp_channel.inbox
      contact = create(:contact, :with_phone_number, account: account)
      contact_inbox = create(:contact_inbox, contact: contact, inbox: inbox, source_id: contact.phone_number.delete('+'))
      conversation = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      template_params = {
        name: 'sample_shipping_confirmation',
        language: 'en_US',
        namespace: '23423423_2342423_324234234_2343224',
        processed_params: { '1' => '2' }
      }
      touch = create(
        :reminder,
        account: account,
        touch_conversation: conversation,
        conversation: conversation,
        remindable: conversation,
        status: :processing,
        content_kind: :channel_template,
        body: nil,
        template_params: template_params
      )

      described_class.new(reminder: touch).perform

      message = conversation.messages.outgoing.last
      expect(touch.reload).to be_completed
      expect(message.additional_attributes['template_params']).to include('name' => 'sample_shipping_confirmation')
      expect(message.additional_attributes['delivery_policy']).to include('delivery_mode' => 'channel_template', 'requires_template' => true)
    end

    context 'when a channel template uses appointment fields' do
      let(:account) { create(:account, limits: { non_web_inboxes: 10 }) }
      let(:whatsapp_channel) do
        create(
          :channel_whatsapp,
          account: account,
          provider: 'whatsapp_cloud',
          sync_templates: false,
          validate_provider_config: false
        )
      end
      let(:contact) { create(:contact, :with_phone_number, account: account) }
      let(:contact_inbox) do
        create(:contact_inbox, contact: contact, inbox: whatsapp_channel.inbox, source_id: contact.phone_number.delete('+'))
      end
      let(:conversation) do
        create(
          :conversation,
          account: account,
          inbox: whatsapp_channel.inbox,
          contact: contact,
          contact_inbox: contact_inbox
        )
      end
      let(:resource) { create(:scheduling_resource, account: account, timezone: 'Asia/Almaty') }
      let(:appointment) do
        create(
          :scheduling_appointment,
          account: account,
          resource: resource,
          contact: contact,
          conversation: nil,
          starts_at: Time.utc(2026, 7, 13, 4, 5),
          ends_at: Time.utc(2026, 7, 13, 4, 35)
        )
      end
      let(:second_param) { '[Время](field://appointment.start_time)' }
      let(:appointment_reminder) do
        create(
          :reminder,
          account: account,
          conversation: conversation,
          target_conversation: conversation,
          target_inbox: whatsapp_channel.inbox,
          target_contact: contact,
          target_contact_inbox: contact_inbox,
          remindable: appointment,
          status: :processing,
          content_kind: :channel_template,
          body: nil,
          template_params: {
            name: 'appointment_scheduled_confirmation',
            language: 'ru',
            processed_params: {
              body: {
                '1' => '[Дата](field://appointment.start_date)',
                '2' => second_param,
                '3' => '14:00'
              }
            }
          }
        )
      end

      before do
        account.enable_features!('scheduling')
        whatsapp_channel.update!(
          message_templates: [
            {
              'name' => 'appointment_scheduled_confirmation',
              'language' => 'ru',
              'status' => 'APPROVED',
              'parameter_format' => 'POSITIONAL',
              'components' => [
                { 'type' => 'BODY', 'text' => 'Запись {{1}} в {{2}}, результат до {{3}}' },
                { 'type' => 'BUTTONS', 'buttons' => [{ 'type' => 'QUICK_REPLY', 'text' => 'Подтвердить' }] }
              ]
            }
          ]
        )
      end

      it 'renders the template params without appointment conversation context' do
        described_class.new(reminder: appointment_reminder).perform

        message = conversation.messages.outgoing.last
        expect(message.additional_attributes.dig('template_params', 'processed_params', 'body')).to eq(
          '1' => '13.07.2026',
          '2' => '09:05',
          '3' => '14:00'
        )

        _, _, _, meta_components = Whatsapp::TemplateProcessorService.new(
          channel: whatsapp_channel,
          template_params: message.additional_attributes['template_params'],
          message: message
        ).call
        expect(meta_components.dig(0, :parameters).pluck(:text)).to eq(['13.07.2026', '09:05', '14:00'])
      end

      it 'renders both date and time from the linked visit after a concurrent move' do
        create(:scheduling_appointment, account: account, contact: contact, conversation: conversation,
                                        starts_at: Time.utc(2026, 7, 15, 8, 30), ends_at: Time.utc(2026, 7, 15, 9))
        allow(Reminders::ExecutionLockService).to receive(:new).and_wrap_original do |original, **args|
          appointment.update_columns(starts_at: Time.utc(2026, 7, 14, 7, 30), # rubocop:disable Rails/SkipsModelValidations
                                     ends_at: Time.utc(2026, 7, 14, 8))
          original.call(**args)
        end

        described_class.new(reminder: appointment_reminder).perform

        message = conversation.messages.outgoing.sole
        expect(message.additional_attributes.dig('template_params', 'processed_params', 'body')).to eq(
          '1' => '14.07.2026', '2' => '12:30', '3' => '14:00'
        )
      end

      it 'materializes an exact confirmation token and confirms the linked appointment idempotently' do
        travel_to(Time.utc(2026, 7, 12, 10, 0)) do
          appointment_reminder.update!(response_action: 'confirm_appointment', response_button_index: 0)

          described_class.new(reminder: appointment_reminder).perform

          message = conversation.messages.outgoing.last
          request = appointment_reminder.reload.confirmation_request
          template_params = message.additional_attributes['template_params']
          _, _, _, meta_components = Whatsapp::TemplateProcessorService.new(
            channel: whatsapp_channel,
            template_params: template_params,
            message: message
          ).call
          button_component = meta_components.find { |component| component[:type] == 'button' }

          expect(request).to be_present
          expect(request.delivery_message).to eq(message)
          expect(message.content_attributes).to include('confirmation_request_id' => request.id)
          expect(button_component.dig(:parameters, 0)).to eq(
            type: 'payload',
            payload: "confirmation:#{request.token}:confirmed"
          )

          2.times do
            Confirmations::ResolveService.new(
              account: account,
              confirmation_request: request,
              decision: 'confirmed',
              source: 'button'
            ).perform
          end

          expect(appointment.reload.status).to eq('confirmed')
          expect(request.reload).to be_confirmed
          expect(request.resolution_metadata).to include('response_action_outcome' => 'appointment_confirmed')
        end
      end

      it 'sends a separate patient confirmation to its own number and resolves it only from that conversation', :aggregate_failures do
        travel_to(Time.utc(2026, 7, 12, 10, 0)) do
          patient = create(:contact, account: account, name: 'Relative', phone_number: nil)
          appointment.update!(patient_contact: patient, client_name: 'Relative Patient', conversation: conversation)
          appointment_reminder.update!(response_action: 'confirm_appointment', response_button_index: 0)
          expect(appointment_reminder.reload.target_contact_id).to eq(contact.id)
          patient.update!(phone_number: '+77000000002')

          expect { described_class.new(reminder: appointment_reminder).perform }.not_to(change { conversation.messages.outgoing.count })

          own_contact_inbox = patient.contact_inboxes.find_by!(inbox: whatsapp_channel.inbox)
          request = appointment_reminder.reload.confirmation_request
          own_conversation = request.conversation
          expect(own_contact_inbox.source_id).to eq('77000000002')
          expect(own_conversation).to have_attributes(contact_id: patient.id, contact_inbox_id: own_contact_inbox.id)
          expect(request).to have_attributes(contact_id: patient.id, delivery_message: own_conversation.messages.outgoing.sole)
          expect(appointment_reminder).to have_attributes(target_contact_id: patient.id, target_conversation_id: own_conversation.id)
          expect(appointment.reload).to have_attributes(contact_id: contact.id, conversation_id: conversation.id)

          owner_text = create(:message, account: account, inbox: whatsapp_channel.inbox, conversation: conversation, sender: contact,
                                        message_type: :incoming, content: 'Подтвердить')
          expect(Confirmations::WhatsappReplyResolver.new(account: account, conversation: conversation, message: owner_text).perform)
            .to include(handled: false)
          expect(request.reload).to be_pending

          reply = create(:message, account: account, inbox: whatsapp_channel.inbox, conversation: own_conversation, sender: patient,
                                   message_type: :incoming, content: 'Подтвердить',
                                   content_attributes: { 'interactive_reply_id' => "confirmation:#{request.token}:confirmed" })
          expect(Confirmations::WhatsappReplyResolver.new(account: account, conversation: own_conversation, message: reply).perform)
            .to include(handled: true, confirmation_request_id: request.id)
          expect(appointment.reload.status).to eq('confirmed')
        end
      end

      context 'when a rendered required param is blank' do
        let(:second_param) { '[Пусто](field://appointment.custom_attributes.unknown)' }

        it 'fails before message materialization' do
          expect do
            described_class.new(reminder: appointment_reminder).perform
          end.to raise_error(ArgumentError, /Template params missing required values: body.2/)

          expect(appointment_reminder.reload).to be_failed
          expect(conversation.messages.outgoing.count).to eq(0)
        end
      end
    end

    it 'fails a touch whose channel has no outbound send service instead of silently not delivering' do
      account = create(:account)
      allow_any_instance_of(Channel::Voice).to receive(:provision_twilio_on_create)
      voice_inbox = create(:channel_voice, account: account).inbox
      contact = create(:contact, account: account)
      voice_conversation = create(:conversation, account: account, inbox: voice_inbox, contact: contact)
      reminder = build(:reminder, account: account, conversation: voice_conversation, remindable: voice_conversation,
                                  body: 'Should not silently fail')

      expect do
        described_class.new(reminder: reminder).perform
      end.to raise_error(ArgumentError, /does not support outbound message delivery/)
    end
  end
end
