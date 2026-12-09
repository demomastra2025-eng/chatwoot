import { flushPromises, mount } from '@vue/test-utils';
import { ref } from 'vue';
import { useAlert } from 'dashboard/composables';
import { useStore, useStoreGetters } from 'dashboard/composables/store';
import AutomationSettings from './Index.vue';
import russianAutomation from 'dashboard/i18n/locale/ru/automation.json';

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

vi.mock('dashboard/composables/store', () => ({
  useStore: vi.fn(),
  useStoreGetters: vi.fn(),
}));

const translate = key =>
  key.split('.').reduce((value, part) => value?.[part], russianAutomation) ||
  key;

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: translate }),
}));

const openEditSpy = vi.fn();
const closeEditSpy = vi.fn();
const showConfirmationSpy = vi.fn(() => Promise.resolve(true));

const mountComponent = ({ dispatch = vi.fn(), records = [] } = {}) => {
  useStore.mockReturnValue({ dispatch });
  useStoreGetters.mockReturnValue({
    'automations/getAutomations': ref(records),
    'automations/getUIFlags': ref({ isFetching: false }),
    getCurrentAccountId: ref(1),
    'accounts/isFeatureEnabledonAccount': ref(() => false),
  });

  return mount(AutomationSettings, {
    global: {
      mocks: {
        $t: translate,
      },
      stubs: {
        Icon: true,
        AddAutomationRule: {
          template:
            "<button data-test=\"add\" @click=\"$emit('save-automation', { name: 'Rule' }, 'create')\" />",
        },
        EditAutomationRule: {
          props: ['selectedResponse'],
          emits: ['save-automation', 'clone-automation', 'delete-automation'],
          methods: {
            open: openEditSpy,
            close: closeEditSpy,
          },
          template:
            '<div data-test="edit-modal"><button data-test="modal-clone" @click="$emit(\'clone-automation\', selectedResponse)" /><button data-test="modal-delete" @click="$emit(\'delete-automation\', selectedResponse)" /></div>',
        },
        Switch: {
          props: ['modelValue'],
          emits: ['update:modelValue'],
          template:
            '<button type="button" @click="$emit(\'update:modelValue\', !modelValue)" />',
        },
        PaginationFooter: {
          props: ['currentPage', 'totalItems', 'itemsPerPage', 'compact'],
          template:
            '<div data-test="pagination-footer" :data-total="totalItems" />',
        },
        'woot-confirm-modal': {
          props: ['confirmLabel', 'cancelLabel'],
          methods: {
            showConfirmation: showConfirmationSpy,
          },
          template:
            '<div data-test="toggle-confirmation"><button>{{ confirmLabel }}</button><button>{{ cancelLabel }}</button></div>',
        },
        'woot-delete-modal': {
          props: ['show', 'messageValue', 'onConfirm'],
          template:
            '<div v-if="show" data-test="delete-modal"><button data-test="confirm-delete" @click="onConfirm" /></div>',
        },
      },
    },
  });
};

describe('Automation settings', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('renders Contacts-style header without intro description, supports search, row click edit, modal clone/delete, and isolated rightmost toggle', async () => {
    const dispatch = vi.fn(() => Promise.resolve());
    const rules = [
      {
        id: 11,
        name: 'Напоминание о записи',
        description: 'Отправляет напоминание за час',
        active: true,
        created_on: 1700000000,
      },
      {
        id: 12,
        name: 'Закрытие спама',
        description: 'Архивирует спам диалоги',
        active: false,
        created_on: 1700001000,
      },
    ];
    const wrapper = mountComponent({ dispatch, records: rules });

    expect(wrapper.find('h1').text()).toBe('Автоматизация');
    expect(wrapper.text()).not.toContain('Автоматизация может заменить');
    expect(wrapper.find('[data-test="automation-search-input"]').exists()).toBe(
      true
    );
    expect(
      wrapper
        .find('[data-test="automation-search-input"] input')
        .attributes('placeholder')
    ).toBe('Поиск');
    expect(wrapper.findAll('[data-test="automation-row-name"]')).toHaveLength(
      2
    );
    expect(
      wrapper.find('[data-test="pagination-footer"]').attributes('data-total')
    ).toBe('2');

    // Search filters rows cleanly
    await wrapper
      .find('[data-test="automation-search-input"] input')
      .setValue('спам');
    expect(wrapper.findAll('[data-test="automation-row-name"]')).toHaveLength(
      1
    );
    expect(wrapper.find('[data-test="automation-row-name"]').text()).toBe(
      'Закрытие спама'
    );

    // Toggling active switch does NOT trigger row click edit modal
    await wrapper.find('[data-test="automation-row-toggle"]').trigger('click');
    await flushPromises();
    expect(openEditSpy).not.toHaveBeenCalled();
    expect(dispatch).toHaveBeenCalledWith('automations/update', {
      id: 12,
      active: true,
    });

    // Clicking the row opens the Edit modal
    await wrapper.find('tbody tr').trigger('click');
    expect(openEditSpy).toHaveBeenCalledTimes(1);

    // Clone inside Edit modal dispatches automations/clone
    await wrapper.find('[data-test="modal-clone"]').trigger('click');
    await flushPromises();
    expect(closeEditSpy).toHaveBeenCalled();
    expect(dispatch).toHaveBeenCalledWith('automations/clone', 12);

    // Delete inside Edit modal opens confirmation and dispatches automations/delete
    await wrapper.find('[data-test="modal-delete"]').trigger('click');
    expect(wrapper.find('[data-test="delete-modal"]').exists()).toBe(true);
    await wrapper.find('[data-test="confirm-delete"]').trigger('click');
    await flushPromises();
    expect(dispatch).toHaveBeenCalledWith('automations/delete', 12);
  });

  it('shows API validation text when automation save fails', async () => {
    const dispatch = vi.fn(action => {
      if (action === 'automations/create') {
        const error = new Error('Validation failed');
        error.response = { data: { error: 'Stage is archived' } };
        return Promise.reject(error);
      }
      return Promise.resolve();
    });
    const wrapper = mountComponent({ dispatch });

    await wrapper.find('[data-test="add"]').trigger('click');
    await flushPromises();

    expect(useAlert).toHaveBeenCalledWith('Stage is archived');
  });

  it('uses the existing Russian yes and no labels for activation and deactivation', () => {
    const wrapper = mountComponent();

    expect(
      wrapper
        .find('[data-test="toggle-confirmation"]')
        .findAll('button')
        .map(button => button.text())
    ).toEqual(['Да', 'Нет']);
  });
});
