import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { createPinia, setActivePinia } from 'pinia';

import { CALENDAR_STORAGE_KEY } from 'dashboard/routes/dashboard/scheduling/constants';
import { useCrmReferencesStore } from 'dashboard/stores/crm/references';
import { useSchedulingCalendarStore } from './calendar';

const { showMock } = vi.hoisted(() => ({
  showMock: vi.fn(),
}));

vi.mock('dashboard/api/scheduling/calendar', () => ({
  default: {
    show: showMock,
  },
}));

describe('useSchedulingCalendarStore', () => {
  beforeEach(() => {
    setActivePinia(createPinia());
    window.localStorage.clear();
    showMock.mockReset();
  });

  afterEach(() => vi.useRealTimers());

  it('restores the last specialists and view on return, but starts at today', () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date('2026-11-03T18:30:00Z'));
    const store = useSchedulingCalendarStore();
    store.setWorkspaceTimezone('Asia/Almaty');
    store.enterCalendar({ accountId: 74, userId: 9, mobile: true });
    expect(store.currentView).toBe('day');
    expect(store.currentPresentation).toBe('list');
    expect(store.selectedResourceIds).toEqual([]);
    store.setSelectedResources([3]);
    store.setPresentation('calendar');
    store.setView('week');
    store.setAnchorDate('2025-01-01T12:00:00Z');
    store.enterCalendar({ accountId: 74, userId: 9, mobile: true });
    expect(store.selectedResourceIds).toEqual([3]);
    expect(store.currentView).toBe('week');
    expect(store.currentPresentation).toBe('calendar');
    expect(store.anchorDate).toBe('2026-11-03T07:00:00.000Z');
    expect(store.currentRange.from.toISOString()).toBe(
      '2026-11-01T19:00:00.000Z'
    );
    expect(
      JSON.parse(localStorage.getItem(`${CALENDAR_STORAGE_KEY}:74:9`))
    ).not.toHaveProperty('anchorDate');
  });

  it('isolates account and actor preferences including an explicitly empty selection', () => {
    const store = useSchedulingCalendarStore();
    store.enterCalendar({ accountId: 74, userId: 9 });
    store.setSelectedResources([3]);
    store.enterCalendar({ accountId: 75, userId: 9, mobile: true });
    expect(store.selectedResourceIds).toEqual([]);
    expect(store.currentPresentation).toBe('list');
    store.setSelectedResources([5]);
    store.enterCalendar({ accountId: 74, userId: 10 });
    expect(store.selectedResourceIds).toEqual([]);
    store.enterCalendar({ accountId: 74, userId: 9 });
    expect(store.selectedResourceIds).toEqual([3]);
    store.setSelectedResources([]);
    store.enterCalendar({ accountId: 74, userId: 9 });
    expect(store.selectedResourceIds).toEqual([]);
  });

  it('uses the workspace day across midnight and preserves an explicit date and manual navigation', async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date('2026-11-03T19:05:00Z'));
    const store = useSchedulingCalendarStore();
    store.setWorkspaceTimezone('Asia/Almaty');
    store.enterCalendar({ accountId: 74, userId: 9, mobile: true });
    expect(store.anchorDate).toBe('2026-11-04T07:00:00.000Z');
    store.enterCalendar({
      accountId: 74,
      userId: 9,
      mobile: true,
      date: '2026-11-10T07:00:00Z',
    });
    expect(store.anchorDate).toBe('2026-11-10T07:00:00.000Z');
    store.shiftAnchor(1);
    showMock.mockResolvedValue({ data: { payload: {} } });
    await store.fetchCalendar();
    expect(store.anchorDate).toBe('2026-11-11T07:00:00.000Z');
    expect(showMock).toHaveBeenLastCalledWith(
      expect.objectContaining({ from: '2026-11-10T19:00:00.000Z' })
    );
  });

  it('does not attribute legacy preferences or invalid resource IDs to the current actor', () => {
    localStorage.setItem(
      CALENDAR_STORAGE_KEY,
      JSON.stringify({ selectedResourceIds: [99], currentView: 'month' })
    );
    const store = useSchedulingCalendarStore();
    store.enterCalendar({ accountId: 74, userId: 9, mobile: true });
    expect(store.selectedResourceIds).toEqual([]);
    expect(store.currentView).toBe('day');
    localStorage.setItem(
      `${CALENDAR_STORAGE_KEY}:74:9`,
      JSON.stringify({
        selectedResourceIds: [3, '3', 0, -2, 'bad'],
        currentView: 'invalid',
      })
    );
    store.enterCalendar({ accountId: 74, userId: 9, mobile: true });
    expect(store.selectedResourceIds).toEqual([3]);
    expect(store.currentView).toBe('day');
  });

  it('rejects a late response from the previous account entry', async () => {
    const store = useSchedulingCalendarStore();
    store.enterCalendar({ accountId: 74, userId: 9 });
    store.setSelectedResources([3]);
    let resolveOld;
    showMock.mockReturnValueOnce(
      new Promise(resolve => {
        resolveOld = resolve;
      })
    );
    const oldRequest = store.fetchCalendar();
    store.enterCalendar({ accountId: 75, userId: 9 });
    resolveOld({
      data: { payload: { resources: [{ id: 3 }], appointments: [{ id: 1 }] } },
    });
    await oldRequest;
    expect(store.resources).toEqual([]);
    expect(store.appointments).toEqual([]);
    expect(store.selectedResourceIds).toEqual([]);
    expect(store.ui.isLoading).toBe(false);
  });

  it('hydrates saved single-select preference and requests the calendar payload with filters', async () => {
    window.localStorage.setItem(
      `${CALENDAR_STORAGE_KEY}:74:9`,
      JSON.stringify({
        anchorDate: '2026-03-09T00:00:00.000Z',
        currentView: 'day',
        selectedResourceIds: ['5'],
      })
    );

    showMock.mockResolvedValue({
      data: {
        payload: {
          appointments: [],
          break_rules: [],
          expenses: [],
          holidays: [],
          payments: [],
          range: {
            from: '2026-03-08T18:00:00.000Z',
            to: '2026-03-09T17:59:59.999Z',
          },
          resources: [{ id: 5, name: 'Dr. Sam' }],
          slots: [],
          time_offs: [],
          work_rules: [],
          workday_overrides: [],
        },
      },
    });

    const store = useSchedulingCalendarStore();
    store.enterCalendar({
      accountId: 74,
      userId: 9,
      now: new Date('2026-11-03T18:00:00Z'),
    });
    store.setStatusFilters(['confirmed']);

    const payload = await store.fetchCalendar();

    expect(store.currentView).toBe('day');
    expect(store.anchorDate).toBe(new Date(2026, 10, 3, 12).toISOString());
    expect(store.selectedResourceIds).toEqual([5]);
    expect(showMock).toHaveBeenCalledWith(
      expect.objectContaining({
        include_slots: true,
        resource_ids: '5',
        status: 'confirmed',
        view: 'day',
      })
    );
    expect(payload.resources).toEqual([{ id: 5, name: 'Dr. Sam' }]);
    expect(store.visibleResources).toEqual([{ id: 5, name: 'Dr. Sam' }]);
  });

  it('normalizes legacy multi-select saved preferences into the single-select model', () => {
    window.localStorage.setItem(
      `${CALENDAR_STORAGE_KEY}:74:9`,
      JSON.stringify({
        currentView: 'week',
        selectedResourceIds: ['5', '8'],
      })
    );

    const store = useSchedulingCalendarStore();
    store.enterCalendar({ accountId: 74, userId: 9 });

    expect(store.selectedResourceIds).toEqual([]);
    expect(
      JSON.parse(window.localStorage.getItem(`${CALENDAR_STORAGE_KEY}:74:9`))
        .selectedResourceIds
    ).toEqual([]);
  });

  it('requests Workspace-timezone day boundaries once a timezone is set', async () => {
    showMock.mockResolvedValue({ data: { payload: {} } });
    const store = useSchedulingCalendarStore();
    store.setView('day');
    // 20:30 UTC on 8 March is already 9 March in Almaty (UTC+5).
    store.setAnchorDate('2026-03-08T20:30:00.000Z');
    store.setWorkspaceTimezone('Asia/Almaty');

    await store.fetchCalendar();

    expect(showMock).toHaveBeenCalledWith(
      expect.objectContaining({
        from: '2026-03-08T19:00:00.000Z',
        to: '2026-03-09T18:59:59.999Z',
        view: 'day',
      })
    );
    expect(store.currentRange.from.toISOString()).toBe(
      '2026-03-08T19:00:00.000Z'
    );
  });

  it('keeps browser-local day boundaries without a Workspace timezone', async () => {
    showMock.mockResolvedValue({ data: { payload: {} } });
    const store = useSchedulingCalendarStore();
    store.setView('day');
    store.setAnchorDate('2026-03-08T20:30:00.000Z');

    await store.fetchCalendar();

    // The browser-local day of the anchor, in any process timezone.
    const anchor = new Date('2026-03-08T20:30:00.000Z');
    const localDay = [
      anchor.getFullYear(),
      anchor.getMonth(),
      anchor.getDate(),
    ];
    expect(showMock).toHaveBeenCalledWith(
      expect.objectContaining({
        from: new Date(...localDay).toISOString(),
        to: new Date(...localDay, 23, 59, 59, 999).toISOString(),
      })
    );
  });

  it('shifts the anchor across Workspace calendar days', () => {
    const store = useSchedulingCalendarStore();
    store.setView('day');
    store.setAnchorDate('2026-03-08T20:30:00.000Z');
    store.setWorkspaceTimezone('Asia/Almaty');

    store.shiftAnchor(1);

    expect(store.anchorDate).toBe('2026-03-09T20:30:00.000Z');
    expect(store.currentRange.from.toISOString()).toBe(
      '2026-03-09T19:00:00.000Z'
    );
  });

  it('keeps realtime appointments that fall inside the Workspace day', () => {
    const store = useSchedulingCalendarStore();
    store.currentView = 'day';
    store.anchorDate = '2026-03-09T06:00:00.000Z';
    store.setWorkspaceTimezone('Asia/Almaty');

    // 19:30 UTC on 8 March is 00:30 on 9 March in Almaty.
    store.syncAppointment({
      ends_at: '2026-03-08T20:00:00.000Z',
      id: 11,
      resource_id: 5,
      starts_at: '2026-03-08T19:30:00.000Z',
      status: 'confirmed',
    });

    expect(store.payload.appointments.map(item => item.id)).toEqual([11]);
  });

  it('passes appointment custom field filters to the calendar request', async () => {
    showMock.mockResolvedValue({
      data: {
        payload: {
          appointments: [],
          break_rules: [],
          expenses: [],
          holidays: [],
          payments: [],
          range: {
            from: '2026-03-09T00:00:00.000Z',
            to: '2026-03-16T00:00:00.000Z',
          },
          resources: [],
          slots: [],
          time_offs: [],
          work_rules: [],
          workday_overrides: [],
        },
      },
    });

    const store = useSchedulingCalendarStore();
    store.setCustomAttributeFilters({
      notes: { operator: 'contains', value: 'follow-up' },
      needs_lab: [true],
      visit_reason: ['follow_up'],
    });

    await store.fetchCalendar();

    expect(showMock).toHaveBeenCalledWith(
      expect.objectContaining({
        custom_attribute_filters: {
          notes: { operator: 'contains', value: 'follow-up' },
          needs_lab: [true],
          visit_reason: ['follow_up'],
        },
      })
    );
  });

  it('shows all appointment statuses by default and excludes cancelled when hideCancelledAppointments is enabled', async () => {
    showMock.mockResolvedValue({ data: { payload: {} } });
    const store = useSchedulingCalendarStore();

    store.enterCalendar({ accountId: 74, userId: 9 });
    await store.fetchCalendar();

    expect(showMock.mock.calls.at(-1)[0]).not.toHaveProperty('status');

    store.setHideCancelledAppointments(true);
    await store.fetchCalendar();

    expect(showMock).toHaveBeenLastCalledWith(
      expect.objectContaining({
        status: 'scheduled,confirmed,completed,no_show',
      })
    );
    expect(
      JSON.parse(window.localStorage.getItem(`${CALENDAR_STORAGE_KEY}:74:9`))
        .hideCancelledAppointments
    ).toBe(true);
  });

  it('resets all appointment filters without changing calendar navigation', () => {
    const store = useSchedulingCalendarStore();
    store.setStatusFilters(['confirmed']);
    store.setCustomAttributeFilters({ visit_reason: ['follow_up'] });
    store.setHideCancelledAppointments(true);
    store.setView('month');

    store.resetFilters();

    expect(store.statusFilters).toEqual([]);
    expect(store.customAttributeFilters).toEqual({});
    expect(store.hideCancelledAppointments).toBe(false);
    expect(store.currentView).toBe('month');
  });

  it('exposes all loaded specialists when no specialist filter is selected (All specialists)', () => {
    const store = useSchedulingCalendarStore();

    store.payload = {
      appointments: [],
      breakRules: [],
      expenses: [],
      holidays: [],
      payments: [],
      range: { from: null, to: null },
      resources: [
        { id: 5, name: 'Dr. Sam' },
        { id: 8, name: 'Dr. Lee' },
      ],
      slots: [],
      timeOffs: [],
      workRules: [],
      workdayOverrides: [],
    };

    expect(store.selectedResourceIds).toEqual([]);
    expect(store.visibleResources).toEqual([
      { id: 5, name: 'Dr. Sam' },
      { id: 8, name: 'Dr. Lee' },
    ]);
  });

  it('merges updated appointment finance snapshots into the calendar payload', () => {
    const store = useSchedulingCalendarStore();

    store.payload = {
      appointments: [
        {
          id: 3,
          startsAt: '2026-03-11T08:00:00.000Z',
        },
      ],
      breakRules: [],
      expenses: [
        { appointmentId: 3, id: 201 },
        { appointmentId: 9, id: 202 },
      ],
      holidays: [],
      payments: [
        { appointmentId: 3, createdAt: '2026-03-11T08:05:00.000Z', id: 301 },
        { appointmentId: 9, createdAt: '2026-03-10T08:05:00.000Z', id: 302 },
      ],
      range: { from: null, to: null },
      resources: [],
      slots: [],
      timeOffs: [],
      workRules: [],
      workdayOverrides: [],
    };

    store.upsertAppointment({
      ends_at: '2026-03-11T09:00:00.000Z',
      expense: { appointment_id: 3, id: 401 },
      id: 3,
      payments: [
        {
          appointment_id: 3,
          created_at: '2026-03-11T08:30:00.000Z',
          id: 501,
        },
      ],
      starts_at: '2026-03-11T08:30:00.000Z',
    });

    expect(store.payload.appointments).toEqual([
      {
        endsAt: '2026-03-11T09:00:00.000Z',
        expense: { appointmentId: 3, id: 401 },
        id: 3,
        payments: [
          {
            appointmentId: 3,
            createdAt: '2026-03-11T08:30:00.000Z',
            id: 501,
          },
        ],
        startsAt: '2026-03-11T08:30:00.000Z',
      },
    ]);
    expect(store.payload.expenses).toEqual([
      { appointmentId: 3, id: 401 },
      { appointmentId: 9, id: 202 },
    ]);
    expect(store.payload.payments).toEqual([
      { appointmentId: 3, createdAt: '2026-03-11T08:30:00.000Z', id: 501 },
      { appointmentId: 9, createdAt: '2026-03-10T08:05:00.000Z', id: 302 },
    ]);
  });

  it('removes synced appointments that no longer match active filters', () => {
    const store = useSchedulingCalendarStore();
    store.currentView = 'week';
    store.anchorDate = '2026-03-09T00:00:00.000Z';
    store.selectedResourceIds = [5];
    store.statusFilters = ['confirmed'];
    store.payload = {
      appointments: [
        {
          id: 3,
          resourceId: 5,
          startsAt: '2026-03-11T08:00:00.000Z',
          endsAt: '2026-03-11T08:30:00.000Z',
          status: 'confirmed',
        },
      ],
      breakRules: [],
      expenses: [],
      holidays: [],
      payments: [],
      range: { from: null, to: null },
      resources: [],
      slots: [],
      timeOffs: [],
      workRules: [],
      workdayOverrides: [],
    };

    store.syncAppointment({
      id: 3,
      resource_id: 9,
      starts_at: '2026-03-11T08:00:00.000Z',
      ends_at: '2026-03-11T08:30:00.000Z',
      status: 'cancelled',
    });

    expect(store.payload.appointments).toEqual([]);
  });

  it('keeps synced appointments when they stay inside the active view and filters', () => {
    const store = useSchedulingCalendarStore();
    store.currentView = 'week';
    store.anchorDate = '2026-03-09T00:00:00.000Z';
    store.selectedResourceIds = [5];
    store.statusFilters = ['confirmed'];

    store.syncAppointment({
      id: 7,
      resource_id: 5,
      starts_at: '2026-03-11T09:00:00.000Z',
      ends_at: '2026-03-11T09:30:00.000Z',
      status: 'confirmed',
    });

    expect(store.payload.appointments).toEqual([
      {
        id: 7,
        resourceId: 5,
        startsAt: '2026-03-11T09:00:00.000Z',
        endsAt: '2026-03-11T09:30:00.000Z',
        status: 'confirmed',
      },
    ]);
  });

  it('applies cancelled visibility to realtime appointment updates', () => {
    const store = useSchedulingCalendarStore();
    store.currentView = 'week';
    store.anchorDate = '2026-03-09T00:00:00.000Z';

    const cancelledAppointment = {
      ends_at: '2026-03-11T09:30:00.000Z',
      id: 7,
      resource_id: 5,
      starts_at: '2026-03-11T09:00:00.000Z',
      status: 'cancelled',
    };

    store.syncAppointment(cancelledAppointment);
    expect(store.payload.appointments).toHaveLength(1);
    expect(store.payload.appointments[0].status).toBe('cancelled');

    store.setHideCancelledAppointments(true);
    store.syncAppointment(cancelledAppointment);

    expect(store.payload.appointments).toEqual([]);
  });

  it('removes synced appointments that no longer match active custom field filters', () => {
    const store = useSchedulingCalendarStore();
    const crmReferencesStore = useCrmReferencesStore();
    crmReferencesStore.fieldDefinitions.appointment = [
      {
        fieldType: 'select',
        key: 'visit_reason',
      },
    ];

    store.currentView = 'week';
    store.anchorDate = '2026-03-09T00:00:00.000Z';
    store.setCustomAttributeFilters({
      visit_reason: ['follow_up'],
    });
    store.payload = {
      appointments: [
        {
          customAttributes: { visit_reason: 'follow_up' },
          endsAt: '2026-03-11T08:30:00.000Z',
          id: 3,
          resourceId: 5,
          startsAt: '2026-03-11T08:00:00.000Z',
          status: 'confirmed',
        },
      ],
      breakRules: [],
      expenses: [],
      holidays: [],
      payments: [],
      range: { from: null, to: null },
      resources: [],
      slots: [],
      timeOffs: [],
      workRules: [],
      workdayOverrides: [],
    };

    store.syncAppointment({
      custom_attributes: { visit_reason: 'initial' },
      ends_at: '2026-03-11T08:30:00.000Z',
      id: 3,
      resource_id: 5,
      starts_at: '2026-03-11T08:00:00.000Z',
      status: 'confirmed',
    });

    expect(store.payload.appointments).toEqual([]);
  });

  it('keeps synced appointments that still match active custom field filters', () => {
    const store = useSchedulingCalendarStore();
    const crmReferencesStore = useCrmReferencesStore();
    crmReferencesStore.fieldDefinitions.appointment = [
      {
        fieldType: 'select',
        key: 'visit_reason',
      },
    ];

    store.currentView = 'week';
    store.anchorDate = '2026-03-09T00:00:00.000Z';
    store.setCustomAttributeFilters({
      visit_reason: ['follow_up'],
    });

    store.syncAppointment({
      custom_attributes: { visit_reason: 'follow_up' },
      ends_at: '2026-03-11T09:30:00.000Z',
      id: 7,
      resource_id: 5,
      starts_at: '2026-03-11T09:00:00.000Z',
      status: 'confirmed',
    });

    expect(store.payload.appointments).toEqual([
      {
        customAttributes: { visit_reason: 'follow_up' },
        endsAt: '2026-03-11T09:30:00.000Z',
        id: 7,
        resourceId: 5,
        startsAt: '2026-03-11T09:00:00.000Z',
        status: 'confirmed',
      },
    ]);
  });

  it('ignores stale calendar responses that finish after a newer filtered request', async () => {
    const store = useSchedulingCalendarStore();
    let resolveFirstRequest;
    let resolveSecondRequest;

    showMock
      .mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveFirstRequest = resolve;
          })
      )
      .mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveSecondRequest = resolve;
          })
      );

    store.selectedResourceIds = [5];
    const firstRequest = store.fetchCalendar();

    store.selectedResourceIds = [8];
    const secondRequest = store.fetchCalendar();

    resolveSecondRequest({
      data: {
        payload: {
          appointments: [
            {
              id: 8,
              resource_id: 8,
              starts_at: '2026-03-11T09:00:00.000Z',
              ends_at: '2026-03-11T09:30:00.000Z',
            },
          ],
          break_rules: [],
          expenses: [],
          holidays: [],
          payments: [],
          range: {
            from: '2026-03-09T00:00:00.000Z',
            to: '2026-03-16T00:00:00.000Z',
          },
          resources: [{ id: 8, name: 'Dr. Eight' }],
          slots: [],
          time_offs: [],
          work_rules: [],
          workday_overrides: [],
        },
      },
    });

    await secondRequest;

    resolveFirstRequest({
      data: {
        payload: {
          appointments: [
            {
              id: 5,
              resource_id: 5,
              starts_at: '2026-03-11T08:00:00.000Z',
              ends_at: '2026-03-11T08:30:00.000Z',
            },
          ],
          break_rules: [],
          expenses: [],
          holidays: [],
          payments: [],
          range: {
            from: '2026-03-09T00:00:00.000Z',
            to: '2026-03-16T00:00:00.000Z',
          },
          resources: [{ id: 5, name: 'Dr. Five' }],
          slots: [],
          time_offs: [],
          work_rules: [],
          workday_overrides: [],
        },
      },
    });

    await firstRequest;

    expect(store.payload.resources).toEqual([{ id: 8, name: 'Dr. Eight' }]);
    expect(store.payload.appointments).toEqual([
      {
        endsAt: '2026-03-11T09:30:00.000Z',
        id: 8,
        resourceId: 8,
        startsAt: '2026-03-11T09:00:00.000Z',
      },
    ]);
  });

  it('tracks authoritative fetch freshness across overlapping fetchCalendar and refresh calls', async () => {
    const store = useSchedulingCalendarStore();
    store.setSelectedResources([101]);

    let resolveFirst;
    let resolveSecond;
    showMock
      .mockReturnValueOnce(
        new Promise(resolve => {
          resolveFirst = resolve;
        })
      )
      .mockReturnValueOnce(
        new Promise(resolve => {
          resolveSecond = resolve;
        })
      );

    expect(store.isCurrentContextLoaded).toBe(false);

    store.setSelectedResources([102]);
    const firstFetch = store.fetchCalendar();
    expect(store.ui.isLoading).toBe(true);
    expect(store.isCurrentContextLoaded).toBe(false);

    // Direct store refresh starts a newer request for the same specialist 102.
    const refreshFetch = store.refresh();
    expect(store.ui.isLoading).toBe(true);
    expect(store.isCurrentContextLoaded).toBe(false);

    // Stale first response resolves while refresh is still in flight.
    resolveFirst({
      data: {
        payload: {
          appointments: [],
          break_rules: [],
          expenses: [],
          holidays: [],
          payments: [],
          range: {
            from: '2026-03-09T00:00:00.000Z',
            to: '2026-03-16T00:00:00.000Z',
          },
          resources: [{ id: 102, name: 'Stale Dr. 102' }],
          slots: [],
          time_offs: [],
          work_rules: [],
          workday_overrides: [],
        },
      },
    });
    await firstFetch;

    expect(store.ui.isLoading).toBe(true);
    expect(store.isCurrentContextLoaded).toBe(false);
    expect(store.payload.resources).toEqual([]);

    // Latest refresh response resolves -> context becomes fresh.
    resolveSecond({
      data: {
        payload: {
          appointments: [],
          break_rules: [],
          expenses: [],
          holidays: [],
          payments: [],
          range: {
            from: '2026-03-09T00:00:00.000Z',
            to: '2026-03-16T00:00:00.000Z',
          },
          resources: [{ id: 102, name: 'Fresh Dr. 102' }],
          slots: [],
          time_offs: [],
          work_rules: [],
          workday_overrides: [],
        },
      },
    });
    await refreshFetch;

    expect(store.ui.isLoading).toBe(false);
    expect(store.isCurrentContextLoaded).toBe(true);
    expect(store.lastSucceededRequestId).toBe(store.activeRequestId);
    expect(store.payload.resources).toEqual([
      { id: 102, name: 'Fresh Dr. 102' },
    ]);

    // Switching specialist invalidates freshness immediately until fetched.
    store.setSelectedResources([103]);
    expect(store.isCurrentContextLoaded).toBe(false);
  });
});
