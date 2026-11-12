# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Telephony::NumberBinding do
  let(:account_97) { create(:account) }
  let(:account_60) { create(:account) }
  let(:conn_97) { create(:telephony_provider_connection, account: account_97, provider_kind: 'wazo', status: 'active') }
  let(:conn_60) { create(:telephony_provider_connection, account: account_60, provider_kind: 'wazo', status: 'active') }

  let(:old_did) { '+77001001001' }
  let(:new_did) { '+77001001002' }
  let(:acc60_did) { '+77002002001' }

  describe 'additional_numbers normalization, sync, and clean rollback (F3, F6)' do
    it 'normalizes additional_numbers on Channel::Voice, syncs to NumberBinding, and removes cleanly', :aggregate_failures do
      channel = create(
        :channel_voice,
        account: account_97,
        provider: 'wazo',
        phone_number: old_did,
        provider_config: {
          number_ref: 'wazo-acc97-main',
          provider_connection_id: conn_97.id,
          routing_mode: 'operator',
          wazo_group_id: 2,
          additional_numbers: [' +7 (700) 100-10-02 ']
        }
      )

      expect(channel.provider_config['additional_numbers']).to eq([new_did])
      binding = described_class.sync_from_voice_channel!(channel)
      expect(binding.metadata).to include('additional_numbers' => [new_did], 'wazo_group_id' => 2)
      expect(binding.normalized_bound_numbers).to eq([old_did, new_did])
      expect(binding.bound_number?('77001001002')).to be(true)
      expect(binding.bound_number?(acc60_did)).to be(false)

      channel.update!(provider_config: channel.provider_config.except('additional_numbers'))
      binding = described_class.sync_from_voice_channel!(channel)
      expect(channel.reload.provider_config).not_to have_key('additional_numbers')
      expect(binding.reload.metadata).not_to have_key('additional_numbers')
      expect(binding.metadata['wazo_group_id']).to eq(2)
      expect(binding.bound_number?(new_did)).to be(false)
      expect(binding.bound_number?(old_did)).to be(true)
    end

    it 'removes additional_numbers from NumberBinding metadata when set to an empty array' do
      channel = create(
        :channel_voice,
        account: account_97,
        provider: 'wazo',
        phone_number: old_did,
        provider_config: {
          number_ref: 'wazo-acc97-empty-rollback',
          provider_connection_id: conn_97.id,
          routing_mode: 'operator',
          additional_numbers: [new_did]
        }
      )
      binding = described_class.sync_from_voice_channel!(channel)
      expect(binding.metadata['additional_numbers']).to eq([new_did])

      channel.update!(provider_config: channel.provider_config.merge('additional_numbers' => []))
      binding = described_class.sync_from_voice_channel!(channel)
      expect(binding.reload.metadata).not_to have_key('additional_numbers')
    end

    it 'does not inject additional_numbers key when untouched on unrelated channels' do
      channel_60 = create(
        :channel_voice,
        account: account_60,
        provider: 'wazo',
        phone_number: acc60_did,
        provider_config: {
          number_ref: 'wazo-acc60-main',
          provider_connection_id: conn_60.id,
          routing_mode: 'operator'
        }
      )
      binding_60 = described_class.sync_from_voice_channel!(channel_60)
      expect(channel_60.provider_config).not_to have_key('additional_numbers')
      expect(binding_60.metadata).not_to have_key('additional_numbers')
    end
  end

  describe 'strict malformed input and global ownership collision checks under advisory lock (F3)' do
    before do
      ch = create(
        :channel_voice,
        account: account_60,
        provider: 'wazo',
        phone_number: acc60_did,
        provider_config: {
          number_ref: 'wazo-acc60-owned',
          provider_connection_id: conn_60.id,
          routing_mode: 'operator',
          additional_numbers: ['+77002002009']
        }
      )
      described_class.sync_from_voice_channel!(ch)
    end

    it 'rejects non-array, blank, invalid, duplicate, or primary-duplicating additional_numbers' do
      ['not-an-array', [''], ['invalid-phone'], [old_did], [new_did, new_did], [new_did, new_did.delete_prefix('+')]].each do |bad_value|
        ch = build(
          :channel_voice,
          account: account_97,
          provider: 'wazo',
          phone_number: old_did,
          provider_config: {
            number_ref: 'wazo-bad',
            provider_connection_id: conn_97.id,
            routing_mode: 'operator',
            additional_numbers: bad_value
          }
        )
        expect(ch).not_to be_valid, "expected #{bad_value.inspect} to be rejected"
        expect(ch.errors[:provider_config]).to be_present
      end
    end

    it 'rejects cross-account collisions against primary phone_number and additional_numbers', :aggregate_failures do
      expect(described_class).to receive(:acquire_number_ownership_lock!).at_least(:once).and_call_original

      collide_primary = build(
        :channel_voice,
        account: account_97, provider: 'wazo', phone_number: old_did,
        provider_config: { number_ref: 'wazo-c1', provider_connection_id: conn_97.id, routing_mode: 'operator', additional_numbers: [acc60_did] }
      )
      expect(collide_primary).not_to be_valid
      expect(collide_primary.errors[:provider_config].join(' ')).to include('collides with an existing')

      collide_alias = build(
        :channel_voice,
        account: account_97, provider: 'wazo', phone_number: old_did,
        provider_config: { number_ref: 'wazo-c2', provider_connection_id: conn_97.id, routing_mode: 'operator', additional_numbers: ['+77002002009'] }
      )
      expect(collide_alias).not_to be_valid

      ch_97 = create(
        :channel_voice,
        account: account_97, provider: 'wazo', phone_number: old_did,
        provider_config: { number_ref: 'wazo-ok', provider_connection_id: conn_97.id, routing_mode: 'operator', additional_numbers: [new_did] }
      )
      described_class.sync_from_voice_channel!(ch_97)

      steal_primary = build(
        :channel_voice,
        account: account_60, provider: 'wazo', phone_number: new_did,
        provider_config: { number_ref: 'wazo-steal', provider_connection_id: conn_60.id, routing_mode: 'operator' }
      )
      expect(steal_primary).not_to be_valid
      expect(steal_primary.errors[:provider_config].join(' ')).to include('collides with an existing')
    end

    it 'rejects within-account collisions across distinct voice channels' do
      ch_one = create(
        :channel_voice,
        account: account_97,
        provider: 'wazo',
        phone_number: old_did,
        provider_config: {
          number_ref: 'wazo-97-one',
          provider_connection_id: conn_97.id,
          routing_mode: 'operator',
          additional_numbers: [new_did]
        }
      )
      described_class.sync_from_voice_channel!(ch_one)

      ch_two = build(
        :channel_voice,
        account: account_97,
        provider: 'wazo',
        phone_number: '+77001001099',
        provider_config: {
          number_ref: 'wazo-97-two',
          provider_connection_id: conn_97.id,
          routing_mode: 'operator',
          additional_numbers: [new_did]
        }
      )
      expect(ch_two).not_to be_valid
    end
  end

  describe 'ProviderConnection metadata secret hygiene (F5)' do
    it 'never serializes wazo_api_password in to_virtual_pbx_h even if accidentally present' do
      conn = create(
        :telephony_provider_connection,
        account: account_97,
        provider_kind: 'wazo',
        metadata: {
          'wazo_tenant_uuid' => 'tenant-one',
          'wazo_api_password_env' => 'TELEPHONY_WAZO_CUSTOM_PASS_ENV',
          'wazo_api_password' => 'never-expose-secret'
        }
      )
      serialized = conn.to_virtual_pbx_h
      expect(serialized[:metadata]).not_to have_key('wazo_api_password')
      expect(serialized.to_json).not_to include('never-expose-secret')
    end
  end

  describe 'direct NumberBinding primary/ingress/display/alias ownership & before_save enforcement (R3)' do
    let!(:owner_channel) do
      create(
        :channel_voice,
        account: account_97,
        provider: 'wazo',
        phone_number: old_did,
        provider_config: {
          number_ref: 'wazo-r3-owner',
          provider_connection_id: conn_97.id,
          routing_mode: 'operator',
          additional_numbers: [new_did]
        }
      )
    end
    let!(:owner_binding) { described_class.sync_from_voice_channel!(owner_channel) }
    let!(:foreign_channel) do
      create(
        :channel_voice,
        account: account_60,
        provider: 'wazo',
        phone_number: acc60_did,
        provider_config: {
          number_ref: 'wazo-r3-foreign',
          provider_connection_id: conn_60.id,
          routing_mode: 'operator'
        }
      )
    end
    let!(:foreign_binding) { described_class.sync_from_voice_channel!(foreign_channel) }

    it 'rejects direct NumberBinding primary, ingress, display, or duplicate-alias updates even with validate: false', :aggregate_failures do
      expect(owner_binding).to be_persisted

      foreign_binding.phone_number = new_did
      expect(foreign_binding.save).to be(false)
      expect(foreign_binding.errors[:phone_number]).to be_present

      foreign_binding.reload
      foreign_binding.ingress_number = old_did
      expect(foreign_binding.save).to be(false)

      foreign_binding.reload
      foreign_binding.display_phone_number = new_did
      expect(foreign_binding.save(validate: false)).to be(false)

      foreign_binding.reload
      foreign_binding.metadata = foreign_binding.metadata.merge('additional_numbers' => ['+77005556677', '77005556677'])
      expect(foreign_binding.save).to be(false)
      expect(foreign_binding.errors[:metadata]).to be_present
    end
  end

  describe 'two-thread PostgreSQL advisory lock serialization across concurrent writers (R3)' do
    self.use_transactional_tests = false

    def wait_for_backend_lock!(pid)
      Timeout.timeout(15) do
        loop do
          wait_type = ActiveRecord::Base.connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
          break if wait_type == 'Lock'

          sleep 0.02
        end
      end
    end

    def seed_concurrent_channels!
      ch97 = create(:channel_voice, account: account_97, provider: 'wazo', phone_number: old_did,
                                    provider_config: { number_ref: 'wazo-conc-97', provider_connection_id: conn_97.id, routing_mode: 'operator' })
      described_class.sync_from_voice_channel!(ch97)
      ch60 = create(:channel_voice, account: account_60, provider: 'wazo', phone_number: acc60_did,
                                    provider_config: { number_ref: 'wazo-conc-60', provider_connection_id: conn_60.id, routing_mode: 'operator' })
      [ch97, described_class.sync_from_voice_channel!(ch60)]
    end

    it 'serializes concurrent conflicting Channel::Voice and NumberBinding writes via pg_advisory_xact_lock so only one commits' do
      contested_did = '+77007778899'
      ch97, b60 = seed_concurrent_channels!
      locked, release, contender_pid, outcomes = Array.new(4) { Queue.new }

      writer_one = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Channel::Voice.transaction do
            c = Channel::Voice.find(ch97.id)
            locked << c.update(provider_config: c.provider_config.merge('additional_numbers' => [contested_did]))
            release.pop
          end
        end
      end
      expect(Timeout.timeout(15) { locked.pop }).to be(true)

      writer_two = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          contender_pid << conn.select_value('SELECT pg_backend_pid()')
          b = described_class.find(b60.id)
          b.phone_number = contested_did
          outcomes << [b.save, b.errors.full_messages.join('; ')]
        end
      end

      wait_for_backend_lock!(Timeout.timeout(15) { contender_pid.pop })
      release << true
      [writer_one, writer_two].each { |t| Timeout.timeout(20) { t.value } }
      second_saved, second_err = outcomes.pop

      expect([second_saved, second_err]).to match([false, a_string_including('collides with an existing')])
      expect([ch97.reload.provider_config['additional_numbers'], b60.reload.phone_number]).to eq([[contested_did], acc60_did])
    ensure
      release << true if release
      [writer_one, writer_two].compact.each { |t| t.join(20) }
    end
  end
end
