import { describe, expect, it } from 'vitest';

import {
  assertCrmEditCurrent,
  buildDealUpdatePayload,
  changedDraftPayload,
  changedObjectKeys,
  createCrmConflictStateMachine,
  isStaleCrmError,
  rebaseSnapshotLockVersion,
} from './conflictDraft';

const deferred = () => {
  let resolve;
  let reject;
  const promise = new Promise((resolvePromise, rejectPromise) => {
    resolve = resolvePromise;
    reject = rejectPromise;
  });
  return { promise, reject, resolve };
};

describe('CRM conflict draft helpers', () => {
  it('retries only fields changed by the local draft', () => {
    expect(
      changedDraftPayload(
        {
          description: 'Server baseline',
          lock_version: 1,
          owner_id: 4,
          title: 'Original',
        },
        {
          description: 'Server baseline',
          lock_version: 3,
          owner_id: 4,
          title: 'Local draft',
        },
        ['lock_version']
      )
    ).toEqual({ title: 'Local draft' });
  });

  it('sends only changed custom-field keys and nulls for local clears', () => {
    expect(
      changedObjectKeys(
        { cleared: 'remove me', local: 1, remote: 1 },
        { local: 2, remote: 1 }
      )
    ).toEqual({ cleared: null, local: 2 });

    expect(
      changedDraftPayload(
        { custom_attributes: { local: 1, remote: 1 } },
        { custom_attributes: { local: 2, remote: 1 } }
      )
    ).toEqual({ custom_attributes: { local: 2 } });
  });

  it('rejects a local save when realtime advanced the record version', () => {
    expect(() =>
      assertCrmEditCurrent({ id: 7, lockVersion: 1 }, { id: 7, lockVersion: 2 })
    ).toThrow('STALE_RECORD');
  });

  it('rebases only the lock version and preserves the original baseline', () => {
    const snapshot = {
      deal: { id: 7, lockVersion: 1, ownerId: 4, title: 'Original' },
      payload: { owner_id: 4, title: 'Original' },
    };

    expect(
      rebaseSnapshotLockVersion(snapshot, 'deal', {
        id: 7,
        lockVersion: 3,
        ownerId: 9,
        title: 'Changed elsewhere',
      })
    ).toEqual({
      deal: { id: 7, lockVersion: 3, ownerId: 4, title: 'Original' },
      payload: { owner_id: 4, title: 'Original' },
    });
  });

  it('recognizes an Axios stale response instead of the transport code', () => {
    expect(
      isStaleCrmError({
        code: 'ERR_BAD_REQUEST',
        message: 'Request failed with status code 409',
        response: {
          status: 409,
          data: { code: 'STALE_RECORD', error: 'Stale object' },
        },
      })
    ).toBe(true);
  });

  it('publishes only the current authoritative conflict reload', async () => {
    const pending = deferred();
    let recordId = 7;
    const applyAuthoritative = vi.fn();
    const machine = createCrmConflictStateMachine();

    machine.markStale();
    const reload = machine.reload({
      applyAuthoritative,
      isCurrentRecord: requestedId => recordId === requestedId,
      loadAuthoritative: () => pending.promise,
      recordId,
    });
    recordId = 8;
    machine.reset();
    pending.resolve({ id: 7, lockVersion: 2 });

    await expect(reload).resolves.toBe(false);
    expect(applyAuthoritative).not.toHaveBeenCalled();
    expect(machine.state).toMatchObject({
      active: false,
      hasAuthoritative: false,
      isReloading: false,
      reloadFailed: false,
    });
  });

  it('includes visual default currency in PATCH when saving amount_minor on a deal with null currency', () => {
    const baseline = { amount_minor: 0, currency: 'KZT', title: 'Deal 114775' };
    const requested = {
      amount_minor: 3500000,
      currency: 'KZT',
      title: 'Deal 114775',
    };

    expect(
      buildDealUpdatePayload({
        baselinePayload: baseline,
        deal: { id: 114775, amountMinor: null, currency: null },
        excludedKeys: ['closing_reasons', 'lock_version', 'stage_id'],
        fallbackCurrency: 'KZT',
        requestedPayload: requested,
      })
    ).toEqual({
      amount_minor: 3500000,
      currency: 'KZT',
    });
  });

  it('does not add currency when editing unrelated fields on a deal without amount or currency', () => {
    const baseline = { amount_minor: 0, currency: 'KZT', title: 'Deal 1' };
    const requested = {
      amount_minor: 0,
      currency: 'KZT',
      title: 'Renamed deal',
    };

    expect(
      buildDealUpdatePayload({
        baselinePayload: baseline,
        deal: { id: 1, amountMinor: null, currency: null },
        excludedKeys: ['closing_reasons', 'lock_version', 'stage_id'],
        fallbackCurrency: 'KZT',
        requestedPayload: requested,
      })
    ).toEqual({
      title: 'Renamed deal',
    });
  });

  it('includes fallback currency when editing a legacy deal that has amount_minor but null currency', () => {
    const baseline = { amount_minor: 50000, currency: 'KZT', title: 'Legacy' };
    const requested = {
      amount_minor: 50000,
      currency: 'KZT',
      title: 'Updated legacy',
    };

    expect(
      buildDealUpdatePayload({
        baselinePayload: baseline,
        deal: { id: 2, amountMinor: 50000, currency: null },
        fallbackCurrency: 'KZT',
        requestedPayload: requested,
      })
    ).toEqual({
      currency: 'KZT',
      title: 'Updated legacy',
    });
  });

  it('does not force currency when clearing amount_minor to null', () => {
    const baseline = { amount_minor: 50000, currency: 'KZT', title: 'Deal' };
    const requested = {
      amount_minor: null,
      currency: 'KZT',
      title: 'Deal',
    };

    expect(
      buildDealUpdatePayload({
        baselinePayload: baseline,
        deal: { id: 3, amountMinor: 50000, currency: null },
        fallbackCurrency: 'KZT',
        requestedPayload: requested,
      })
    ).toEqual({
      amount_minor: null,
    });
  });

  it('does not redundantly send currency when the deal already persists currency', () => {
    const baseline = { amount_minor: 50000, currency: 'USD', title: 'Deal' };
    const requested = {
      amount_minor: 75000,
      currency: 'USD',
      title: 'Deal',
    };

    expect(
      buildDealUpdatePayload({
        baselinePayload: baseline,
        deal: { id: 4, amountMinor: 50000, currency: 'USD' },
        fallbackCurrency: 'KZT',
        requestedPayload: requested,
      })
    ).toEqual({
      amount_minor: 75000,
    });
  });

  it('includes draft currency on 409 retry when server changed currency from null to USD', () => {
    const baseline = {
      amount_minor: null,
      currency: 'KZT',
      title: 'Deal 114775',
    };
    const requested = {
      amount_minor: 3500000,
      currency: 'KZT',
      title: 'Deal 114775',
    };

    expect(
      buildDealUpdatePayload({
        baselinePayload: baseline,
        deal: {
          id: 114775,
          amountMinor: 100000,
          currency: 'USD',
          lockVersion: 2,
        },
        excludedKeys: ['closing_reasons', 'lock_version', 'stage_id'],
        fallbackCurrency: 'KZT',
        requestedPayload: requested,
      })
    ).toEqual({
      amount_minor: 3500000,
      currency: 'KZT',
    });
  });

  it('keeps explicit currency and 0 amount when entering 0 on a null-amount deal', () => {
    const baseline = {
      amount_minor: null,
      currency: 'KZT',
      title: 'Deal 114775',
    };
    const requested = {
      amount_minor: 0,
      currency: 'KZT',
      title: 'Deal 114775',
    };

    expect(
      buildDealUpdatePayload({
        baselinePayload: baseline,
        deal: { id: 114775, amountMinor: null, currency: null },
        excludedKeys: ['closing_reasons', 'lock_version', 'stage_id'],
        fallbackCurrency: 'KZT',
        requestedPayload: requested,
      })
    ).toEqual({
      amount_minor: 0,
      currency: 'KZT',
    });
  });

  it('does not overwrite server currency when retrying an unrelated title edit after 409', () => {
    const baseline = {
      amount_minor: 50000,
      currency: 'KZT',
      title: 'Old title',
    };
    const requested = {
      amount_minor: 50000,
      currency: 'KZT',
      title: 'New title',
    };

    expect(
      buildDealUpdatePayload({
        baselinePayload: baseline,
        deal: { id: 5, amountMinor: 50000, currency: 'USD', lockVersion: 2 },
        fallbackCurrency: 'KZT',
        requestedPayload: requested,
      })
    ).toEqual({
      title: 'New title',
    });
  });

  it('keeps a conflict retryable after an authoritative reload failure', async () => {
    const machine = createCrmConflictStateMachine();

    machine.markStale();
    await expect(
      machine.reload({
        applyAuthoritative: vi.fn(),
        isCurrentRecord: requestedId => requestedId === 7,
        loadAuthoritative: vi
          .fn()
          .mockRejectedValue(new Error('reload failed')),
        recordId: 7,
      })
    ).resolves.toBe(true);
    expect(machine.state).toMatchObject({
      active: true,
      hasAuthoritative: false,
      isReloading: false,
      reloadFailed: true,
    });
  });
});
