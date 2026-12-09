import { flushPromises, mount } from '@vue/test-utils';
import { createPinia, setActivePinia } from 'pinia';
import { beforeEach, describe, expect, it, vi } from 'vitest';

import SchedulingServicesPage from './SchedulingServicesPage.vue';
import SchedulingServicesAPI from 'dashboard/api/scheduling/services';
import SchedulingResourcesAPI from 'dashboard/api/scheduling/resources';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: key => key,
  }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

vi.mock('dashboard/api/scheduling/services', () => ({
  default: {
    get: vi.fn(),
    create: vi.fn(),
    update: vi.fn(),
    delete: vi.fn(),
  },
}));

vi.mock('dashboard/api/scheduling/resources', () => ({
  default: {
    get: vi.fn(),
  },
}));

const sampleServices = [
  {
    id: 1,
    name: 'Консультация терапевта',
    service_type: 'Приём',
    category: 'Терапия',
    duration_min: 30,
    base_price: 12000,
    active: true,
    prices: [],
  },
  {
    id: 2,
    name: 'УЗИ брюшной полости',
    service_type: 'Диагностика',
    category: 'УЗИ',
    duration_min: 45,
    base_price: 18000,
    active: false,
    prices: [],
  },
];

const mountPage = async () => {
  const wrapper = mount(SchedulingServicesPage, {
    global: {
      mocks: {
        $t: key => key,
      },
      stubs: {
        Button: {
          props: ['label', 'icon', 'disabled'],
          emits: ['click'],
          template:
            '<button type="button" :disabled="disabled" @click.stop="$emit(\'click\', $event)">{{ label }}</button>',
        },
        Icon: true,
        Input: {
          props: ['modelValue', 'placeholder', 'type'],
          template:
            '<input :value="modelValue" :placeholder="placeholder" @input="$emit(\'update:modelValue\', $event.target.value)" />',
        },
        PaginationFooter: {
          props: ['currentPage', 'totalItems', 'itemsPerPage'],
          template:
            '<div data-test="services-pagination-footer">{{ currentPage }}/{{ totalItems }}/{{ itemsPerPage }}</div>',
        },
        SelectMenu: {
          props: ['modelValue', 'options', 'label'],
          template:
            '<div class="select-menu-stub"><button v-for="option in options" :key="option.value" type="button" :data-option="option.value" @click="$emit(\'update:modelValue\', option.value)">{{ option.label }}</button></div>',
        },
        Spinner: true,
        Switch: true,
        TextArea: true,
        SchedulingDrawer: true,
        SchedulingDurationInput: true,
        SchedulingEmptyState: {
          props: ['title', 'actionLabel'],
          template:
            '<div data-test="empty-state"><span>{{ title }}</span><button type="button" data-test="empty-action" @click="$emit(\'action\')">{{ actionLabel }}</button></div>',
        },
        SchedulingErrorState: true,
        SchedulingFormFieldGroup: { template: '<div><slot /></div>' },
        SchedulingMoneyInput: true,
      },
    },
  });
  await flushPromises();
  return wrapper;
};

describe('SchedulingServicesPage', () => {
  beforeEach(() => {
    setActivePinia(createPinia());
    vi.clearAllMocks();
    SchedulingServicesAPI.get.mockResolvedValue({
      data: { payload: sampleServices },
    });
    SchedulingResourcesAPI.get.mockResolvedValue({
      data: { payload: [] },
    });
  });

  it('renders unified DsPageHeader with search, filter, sort, and add button matching Contacts reference', async () => {
    const wrapper = await mountPage();

    expect(wrapper.find('[data-test="services-search-input"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-test="services-filter-trigger"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-test="services-sort-menu"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-test="add-service-button"]').exists()).toBe(
      true
    );
    expect(wrapper.findAll('tbody tr')).toHaveLength(2);
  });

  it('filters services by search query and status popover', async () => {
    const wrapper = await mountPage();

    await wrapper.get('[data-test="services-search-input"]').setValue('УЗИ');
    expect(wrapper.findAll('tbody tr')).toHaveLength(1);
    expect(wrapper.text()).toContain('УЗИ брюшной полости');

    await wrapper.get('[data-test="services-search-input"]').setValue('');
    await wrapper.get('[data-test="services-filter-trigger"]').trigger('click');
    expect(wrapper.find('[data-test="services-filter-popover"]').exists()).toBe(
      true
    );

    await wrapper
      .get('[data-test="services-status-option-active"]')
      .trigger('click');
    expect(wrapper.findAll('tbody tr')).toHaveLength(1);
    expect(wrapper.text()).toContain('Консультация терапевта');
    expect(wrapper.find('[data-test="services-active-filters"]').exists()).toBe(
      true
    );

    await wrapper.get('[data-test="services-reset-filters"]').trigger('click');
    expect(wrapper.findAll('tbody tr')).toHaveLength(2);
    expect(wrapper.find('[data-test="services-active-filters"]').exists()).toBe(
      false
    );
  });

  it('sorts services via CatalogSortMenu', async () => {
    const wrapper = await mountPage();

    await wrapper
      .get(
        '[data-test="services-sort-menu"] [data-test="catalog-sort-trigger"]'
      )
      .trigger('click');
    await wrapper
      .get('[data-test="catalog-sort-field"] [data-option="basePrice"]')
      .trigger('click');
    await wrapper
      .get('[data-test="catalog-sort-order"] [data-option="-"]')
      .trigger('click');

    const rows = wrapper.findAll('tbody tr');
    expect(rows[0].text()).toContain('УЗИ брюшной полости');
    expect(rows[1].text()).toContain('Консультация терапевта');
  });
});
