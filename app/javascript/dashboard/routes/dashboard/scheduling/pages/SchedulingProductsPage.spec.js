import { flushPromises, mount } from '@vue/test-utils';
import { createPinia, setActivePinia } from 'pinia';
import { beforeEach, describe, expect, it, vi } from 'vitest';

import SchedulingProductsPage from './SchedulingProductsPage.vue';
import SchedulingProductsAPI from 'dashboard/api/scheduling/products';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: key => key,
  }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

vi.mock('dashboard/api/scheduling/products', () => ({
  default: {
    get: vi.fn(),
    create: vi.fn(),
    update: vi.fn(),
    delete: vi.fn(),
  },
}));

const sampleProducts = [
  {
    id: 101,
    name: 'Смартфон Apple iPhone 16 Pro',
    item_type: 'product',
    code: 'IP16PRO-BASE',
    article: 'APL-IP16P',
    category: 'Смартфоны и гаджеты',
    uom: 'шт',
    price: 649990,
    wholesale_price: 610000,
    kaspi_price: 679990,
    stock: 14,
    reserve: 2,
    in_transit: 6,
    available_now: 12,
    active: true,
    custom_attributes: { Бренд: 'Apple' },
  },
  {
    id: 102,
    name: 'Комбо-набор «iPhone 16 Pro Под Ключ»',
    item_type: 'bundle',
    code: 'BNDL-IP16P-FULL',
    category: 'Смартфоны и гаджеты',
    uom: 'шт',
    price: 664990,
    wholesale_price: null,
    stock: 12,
    reserve: 0,
    in_transit: 0,
    available_now: 12,
    active: true,
    custom_attributes: {},
  },
  {
    id: 103,
    name: 'Apple iPhone 16 Pro · Desert Titanium, 512 GB',
    item_type: 'variant',
    code: 'IP16P-DES-512',
    category: 'Смартфоны и гаджеты',
    uom: 'шт',
    price: 749990,
    wholesale_price: 719990,
    stock: 0,
    reserve: 3,
    in_transit: 0,
    available_now: 0,
    active: true,
    custom_attributes: {},
  },
  {
    id: 104,
    name: 'Архивный кабель USB-C',
    item_type: 'product',
    code: 'CAB-USBC-OLD',
    category: 'Аксессуары',
    uom: 'шт',
    price: 9990,
    wholesale_price: null,
    stock: 5,
    reserve: 0,
    in_transit: 0,
    available_now: 5,
    active: false,
    custom_attributes: {},
  },
];

const mountPage = async (options = {}) => {
  const wrapper = mount(SchedulingProductsPage, {
    ...options,
    global: {
      mocks: {
        $t: key => key,
      },
      stubs: {
        OnClickOutside: {
          name: 'OnClickOutside',
          props: ['options'],
          emits: ['trigger'],
          mounted() {
            this.handleWindowClick = event => {
              const target = event.target;
              if (this.$el && this.$el.contains(target)) return;
              const ignore = this.options?.ignore || [];
              if (ignore.some(selector => target?.closest?.(selector))) {
                return;
              }
              this.$emit('trigger', event);
            };
            window.addEventListener('click', this.handleWindowClick, true);
          },
          unmounted() {
            window.removeEventListener('click', this.handleWindowClick, true);
          },
          template: '<div><slot /></div>',
        },
        Button: {
          props: ['label', 'disabled', 'icon'],
          emits: ['click'],
          template:
            '<button type="button" :disabled="disabled" @click="$emit(\'click\', $event)">{{ label }}</button>',
        },
        Icon: {
          props: ['icon'],
          template: '<span :data-icon="icon" />',
        },
        Input: {
          props: ['modelValue', 'label', 'placeholder', 'type'],
          emits: ['update:modelValue', 'focus', 'keydown'],
          template:
            '<input :type="type || \'text\'" :value="modelValue" :placeholder="placeholder" @focus="$emit(\'focus\', $event)" @keydown="$emit(\'keydown\', $event)" @input="$emit(\'update:modelValue\', $event.target.value)" />',
        },
        SelectMenu: {
          props: ['modelValue', 'options', 'label'],
          emits: ['update:modelValue'],
          template:
            '<div data-test="select-menu-stub"><button type="button" data-test="select-menu-label">{{ label }}</button><button v-for="opt in options" :key="opt.value" type="button" :data-option="opt.value" @click="$emit(\'update:modelValue\', opt.value)">{{ opt.label }}</button></div>',
        },
        PaginationFooter: {
          props: ['currentPage', 'totalItems', 'itemsPerPage'],
          emits: ['update:currentPage'],
          template:
            '<div data-test="products-pagination-footer"><span>{{ currentPage }}/{{ totalItems }}/{{ itemsPerPage }}</span><button type="button" data-test="next-page-btn" @click="$emit(\'update:currentPage\', currentPage + 1)">Next</button></div>',
        },
        Spinner: true,
        Switch: true,
        TextArea: true,
        SchedulingDrawer: {
          props: ['modelValue', 'title', 'description'],
          template:
            '<div v-if="modelValue" data-test="drawer"><h2 data-test="drawer-title">{{ title }}</h2><slot /><slot name="footer" /></div>',
        },
        SchedulingEmptyState: {
          props: ['title', 'actionLabel'],
          emits: ['action'],
          template:
            '<div data-test="empty-state"><span>{{ title }}</span><button type="button" data-test="empty-action" @click="$emit(\'action\')">{{ actionLabel }}</button></div>',
        },
        SchedulingErrorState: true,
        SchedulingFormFieldGroup: {
          template: '<div><slot /></div>',
        },
        SchedulingMoneyInput: true,
      },
    },
  });
  await flushPromises();
  return wrapper;
};

