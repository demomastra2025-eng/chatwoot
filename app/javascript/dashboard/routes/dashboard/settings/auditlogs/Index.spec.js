import { mount } from '@vue/test-utils';
import { nextTick, reactive, ref } from 'vue';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import AuditLogsIndex from './Index.vue';

const route = reactive({ name: 'auditlogs_list', query: {} });
const routerReplace = vi.fn(({ query } = {}) => {
  route.query = { ...(query || {}) };
});
const dispatchMock = vi.fn(() => Promise.resolve());
const recordsRef = ref([]);
const metaRef = ref({ currentPage: 1, perPage: 15, totalEntries: 2 });

vi.mock('vue-router', () => ({
  useRoute: () => route,
  useRouter: () => ({ replace: routerReplace }),
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({ dispatch: dispatchMock }),
  useStoreGetters: () => ({
    'auditlogs/getAuditLogs': recordsRef,
    'auditlogs/getMeta': metaRef,
    'auditlogs/getUIFlags': ref({ fetchingList: false }),
    'agents/getAgents': ref([]),
    'globalConfig/get': ref({}),
  }),
}));

let activeWrapper;

const mountPage = () => {
  activeWrapper = mount(AuditLogsIndex, {
    global: {
      mocks: { $t: key => key },
      stubs: {
        Icon: true,
        ComboBox: {
          props: ['modelValue', 'options', 'placeholder', 'size'],
          emits: ['update:modelValue'],
          template:
            '<select :data-size="size" :value="modelValue" @change="$emit(\'update:modelValue\', $event.target.value)"><option v-for="o in options" :key="o.value" :value="o.value">{{ o.label }}</option></select>',
        },
        Button: {
          props: ['label'],
          emits: ['click'],
          template:
            '<button type="button" @click="$emit(\'click\')">{{ label }}</button>',
        },
        PaginationFooter: {
          props: ['currentPage', 'totalItems', 'itemsPerPage', 'compact'],
          emits: ['update:current-page'],
          template:
            '<div data-test="pagination-footer" :data-total="totalItems" />',
        },
      },
    },
  });
  return activeWrapper;
};

const auditFetchCalls = () =>
  dispatchMock.mock.calls.filter(([action]) => action === 'auditlogs/fetch');

