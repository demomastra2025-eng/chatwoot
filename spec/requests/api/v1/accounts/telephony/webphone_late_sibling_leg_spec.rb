require 'rails_helper'

# The browsers of one Beeline call report their legs one after another. An
# operator may take the call before the browser of another operator has
# reported its own leg: that leg joins the group of a call somebody already
# owns, so it is closed at once and rings nowhere. A caller who dials again
# after the first call is over is a new call and still rings.
RSpec.describe 'Telephony webphone leg reported after the call was taken', type: :request do
  include_context 'with three Beeline operator browsers'

  def claim!(index, leg)
    Telephony::OperatorCallClaimService.new(account: account, user: operators[index], call_ref: leg.external_call_ref).perform
  end

  def answer!(index, leg)
    Telephony::OperatorCallAnsweredService.new(account: account, user: operators[index], call_ref: leg.external_call_ref).perform
  end

  def end_call!(index, leg, status)
    Telephony::OperatorCallRejectService.new(
      account: account, user: operators[index], call_ref: leg.external_call_ref, status: status
    ).perform
  end

  def have_broadcast_incoming(leg, to: anything)
    have_received(:broadcast).with(to, hash_including(event: 'voice_call.incoming', data: hash_including(call_sid: leg.external_call_ref)))
  end

  def have_broadcast_claimed(leg, to:)
    have_received(:broadcast).with(to, hash_including(event: 'voice_call.claimed', data: hash_including(callSid: leg.external_call_ref)))
  end

  let(:first_leg) { leg_session(profiles[0], 'sip-call-id-0') }

  shared_examples 'a leg that joins a call somebody owns' do
    it 'closes the new leg at once as answered by another operator' do
      report_leg(profiles[1], 'sip-call-id-1', physical_call_id: 'phys-owned-call')

      expect(leg_session(profiles[1], 'sip-call-id-1')).to have_attributes(status: 'no_answer', end_reason: 'answered_by_other_operator')
    end

    it 'rings nobody for the new leg and tells only its operator that the call was taken' do
      report_leg(profiles[1], 'sip-call-id-1', physical_call_id: 'phys-owned-call')
      late = leg_session(profiles[1], 'sip-call-id-1')

      expect(ActionCable.server).not_to have_broadcast_incoming(late)
      expect(ActionCable.server).to have_broadcast_claimed(late, to: operators[1].pubsub_token)
      expect(ActionCable.server).not_to have_broadcast_claimed(late, to: operators[0].pubsub_token)
    end

    it 'answers the browser that reported the leg with the closed leg' do
      report_leg(profiles[1], 'sip-call-id-1', physical_call_id: 'phys-owned-call')

      expect(response.parsed_body['payload']).to include(
        'call_ref' => leg_session(profiles[1], 'sip-call-id-1').external_call_ref, 'status' => 'no_answer',
        'logical_call_key' => logical_key(first_leg)
      )
    end

    it 'keeps the leg of the operator who owns the call and its group' do
      report_leg(profiles[1], 'sip-call-id-1', physical_call_id: 'phys-owned-call')
      late = leg_session(profiles[1], 'sip-call-id-1')

      expect(first_leg.reload.status).to eq(owner_status)
      expect(first_leg.end_reason).to be_nil
      expect(first_leg.metadata.dig('operator_claim', 'user_id')).to eq(operators[0].id)
      expect(logical_key(late)).to eq(logical_key(first_leg))
      expect(first_leg.logical_group_sessions).to contain_exactly(first_leg, late)
    end

    it 'closes the legs of every operator who reports late' do
      report_leg(profiles[1], 'sip-call-id-1', physical_call_id: 'phys-owned-call')
      report_leg(profiles[2], 'sip-call-id-2', physical_call_id: 'phys-owned-call')

      expect(%w[sip-call-id-1 sip-call-id-2].map { |id| leg_session(profiles[id[-1].to_i], id).status }).to all(eq('no_answer'))
      expect(ActionCable.server).not_to have_broadcast_incoming(leg_session(profiles[2], 'sip-call-id-2'))
    end

    it 'changes nothing when the browser reports the same leg again' do
      report_leg(profiles[1], 'sip-call-id-1', physical_call_id: 'phys-owned-call')
      late = leg_session(profiles[1], 'sip-call-id-1')

      expect do
        report_leg(profiles[1], 'sip-call-id-1', physical_call_id: 'phys-owned-call')
      end.not_to(change { [account.telephony_call_sessions.count, late.reload.status, late.end_reason] })
      expect(response.parsed_body['payload']).to include('call_ref' => late.external_call_ref, 'status' => 'no_answer')
      expect(ActionCable.server).not_to have_broadcast_incoming(late)
      expect(ActionCable.server).to have_broadcast_claimed(late, to: operators[1].pubsub_token).once
      expect(first_leg.reload.status).to eq(owner_status)
    end

    it 'keeps the closed leg closed when the claim is replayed' do
      report_leg(profiles[1], 'sip-call-id-1', physical_call_id: 'phys-owned-call')

      expect(claim!(0, first_leg)).to include(claimed: true, user_id: operators[0].id)

      expect(leg_session(profiles[1], 'sip-call-id-1').status).to eq('no_answer')
      expect(first_leg.reload.status).to eq(owner_status)
    end

    it 'does not let the operator of the closed leg take the call' do
      report_leg(profiles[1], 'sip-call-id-1', physical_call_id: 'phys-owned-call')

      expect { claim!(1, leg_session(profiles[1], 'sip-call-id-1')) }.to raise_error(Telephony::Error) { |error|
        expect(error.code).to eq('CALL_NOT_CLAIMABLE')
      }
    end
  end

  context 'when the first operator claimed the call' do
    let(:owner_status) { 'connecting' }

    before do
      report_leg(profiles[0], 'sip-call-id-0', physical_call_id: 'phys-owned-call')
      claim!(0, first_leg)
    end

    it_behaves_like 'a leg that joins a call somebody owns'
  end

  context 'when the first operator answered the call' do
    let(:owner_status) { 'in_progress' }

    before do
      report_leg(profiles[0], 'sip-call-id-0', physical_call_id: 'phys-owned-call')
      claim!(0, first_leg)
      answer!(0, first_leg)
    end

    it_behaves_like 'a leg that joins a call somebody owns'
  end

  context 'when the operator who claimed the call holds a leg that is not the oldest one' do
    it 'closes the new leg as well' do
      report_leg(profiles[0], 'sip-call-id-0', physical_call_id: 'phys-owned-call')
      report_leg(profiles[1], 'sip-call-id-1', physical_call_id: 'phys-owned-call')
      claim!(1, leg_session(profiles[1], 'sip-call-id-1'))

      report_leg(profiles[2], 'sip-call-id-2', physical_call_id: 'phys-owned-call')

      expect(leg_session(profiles[2], 'sip-call-id-2').status).to eq('no_answer')
      expect(leg_session(profiles[1], 'sip-call-id-1').status).to eq('connecting')
      expect(leg_session(profiles[0], 'sip-call-id-0').status).to eq('no_answer')
    end
  end

  context 'when the claim of a non-oldest leg is committed but its own closer has not run yet' do
    # The claim is copied onto the oldest leg (the fence) as well as the
    # claimer's leg. A late report that is admitted in this window must close
    # only itself, whichever of the two it finds as the owner.
    let(:claimer_leg) { leg_session(profiles[1], 'sip-call-id-1') }

    before do
      report_leg(profiles[0], 'sip-call-id-0', physical_call_id: 'phys-owned-call')
      report_leg(profiles[1], 'sip-call-id-1', physical_call_id: 'phys-owned-call')
      allow_any_instance_of(Telephony::OperatorCallClaimService).to receive(:close_sibling_legs!) # rubocop:disable RSpec/AnyInstance
      claim!(1, claimer_leg)
      report_leg(profiles[2], 'sip-call-id-2', physical_call_id: 'phys-owned-call')
    end

    it 'closes only the late leg and keeps the claimer leg open' do
      expect(leg_session(profiles[2], 'sip-call-id-2')).to have_attributes(status: 'no_answer', end_reason: 'answered_by_other_operator')
      expect(claimer_leg.reload.status).to eq('connecting')
      expect(claimer_leg.end_reason).to be_nil
    end

    it 'leaves the claimer able to answer once its own closer has run' do
      Telephony::SiblingLegCloser.new(call_session: claimer_leg.reload).perform

      expect(leg_session(profiles[0], 'sip-call-id-0').status).to eq('no_answer')
      expect(claimer_leg.reload.status).to eq('connecting')
      expect { answer!(1, claimer_leg) }.not_to raise_error
      expect(claimer_leg.reload).to have_attributes(status: 'in_progress')
      expect(claimer_leg.answered_at).to be_present
    end
  end

  # An operator who is busy on another call gets a reject (target_operator_busy)
  # as the routing decision for his leg. The leg is as late as any other.
  describe 'a late leg of an operator who is busy on another call' do
    let(:busy_leg) { leg_session(profiles[1], 'sip-call-id-1') }

    before do
      report_leg(profiles[1], 'other-call', from: '+70000000777')
      claim!(1, leg_session(profiles[1], 'other-call'))
      report_leg(profiles[0], 'sip-call-id-0', physical_call_id: 'phys-owned-call')
      claim!(0, first_leg)
    end

    shared_examples 'a busy operator whose late leg is closed' do
      before { report_leg(profiles[1], 'sip-call-id-1', physical_call_id: 'phys-owned-call') }

      it 'was refused as busy by routing and closed as answered by another operator' do
        expect(busy_leg.metadata.dig('metadata', 'route_reason')).to eq('target_operator_busy')
        expect(busy_leg).to have_attributes(status: 'no_answer', end_reason: 'answered_by_other_operator')
      end

      it 'gives the browser the closed leg and rings nobody' do
        expect(response.parsed_body['payload']).to include('call_ref' => busy_leg.external_call_ref, 'status' => 'no_answer')
        expect(ActionCable.server).not_to have_broadcast_incoming(busy_leg)
        expect(ActionCable.server).to have_broadcast_claimed(busy_leg, to: operators[1].pubsub_token)
      end

      it 'leaves the owner of the call and the other call of the busy operator alone' do
        expect(first_leg.reload.status).to eq(owner_status)
        expect(leg_session(profiles[1], 'other-call').status).to eq('connecting')
      end

      it 'changes nothing when the browser reports the leg again' do
        expect { report_leg(profiles[1], 'sip-call-id-1', physical_call_id: 'phys-owned-call') }.not_to(
          change { [account.telephony_call_sessions.count, busy_leg.reload.status] }
        )
        expect(ActionCable.server).to have_broadcast_claimed(busy_leg, to: operators[1].pubsub_token).once
      end
    end

    context 'when the other operator claimed the call' do
      let(:owner_status) { 'connecting' }

      it_behaves_like 'a busy operator whose late leg is closed'
    end

    context 'when the other operator answered the call' do
      let(:owner_status) { 'in_progress' }

      before { answer!(0, first_leg) }

      it_behaves_like 'a busy operator whose late leg is closed'
    end
  end

  # The routing decision of a report is taken before the claim of the same
  # operator commits (the claim does not wait for the intake lock). The leg of
  # the claimer must not be closed by the report that races his claim.
  context 'when the claimer own report is admitted while his claim commits' do
    let(:claimer_leg) { leg_session(profiles[1], 'sip-call-id-1') }

    let(:decisions) { [] }

    before do
      report_leg(profiles[0], 'sip-call-id-0')
      report_leg(profiles[1], 'sip-call-id-1')
      allow_any_instance_of(Telephony::OperatorCallClaimService).to receive(:close_sibling_legs!) # rubocop:disable RSpec/AnyInstance
      claimed = false
      # rubocop:disable RSpec/AnyInstance
      allow_any_instance_of(Telephony::WebphoneService).to receive(:perform_browser_sip_incoming_route).and_wrap_original do |original, *args|
        original.call(*args).tap do |decision|
          next if claimed

          claimed = true
          decisions << decision[:action]
          claim!(1, claimer_leg)
        end
      end
      # rubocop:enable RSpec/AnyInstance
      report_leg(profiles[1], 'sip-call-id-1')
    end

    it 'keeps the leg of the claimer open and gives its browser a live status' do
      expect(decisions).to eq(['operator'])
      expect(claimer_leg.reload).to have_attributes(status: 'connecting', end_reason: nil)
      expect(response.parsed_body['payload']['status']).not_to eq('no_answer')
      expect(claimer_leg.metadata.dig('operator_claim', 'user_id')).to eq(operators[1].id)
    end

    it 'leaves the claimer able to answer once his own closer has run' do
      Telephony::SiblingLegCloser.new(call_session: claimer_leg.reload).perform

      expect(leg_session(profiles[0], 'sip-call-id-0').status).to eq('no_answer')
      expect { answer!(1, claimer_leg) }.not_to raise_error
      expect(claimer_leg.reload).to have_attributes(status: 'in_progress')
    end
  end

  context 'when nobody claimed the call yet' do
    it 'still rings every operator who reports' do
      report_leg(profiles[0], 'sip-call-id-0')
      report_leg(profiles[1], 'sip-call-id-1')

      late = leg_session(profiles[1], 'sip-call-id-1')
      expect(late.status).to eq('ringing')
      expect(ActionCable.server).to have_broadcast_incoming(late, to: operators[1].pubsub_token)
    end
  end

  describe 'a caller who dials again after the first call is over' do
    let(:redial) { leg_session(profiles[1], 'sip-call-id-redial') }

    shared_examples 'a new call that rings' do
      before { report_leg(profiles[1], 'sip-call-id-redial') }

      it 'rings as a call of its own' do
        expect(redial.status).to eq('ringing')
        expect(logical_key(redial)).not_to eq(logical_key(first_leg))
        expect(ActionCable.server).to have_broadcast_incoming(redial, to: operators[1].pubsub_token)
      end

      it 'can be taken by an operator' do
        expect(claim!(1, redial)).to include(claimed: true, user_id: operators[1].id)
      end
    end

    context 'when the first call was answered and completed' do
      before do
        report_leg(profiles[0], 'sip-call-id-0')
        claim!(0, first_leg)
        answer!(0, first_leg)
        end_call!(0, first_leg, 'completed')
      end

      it_behaves_like 'a new call that rings'
    end

    context 'when the operator who claimed the first call gave up' do
      before do
        report_leg(profiles[0], 'sip-call-id-0')
        claim!(0, first_leg)
        end_call!(0, first_leg, 'failed')
      end

      it_behaves_like 'a new call that rings'
    end

    context 'when nobody answered the first call' do
      before do
        report_leg(profiles[0], 'sip-call-id-0')
        end_call!(0, first_leg, 'no_answer')
      end

      it_behaves_like 'a new call that rings'
    end
  end

  describe 'Case #977 late ring-group leg arriving 44.8s after ring start and 807ms after answer' do
    let(:t0) { Time.zone.parse('2026-11-26 06:34:19 UTC') }
    let(:answered_at) { Time.zone.parse('2026-11-26 06:35:03.066 UTC') }
    let(:late_leg_at) { Time.zone.parse('2026-11-26 06:35:03.873 UTC') }
    let(:late_hangup_at) { Time.zone.parse('2026-11-26 06:35:03.989 UTC') }

    def report_initial_ring_group!
      travel_to(t0) do
        report_leg(profiles[0], 'call-51097')
        report_leg(profiles[1], 'call-51098')
        report_leg(profiles[2], 'call-51099')
      end
    end

    def answer_winning_leg!
      travel_to(answered_at) do
        claim!(2, leg_session(profiles[2], 'call-51099'))
        answer!(2, leg_session(profiles[2], 'call-51099'))
      end
    end

    def assert_case977_reconciled!(late_leg, winner)
      expect(late_leg.reload).to have_attributes(status: 'no_answer', end_reason: 'answered_by_other_operator', duration_seconds: 0)
      expect(logical_key(late_leg)).to eq(logical_key(winner.reload))
      assert_case977_chat!(winner.conversation.reload)
      assert_case977_report_and_history!
    end

    def assert_case977_chat!(conv)
      expect(Telephony::MissedCallCallbackTracker.waiting_for_callback?(conv)).to be(false)
      expect(conv.additional_attributes['last_missed_call_ref']).to be_nil
      expect(conv.messages.voice_calls.map { |m| m.content_attributes.dig('data', 'status') }).to eq(['completed'])
    end

    def assert_case977_report_and_history!
      report = Reports::CallsQuery.new(account: account, params: { from: t0.beginning_of_day.iso8601, to: (t0 + 1.hour).iso8601 }).perform
      expect(report[:summary]).to include(logical_call_count: 1, answered_count: 1, unanswered_count: 0)
      missed = Telephony::LogicalCallHistoryQuery.new(relation: account.telephony_call_sessions, limit: 20, status: 'no_answer').call
      expect(missed).to be_empty
    end

    it 'keeps the +807ms heuristic leg ringing without SIP decline and reconciles it on +923ms no_answer with zero fake missed call' do
      report_initial_ring_group!
      answer_winning_leg!
      winner = leg_session(profiles[2], 'call-51099')

      travel_to(late_leg_at) { report_leg(profiles[1], 'call-51102') }
      late_leg = leg_session(profiles[1], 'call-51102')

      expect(response.parsed_body['payload']).to include('call_ref' => late_leg.external_call_ref, 'status' => 'ringing')
      expect(late_leg).to have_attributes(status: 'ringing', end_reason: nil)
      expect(logical_key(late_leg)).not_to eq(logical_key(winner))

      reject_redial!(1, late_leg, at: late_hangup_at)
      ingest_delayed_completion!(
        winner, arrived_at: answered_at + 10.seconds, actual_ended_at: answered_at + 10.seconds, event_key: 'case-977-winner-done'
      )

      assert_case977_reconciled!(late_leg, winner)
    end

    it 'reconciles an ungrouped late leg ending with remote_hangup while the sibling call is active' do
      report_initial_ring_group!
      travel_to(answered_at - 0.5.seconds) { report_leg(profiles[1], 'call-51102-pre') }
      answer_winning_leg!
      winner = leg_session(profiles[2], 'call-51099')
      late_leg = leg_session(profiles[1], 'call-51102-pre')

      travel_to(late_hangup_at) do
        Telephony::OperatorCallRejectService.new(
          account: account, user: operators[1], call_ref: late_leg.external_call_ref,
          status: 'no_answer', reason: 'remote_hangup'
        ).perform
      end

      expect(late_leg.reload).to have_attributes(status: 'no_answer', end_reason: 'answered_by_other_operator')
      expect(logical_key(late_leg)).to eq(logical_key(winner))
      conversation = winner.reload.conversation
      expect(Telephony::MissedCallCallbackTracker.waiting_for_callback?(conversation)).to be(false)
      expect(conversation.additional_attributes['last_missed_call_ref']).to be_nil
      missed_cards = conversation.messages.voice_calls.select { |m| m.content_attributes.dig('data', 'status') == 'no_answer' }
      expect(missed_cards).to be_empty
    end

    it 'still creates a missed call card and sets waiting_for_callback for a genuine missed call after hangup' do
      report_initial_ring_group!
      answer_winning_leg!
      winner = leg_session(profiles[2], 'call-51099')
      travel_to(Time.zone.parse('2026-11-26 06:38:38.545 UTC')) { end_call!(2, winner, 'completed') }

      travel_to(Time.zone.parse('2026-11-26 06:40:38 UTC')) do
        report_leg(profiles[1], 'call-real-missed')
        missed_leg = leg_session(profiles[1], 'call-real-missed')
        Telephony::OperatorCallRejectService.new(
          account: account, user: operators[1], call_ref: missed_leg.external_call_ref,
          status: 'no_answer', reason: 'remote_hangup'
        ).perform

        expect(missed_leg.reload.end_reason).to eq('remote_hangup')
        conversation = winner.reload.conversation
        expect(Telephony::MissedCallCallbackTracker.waiting_for_callback?(conversation)).to be(true)
        expect(conversation.additional_attributes['last_missed_call_ref']).to eq(missed_leg.external_call_ref)
      end
    end

    it 'still creates exactly one missed call card and sets waiting_for_callback when all ring-group legs go unanswered' do
      report_initial_ring_group!
      travel_to(t0 + 25.seconds) do
        [['call-51097', 0], ['call-51098', 1], ['call-51099', 2]].each do |call_id, idx|
          leg = leg_session(profiles[idx], call_id)
          Telephony::OperatorCallRejectService.new(
            account: account, user: operators[idx], call_ref: leg.external_call_ref,
            status: 'no_answer', reason: 'remote_hangup'
          ).perform
        end
      end

      conversation = leg_session(profiles[0], 'call-51097').reload.conversation
      expect(conversation).to be_present
      expect(Telephony::MissedCallCallbackTracker.waiting_for_callback?(conversation)).to be(true)
      expect(conversation.messages.voice_calls.count).to eq(1)
    end

    it 'preserves a redial arriving at +38s after answer when the first call ended at +36s and its hangup arrives at +39s (QA R1 P1 #1)' do
      report_initial_ring_group!
      answer_winning_leg!
      winner = leg_session(profiles[2], 'call-51099')

      # New redial arrives at +38s after answer while first call's completed event has not yet arrived
      travel_to(answered_at + 38.seconds) { report_leg(profiles[1], 'call-redial-38s') }
      redial = leg_session(profiles[1], 'call-redial-38s')

      expect(redial).to have_attributes(status: 'ringing', end_reason: nil)
      expect(logical_key(redial)).not_to eq(logical_key(winner))
      expect(ActionCable.server).to have_broadcast_incoming(redial, to: operators[1].pubsub_token)

      # Delayed hangup for the first call arrives at +39s (with actual call end at +36s)
      travel_to(answered_at + 39.seconds) do
        Telephony::EventsIngestionService.new(
          payload: {
            event_key: 'delayed-hangup-51099', account_id: account.id, call_ref: winner.external_call_ref,
            provider: 'beeline', event: 'session_completed', status: 'completed', direction: 'inbound',
            occurred_at: (answered_at + 36.seconds).iso8601(3), ended_at: (answered_at + 36.seconds).iso8601(3)
          }
        ).perform
      end

      # Redial goes unanswered at +45s: genuine missed call card, callback flag, and report row preserved
      travel_to(answered_at + 45.seconds) do
        Telephony::OperatorCallRejectService.new(
          account: account, user: operators[1], call_ref: redial.external_call_ref,
          status: 'no_answer', reason: 'remote_hangup'
        ).perform
      end

      expect(redial.reload).to have_attributes(status: 'no_answer', end_reason: 'remote_hangup')
      conversation = redial.conversation.reload
      expect(Telephony::MissedCallCallbackTracker.waiting_for_callback?(conversation)).to be(true)
      expect(conversation.additional_attributes['last_missed_call_ref']).to eq(redial.external_call_ref)
      missed_cards = conversation.messages.voice_calls.select { |m| m.content_attributes.dig('data', 'status') == 'no_answer' }
      expect(missed_cards.size).to eq(1)
    end

    it 'cleans up fake no_answer card, group, and last_missed_call_ref when answer arrives 2s after no_answer at +0.2s (QA R1 P1 #2)' do
      report_initial_ring_group!
      winner = leg_session(profiles[2], 'call-51099')

      # Separate-group late leg arrives before winner is claimed/answered (after 20s ringing window)
      travel_to(answered_at - 0.5.seconds) { report_leg(profiles[1], 'call-51102-out-of-order') }
      late_leg = leg_session(profiles[1], 'call-51102-out-of-order')
      expect(logical_key(late_leg)).not_to eq(logical_key(winner))

      # Operator claims at actual answer time, but answer event is delayed by 2s; late leg terminates at +0.2s first
      travel_to(answered_at) { claim!(2, winner) }
      travel_to(answered_at + 0.2.seconds) do
        Telephony::OperatorCallRejectService.new(
          account: account, user: operators[1], call_ref: late_leg.external_call_ref,
          status: 'no_answer', reason: 'remote_hangup'
        ).perform
      end

      conversation = late_leg.reload.conversation.reload
      expect(conversation.additional_attributes['last_missed_call_ref']).to eq(late_leg.external_call_ref)

      # Delayed answer event arrives 2s after actual answer
      travel_to(answered_at + 2.seconds) do
        Telephony::OperatorCallAnsweredService.new(
          account: account, user: operators[2], call_ref: winner.external_call_ref,
          answered_at: answered_at
        ).perform
      end

      expect(late_leg.reload).to have_attributes(status: 'no_answer', end_reason: 'answered_by_other_operator')
      expect(logical_key(late_leg)).to eq(logical_key(winner.reload))
      conversation.reload
      expect(Telephony::MissedCallCallbackTracker.waiting_for_callback?(conversation)).to be(false)
      expect(conversation.additional_attributes).not_to include('last_missed_call_ref', 'last_missed_call_at')
      missed_cards = conversation.messages.voice_calls.select { |m| m.content_attributes.dig('data', 'status') == 'no_answer' }
      expect(missed_cards).to be_empty
    end

    def ingest_delayed_completion!(winner, arrived_at:, actual_ended_at:, event_key:, with_usec: false)
      travel_to(arrived_at, with_usec: with_usec) do
        Telephony::EventsIngestionService.new(
          payload: {
            event_key: event_key, account_id: account.id, call_ref: winner.external_call_ref,
            provider: 'beeline', event: 'session_completed', status: 'completed', direction: 'inbound',
            occurred_at: actual_ended_at.iso8601(3), ended_at: actual_ended_at.iso8601(3)
          }
        ).perform
      end
    end

    def reject_redial!(operator_index, leg, at:, with_usec: false)
      travel_to(at, with_usec: with_usec) do
        Telephony::OperatorCallRejectService.new(
          account: account, user: operators[operator_index], call_ref: leg.external_call_ref,
          status: 'no_answer', reason: 'remote_hangup'
        ).perform
      end
    end

    def assert_preserved_missed_redial!(redial, winner)
      assert_missed_redial_session_and_callback!(redial, winner)
      assert_missed_redial_report_and_history!(redial)
    end

    def assert_missed_redial_session_and_callback!(redial, winner)
      expect(redial.reload).to have_attributes(status: 'no_answer', end_reason: 'remote_hangup')
      expect(logical_key(redial)).not_to eq(logical_key(winner.reload))
      assert_missed_redial_conversation!(redial.conversation.reload, redial.external_call_ref)
    end

    def assert_missed_redial_conversation!(conv, call_ref)
      expect(Telephony::MissedCallCallbackTracker.waiting_for_callback?(conv)).to be(true)
      expect(conv.additional_attributes['last_missed_call_ref']).to eq(call_ref)
      missed_cards = conv.messages.voice_calls.select { |m| m.content_attributes.dig('data', 'status') == 'no_answer' }
      expect(missed_cards.size).to eq(1)
    end

    def assert_missed_redial_report_and_history!(redial)
      report = Reports::CallsQuery.new(
        account: account, params: { from: t0.beginning_of_day.iso8601, to: (t0 + 1.hour).iso8601 }
      ).perform
      expect(report[:summary]).to include(logical_call_count: 2, answered_count: 1, unanswered_count: 1)

      missed_history = Telephony::LogicalCallHistoryQuery.new(
        relation: account.telephony_call_sessions, limit: 20, status: 'no_answer'
      ).call
      expect(missed_history.map(&:id)).to eq([redial.id])
    end

    it 'preserves a short redial at +10s when Call 1 ended at +8s and delayed hangup arrives at +11s (QA R2 P1 #1)' do
      extra_profiles = Array.new(2) do |idx|
        op = create(:user, account: account, role: :agent)
        create(:inbox_member, inbox: channel.inbox, user: op)
        ext = (1004 + idx).to_s
        profile = create(
          :telephony_sip_profile, account: account, inbox: channel.inbox, user: op, provider_connection: connection,
                                  internal_extension: ext, sip_username: ext, sip_password: 'test-only-password',
                                  sip_host: 'cloudpbx.beeline.kz', agent_ref: "beeline-profile-#{ext}",
                                  agent_aor: "sip:#{ext}@cloudpbx.beeline.kz", availability_mode: 'browser_webphone', status: 'active'
        )
        mark_sip_profile_registered!(profile)
        profile
      end

      travel_to(t0) do
        report_leg(profiles[0], 'call-51097')
        report_leg(profiles[1], 'call-51098')
        report_leg(profiles[2], 'call-51099')
        report_leg(extra_profiles[0], 'call-51100')
        report_leg(extra_profiles[1], 'call-51101')
      end
      answer_winning_leg!
      winner = leg_session(profiles[2], 'call-51099')

      travel_to(answered_at + 10.seconds) { report_leg(profiles[1], 'call-redial-10s') }
      redial = leg_session(profiles[1], 'call-redial-10s')

      expect(redial).to have_attributes(status: 'ringing', end_reason: nil)
      expect(logical_key(redial)).not_to eq(logical_key(winner))
      expect(ActionCable.server).to have_broadcast_incoming(redial, to: operators[1].pubsub_token)

      ingest_delayed_completion!(
        winner, arrived_at: answered_at + 11.seconds, actual_ended_at: answered_at + 8.seconds, event_key: 'delayed-hangup-r2-8s'
      )
      reject_redial!(1, redial, at: answered_at + 17.seconds)

      assert_preserved_missed_redial!(redial, winner)
    end

    it 'preserves a +10s redial that ends at +10.5s before Call 1 delayed hangup arrives at +11s' do
      report_initial_ring_group!
      answer_winning_leg!
      winner = leg_session(profiles[2], 'call-51099')

      travel_to(answered_at + 10.seconds) { report_leg(profiles[1], 'call-redial-10s-fast-end') }
      redial = leg_session(profiles[1], 'call-redial-10s-fast-end')
      expect(redial).to have_attributes(status: 'ringing', end_reason: nil)

      reject_redial!(1, redial, at: answered_at + 10.5.seconds)
      ingest_delayed_completion!(
        winner, arrived_at: answered_at + 11.seconds, actual_ended_at: answered_at + 8.seconds, event_key: 'delayed-hangup-r2-fast-end'
      )

      assert_preserved_missed_redial!(redial, winner)
    end

    def report_leg_with_physical_id(profile, call_id, physical_call_id:)
      post incoming_path,
           params: leg_params(profile, call_id).merge(physical_call_id: physical_call_id),
           headers: auth_headers(profile.user), as: :json
      expect(response).to have_http_status(:ok), "leg #{call_id} was refused: #{response.body}"
    end

    it 'keeps an ultra-short +2s redial ringing for operator answer and creates a real missed call on +7s hangup (QA R3 P1)' do
      report_initial_ring_group!
      answer_winning_leg!
      winner = leg_session(profiles[2], 'call-51099')

      travel_to(answered_at + 2.seconds) { report_leg(profiles[1], 'call-redial-2s') }
      redial = leg_session(profiles[1], 'call-redial-2s')
      expect(response.parsed_body['payload']).to include('call_ref' => redial.external_call_ref, 'status' => 'ringing')
      expect(redial).to have_attributes(status: 'ringing', end_reason: nil)
      expect(logical_key(redial)).not_to eq(logical_key(winner))
      expect(ActionCable.server).to have_broadcast_incoming(redial, to: operators[1].pubsub_token)

      ingest_delayed_completion!(
        winner, arrived_at: answered_at + 3.seconds, actual_ended_at: answered_at + 1.second, event_key: 'delayed-hangup-ultra-1s'
      )

      expect(redial.reload).to have_attributes(status: 'ringing', end_reason: nil, ended_at: nil)
      reject_redial!(1, redial, at: answered_at + 7.seconds)
      assert_preserved_missed_redial!(redial, winner)
    end

    it 'lets an operator answer a live +2s redial without physical_call_id before or after Call 1 delayed completion (QA R3 P1)' do
      report_initial_ring_group!
      answer_winning_leg!
      winner = leg_session(profiles[2], 'call-51099')

      travel_to(answered_at + 2.seconds) { report_leg(profiles[1], 'call-redial-2s-answer') }
      redial = leg_session(profiles[1], 'call-redial-2s-answer')
      expect(response.parsed_body['payload']).to include('call_ref' => redial.external_call_ref, 'status' => 'ringing')
      expect(logical_key(redial)).not_to eq(logical_key(winner))

      travel_to(answered_at + 2.5.seconds) do
        expect(claim!(1, redial)).to include(claimed: true, user_id: operators[1].id)
        answer!(1, redial)
      end

      ingest_delayed_completion!(
        winner, arrived_at: answered_at + 3.seconds, actual_ended_at: answered_at + 1.second, event_key: 'delayed-hangup-live-answer'
      )
      travel_to(answered_at + 12.seconds) { end_call!(1, redial.reload, 'completed') }

      expect(winner.reload.status).to eq('completed')
      expect(redial.reload.status).to eq('completed')
      expect(logical_key(redial)).not_to eq(logical_key(winner))
      report = Reports::CallsQuery.new(
        account: account, params: { from: t0.beginning_of_day.iso8601, to: (t0 + 1.hour).iso8601 }
      ).perform
      expect(report[:summary]).to include(logical_call_count: 2, answered_count: 2, unanswered_count: 0)
    end

    it 'retroactively detaches and re-ingests an ultra-short +2s redial whose no_answer arrived at +2.5s before Call 1 hangup at +3s' do
      report_initial_ring_group!
      answer_winning_leg!
      winner = leg_session(profiles[2], 'call-51099')

      travel_to(answered_at + 2.seconds) { report_leg(profiles[1], 'call-redial-2s-early-reject') }
      redial = leg_session(profiles[1], 'call-redial-2s-early-reject')
      expect(response.parsed_body['payload']).to include('call_ref' => redial.external_call_ref, 'status' => 'ringing')
      reject_redial!(1, redial, at: answered_at + 2.5.seconds)
      expect(redial.reload).to have_attributes(status: 'no_answer', end_reason: 'answered_by_other_operator', duration_seconds: 0)

      ingest_delayed_completion!(
        winner, arrived_at: answered_at + 3.seconds, actual_ended_at: answered_at + 1.second, event_key: 'delayed-hangup-ultra-early-reject'
      )

      assert_preserved_missed_redial!(redial, winner)
      expect(redial.reload.ended_at).to eq((answered_at + 2.5.seconds).change(usec: 0))
    end

    it 'immediately closes a confirmed matching physical_call_id late leg while keeping a conflicting physical_call_id ringing' do
      travel_to(t0) do
        report_leg_with_physical_id(profiles[0], 'call-phys-0', physical_call_id: 'phys-call-1')
        report_leg_with_physical_id(profiles[1], 'call-phys-1', physical_call_id: 'phys-call-1')
        report_leg_with_physical_id(profiles[2], 'call-phys-2', physical_call_id: 'phys-call-1')
      end
      winner = leg_session(profiles[2], 'call-phys-2')
      travel_to(answered_at) do
        claim!(2, winner)
        answer!(2, winner)
      end

      travel_to(answered_at + 6.seconds) { report_leg_with_physical_id(profiles[1], 'call-phys-late', physical_call_id: 'phys-call-1') }
      late_same = leg_session(profiles[1], 'call-phys-late')
      expect(late_same).to have_attributes(status: 'no_answer', end_reason: 'answered_by_other_operator')
      expect(logical_key(late_same)).to eq(logical_key(winner))

      travel_to(answered_at + 2.seconds) { report_leg_with_physical_id(profiles[1], 'call-phys-other', physical_call_id: 'phys-call-2') }
      other_call = leg_session(profiles[1], 'call-phys-other')
      expect(other_call).to have_attributes(status: 'ringing', end_reason: nil)
      expect(logical_key(other_call)).not_to eq(logical_key(winner))
    end

    it 'keeps a +2s repeating-profile redial ringing even when Call 1 was answered within SIBLING_LEG_WINDOW (< 20s)' do
      report_initial_ring_group!
      winner = leg_session(profiles[2], 'call-51099')
      travel_to(t0 + 2.seconds) do
        claim!(2, winner)
        answer!(2, winner)
      end

      travel_to(t0 + 4.seconds) { report_leg(profiles[1], 'call-short-redial-2s') }
      redial = leg_session(profiles[1], 'call-short-redial-2s')
      expect(response.parsed_body['payload']).to include('call_ref' => redial.external_call_ref, 'status' => 'ringing')
      expect(redial).to have_attributes(status: 'ringing', end_reason: nil)
      expect(logical_key(redial)).not_to eq(logical_key(winner))
      travel_to(t0 + 4.seconds) { expect(claim!(1, redial)).to include(claimed: true, user_id: operators[1].id) }
    end

    it 'destroys any stray ringing voice card created during the 116ms window of Case #977 once no_answer reconciles' do
      report_initial_ring_group!
      answer_winning_leg!
      winner = leg_session(profiles[2], 'call-51099')

      travel_to(late_leg_at) { report_leg(profiles[1], 'call-51102-ring-card') }
      late_leg = leg_session(profiles[1], 'call-51102-ring-card')
      travel_to(late_leg_at + 0.05.seconds) do
        Telephony::EventsIngestionService.new(
          payload: {
            event_key: 'route_lookup:call-51102-ring-card:session_started', account_id: account.id,
            call_ref: late_leg.external_call_ref, provider: 'beeline', event: 'session_started',
            status: 'ringing', direction: 'inbound', occurred_at: (late_leg_at + 0.05.seconds).iso8601(3)
          }
        ).perform
      end

      reject_redial!(1, late_leg, at: late_hangup_at)
      ingest_delayed_completion!(
        winner, arrived_at: answered_at + 10.seconds, actual_ended_at: answered_at + 10.seconds, event_key: 'case-977-ring-card-done'
      )

      assert_case977_reconciled!(late_leg, winner)
    end

    it 'keeps a +2s redial without physical_call_id ringing on a brand-new profile after fast +2s answer (QA R4 P1 #1)' do
      travel_to(t0) { report_leg(profiles[0], 'call-fast-0') }
      winner = leg_session(profiles[0], 'call-fast-0')
      fast_answer_at = t0 + 2.seconds
      travel_to(fast_answer_at) do
        claim!(0, winner)
        answer!(0, winner)
      end

      # Call 1 actually ended at +1s after answer (+3s from start), delayed hangup arrives at +3s after answer (+5s).
      # At +2s after answer (+4s from start), redial without physical_call_id arrives on brand-new profile[1].
      travel_to(fast_answer_at + 2.seconds) { report_leg(profiles[1], 'call-fast-redial-new-profile') }
      redial = leg_session(profiles[1], 'call-fast-redial-new-profile')

      expect(response.parsed_body['payload']).to include('call_ref' => redial.external_call_ref, 'status' => 'ringing')
      expect(redial).to have_attributes(status: 'ringing', end_reason: nil)
      expect(logical_key(redial)).not_to eq(logical_key(winner))
      expect(ActionCable.server).to have_broadcast_incoming(redial, to: operators[1].pubsub_token)

      # Brand-new operator answers before Call 1 delayed hangup arrives (HTTP 200, no 409)
      travel_to(fast_answer_at + 2.4.seconds) do
        expect(claim!(1, redial)).to include(claimed: true, user_id: operators[1].id)
        answer!(1, redial)
      end

      ingest_delayed_completion!(
        winner, arrived_at: fast_answer_at + 3.seconds, actual_ended_at: fast_answer_at + 1.second, event_key: 'qa-r4-p1-1-call1-end'
      )
      travel_to(fast_answer_at + 10.seconds) { end_call!(1, redial.reload, 'completed') }

      expect([winner.reload.status, redial.reload.status]).to eq(%w[completed completed])
      report = Reports::CallsQuery.new(
        account: account, params: { from: t0.beginning_of_day.iso8601, to: (t0 + 1.hour).iso8601 }
      ).perform
      expect(report[:summary]).to include(logical_call_count: 2, answered_count: 2, unanswered_count: 0)
    end

    it 'reconciles a genuine +807ms/+116ms late leg on a new profile after fast +2s answer while Call 1 stays active (QA R4 #977)' do
      travel_to(t0) { report_leg(profiles[0], 'call-fast-977-0') }
      winner = leg_session(profiles[0], 'call-fast-977-0')
      fast_answer_at = t0 + 2.seconds
      travel_to(fast_answer_at) do
        claim!(0, winner)
        answer!(0, winner)
      end

      travel_to(fast_answer_at + 0.807.seconds) { report_leg(profiles[1], 'call-fast-977-late') }
      late_leg = leg_session(profiles[1], 'call-fast-977-late')
      expect(response.parsed_body['payload']).to include('call_ref' => late_leg.external_call_ref, 'status' => 'ringing')

      reject_redial!(1, late_leg, at: fast_answer_at + 0.923.seconds)
      ingest_delayed_completion!(
        winner, arrived_at: fast_answer_at + 10.seconds, actual_ended_at: fast_answer_at + 10.seconds, event_key: 'qa-r4-977-done'
      )

      assert_case977_reconciled!(late_leg, winner)
    end

    it 'restores two sequential missed redials as 2 distinct missed calls and 2 missed cards on delayed completion (QA R4 P1 #2)' do
      report_initial_ring_group!
      answer_winning_leg!
      winner = leg_session(profiles[2], 'call-51099')

      travel_to(answered_at + 2.seconds) { report_leg(profiles[0], 'call-seq-redial-1') }
      redial1 = leg_session(profiles[0], 'call-seq-redial-1')
      expect(response.parsed_body['payload']).to include('call_ref' => redial1.external_call_ref, 'status' => 'ringing')
      reject_redial!(0, redial1, at: answered_at + 2.384.seconds)

      travel_to(answered_at + 3.seconds) { report_leg(profiles[1], 'call-seq-redial-2') }
      redial2 = leg_session(profiles[1], 'call-seq-redial-2')
      expect(response.parsed_body['payload']).to include('call_ref' => redial2.external_call_ref, 'status' => 'ringing')
      expect(logical_key(redial2)).not_to eq(logical_key(redial1))
      reject_redial!(1, redial2, at: answered_at + 3.384.seconds)

      ingest_delayed_completion!(
        winner, arrived_at: answered_at + 4.seconds, actual_ended_at: answered_at + 1.second, event_key: 'qa-r4-p1-2-call1-end'
      )

      expect([redial1.reload, redial2.reload]).to all(have_attributes(status: 'no_answer', end_reason: 'remote_hangup'))
      expect([logical_key(winner), logical_key(redial1), logical_key(redial2)].uniq.size).to eq(3)

      report = Reports::CallsQuery.new(
        account: account, params: { from: t0.beginning_of_day.iso8601, to: (t0 + 1.hour).iso8601 }
      ).perform
      expect(report[:summary]).to include(logical_call_count: 3, answered_count: 1, unanswered_count: 2)

      conversation = winner.reload.conversation.reload
      missed_cards = conversation.messages.voice_calls.select { |m| m.content_attributes.dig('data', 'status') == 'no_answer' }
      expect(missed_cards.size).to eq(2)
    end

    it 'does not bridge two calls with different confirmed physical_call_ids through an earliest no-ID leg (QA R4 P1 #3)' do
      travel_to(t0) do
        report_leg(profiles[0], 'call-no-id-root')
        report_leg(profiles[1], 'call-phys-a', physical_call_id: 'phys-call-A')
        report_leg(profiles[2], 'call-phys-b', physical_call_id: 'phys-call-B')
      end

      leg_a = leg_session(profiles[1], 'call-phys-a')
      leg_b = leg_session(profiles[2], 'call-phys-b')
      expect(logical_key(leg_a)).not_to eq(logical_key(leg_b))

      travel_to(t0 + 1.second) do
        expect(claim!(1, leg_a)).to include(claimed: true, user_id: operators[1].id)
        answer!(1, leg_a)
      end

      expect(leg_b.reload).to have_attributes(status: 'ringing', end_reason: nil)

      travel_to(t0 + 2.seconds) do
        expect(claim!(2, leg_b)).to include(claimed: true, user_id: operators[2].id)
        answer!(2, leg_b)
      end

      expect(leg_a.reload.status).to eq('in_progress')
      expect(leg_b.reload.status).to eq('in_progress')
    end

    def assert_single_answered_without_missed_card!(winner, late_leg)
      expect(late_leg.reload).to have_attributes(status: 'no_answer', end_reason: Telephony::SiblingLegCloser::END_REASON)
      expect(logical_key(late_leg)).to eq(logical_key(winner))
      assert_single_answered_report!
      assert_no_missed_card_or_callback!(winner.reload.conversation.reload)
    end

    def assert_single_answered_report!
      report = Reports::CallsQuery.new(
        account: account, params: { from: t0.beginning_of_day.iso8601, to: (t0 + 1.hour).iso8601 }
      ).perform
      expect(report[:summary]).to include(logical_call_count: 1, answered_count: 1, unanswered_count: 0)
      expect(Telephony::LogicalCallHistoryQuery.new(relation: account.telephony_call_sessions, limit: 20).call.size).to eq(1)
    end

    def assert_no_missed_card_or_callback!(conversation)
      missed_cards = conversation.messages.voice_calls.select { |m| m.content_attributes.dig('data', 'status') == 'no_answer' }
      expect(missed_cards).to be_empty
      expect(conversation.custom_attributes['waiting_for_callback']).not_to be(true)
      expect(conversation.additional_attributes['waiting_for_callback']).not_to be(true)
    end

    it 'closes a +6s late leg immediately during an active call when confirmed physical_call_id is only on a closed sibling (QA R5 P1 Case 1)' do
      travel_to(t0) do
        report_leg(profiles[0], 'call-r5-c1-winner')
        report_leg(profiles[1], 'call-r5-c1-sib', physical_call_id: 'phys-r5-case-1')
      end
      winner = leg_session(profiles[0], 'call-r5-c1-winner')
      sibling = leg_session(profiles[1], 'call-r5-c1-sib')
      expect(logical_key(sibling)).to eq(logical_key(winner))

      travel_to(answered_at) do
        expect(claim!(0, winner)).to include(claimed: true, user_id: operators[0].id)
        answer!(0, winner)
      end
      expect(sibling.reload).to have_attributes(status: 'no_answer', end_reason: Telephony::SiblingLegCloser::END_REASON)

      travel_to(answered_at + 6.seconds) { report_leg(profiles[1], 'call-r5-c1-late', physical_call_id: 'phys-r5-case-1') }
      late_leg = leg_session(profiles[1], 'call-r5-c1-late')
      expect(response.parsed_body['payload']).to include('call_ref' => late_leg.external_call_ref, 'status' => 'no_answer')
      expect(late_leg).to have_attributes(status: 'no_answer', end_reason: Telephony::SiblingLegCloser::END_REASON)

      reject_redial!(1, late_leg, at: answered_at + 6.116.seconds)
      assert_single_answered_without_missed_card!(winner, late_leg)
    end

    it 'keeps a +6s late leg attached after delayed call end when confirmed physical_call_id is only on a closed sibling (QA R5 P1 Case 2)' do
      travel_to(t0) do
        report_leg(profiles[0], 'call-r5-c2-winner')
        report_leg(profiles[1], 'call-r5-c2-sib', physical_call_id: 'phys-r5-case-2')
      end
      winner = leg_session(profiles[0], 'call-r5-c2-winner')
      fast_answer_at = t0 + 2.seconds
      actual_end_at = fast_answer_at + 1.second

      travel_to(fast_answer_at) do
        expect(claim!(0, winner)).to include(claimed: true, user_id: operators[0].id)
        answer!(0, winner)
      end

      travel_to(fast_answer_at + 6.seconds) { report_leg(profiles[1], 'call-r5-c2-late', physical_call_id: 'phys-r5-case-2') }
      late_leg = leg_session(profiles[1], 'call-r5-c2-late')
      expect(response.parsed_body['payload']).to include('call_ref' => late_leg.external_call_ref, 'status' => 'no_answer')
      expect(late_leg).to have_attributes(status: 'no_answer', end_reason: Telephony::SiblingLegCloser::END_REASON)

      reject_redial!(1, late_leg, at: fast_answer_at + 6.116.seconds)
      ingest_delayed_completion!(
        winner, arrived_at: fast_answer_at + 7.seconds, actual_ended_at: actual_end_at, event_key: 'qa-r5-case2-delayed-end'
      )

      assert_single_answered_without_missed_card!(winner, late_leg)
    end

    it 'keeps a different physical_call_id ringing independently when a no-ID answered leg has a closed sibling with ID_1 (QA R5 R4#3 guard)' do
      travel_to(t0) do
        report_leg(profiles[0], 'call-r5-g-winner')
        report_leg(profiles[1], 'call-r5-g-sib', physical_call_id: 'phys-r5-id-1')
      end
      winner = leg_session(profiles[0], 'call-r5-g-winner')

      travel_to(t0 + 2.seconds) do
        expect(claim!(0, winner)).to include(claimed: true, user_id: operators[0].id)
        answer!(0, winner)
      end

      travel_to(t0 + 8.seconds) { report_leg(profiles[2], 'call-r5-g-other', physical_call_id: 'phys-r5-id-2') }
      other_call = leg_session(profiles[2], 'call-r5-g-other')
      expect(response.parsed_body['payload']).to include('call_ref' => other_call.external_call_ref, 'status' => 'ringing')
      expect(logical_key(other_call)).not_to eq(logical_key(winner))

      travel_to(t0 + 9.seconds) do
        expect(claim!(2, other_call)).to include(claimed: true, user_id: operators[2].id)
        answer!(2, other_call)
      end

      expect(winner.reload.status).to eq('in_progress')
      expect(other_call.reload.status).to eq('in_progress')
    end

    def two_answered_report_summary
      Reports::CallsQuery.new(
        account: account, params: { from: t0.beginning_of_day.iso8601, to: (t0 + 1.hour).iso8601 }
      ).perform[:summary]
    end

    def seed_heuristically_reconciled_id2!(answer_time:, leg_b_offset:, key_prefix:)
      travel_to(t0) { report_leg(profiles[0], "#{key_prefix}-a") }
      winner = leg_session(profiles[0], "#{key_prefix}-a")
      travel_to(answer_time) { claim!(0, winner) && answer!(0, winner) }
      travel_to(answer_time + leg_b_offset) { report_leg(profiles[1], "#{key_prefix}-b", physical_call_id: "#{key_prefix}-id-2") }
      leg_b = leg_session(profiles[1], "#{key_prefix}-b")
      reject_redial!(1, leg_b, at: answer_time + leg_b_offset + 0.116.seconds)
      [winner, leg_b.reload]
    end

    def complete_both_calls!(winner, leg_c, answer_time:, key_prefix:)
      ingest_delayed_completion!(
        winner, arrived_at: answer_time + 3.seconds, actual_ended_at: answer_time + 1.second, event_key: "#{key_prefix}-delayed-end"
      )
      travel_to(answer_time + 10.seconds) { end_call!(2, leg_c.reload, 'completed') }
    end

    it 'keeps a second live INVITE with ID_2 ringing after a heuristically reconciled leg on a >20s call (QA R6 P1 #1 main)' do
      winner, leg_b = seed_heuristically_reconciled_id2!(answer_time: answered_at, leg_b_offset: 2.seconds, key_prefix: 'r6-p1-main')
      expect(leg_b.metadata.dig('metadata', 'reconciled_group_membership')).to eq('heuristic')

      travel_to(answered_at + 2.25.seconds) { report_leg(profiles[2], 'r6-p1-main-c', physical_call_id: 'r6-p1-main-id-2') }
      leg_c = leg_session(profiles[2], 'r6-p1-main-c')
      expect(response.parsed_body['payload']).to include('call_ref' => leg_c.external_call_ref, 'status' => 'ringing')
      expect(logical_key(leg_c)).not_to eq(logical_key(winner))

      travel_to(answered_at + 2.35.seconds) do
        expect(claim!(2, leg_c)).to include(claimed: true, user_id: operators[2].id)
        answer!(2, leg_c)
      end

      complete_both_calls!(winner, leg_c, answer_time: answered_at, key_prefix: 'r6-p1-main')
      expect(two_answered_report_summary).to include(logical_call_count: 2, answered_count: 2, unanswered_count: 0)
    end

    it 'keeps a parallel call INVITE with ID_2 ringing when leg B started 100ms before actual call end (QA R6 P1 #1 parallel)' do
      winner, leg_b = seed_heuristically_reconciled_id2!(answer_time: answered_at, leg_b_offset: 0.9.seconds, key_prefix: 'r6-p1-par')
      expect(leg_b.metadata.dig('metadata', 'reconciled_group_membership')).to eq('heuristic')

      travel_to(answered_at + 1.15.seconds) { report_leg(profiles[2], 'r6-p1-par-c', physical_call_id: 'r6-p1-par-id-2') }
      leg_c = leg_session(profiles[2], 'r6-p1-par-c')
      expect(response.parsed_body['payload']).to include('call_ref' => leg_c.external_call_ref, 'status' => 'ringing')
      expect(logical_key(leg_c)).not_to eq(logical_key(winner))

      travel_to(answered_at + 1.25.seconds) do
        expect(claim!(2, leg_c)).to include(claimed: true, user_id: operators[2].id)
        answer!(2, leg_c)
      end

      complete_both_calls!(winner, leg_c, answer_time: answered_at, key_prefix: 'r6-p1-par')
      expect(two_answered_report_summary).to include(logical_call_count: 2, answered_count: 2, unanswered_count: 0)
    end

    it 'keeps a second live INVITE with ID_2 ringing inside the 20-second window (QA R6 P1 #1 short)' do
      short_answer = t0 + 2.seconds
      winner, leg_b = seed_heuristically_reconciled_id2!(answer_time: short_answer, leg_b_offset: 2.seconds, key_prefix: 'r6-p1-short')
      expect(leg_b.metadata.dig('metadata', 'reconciled_group_membership')).to eq('heuristic')

      travel_to(short_answer + 2.25.seconds) { report_leg(profiles[2], 'r6-p1-short-c', physical_call_id: 'r6-p1-short-id-2') }
      leg_c = leg_session(profiles[2], 'r6-p1-short-c')
      expect(response.parsed_body['payload']).to include('call_ref' => leg_c.external_call_ref, 'status' => 'ringing')
      expect(logical_key(leg_c)).not_to eq(logical_key(winner))

      travel_to(short_answer + 2.35.seconds) do
        expect(claim!(2, leg_c)).to include(claimed: true, user_id: operators[2].id)
        answer!(2, leg_c)
      end

      complete_both_calls!(winner, leg_c, answer_time: short_answer, key_prefix: 'r6-p1-short')
      expect(two_answered_report_summary).to include(logical_call_count: 2, answered_count: 2, unanswered_count: 0)
    end

    it 'still uses confirmed ID_1 from an original sibling that went no_answer before operator A answered (QA R6 control #4)' do
      travel_to(t0) do
        report_leg(profiles[0], 'r6-c4-winner')
        report_leg(profiles[1], 'r6-c4-orig-sib', physical_call_id: 'phys-r6-orig-1')
      end
      winner = leg_session(profiles[0], 'r6-c4-winner')
      orig_sib = leg_session(profiles[1], 'r6-c4-orig-sib')
      reject_redial!(1, orig_sib, at: t0 + 1.second)

      travel_to(t0 + 2.seconds) do
        expect(claim!(0, winner)).to include(claimed: true, user_id: operators[0].id)
        answer!(0, winner)
      end
      expect(orig_sib.reload.metadata.dig('metadata', 'reconciled_group_membership')).to eq('original')

      travel_to(t0 + 8.seconds) { report_leg(profiles[2], 'r6-c4-late-id1', physical_call_id: 'phys-r6-orig-1') }
      late_id1 = leg_session(profiles[2], 'r6-c4-late-id1')
      expect(late_id1).to have_attributes(status: 'no_answer', end_reason: Telephony::SiblingLegCloser::END_REASON)
      expect(logical_key(late_id1)).to eq(logical_key(winner))

      travel_to(t0 + 8.2.seconds) { report_leg(profiles[1], 'r6-c4-other-id2', physical_call_id: 'phys-r6-other-2') }
      other_id2 = leg_session(profiles[1], 'r6-c4-other-id2')
      expect(other_id2).to have_attributes(status: 'ringing', end_reason: nil)
      expect(logical_key(other_id2)).not_to eq(logical_key(winner))
    end

    def assert_clean_two_answered_calls!(winner, leg_c)
      expect(two_answered_report_summary).to include(logical_call_count: 2, answered_count: 2, unanswered_count: 0)
      history = Telephony::LogicalCallHistoryQuery.new(relation: account.telephony_call_sessions, limit: 20).call
      expect(history.map(&:id)).to contain_exactly(winner.id, leg_c.id)
      assert_no_missed_call_artifacts!(leg_c.reload.conversation&.reload || winner.reload.conversation&.reload)
    end

    def assert_no_missed_call_artifacts!(conv)
      expect(Telephony::MissedCallCallbackTracker.waiting_for_callback?(conv)).to be(false)
      expect(conv.additional_attributes['last_missed_call_ref']).to be_nil
      missed_cards = conv.messages.voice_calls.select { |m| m.content_attributes.dig('data', 'status') == 'no_answer' }
      expect(missed_cards).to be_empty
    end

    def start_answered_call_a!(answer_time, key_prefix)
      travel_to(t0, with_usec: true) { report_leg(profiles[0], "#{key_prefix}-a") }
      winner = leg_session(profiles[0], "#{key_prefix}-a")
      travel_to(answer_time, with_usec: true) { claim!(0, winner) && answer!(0, winner) }
      winner
    end

    def report_leg_at(profile_index, call_id, at:, physical_call_id: nil)
      travel_to(at, with_usec: true) { report_leg(profiles[profile_index], call_id, physical_call_id: physical_call_id) }
      leg_session(profiles[profile_index], call_id)
    end

    def claim_and_answer_leg!(operator_index, leg, at:)
      travel_to(at, with_usec: true) do
        expect(claim!(operator_index, leg.reload)).to include(claimed: true, user_id: operators[operator_index].id)
        answer!(operator_index, leg.reload)
      end
    end

    def ingest_r7_completion!(winner, answer_time, key_prefix)
      ingest_delayed_completion!(
        winner,
        arrived_at: answer_time + 3.seconds,
        actual_ended_at: answer_time + 1.second,
        event_key: "#{key_prefix}-end",
        with_usec: true
      )
    end

    def strip_reconciled_membership!(leg)
      meta = leg.reload.metadata.deep_dup
      meta['metadata'].delete('reconciled_group_membership')
      leg.update!(metadata: meta)
    end

    def seed_r7_p1_one!(answer_time:, key_prefix:, leg_b_id:, legacy: false)
      winner = start_answered_call_a!(answer_time, key_prefix)
      leg_b = report_leg_at(1, "#{key_prefix}-b", at: answer_time + 2.seconds, physical_call_id: leg_b_id)
      reject_redial!(1, leg_b, at: answer_time + 2.116.seconds, with_usec: true)
      strip_reconciled_membership!(leg_b) if legacy
      [winner, leg_b.reload]
    end

    def run_r7_p1_one_redial!(winner, answer_time:, key_prefix:, leg_c_id:)
      leg_c = report_leg_at(2, "#{key_prefix}-c", at: answer_time + 2.25.seconds, physical_call_id: leg_c_id)
      expect(response.parsed_body['payload']).to include('call_ref' => leg_c.external_call_ref, 'status' => 'ringing')
      claim_and_answer_leg!(2, leg_c, at: answer_time + 2.35.seconds)
      ingest_r7_completion!(winner, answer_time, key_prefix)
      travel_to(answer_time + 10.seconds, with_usec: true) { end_call!(2, leg_c.reload, 'completed') }
      leg_c.reload
    end

    it 'reports 2/2/0 with 0 bogus missed calls at millisecond precision when B ended 134ms before C on +44.066s call (QA R7 P1 #1 long)' do
      winner, leg_b = seed_r7_p1_one!(answer_time: answered_at, key_prefix: 'r7-p1-long', leg_b_id: 'phys-r7-long-id2')
      expect(leg_b.metadata.dig('metadata', 'reconciled_group_membership')).to eq('heuristic')
      leg_c = run_r7_p1_one_redial!(winner, answer_time: answered_at, key_prefix: 'r7-p1-long', leg_c_id: 'phys-r7-long-id2')

      expect((leg_c.created_at - leg_b.reload.ended_at).round(3)).to eq(0.134)
      expect(logical_key(leg_b)).to eq(logical_key(leg_c))
      expect(leg_b.metadata.dig('metadata', 'reconciled_group_membership')).to eq('confirmed_physical_id')
      assert_clean_two_answered_calls!(winner, leg_c)
    end

    it 'reports 2/2/0 with 0 bogus missed calls for +2.000s answer and legacy reconciled_from_terminal marker (QA R7 P1 #1 short/legacy)' do
      short_answer = t0 + 2.seconds
      winner, leg_b = seed_r7_p1_one!(answer_time: short_answer, key_prefix: 'r7-p1-short', leg_b_id: 'phys-r7-short-id2', legacy: true)
      expect(leg_b.metadata.dig('metadata', 'reconciled_group_membership')).to be_nil
      expect(leg_b.metadata.dig('metadata', 'reconciled_from_terminal')).to be(true)
      leg_c = run_r7_p1_one_redial!(winner, answer_time: short_answer, key_prefix: 'r7-p1-short', leg_c_id: 'phys-r7-short-id2')

      expect((leg_c.created_at - leg_b.reload.ended_at).round(3)).to eq(0.134)
      assert_clean_two_answered_calls!(winner, leg_c)
    end

    it 'preserves 3/2/1 when detached B carries a different physical_call_id ID_3 (QA R7 P1 #1 negative control)' do
      winner, leg_b = seed_r7_p1_one!(answer_time: answered_at, key_prefix: 'r7-p1-neg-id3', leg_b_id: 'phys-r7-neg-id3')
      leg_c = run_r7_p1_one_redial!(winner, answer_time: answered_at, key_prefix: 'r7-p1-neg-id3', leg_c_id: 'phys-r7-neg-id2')

      expect(two_answered_report_summary).to include(logical_call_count: 3, answered_count: 2, unanswered_count: 1)
      expect(leg_b.reload).to have_attributes(status: 'no_answer', end_reason: 'remote_hangup')
      expect(logical_key(leg_b)).not_to eq(logical_key(leg_c))
    end

    it 'preserves 3/2/1 when detached B carries no physical_call_id (QA R7 P1 #1 blank negative control)' do
      winner, leg_b = seed_r7_p1_one!(answer_time: answered_at, key_prefix: 'r7-p1-neg-blank', leg_b_id: nil)
      leg_c = run_r7_p1_one_redial!(winner, answer_time: answered_at, key_prefix: 'r7-p1-neg-blank', leg_c_id: 'phys-r7-neg-blank-id2')

      expect(two_answered_report_summary).to include(logical_call_count: 3, answered_count: 2, unanswered_count: 1)
      expect(leg_b.reload).to have_attributes(status: 'no_answer', end_reason: 'remote_hangup')
      expect(logical_key(leg_b)).not_to eq(logical_key(leg_c))
    end

    def setup_r7_p1_two_legs!(b_offset:, c_offset:, b_end_offset:, key_prefix:)
      id2 = "#{key_prefix}-id2"
      leg_b = report_leg_at(1, "#{key_prefix}-b", at: answered_at + b_offset, physical_call_id: id2)
      leg_c = report_leg_at(2, "#{key_prefix}-c", at: answered_at + c_offset, physical_call_id: id2)
      expect(leg_c).to have_attributes(status: 'ringing', logical_call_group_ref: leg_b.external_call_ref)
      reject_redial!(1, leg_b, at: answered_at + b_end_offset, with_usec: true)
      expect(leg_c.reload.status).to eq('ringing')
      leg_c
    end

    def run_r7_p1_two_scenario!(b_offset:, c_offset:, b_end_offset:, claim_after_completion:, key_prefix:)
      winner = start_answered_call_a!(answered_at, key_prefix)
      leg_c = setup_r7_p1_two_legs!(b_offset: b_offset, c_offset: c_offset, b_end_offset: b_end_offset, key_prefix: key_prefix)
      ingest_r7_completion!(winner, answered_at, key_prefix) if claim_after_completion
      claim_time = claim_after_completion ? answered_at + 3.1.seconds : answered_at + b_end_offset + 0.1.seconds
      claim_and_answer_leg!(2, leg_c, at: claim_time)
      ingest_r7_completion!(winner, answered_at, key_prefix) unless claim_after_completion
      travel_to(answered_at + 10.seconds, with_usec: true) { end_call!(2, leg_c.reload, 'completed') }
      [winner, leg_c.reload]
    end

    it 'allows claiming & answering live C (HTTP 200) before and after A completion in Scenario 2a (+2.000/+2.100/+2.116s, QA R7 P1 #2)' do
      winner, leg_c = run_r7_p1_two_scenario!(
        b_offset: 2.seconds, c_offset: 2.1.seconds, b_end_offset: 2.116.seconds,
        claim_after_completion: false, key_prefix: 'r7-p2-2a-before'
      )
      assert_clean_two_answered_calls!(winner, leg_c)
    end

    it 'allows claiming & answering live C after A completion in Scenario 2a (+2.000/+2.100/+2.116s, QA R7 P1 #2)' do
      winner, leg_c = run_r7_p1_two_scenario!(
        b_offset: 2.seconds, c_offset: 2.1.seconds, b_end_offset: 2.116.seconds,
        claim_after_completion: true, key_prefix: 'r7-p2-2a-after'
      )
      assert_clean_two_answered_calls!(winner, leg_c)
    end

    it 'allows claiming & answering live C before A completion in Scenario 2b (+0.900/+1.150/+1.216s, QA R7 P1 #2)' do
      winner, leg_c = run_r7_p1_two_scenario!(
        b_offset: 0.9.seconds, c_offset: 1.15.seconds, b_end_offset: 1.216.seconds,
        claim_after_completion: false, key_prefix: 'r7-p2-2b-before'
      )
      assert_clean_two_answered_calls!(winner, leg_c)
    end

    it 'allows claiming & answering live C after A completion in Scenario 2b (+0.900/+1.150/+1.216s, QA R7 P1 #2)' do
      winner, leg_c = run_r7_p1_two_scenario!(
        b_offset: 0.9.seconds, c_offset: 1.15.seconds, b_end_offset: 1.216.seconds,
        claim_after_completion: true, key_prefix: 'r7-p2-2b-after'
      )
      assert_clean_two_answered_calls!(winner, leg_c)
    end

    it 'never returns CALL_ALREADY_CLAIMED even if B was already heuristically attached to A in legacy DB state (QA R7 P1 #2 defense in depth)' do
      travel_to(t0, with_usec: true) { report_leg(profiles[0], 'r7-p2-dd-a') }
      winner = leg_session(profiles[0], 'r7-p2-dd-a')
      travel_to(answered_at, with_usec: true) { claim!(0, winner) && answer!(0, winner) }
      travel_to(answered_at + 0.9.seconds, with_usec: true) { report_leg(profiles[1], 'r7-p2-dd-b', physical_call_id: 'r7-p2-dd-id2') }
      leg_b = leg_session(profiles[1], 'r7-p2-dd-b')
      travel_to(answered_at + 1.15.seconds, with_usec: true) { report_leg(profiles[2], 'r7-p2-dd-c', physical_call_id: 'r7-p2-dd-id2') }
      leg_c = leg_session(profiles[2], 'r7-p2-dd-c')

      # Simulate pre-existing legacy DB corruption: B heuristically rewritten to A while C still points to B
      b_meta = leg_b.metadata.deep_dup
      b_meta['metadata'].merge!(
        'logical_call_key' => logical_key(winner), 'call_group_key' => logical_key(winner),
        'logical_call_group_ref' => winner.external_call_ref, 'answered_call_ref' => winner.external_call_ref,
        'reconciled_from_terminal' => true
      )
      leg_b.update!(status: 'no_answer', end_reason: Telephony::SiblingLegCloser::END_REASON, ended_at: answered_at + 1.216.seconds, metadata: b_meta)

      travel_to(answered_at + 1.35.seconds, with_usec: true) do
        expect(claim!(2, leg_c.reload)).to include(claimed: true, user_id: operators[2].id)
        answer!(2, leg_c.reload)
      end
      ingest_delayed_completion!(
        winner, arrived_at: answered_at + 3.seconds, actual_ended_at: answered_at + 1.second, event_key: 'r7-p2-dd-end', with_usec: true
      )
      travel_to(answered_at + 10.seconds, with_usec: true) { end_call!(2, leg_c.reload, 'completed') }
      assert_clean_two_answered_calls!(winner, leg_c.reload)
    end

    it 'still closes late legs carrying confirmed ID_1 of call A cleanly at millisecond precision (QA R7 control)' do
      travel_to(t0, with_usec: true) do
        report_leg(profiles[0], 'r7-ctrl-a', physical_call_id: 'phys-r7-ctrl-id1')
        report_leg(profiles[1], 'r7-ctrl-sib', physical_call_id: 'phys-r7-ctrl-id1')
      end
      winner = leg_session(profiles[0], 'r7-ctrl-a')
      travel_to(answered_at, with_usec: true) { claim!(0, winner) && answer!(0, winner) }

      travel_to(answered_at + 0.807.seconds, with_usec: true) { report_leg(profiles[2], 'r7-ctrl-late', physical_call_id: 'phys-r7-ctrl-id1') }
      late = leg_session(profiles[2], 'r7-ctrl-late')
      expect(late).to have_attributes(status: 'no_answer', end_reason: Telephony::SiblingLegCloser::END_REASON)
      expect(logical_key(late)).to eq(logical_key(winner))

      ingest_delayed_completion!(
        winner, arrived_at: answered_at + 3.seconds, actual_ended_at: answered_at + 1.second, event_key: 'r7-ctrl-end', with_usec: true
      )
      expect(two_answered_report_summary).to include(logical_call_count: 1, answered_count: 1, unanswered_count: 0)
    end

    def assert_missed_cards_and_callback!(conv, count:, waiting:)
      missed_cards = conv.messages.voice_calls.select { |m| m.content_attributes.dig('data', 'status') == 'no_answer' }
      expect(missed_cards.size).to eq(count)
      expect(Telephony::MissedCallCallbackTracker.waiting_for_callback?(conv)).to be(waiting)
    end

    def assert_single_missed_redial!(winner, expected_missed_leg, waiting_for_callback: true)
      expect(two_answered_report_summary).to include(logical_call_count: 2, answered_count: 1, unanswered_count: 1)
      history = Telephony::LogicalCallHistoryQuery.new(relation: account.telephony_call_sessions, limit: 20).call
      expect(history.map(&:id)).to contain_exactly(winner.id, expected_missed_leg.id)
      conv = expected_missed_leg.reload.conversation&.reload || winner.reload.conversation&.reload
      assert_missed_cards_and_callback!(conv, count: 1, waiting: waiting_for_callback)
    end

    def finish_r8_probe!(winner, answer_time:, complete_offset:, key_prefix:)
      ingest_delayed_completion!(
        winner,
        arrived_at: answer_time + complete_offset,
        actual_ended_at: answer_time + 1.second,
        event_key: "#{key_prefix}-end",
        with_usec: true
      )
    end

    def run_probe_3a_broadcast_missed!(answer_time:, key_prefix:, complete_offset: 3.seconds)
      winner = start_answered_call_a!(answer_time, key_prefix)
      leg_b = report_leg_at(1, "#{key_prefix}-b", at: answer_time + 2.seconds, physical_call_id: "#{key_prefix}-id2")
      leg_c = report_leg_at(2, "#{key_prefix}-c", at: answer_time + 2.1.seconds, physical_call_id: "#{key_prefix}-id2")
      reject_redial!(1, leg_b, at: answer_time + 2.116.seconds, with_usec: true)
      reject_redial!(2, leg_c.reload, at: answer_time + 2.5.seconds, with_usec: true)
      yield(winner, leg_b.reload, leg_c.reload) if block_given?
      finish_r8_probe!(winner, answer_time: answer_time, complete_offset: complete_offset, key_prefix: key_prefix)
      [winner.reload, leg_b.reload, leg_c.reload]
    end

    def run_probe_3g_delayed_completion!(key_prefix:)
      winner, leg_b = seed_r7_p1_one!(answer_time: answered_at, key_prefix: key_prefix, leg_b_id: "#{key_prefix}-id2")
      leg_c = report_leg_at(2, "#{key_prefix}-c", at: answered_at + 2.25.seconds, physical_call_id: "#{key_prefix}-id2")
      reject_redial!(2, leg_c.reload, at: answered_at + 35.seconds, with_usec: true)
      yield(winner, leg_b.reload, leg_c.reload) if block_given?
      finish_r8_probe!(winner, answer_time: answered_at, complete_offset: 40.seconds, key_prefix: key_prefix)
      [winner.reload, leg_b.reload, leg_c.reload]
    end

    it 're-attaches detached C into terminal-unanswered B on +44.066s broadcast missed redial (QA R8 Probe 3A)' do
      winner, leg_b, leg_c = run_probe_3a_broadcast_missed!(answer_time: answered_at, key_prefix: 'r8-3a-long')

      expect(logical_key(leg_c)).to eq(logical_key(leg_b))
      expect(leg_c).to have_attributes(status: 'no_answer', end_reason: 'remote_hangup')
      expect(leg_c.metadata.dig('metadata', 'reconciled_group_membership')).to eq('confirmed_physical_id')
      expect(leg_c.metadata.dig('metadata', 'answered_call_ref')).to be_nil
      assert_single_missed_redial!(winner, leg_b, waiting_for_callback: true)
    end

    it 're-attaches detached C into terminal-unanswered B on +2.000s broadcast missed redial (QA R8 Probe 3A-short)' do
      winner, leg_b, leg_c = run_probe_3a_broadcast_missed!(answer_time: t0 + 2.seconds, key_prefix: 'r8-3a-short')

      expect(logical_key(leg_c)).to eq(logical_key(leg_b))
      expect(leg_c).to have_attributes(status: 'no_answer', end_reason: 'remote_hangup')
      assert_single_missed_redial!(winner, leg_b, waiting_for_callback: true)
    end

    it 're-attaches detached B into terminal-unanswered C when A completes at +40s past OVERLAP_GRACE (QA R8 Probe 3G)' do
      winner, leg_b, leg_c = run_probe_3g_delayed_completion!(key_prefix: 'r8-3g')

      expect(logical_key(leg_b)).to eq(logical_key(leg_c))
      expect(leg_b).to have_attributes(status: 'no_answer', end_reason: 'remote_hangup')
      expect(leg_b.metadata.dig('metadata', 'reconciled_group_membership')).to eq('confirmed_physical_id')
      assert_single_missed_redial!(winner, leg_c, waiting_for_callback: true)
    end

    it 'does not re-open waiting_for_callback in Probe 3A when redial E (ID_3) answered before A completes (QA R8 callback)' do
      leg_e = nil
      winner, leg_b, leg_c = run_probe_3a_broadcast_missed!(answer_time: answered_at, key_prefix: 'r8-3a-cb', complete_offset: 15.seconds) do
        leg_e = report_leg_at(2, 'r8-3a-cb-e', at: answered_at + 10.seconds, physical_call_id: 'r8-3a-cb-id3')
        claim_and_answer_leg!(2, leg_e, at: answered_at + 10.1.seconds)
        travel_to(answered_at + 12.seconds, with_usec: true) { end_call!(2, leg_e.reload, 'completed') }
      end

      expect(logical_key(leg_c)).to eq(logical_key(leg_b))
      expect(two_answered_report_summary).to include(logical_call_count: 3, answered_count: 2, unanswered_count: 1)
      history = Telephony::LogicalCallHistoryQuery.new(relation: account.telephony_call_sessions, limit: 20).call
      expect(history.map(&:id)).to contain_exactly(winner.id, leg_b.id, leg_e.reload.id)
      assert_missed_cards_and_callback!(leg_b.reload.conversation.reload, count: 1, waiting: false)
    end

    it 'does not re-open waiting_for_callback in Probe 3G when redial E (ID_3) answered before A completes (QA R8 callback)' do
      leg_e = nil
      winner, leg_b, leg_c = run_probe_3g_delayed_completion!(key_prefix: 'r8-3g-cb') do
        leg_e = report_leg_at(1, 'r8-3g-cb-e', at: answered_at + 37.seconds, physical_call_id: 'r8-3g-cb-id3')
        claim_and_answer_leg!(1, leg_e, at: answered_at + 37.1.seconds)
      end

      expect(logical_key(leg_b)).to eq(logical_key(leg_c))
      expect(two_answered_report_summary).to include(logical_call_count: 3, answered_count: 2, unanswered_count: 1)
      history = Telephony::LogicalCallHistoryQuery.new(relation: account.telephony_call_sessions, limit: 20).call
      expect(history.map(&:id)).to contain_exactly(winner.id, leg_c.id, leg_e.reload.id)
      assert_missed_cards_and_callback!(leg_c.reload.conversation.reload, count: 1, waiting: false)
    end
  end
end