describe('SchedulingProductsPage', () => {
  beforeEach(() => {
    setActivePinia(createPinia());
    vi.clearAllMocks();
    SchedulingProductsAPI.get.mockResolvedValue({
      data: {
        payload: sampleProducts,
        meta: { count: sampleProducts.length },
      },
    });
  });

  it('renders single-row header on bg-n-surface-1 without redundant header count, with unified search bar, category SelectMenu, and no second toolbar', async () => {
    const wrapper = await mountPage();

    expect(SchedulingProductsAPI.get).toHaveBeenCalledWith({
      include_inactive: true,
    });
    expect(wrapper.find('section').classes()).toContain('bg-n-surface-1');
    expect(wrapper.find('[data-test="products-summary-pill"]').exists()).toBe(
      false
    );
    expect(wrapper.find('[data-test="products-toolbar"]').exists()).toBe(false);
    expect(wrapper.find('[data-test="products-count"]').exists()).toBe(false);
    expect(wrapper.find('[data-test="products-search-bar"]').exists()).toBe(
      false
    );
    expect(wrapper.find('[data-test="products-search-input"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-test="products-filter-trigger"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-test="products-sort-menu"]').exists()).toBe(
      true
    );
    expect(
      wrapper.find('[data-test="products-category-filter"]').exists()
    ).toBe(true);
    expect(wrapper.find('[data-test="add-product-button"]').exists()).toBe(
      true
    );
    expect(wrapper.text()).not.toContain('Бренд: Apple');
    expect(wrapper.text()).not.toContain('MOYSKLAD');
  });

  it('renders 4 clean columns plus hover-only actions in unified DsTable workspace style without Статус column', async () => {
    const wrapper = await mountPage();

    const table = wrapper.get('table');
    const headerCells = table.findAll('thead th');
    expect(headerCells).toHaveLength(5);
    expect(headerCells.map(cell => cell.text())).toEqual([
      'SCHEDULING.PRODUCTS.TABLE.NAME',
      'SCHEDULING.PRODUCTS.TABLE.CATEGORY',
      'SCHEDULING.PRODUCTS.TABLE.PRICE',
      'SCHEDULING.PRODUCTS.TABLE.STOCK',
      '',
    ]);
    expect(headerCells[2].classes()).toContain('text-end');
    expect(headerCells[3].classes()).toContain('text-end');
    expect(wrapper.text()).not.toContain('SCHEDULING.GENERAL.STATUS');
    expect(wrapper.text()).not.toContain('SCHEDULING.GENERAL.ACTIVE');

    const rows = table.findAll('tbody tr');
    expect(rows).toHaveLength(3);
    expect(rows[0].classes()).toContain('group');

    const actionTrigger = rows[0].get(
      '[data-test="product-row-actions-trigger"]'
    );
    expect(actionTrigger.classes()).toContain('opacity-0');
    expect(actionTrigger.classes()).toContain('group-hover:opacity-100');
  });

  it('conditionally renders wholesale price, reserve/in-transit, zero-stock accent, and plain-text type subtitles', async () => {
    const wrapper = await mountPage();
    const rows = wrapper.findAll('tbody tr');

    // Row 0: regular product with wholesale price + reserve & in-transit
    expect(rows[0].get('[data-test="product-subtitle"]').text()).toBe(
      'IP16PRO-BASE · APL-IP16P'
    );
    expect(rows[0].find('[data-test="product-wholesale-price"]').exists()).toBe(
      true
    );
    expect(
      rows[0].get('[data-test="product-wholesale-price"]').text()
    ).toContain('SCHEDULING.PRODUCTS.WHOLESALE_SHORT');
    expect(
      rows[0].get('[data-test="product-stock-count"]').classes()
    ).toContain('text-n-slate-12');
    expect(rows[0].get('[data-test="product-stock-secondary"]').text()).toBe(
      'SCHEDULING.PRODUCTS.RESERVE_SHORT 2 · SCHEDULING.PRODUCTS.IN_TRANSIT_SHORT 6'
    );

    // Row 1: bundle without wholesale price and with 0 reserve/in-transit
    expect(rows[1].get('[data-test="product-subtitle"]').text()).toBe(
      'BNDL-IP16P-FULL · SCHEDULING.PRODUCTS.TYPES.BUNDLE'
    );
    expect(rows[1].find('[data-test="product-wholesale-price"]').exists()).toBe(
      false
    );
    expect(rows[1].find('[data-test="product-stock-secondary"]').exists()).toBe(
      false
    );

    // Row 2: variant with 0 stock (calm muted amber) and reserve 3
    expect(rows[2].get('[data-test="product-subtitle"]').text()).toBe(
      'IP16P-DES-512 · SCHEDULING.PRODUCTS.TYPES.VARIANT'
    );
    expect(
      rows[2].get('[data-test="product-stock-count"]').classes()
    ).toContain('text-n-amber-11');
    expect(rows[2].get('[data-test="product-stock-secondary"]').text()).toBe(
      'SCHEDULING.PRODUCTS.RESERVE_SHORT 3'
    );

    // No filler words or hidden badges on active rows
    expect(wrapper.find('[data-test="product-hidden-badge"]').exists()).toBe(
      false
    );
    expect(wrapper.text()).not.toContain('Розница');
    expect(wrapper.text()).not.toContain('В наличии');
  });

  it('opens filter popover, filters by type and inactive flag, shows active chips and Скрыт badge on inactive items', async () => {
    const wrapper = await mountPage();

    expect(wrapper.find('[data-test="products-filter-popover"]').exists()).toBe(
      false
    );
    await wrapper.get('[data-test="products-filter-trigger"]').trigger('click');
    expect(wrapper.find('[data-test="products-filter-popover"]').exists()).toBe(
      true
    );

    // Filter by bundle type
    await wrapper
      .get('[data-test="products-type-option-bundle"]')
      .trigger('click');
    expect(wrapper.findAll('tbody tr')).toHaveLength(1);
    expect(wrapper.text()).toContain('Комбо-набор «iPhone 16 Pro Под Ключ»');
    expect(
      wrapper.find('[data-test="products-filter-chip-itemType"]').exists()
    ).toBe(true);

    // Remove type chip
    await wrapper
      .get('[data-test="products-filter-chip-itemType"]')
      .trigger('click');
    expect(wrapper.findAll('tbody tr')).toHaveLength(3);

    // Toggle show inactive
    await wrapper
      .get('[data-test="products-show-inactive-checkbox"]')
      .setValue(true);
    expect(wrapper.findAll('tbody tr')).toHaveLength(4);
    expect(
      wrapper.find('[data-test="products-filter-chip-showInactive"]').exists()
    ).toBe(true);

    const hiddenBadges = wrapper.findAll('[data-test="product-hidden-badge"]');
    expect(hiddenBadges).toHaveLength(1);
    expect(hiddenBadges[0].text()).toBe('SCHEDULING.PRODUCTS.HIDDEN_BADGE');

    // Reset via chip reset button
    await wrapper.get('[data-test="products-reset-filters"]').trigger('click');
    expect(wrapper.findAll('tbody tr')).toHaveLength(3);
    expect(wrapper.find('[data-test="products-active-filters"]').exists()).toBe(
      false
    );
  });

  it('filters products by search query and category SelectMenu', async () => {
    const wrapper = await mountPage();

    await wrapper
      .get('[data-test="products-search-input"]')
      .setValue('Desert Titanium');
    expect(wrapper.findAll('tbody tr')).toHaveLength(1);
    expect(wrapper.text()).toContain('Desert Titanium');

    await wrapper.get('[data-test="products-search-input"]').setValue('');
    await wrapper.get('[data-test="products-filter-trigger"]').trigger('click');
    await wrapper
      .get('[data-test="products-show-inactive-checkbox"]')
      .setValue(true);

    await wrapper
      .get('[data-test="products-category-filter"] [data-option="Аксессуары"]')
      .trigger('click');
    expect(wrapper.findAll('tbody tr')).toHaveLength(1);
    expect(wrapper.text()).toContain('Архивный кабель USB-C');
  });

  it('keeps unified header search and actions visible when catalog is empty', async () => {
    SchedulingProductsAPI.get.mockResolvedValueOnce({
      data: {
        payload: [],
        meta: { count: 0 },
      },
    });

    const wrapper = await mountPage();

    expect(wrapper.find('[data-test="products-count"]').exists()).toBe(false);
    expect(wrapper.find('[data-test="products-search-input"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-test="products-sort-menu"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-test="empty-state"]').exists()).toBe(true);
  });

  it('shows compact PaginationFooter with counter for non-empty lists and paginates > 25 items', async () => {
    const singlePageWrapper = await mountPage();
    expect(
      singlePageWrapper
        .find('[data-test="products-pagination-footer"]')
        .exists()
    ).toBe(true);
    expect(
      singlePageWrapper.get('[data-test="products-pagination-footer"]').text()
    ).toContain('1/3/25');

    const manyProducts = Array.from({ length: 28 }, (_, index) => ({
      id: 500 + index,
      name: `Товар ${index + 1}`,
      item_type: 'product',
      code: `SKU-${index + 1}`,
      category: 'Каталог',
      uom: 'шт',
      price: 10000 + index * 100,
      stock: 5,
      reserve: 0,
      in_transit: 0,
      available_now: 5,
      active: true,
    }));

    SchedulingProductsAPI.get.mockResolvedValueOnce({
      data: {
        payload: manyProducts,
        meta: { count: manyProducts.length },
      },
    });

    const multiPageWrapper = await mountPage();
    expect(
      multiPageWrapper.find('[data-test="products-pagination-footer"]').exists()
    ).toBe(true);
    expect(multiPageWrapper.findAll('tbody tr')).toHaveLength(25);

    await multiPageWrapper.get('[data-test="next-page-btn"]').trigger('click');
    expect(multiPageWrapper.findAll('tbody tr')).toHaveLength(3);
  });

  it('opens edit drawer on row click and keeps action menu working without bubbling', async () => {
    const wrapper = await mountPage();

    expect(wrapper.find('[data-test="drawer"]').exists()).toBe(false);

    const firstRow = wrapper.findAll('tbody tr')[0];
    await firstRow.trigger('click');
    expect(wrapper.find('[data-test="drawer"]').exists()).toBe(true);
    expect(wrapper.get('[data-test="drawer-title"]').text()).toBe(
      'SCHEDULING.PRODUCTS.EDIT'
    );

    // Close and verify action menu opens without triggering drawer
    wrapper.unmount();

    const wrapper2 = await mountPage();
    await wrapper2
      .get('[data-test="product-row-actions-trigger"]')
      .trigger('click');
    expect(wrapper2.find('[data-test="drawer"]').exists()).toBe(false);
    const menu = wrapper2.findComponent({ name: 'DropdownMenu' });
    expect(menu.props('menuItems').map(item => item.action)).toEqual([
      'edit',
      'toggle',
      'delete',
    ]);
    wrapper2.unmount();
  });

  it('opens create drawer when Add Product button is clicked', async () => {
    const wrapper = await mountPage();

    await wrapper.get('[data-test="add-product-button"]').trigger('click');
    expect(wrapper.find('[data-test="drawer"]').exists()).toBe(true);
    expect(wrapper.get('[data-test="drawer-title"]').text()).toBe(
      'SCHEDULING.PRODUCTS.ADD'
    );
  });

  it('shows wholesale price for 0 and 500, and hides it for null and undefined', async () => {
    SchedulingProductsAPI.get.mockResolvedValueOnce({
      data: {
        payload: [
          {
            id: 201,
            name: 'Товар с оптом 0',
            item_type: 'product',
            price: 1000,
            wholesale_price: 0,
            stock: 5,
            reserve: 0,
            in_transit: 0,
            available_now: 5,
            active: true,
          },
          {
            id: 202,
            name: 'Товар с оптом null',
            item_type: 'product',
            price: 1000,
            wholesale_price: null,
            stock: 5,
            reserve: 0,
            in_transit: 0,
            available_now: 5,
            active: true,
          },
          {
            id: 203,
            name: 'Товар без поля опта',
            item_type: 'product',
            price: 1000,
            stock: 5,
            reserve: 0,
            in_transit: 0,
            available_now: 5,
            active: true,
          },
          {
            id: 204,
            name: 'Товар с оптом 500',
            item_type: 'product',
            price: 1000,
            wholesale_price: 500,
            stock: 5,
            reserve: 0,
            in_transit: 0,
            available_now: 5,
            active: true,
          },
        ],
        meta: { count: 4 },
      },
    });

    const wrapper = await mountPage();
    const rows = wrapper.findAll('tbody tr');
    expect(rows).toHaveLength(4);

    // 0 -> shown
    expect(rows[0].find('[data-test="product-wholesale-price"]').exists()).toBe(
      true
    );
    expect(rows[0].get('[data-test="product-wholesale-price"]').text()).toBe(
      'SCHEDULING.PRODUCTS.WHOLESALE_SHORT 0 SCHEDULING.PRODUCTS.CURRENCY_SYMBOL'
    );

    // null -> hidden
    expect(rows[1].find('[data-test="product-wholesale-price"]').exists()).toBe(
      false
    );

    // undefined -> hidden
    expect(rows[2].find('[data-test="product-wholesale-price"]').exists()).toBe(
      false
    );

    // 500 -> shown
    expect(rows[3].find('[data-test="product-wholesale-price"]').exists()).toBe(
      true
    );
    expect(rows[3].get('[data-test="product-wholesale-price"]').text()).toBe(
      'SCHEDULING.PRODUCTS.WHOLESALE_SHORT 500 SCHEDULING.PRODUCTS.CURRENCY_SYMBOL'
    );
  });

  it('applies zero-stock accent strictly when available stock is 0 and not for negative or positive stock', async () => {
    SchedulingProductsAPI.get.mockResolvedValueOnce({
      data: {
        payload: [
          {
            id: 301,
            name: 'Отрицательный остаток',
            item_type: 'product',
            uom: 'шт',
            price: 1000,
            stock: 2,
            reserve: 5,
            in_transit: 0,
            available_now: -3,
            active: true,
          },
          {
            id: 302,
            name: 'Нулевой остаток',
            item_type: 'product',
            uom: 'шт',
            price: 1000,
            stock: 0,
            reserve: 0,
            in_transit: 0,
            available_now: 0,
            active: true,
          },
          {
            id: 303,
            name: 'Положительный остаток',
            item_type: 'product',
            uom: 'шт',
            price: 1000,
            stock: 8,
            reserve: 0,
            in_transit: 0,
            available_now: 8,
            active: true,
          },
        ],
        meta: { count: 3 },
      },
    });

    const wrapper = await mountPage();
    const rows = wrapper.findAll('tbody tr');
    expect(rows).toHaveLength(3);

    const negativeStock = rows[0].get('[data-test="product-stock-count"]');
    expect(negativeStock.text()).toContain('-3');
    expect(negativeStock.classes()).toContain('text-n-slate-12');
    expect(negativeStock.classes()).not.toContain('text-n-amber-11');

    const zeroStock = rows[1].get('[data-test="product-stock-count"]');
    expect(zeroStock.text()).toContain('0');
    expect(zeroStock.classes()).toContain('text-n-amber-11');
    expect(zeroStock.classes()).not.toContain('text-n-slate-12');

    const positiveStock = rows[2].get('[data-test="product-stock-count"]');
    expect(positiveStock.text()).toContain('8');
    expect(positiveStock.classes()).toContain('text-n-slate-12');
    expect(positiveStock.classes()).not.toContain('text-n-amber-11');
  });

  it('keeps category literally named "all" distinct from the "Все категории" reset option', async () => {
    SchedulingProductsAPI.get.mockResolvedValueOnce({
      data: {
        payload: [
          {
            id: 401,
            name: 'Товар из категории all',
            item_type: 'product',
            category: 'all',
            price: 1000,
            stock: 3,
            reserve: 0,
            in_transit: 0,
            available_now: 3,
            active: true,
          },
          {
            id: 402,
            name: 'Товар из другой категории',
            item_type: 'product',
            category: 'Смартфоны',
            price: 2000,
            stock: 4,
            reserve: 0,
            in_transit: 0,
            available_now: 4,
            active: true,
          },
        ],
        meta: { count: 2 },
      },
    });

    const wrapper = await mountPage();
    expect(wrapper.findAll('tbody tr')).toHaveLength(2);
    expect(wrapper.get('[data-test="select-menu-label"]').text()).toBe(
      'SCHEDULING.PRODUCTS.FILTERS.CATEGORIES'
    );

    // Select real category named "all"
    await wrapper
      .get('[data-test="products-category-filter"] [data-option="all"]')
      .trigger('click');
    expect(wrapper.findAll('tbody tr')).toHaveLength(1);
    expect(wrapper.text()).toContain('Товар из категории all');
    expect(wrapper.text()).not.toContain('Товар из другой категории');
    expect(wrapper.get('[data-test="select-menu-label"]').text()).toBe('all');

    // Reset back to "Все категории"
    await wrapper
      .get('[data-test="products-category-filter"] [data-option=""]')
      .trigger('click');
    expect(wrapper.findAll('tbody tr')).toHaveLength(2);
    expect(wrapper.get('[data-test="select-menu-label"]').text()).toBe(
      'SCHEDULING.PRODUCTS.FILTERS.CATEGORIES'
    );
  });

  it('toggles row action menu closed on second click of ellipsis when multiple rows exist', async () => {
    const wrapper = await mountPage({ attachTo: document.body });

    try {
      const triggers = wrapper.findAll(
        '[data-test="product-row-actions-trigger"]'
      );
      expect(triggers.length).toBeGreaterThanOrEqual(2);

      // First click opens row 0 menu
      await triggers[0].trigger('click');
      expect(wrapper.findComponent({ name: 'DropdownMenu' }).exists()).toBe(
        true
      );
      expect(
        wrapper.findComponent({ name: 'DropdownMenu' }).props('menuItems')[0]
          .value
      ).toBe(101);

      // Second click on same trigger closes it even with sibling OnClickOutside rows
      await triggers[0].trigger('click');
      expect(wrapper.findComponent({ name: 'DropdownMenu' }).exists()).toBe(
        false
      );

      // Re-open row 0, then click row 1 trigger to switch active menu
      await triggers[0].trigger('click');
      expect(wrapper.findComponent({ name: 'DropdownMenu' }).exists()).toBe(
        true
      );

      await triggers[1].trigger('click');
      expect(wrapper.findComponent({ name: 'DropdownMenu' }).exists()).toBe(
        true
      );
      expect(
        wrapper.findComponent({ name: 'DropdownMenu' }).props('menuItems')[0]
          .value
      ).toBe(102);

      // Clicking outside closes the active row menu
      document.body.dispatchEvent(new MouseEvent('click', { bubbles: true }));
      await flushPromises();
      expect(wrapper.findComponent({ name: 'DropdownMenu' }).exists()).toBe(
        false
      );
    } finally {
      wrapper.unmount();
    }
  });
});
