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
          additional_numbers: [' +7 (700) 100-10-02 ', new_did]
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

    it 'rejects non-array, blank, invalid, or primary-duplicating additional_numbers' do
      ['not-an-array', [''], ['invalid-phone'], [old_did]].each do |bad_value|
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
end
