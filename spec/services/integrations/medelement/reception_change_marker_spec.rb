require 'rails_helper'

RSpec.describe Integrations::Medelement::ReceptionChangeMarker do
  let(:delta_detail) do
    {
      'RECEPTION_CODE' => 'rx-100',
      'PROFILE_CODE' => 'pat-42',
      'SPECIALIST_CODE' => 'doc-7',
      'STARTTIME' => '07.10.2026 10:00',
      'ENDTIME' => '07.10.2026 10:30:00',
      'ACTIVE' => '1',
      'REMOVED' => '0',
      'SERVICES' => [
        { 'CODE' => 'svc-a', 'PRICE' => 5000, 'PAID' => true },
        { 'CODE' => 'svc-b', 'PRICE' => 7500.0, 'COMMENT' => '' }
      ]
    }
  end

  let(:full_sweep_payload) do
    {
      'RECEPTION_CODE' => 'rx-100',
      'PATIENT_CODE' => 'pat-42',
      'COMPANY_CABINET_CODE' => 'cab-2',
      'specialistCode' => 'doc-7',
      'STARTTIME' => '2026-10-07T10:00:00.000',
      'ENDTIME' => '2026-10-07 10:30:00',
      'ACTIVE' => 1,
      'REMOVED' => 0,
      'PAID' => 1,
      'NOTIFY' => 1,
      'MARKER_CODE' => 'mk-99',
      'UPDATE_DATE' => '07.10.2026 10:01:00',
      'UPDATED_AT' => '2026-10-07 10:01:00',
      'UPDATE_DATETIME' => '2026-10-07T10:01:00',
      'SERVICES' => [
        { 'PAID' => '1', 'PRICE' => '5000', 'CODE' => 'svc-a' },
        { 'PRICE' => '7500', 'CODE' => 'svc-b', 'COMMENT' => nil }
      ]
    }
  end

  it 'computes the exact same marker for get_reception delta and full-sweep list+detail payloads' do
    expect(described_class.call(delta_detail, time_zone: 'Asia/Almaty')).to eq(
      described_class.call(full_sweep_payload, time_zone: 'Asia/Almaty')
    )
  end

  it 'matches clinic local timestamps with equivalent UTC timestamps' do
    utc_payload = full_sweep_payload.merge('STARTTIME' => '2026-10-07T05:00:00Z', 'ENDTIME' => '2026-10-07T05:30:00Z')
    expect(described_class.call(delta_detail, time_zone: 'Asia/Almaty')).to eq(
      described_class.call(utc_payload, time_zone: 'Asia/Almaty')
    )
  end

  it 'returns removed for any truthy REMOVED representation' do
    [1, '1', true, 'true'].each do |flag|
      expect(described_class.call(delta_detail.merge('REMOVED' => flag))).to eq('removed')
    end
  end

  it 'produces a different marker when service order (primary service) changes' do
    swapped = delta_detail.merge('SERVICES' => delta_detail['SERVICES'].reverse)
    expect(described_class.call(swapped)).not_to eq(described_class.call(delta_detail))
  end

  it 'produces a different marker when an explicit provider outcome status is present' do
    no_show = delta_detail.merge('VISIT_STATUS_NAME' => 'неявка')
    expect(described_class.call(no_show)).not_to eq(described_class.call(delta_detail))
    expect(described_class.call(no_show)).to eq(described_class.call(delta_detail.merge('STATUS' => 'no_show')))
  end

  it 'produces a different marker when a canonical reception field changes' do
    baseline = described_class.call(delta_detail)

    expect(described_class.call(delta_detail.merge('STARTTIME' => '07.10.2026 11:00'))).not_to eq(baseline)
    expect(described_class.call(delta_detail.merge('ACTIVE' => 0))).not_to eq(baseline)
    expect(described_class.call(delta_detail.merge('SPECIALIST_CODE' => 'doc-8'))).not_to eq(baseline)
    expect(described_class.call(delta_detail.merge('PROFILE_CODE' => 'pat-99'))).not_to eq(baseline)
    expect(described_class.call(delta_detail.merge('SERVICES' => [{ 'CODE' => 'svc-a', 'PRICE' => 5000 }]))).not_to eq(baseline)
  end

  it 'ignores the generated retry token when comparing real timestamps' do
    version = '2026-10-07T06:50:30Z'
    row = { 'UPDATE_DATE' => version }
    token = 'unconfirmed:2026100712'

    expect(described_class.latest_version([row], time_zone: 'Asia/Almaty', previous: token)).to eq(version)
    expect(described_class.latest_version([], time_zone: 'Asia/Almaty', previous: token)).to eq(token)
  end

  it 'compacts versions above 128 bytes and preserves stored tokens', :aggregate_failures, :mini_r21 do
    boundary = 'я' * 64
    long = "#{boundary}a"

    expect(described_class.compact_version(boundary)).to eq(boundary)
    expect(described_class.compact_version(long)).to eq("sha256:#{Digest::SHA256.hexdigest(long)}")
    expect(described_class.compact_version('raw:unconfirmed:123')).to eq('raw:unconfirmed:123')
    expect(described_class.compact_version(' ')).to be_nil
  end

  it 'leaves room to escape a short opaque version and hashes longer input by bytes', :aggregate_failures, :mini_r22 do
    boundary = "raw:#{'я' * 60}"
    long = "#{boundary}a"

    expect(described_class.encode_opaque(boundary)).to eq("raw:#{boundary}")
    expect(described_class.encode_opaque(boundary).bytesize).to eq(128)
    expect(described_class.encode_opaque(long)).to eq("sha256:#{Digest::SHA256.hexdigest(long)}")
    expect(described_class.encode_opaque('revision-a')).to eq('revision-a')
    expect(described_class.encode_opaque(' ')).to be_nil
  end

  %w[raw:2026-10-07T06:50:30Z unconfirmed:2026100712 sha256:2026-10-07T06:50:30Z].each do |raw|
    it "escapes the provider literal #{raw} once and treats it as opaque", :aggregate_failures, :mini_r22 do
      row = { 'UPDATE_DATE' => raw }
      token = "raw:#{raw}"

      expect(described_class.provider_updated_at(row)).to be_nil
      expect(described_class.latest_version([row], time_zone: 'Asia/Almaty')).to eq(token)
      expect(described_class.latest_version([], time_zone: 'Asia/Almaty', previous: token)).to eq(token)
    end
  end

  context 'with a known list version' do
    let(:version) { '2026-10-07T06:50:30Z' }
    let(:card) { delta_detail.merge('UPDATE_DATE' => version) }
    let(:matching_at) { Time.iso8601('2026-10-07T06:53:00Z') }

    def stale?(entries, detail = card, retrying: false)
      observation = { matching_applied_at: matching_at, retrying: retrying }
      described_class.stale_retry_state(detail, entries, time_zone: 'Asia/Almaty', retry_state: { 'v' => version }, observation: observation).present?
    end

    {
      'REMOVED' => true, 'STATUS' => 'неявка', 'ACTIVE' => false, 'STARTTIME' => '07.10.2026 10:10',
      'ENDTIME' => '07.10.2026 10:40', 'SPECIALIST_CODE' => 'doc-8'
    }.each do |field, value|
      it "rejects a matching old card when the list contradicts its #{field}" do
        expect(stale?([{ field => value, 'UPDATE_DATE' => version }])).to be true
      end
    end

    it 'ignores contradictions from list versions older than the newest reported change' do
      rows = [
        { 'STATUS' => 'неявка', 'UPDATE_DATE' => '2026-10-07T06:50:15Z' },
        { 'ACTIVE' => true, 'STARTTIME' => '2026-10-07T05:00:00Z', 'REMOVED' => false, 'UPDATE_DATE' => version }
      ]

      expect(stale?(rows)).to be false
    end

    it 'does not let an undated card close a pending retry even if it was previously applied after the list version' do
      detail = card.except('UPDATE_DATE')
      expect(stale?([], detail, retrying: true)).to be true
      expect(stale?([], detail)).to be false
    end

    context 'when the card reports removal' do
      let(:matching_at) { nil }
      let(:removed) { card.merge('REMOVED' => 1) }
      let(:no_show) { { 'STATUS' => 'no_show', 'UPDATE_DATE' => version } }

      it 'keeps retrying if the removal predates a dated no-show', :mini_r20 do
        older_removal = removed.merge('UPDATE_DATE' => '2026-10-07T06:45:00Z')

        expect(stale?([no_show], older_removal)).to be true
      end

      it 'keeps retrying if an undated row explicitly keeps the reception', :mini_r20 do
        expect(stale?([{ 'REMOVED' => 0 }], removed)).to be true
      end

      it 'does not confirm a removal from an older row or its undated copy', :mini_r21 do
        older = { 'REMOVED' => 1, 'UPDATE_DATE' => '2026-10-07T06:45:00Z' }
        [[], [older.except('UPDATE_DATE')]].each do |copies|
          expect(stale?([no_show, older, *copies], removed)).to be true
        end
      end

      it 'confirms a removal reported by a relevant undated row', :mini_r21 do
        expect(stale?([no_show, { 'REMOVED' => 1 }], removed)).to be false
      end
    end

    context 'with an older completed row beside the current no-show' do
      let(:no_show) { card.merge('VISIT_STATUS_NAME' => 'Не явился') }
      let(:completed) { delta_detail.merge('VISIT_STATUS_NAME' => 'Завершено') }
      let(:older) { completed.merge('UPDATE_DATE' => '2026-10-07T05:35:00Z') }

      it 'ignores canonical full, minimal, nil-services, and bad-date copies' do
        full = completed.except('PROFILE_CODE').merge('PATIENT_CODE' => ' pat-42 ', 'SERVICES' => full_sweep_payload.fetch('SERVICES'))
        minimal = completed.slice('RECEPTION_CODE', 'VISIT_STATUS_NAME')
        copies = [full, minimal, minimal.merge('SERVICES' => nil, 'PATIENT_CODE' => ' '), full.merge('DATE_EDIT' => 'bad', 'UPDATE_DATE' => 'bad')]

        copies.each { |copy| expect(stale?([older, no_show, copy], no_show)).to be false }
      end

      [1, true].each do |deleted|
        it "ignores a copy that omits an already deleted service with flag #{deleted}", :mini_r20 do
          active = completed.fetch('SERVICES').first
          original = older.merge('SERVICES' => [active.merge('DELETED' => 0), { CODE: 'svc-deleted', DELETED: deleted }])
          copy = completed.merge('SERVICES' => [active])

          expect(stale?([original, no_show, copy], no_show)).to be false
        end
      end

      {
        'different services' => { 'SERVICES' => [{ 'CODE' => 'svc-c' }] },
        'an explicit empty service list' => { 'SERVICES' => [] },
        'an all-deleted service list' => { 'SERVICES' => [{ 'CODE' => 'svc-a', 'DELETED' => 1 }, { 'CODE' => 'svc-b', 'DELETED' => true }] },
        'a different patient code' => { 'PATIENT_CODE' => 'pat-other' },
        'a different profile code' => { 'PROFILE_CODE' => 'pat-other' }
      }.each do |change, fields|
        it "keeps the conflict when the undated row asserts #{change}", :mini_r19, :mini_r20 do
          expect(stale?([older, no_show, completed.merge(fields)], no_show)).to be true
        end
      end

      it 'compares services and patient codes only between list rows' do
        listed = no_show.merge('SERVICES' => [], 'PATIENT_CODE' => 'pat-other')

        expect(stale?([older, listed], no_show)).to be false
      end
    end
  end

  describe '.stale_retry_state' do
    it 'matches a hashed version on an applied card and distinguishes the literal digest', :aggregate_failures, :mini_r21, :mini_r22 do
      raw = "#{'q' * 2999}1"
      token = "sha256:#{Digest::SHA256.hexdigest(raw)}"
      detail = delta_detail.merge('UPDATE_DATE' => raw)
      state = { 'v' => token }
      started_at = Time.iso8601('2026-10-07T06:55:00Z')
      observation = { started_at: started_at, matching_applied_at: Time.iso8601('2026-10-07T05:41:00Z'), retrying: true }

      expect(described_class.stale_retry_state(detail, [], time_zone: 'Asia/Almaty', retry_state: state, observation: observation)).to be_nil
      expect(described_class.stale_retry_state(detail.merge('UPDATE_DATE' => token), [], time_zone: 'Asia/Almaty',
                                                                                         retry_state: state, observation: observation)).to eq([token,
                                                                                                                                               nil])
    end

    it 'keeps 24 exact values and overflows the field on the 25th distinct value', :aggregate_failures, :mini_r21 do
      started_at = Time.iso8601('2026-10-07T06:55:00Z')
      times = Array.new(25) { |index| Time.iso8601('2026-10-07T05:01:00Z') + index.minutes }
      entries = times.map { |at| { 'STARTTIME' => at.iso8601 } }
      observation = { started_at: started_at }

      kept = described_class.stale_retry_state(delta_detail, entries.first(24), time_zone: 'Asia/Almaty', retry_state: {}, observation: observation)
      overflow = described_class.stale_retry_state(delta_detail, entries, time_zone: 'Asia/Almaty', retry_state: {}, observation: observation)

      expect(kept.last).to eq('STARTTIME' => times.first(24).map(&:iso8601))
      expect(overflow.last).to eq('STARTTIME' => true)
    end

    it 'retains an overflowed end time when the card reports an invalid interval', :mini_r21 do
      detail = delta_detail.merge('ENDTIME' => delta_detail.fetch('STARTTIME'))
      started_at = Time.iso8601('2026-10-07T06:55:00Z')
      expected = { 'ENDTIME' => true }
      stale = described_class.stale_retry_state(detail, [], time_zone: 'Asia/Almaty', retry_state: { 'e' => expected },
                                                            observation: { started_at: started_at })

      expect(stale.last).to eq(expected)
    end

    context 'with overflowed intervals from an undated poll', :mini_r22 do
      let(:started_at) { Time.iso8601('2026-10-07T06:55:00Z') }
      let(:overflow) { { 'STARTTIME' => true, 'ENDTIME' => true } }
      let(:listed) { { 'UPDATE_DATE' => '2026-10-07T06:54:40Z', 'STARTTIME' => '2026-10-07T05:25:00Z', 'ENDTIME' => '2026-10-07T05:45:00Z' } }
      let(:card) { delta_detail.merge(listed, 'STATUS' => 'no_show') }

      def pending_from(rows, detail: card, expected: overflow, version: "unconfirmed:#{started_at.to_i}")
        retry_state = { 'at' => started_at.to_i, 'v' => version, 'e' => expected }
        described_class.stale_retry_state(detail, rows, time_zone: 'Asia/Almaty', retry_state: retry_state,
                                                        observation: { started_at: started_at })&.last
      end

      it 'clears overflow when a dated row confirms both times' do
        expect(pending_from([listed])).to be_nil
      end

      it 'keeps overflow when the matching card predates the list' do
        older_card = card.merge('UPDATE_DATE' => '2026-10-07T06:50:00Z')

        expect(pending_from([listed], detail: older_card)).to eq(overflow)
      end

      it 'keeps overflow while the explicit no-show expectation is unresolved', :mini_r23 do
        completed = card.merge('STATUS' => 'Завершено')
        expected = overflow.merge('PROVIDER_STATUS' => 'no_show')

        expect(pending_from([listed], detail: completed, expected: expected)).to eq(expected)
      end

      it 'keeps both overflowed times when only one is confirmed', :mini_r23 do
        expect(pending_from([listed.except('ENDTIME')])).to eq(overflow)
      end

      it 'keeps overflow when the list is empty or the matching row is undated', :aggregate_failures do
        expect(pending_from([])).to eq(overflow)
        expect(pending_from([listed.except('UPDATE_DATE')])).to eq(overflow)
      end

      [nil, '2026-10-07T06:54:40Z'].each do |date|
        it "keeps both overflowed times with a conflicting sibling row with #{date || 'no date'}", :aggregate_failures, :mini_r23 do
          times = { 'STARTTIME' => '2026-10-07T05:30:00Z', 'ENDTIME' => '2026-10-07T05:50:00Z' }
          rows = [listed, times.merge('UPDATE_DATE' => date)]

          expect(pending_from(rows)).to eq(overflow)
          expect(pending_from(rows, version: listed.fetch('UPDATE_DATE'))).to eq(overflow)
        end
      end

      it 'keeps overflow when a sibling contradicts the card status', :mini_r23 do
        sibling = { 'STATUS' => 'completed', 'UPDATE_DATE' => listed.fetch('UPDATE_DATE') }

        expect(pending_from([listed, sibling])).to eq(overflow.merge('PROVIDER_STATUS' => 'completed'))
      end
    end

    it 'keeps retrying when the only card is a previously applied removal outside the overlap', :mini_r20 do
      started_at = Time.iso8601('2026-10-07T06:55:00Z')
      detail = delta_detail.merge('REMOVED' => 1, 'UPDATE_DATE' => '2026-10-07T05:35:00Z')
      observation = { started_at: started_at, matching_applied_at: started_at - 74.minutes, overlap_start: started_at - 3.minutes }
      rows = [{ 'STATUS' => 'no_show' }]

      expect(described_class.stale_retry_state(detail, rows, time_zone: 'Asia/Almaty', retry_state: {}, observation: observation))
        .to eq(["unconfirmed:#{started_at.to_i}", { 'PROVIDER_STATUS' => 'no_show' }])
    end

    it 'unions saved and repeated outcomes including scheduled', :mini_r19 do
      started_at = Time.iso8601('2026-10-07T06:55:00Z')
      version = "unconfirmed:#{started_at.to_i}"
      retry_state = { 'at' => started_at.to_i, 'v' => version, 'e' => { 'PROVIDER_STATUS' => nil } }
      detail = delta_detail.merge('VISIT_STATUS_NAME' => 'Завершено', 'UPDATE_DATE' => '2026-10-07T06:25:00Z')
      entries = [{ 'STATUS' => 'no_show' }, { 'STATUS' => 'scheduled' }, { 'STATUS' => 'no_show' }]
      observation = { started_at: started_at, retrying: true }

      expect(described_class.stale_retry_state(detail, entries, time_zone: 'Asia/Almaty', retry_state: retry_state, observation: observation))
        .to eq([version, { 'PROVIDER_STATUS' => [nil, 'no_show'] }])
    end
  end
end
