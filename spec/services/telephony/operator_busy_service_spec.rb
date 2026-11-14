require 'rails_helper'

RSpec.describe Telephony::OperatorBusyService do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account, role: :agent) }
  let(:service) { described_class.new(account: account, user: user) }

  describe '.busy_user_ids' do
    it 'resolves a claimed SIP profile to its user even without a user id in the claim' do
      profile = create(:telephony_sip_profile, account: account, user: user)
      session = create(
        :telephony_call_session, account: account, status: 'connecting', direction: 'inbound',
                                 metadata: { 'operator_claim' => { 'sip_profile_id' => profile.id } }
      )

      expect(described_class.busy_user_ids(account: account, user_ids: [user.id])).to eq([user.id])
      expect(
        described_class.busy_user_ids(
          account: account, user_ids: [user.id], excluding_telephony_call_ref: session.external_call_ref
        )
      ).to be_empty
    end

    it 'ignores accepted calls in another account' do
      other_account = create(:account)
      create(:call, account: other_account, status: 'in_progress', accepted_by_agent_id: user.id, provider: :whatsapp)

      expect(described_class.busy_user_ids(account: account, user_ids: [user.id])).to be_empty
    end
  end

  describe '#busy?' do
    %w[target_user_id target_sip_profile_id telephony_sip_profile_id].each do |key|
      it "protects pre-claim native ringing identified by #{key}" do
        profile = create(:telephony_sip_profile, account: account, user: user)
        value = key == 'target_user_id' ? user.id : profile.id
        call = create(:telephony_call_session, account: account, status: 'ringing', direction: 'inbound',
                                               metadata: { 'metadata' => { key => value } })

        expect(service.busy?).to be(true)
        expect(described_class.busy_user_ids(account: account, user_ids: [user.id])).to eq([user.id])
        call.update!(status: 'completed')
        expect(described_class.new(account: account, user: user).busy?).to be(false)
      end
    end

    it 'is false when the operator has no active call' do
      expect(service.busy?).to be(false)
    end

    it 'does not treat an unclaimed inbound routing candidate as busy' do
      create(
        :telephony_call_session,
        account: account,
        direction: 'inbound',
        status: 'ringing',
        metadata: { 'metadata' => { 'chatwoot_user_id' => user.id } }
      )

      expect(service.busy?).to be(false)
    end

    it 'detects an active telephony call claimed through metadata' do
      create(
        :telephony_call_session,
        account: account,
        status: 'in_progress',
        metadata: { 'operator_claim' => { 'user_id' => user.id } }
      )

      expect(service.busy?).to be(true)
      expect(service.busy_details).to include(channel: 'voice')
    end

    it 'detects an active call claimed only through a SIP profile' do
      profile = create(:telephony_sip_profile, account: account, user: user)
      create(
        :telephony_call_session, account: account, direction: 'inbound', status: 'in_progress',
                                 metadata: { 'operator_claim' => { 'sip_profile_id' => profile.id } }
      )

      expect(service.busy?).to be(true)
      expect(service.busy_details).to include(channel: 'voice')
    end

    it 'detects an active WhatsApp call accepted by the operator' do
      create(:call, account: account, status: 'in_progress', accepted_by_agent_id: user.id, provider: :whatsapp)

      expect(service.busy?).to be(true)
      expect(service.busy_details).to include(channel: 'whatsapp')
    end

    it 'ignores explicitly excluded calls' do
      telephony_call = create(
        :telephony_call_session,
        account: account,
        status: 'in_progress',
        metadata: { 'operator_claim' => { 'user_id' => user.id } }
      )
      whatsapp_call = create(
        :call,
        account: account,
        status: 'in_progress',
        accepted_by_agent_id: user.id,
        provider: :whatsapp
      )

      availability = described_class.new(
        account: account,
        user: user,
        excluding_telephony_call: telephony_call,
        excluding_whatsapp_call: whatsapp_call
      )

      expect(availability.busy?).to be(false)
    end

    it 'never treats a voice_agent SIP profile as busy even when an active call claims it' do
      voice_agent_profile = create(
        :telephony_sip_profile,
        account: account,
        user: nil,
        profile_kind: 'voice_agent',
        internal_extension: '1999',
        sip_username: 'voice-agent-1999',
        credentials_ref: 'cred-voice-agent-1999',
        password_secret_ref: 'cred-voice-agent-1999'
      )
      create(
        :telephony_call_session,
        account: account,
        direction: 'inbound',
        status: 'in_progress',
        metadata: { 'operator_claim' => { 'sip_profile_id' => voice_agent_profile.id } }
      )

      availability = described_class.new(account: account, sip_profile: voice_agent_profile)
      expect(availability.busy?).to be(false)
      expect(availability.busy_details).to be_nil
    end
  end

  describe 'status-aware freshness in individual and batched availability' do
    def expect_availability(busy)
      expect(service.busy?).to be(busy)
      expect(service.busy_details.present?).to be(busy)
      expect(described_class.busy_user_ids(account: account, user_ids: [user.id])).to eq(busy ? [user.id] : [])
    end

    stale_starts = [nil, 2.days]
    stale_statuses = %w[ringing in_progress]
    %i[call telephony_call_session].each do |factory|
      context "with #{factory}" do
        let(:call) do
          attributes = if factory == :call
                         { accepted_by_agent_id: user.id, provider: :whatsapp }
                       else
                         { metadata: { 'operator_claim' => { 'user_id' => user.id } } }
                       end
          create(factory, account: account, **attributes)
        end

        stale_statuses.each do |status|
          stale_starts.each do |started_ago|
            it "ignores multi-day #{status} with started_at #{started_ago.inspect}" do
              call.update!(status: status, created_at: 3.days.ago, updated_at: 2.days.ago,
                           started_at: started_ago&.ago)
              expect_availability(false)
            end
          end
        end

        [
          ['ringing', nil, 3.minutes, true],
          ['ringing', nil, 3.minutes + 1.second, false],
          ['in_progress', nil, 4.hours, true],
          ['in_progress', nil, 4.hours + 1.second, false],
          ['in_progress', 90.minutes, 2.days, true],
          ['in_progress', 3.hours, 2.days, true],
          ['in_progress', 2.days, 30.seconds, true]
        ].each do |status, started_ago, updated_ago, busy|
          it "uses the correct freshness window for #{status}, start #{started_ago}, update #{updated_ago}" do
            freeze_time do
              call.update!(status: status, created_at: 3.days.ago, updated_at: updated_ago.ago,
                           started_at: started_ago&.ago)
              expect_availability(busy)
            end
          end
        end

        it 'protects an answered call with no start using its creation time' do
          call.update!(status: 'in_progress', started_at: nil, created_at: 90.minutes.ago, updated_at: 2.days.ago)
          expect_availability(true)
        end
      end
    end

    Telephony::CallSession::ACTIVE_STATUS_VALUES.each do |status|
      it "applies freshness to SIP status #{status}, including legacy aliases" do
        call = create(:telephony_call_session, account: account,
                                               metadata: { 'operator_claim' => { 'user_id' => user.id } })
        answered = Telephony::CallSession.normalize_status(status) == 'in_progress'
        # Legacy aliases must bypass the model normalization callback.
        # rubocop:disable Rails/SkipsModelValidations
        call.update_columns(status: status, created_at: 2.days.ago, started_at: nil,
                            updated_at: (answered ? 4.hours + 1.second : 3.minutes + 1.second).ago)
        expect_availability(false)
        call.update_columns(updated_at: 30.seconds.ago)
        # rubocop:enable Rails/SkipsModelValidations
        expect(described_class.new(account: account, user: user).busy?).to be(true)
        expect(described_class.busy_user_ids(account: account, user_ids: [user.id])).to eq([user.id])
      end
    end

    %w[target_user_id target_sip_profile_id telephony_sip_profile_id].each do |key|
      it "ignores stale native inbound #{key}" do
        profile = create(:telephony_sip_profile, account: account, user: user)
        value = key == 'target_user_id' ? user.id : profile.id
        create(:telephony_call_session, account: account, status: 'ringing', direction: 'inbound',
                                        created_at: 4.minutes.ago, updated_at: 4.minutes.ago,
                                        metadata: { 'metadata' => { key => value } })
        expect_availability(false)
      end
    end
  end

  describe '#with_lock' do
    it 'raises a controlled conflict before yielding when the operator is busy' do
      create(
        :telephony_call_session,
        account: account,
        direction: 'outbound',
        status: 'connecting',
        metadata: { 'operator_identity' => { 'user_id' => user.id } }
      )
      yielded = false

      expect do
        service.with_lock { yielded = true }
      end.to raise_error(Telephony::Error) { |error|
        expect(error.code).to eq('OPERATOR_BUSY')
        expect(error.status).to eq(:conflict)
      }
      expect(yielded).to be(false)
    end
  end
end