describe('Audit Logs Index.vue', () => {
  afterEach(() => {
    activeWrapper?.unmount();
    activeWrapper = null;
  });

  beforeEach(() => {
    route.name = 'auditlogs_list';
    route.query = {};
    routerReplace.mockClear();
    dispatchMock.mockClear();
    recordsRef.value = [
      {
        id: 1,
        auditable_type: 'Inbox',
        auditable_id: 7,
        action: 'create',
        username: 'admin@example.com',
        remote_address: '10.0.0.1',
        created_at: 1700000000,
        audited_changes: { name: 'Support' },
      },
    ];
    metaRef.value = { currentPage: 1, perPage: 15, totalEntries: 2 };
  });

  it('renders single-row desktop header with aligned 32px controls and pagination footer', () => {
    const wrapper = mountPage();

    expect(wrapper.find('h1').text()).toBe('AUDIT_LOGS.HEADER');
    expect(wrapper.get('[data-test="audit-logs-filters"]').classes()).toContain(
      'lg:flex-nowrap'
    );
    expect(
      wrapper.get('[data-test="audit-logs-search"] input').classes()
    ).toContain('!h-8');
    expect(
      wrapper
        .get('[data-test="audit-logs-entity-filter"]')
        .attributes('data-size')
    ).toBe('sm');
    expect(
      wrapper
        .get('[data-test="audit-logs-action-filter"]')
        .attributes('data-size')
    ).toBe('sm');
    expect(
      wrapper.get('[data-test="audit-logs-date-trigger"]').classes()
    ).toContain('h-8');
    expect(wrapper.find('[data-test="audit-logs-date-popover"]').exists()).toBe(
      false
    );
    expect(
      wrapper.find('[data-test="pagination-footer"]').attributes('data-total')
    ).toBe('2');
    expect(auditFetchCalls()).toHaveLength(1);
    expect(dispatchMock).toHaveBeenCalledWith('auditlogs/fetch', {
      page: 1,
      q: undefined,
      from: undefined,
      to: undefined,
      actionType: undefined,
      auditableType: undefined,
    });
  });

  it('keeps period popover open across from/to selection, fires strictly one fetch per change, and resets label cleanly on clear', async () => {
    const wrapper = mountPage();
    dispatchMock.mockClear();

    await wrapper
      .get('[data-test="audit-logs-entity-filter"]')
      .setValue('Inbox');
    await nextTick();
    expect(auditFetchCalls()).toHaveLength(1);

    await wrapper
      .get('[data-test="audit-logs-action-filter"]')
      .setValue('destroy');
    await nextTick();
    expect(auditFetchCalls()).toHaveLength(2);

    await wrapper.get('[data-test="audit-logs-date-trigger"]').trigger('click');
    expect(wrapper.find('[data-test="audit-logs-date-popover"]').exists()).toBe(
      true
    );

    await wrapper
      .get('[data-test="audit-logs-date-from"]')
      .setValue('2026-12-01');
    await nextTick();
    // Popover must stay open after selecting dateFrom (H1)
    expect(wrapper.find('[data-test="audit-logs-date-popover"]').exists()).toBe(
      true
    );
    expect(wrapper.get('[data-test="audit-logs-date-trigger"]').text()).toBe(
      '01.12'
    );
    expect(auditFetchCalls()).toHaveLength(3);

    await wrapper
      .get('[data-test="audit-logs-date-to"]')
      .setValue('2026-12-06');
    await nextTick();
    expect(wrapper.find('[data-test="audit-logs-date-popover"]').exists()).toBe(
      true
    );
    expect(wrapper.get('[data-test="audit-logs-date-trigger"]').text()).toBe(
      '01.12 - 06.12'
    );
    expect(
      wrapper.get('[data-test="audit-logs-date-trigger"]').classes()
    ).toContain('border-n-brand');
    expect(auditFetchCalls()).toHaveLength(4);
    expect(dispatchMock).toHaveBeenLastCalledWith('auditlogs/fetch', {
      page: 1,
      q: undefined,
      from: '2026-12-01',
      to: '2026-12-06',
      actionType: 'destroy',
      auditableType: 'Inbox',
    });

    await wrapper.get('[data-test="audit-logs-date-clear"]').trigger('click');
    await nextTick();
    expect(wrapper.find('[data-test="audit-logs-date-popover"]').exists()).toBe(
      false
    );
    // Label and border must immediately reset to default Period state (H2)
    expect(wrapper.get('[data-test="audit-logs-date-trigger"]').text()).toBe(
      'AUDIT_LOGS.FILTERS.PERIOD'
    );
    expect(
      wrapper.get('[data-test="audit-logs-date-trigger"]').classes()
    ).toContain('border-n-weak');
    expect(route.query).toEqual({
      action_type: 'destroy',
      auditable_type: 'Inbox',
    });
    expect(auditFetchCalls()).toHaveLength(5);
    expect(dispatchMock).toHaveBeenLastCalledWith('auditlogs/fetch', {
      page: 1,
      q: undefined,
      from: undefined,
      to: undefined,
      actionType: 'destroy',
      auditableType: 'Inbox',
    });

    await wrapper
      .get('[data-test="audit-logs-reset-filters"]')
      .trigger('click');
    await nextTick();
    expect(auditFetchCalls()).toHaveLength(6);
    expect(dispatchMock).toHaveBeenLastCalledWith('auditlogs/fetch', {
      page: 1,
      q: undefined,
      from: undefined,
      to: undefined,
      actionType: undefined,
      auditableType: undefined,
    });
  });

  it('syncs external route.query changes (e.g. browser back/forward) with a single fetch', async () => {
    const wrapper = mountPage();
    dispatchMock.mockClear();

    route.query = { from: '2026-12-02', to: '2026-12-05', page: '2' };
    await nextTick();
    await nextTick();

    expect(wrapper.get('[data-test="audit-logs-date-trigger"]').text()).toBe(
      '02.12 - 05.12'
    );
    expect(auditFetchCalls()).toHaveLength(1);
    expect(dispatchMock).toHaveBeenLastCalledWith('auditlogs/fetch', {
      page: 2,
      q: undefined,
      from: '2026-12-02',
      to: '2026-12-05',
      actionType: undefined,
      auditableType: undefined,
    });

    route.query = {};
    await nextTick();
    await nextTick();

    expect(wrapper.get('[data-test="audit-logs-date-trigger"]').text()).toBe(
      'AUDIT_LOGS.FILTERS.PERIOD'
    );
    expect(auditFetchCalls()).toHaveLength(2);
  });
});
