import { mount } from '@vue/test-utils';
import { ref } from 'vue';
import { describe, expect, it, vi, beforeEach } from 'vitest';

import CannedIndex from './Index.vue';

const dispatchMock = vi.fn(() => Promise.resolve());
const recordsRef = ref([]);

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

vi.mock('shared/composables/useMessageFormatter', () => ({
  useMessageFormatter: () => ({ getPlainText: text => text }),
}));

vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({ dispatch: dispatchMock }),
  useStoreGetters: () => ({
    getSortedCannedResponses: ref(() => recordsRef.value),
    getUIFlags: ref({ fetchingList: false }),
  }),
}));

const mountPage = (props = {}) =>
  mount(CannedIndex, {
    props,
    global: {
      mocks: { $t: key => key },
      directives: { tooltip: () => {} },
      stubs: {
        AddCanned: true,
        EditCanned: true,
        'woot-modal': true,
        'woot-delete-modal': true,
        Icon: true,
        Button: {
          props: ['label', 'icon'],
          emits: ['click'],
          template:
            '<button type="button" @click="$emit(\'click\')">{{ label }}</button>',
        },
        PaginationFooter: {
          props: ['currentPage', 'totalItems', 'itemsPerPage', 'compact'],
          template:
            '<div data-test="pagination-footer" :data-total="totalItems" :data-compact="String(compact)" />',
        },
      },
    },
  });

describe('Canned Responses Index.vue', () => {
  beforeEach(() => {
    dispatchMock.mockClear();
    recordsRef.value = [
      { id: 1, short_code: 'hello', content: 'Hello there!' },
      { id: 2, short_code: 'bye', content: 'See you soon!' },
    ];
  });

  it('renders bare title with search input and add button in header and pagination footer at bottom', () => {
    const wrapper = mountPage();

    expect(wrapper.find('h1').text()).toBe('CANNED_MGMT.HEADER');
    expect(wrapper.text()).not.toContain('CANNED_MGMT.DESCRIPTION');
    expect(wrapper.find('[data-test="canned-search-input"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-test="canned-add-button"]').exists()).toBe(true);
    expect(
      wrapper.find('[data-test="pagination-footer"]').attributes('data-total')
    ).toBe('2');
    expect(dispatchMock).toHaveBeenCalledWith('getCannedResponse');
  });

  it('filters rows by search query', async () => {
    const wrapper = mountPage();
    const input = wrapper.get('input[type="search"]');
    await input.setValue('bye');

    expect(wrapper.text()).toContain('bye');
    expect(wrapper.text()).not.toContain('Hello there!');
    expect(
      wrapper.find('[data-test="pagination-footer"]').attributes('data-total')
    ).toBe('1');
  });
});
