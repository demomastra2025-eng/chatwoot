<script setup>
import {
  computed,
  inject,
  onBeforeUnmount,
  onMounted,
  reactive,
  ref,
  watch,
} from 'vue';
import { useI18n } from 'vue-i18n';
import { routeLocationKey } from 'vue-router';
import { OnClickOutside } from '@vueuse/components';

import { useAlert } from 'dashboard/composables';
import Button from 'dashboard/components-next/button/Button.vue';
import Checkbox from 'dashboard/components-next/checkbox/Checkbox.vue';
import DropdownMenu from 'dashboard/components-next/dropdown-menu/DropdownMenu.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';
import SelectMenu from 'dashboard/components-next/selectmenu/SelectMenu.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';
import TextArea from 'dashboard/components-next/textarea/TextArea.vue';
import SchedulingDrawer from 'dashboard/components-next/Scheduling/SchedulingDrawer.vue';
import SchedulingEmptyState from 'dashboard/components-next/Scheduling/SchedulingEmptyState.vue';
import SchedulingErrorState from 'dashboard/components-next/Scheduling/SchedulingErrorState.vue';
import SchedulingFormFieldGroup from 'dashboard/components-next/Scheduling/SchedulingFormFieldGroup.vue';
import SchedulingMoneyInput from 'dashboard/components-next/Scheduling/SchedulingMoneyInput.vue';
import CatalogSortMenu from 'dashboard/components-next/Scheduling/CatalogSortMenu.vue';
import SchedulingPageHeader from 'dashboard/components-next/Scheduling/SchedulingPageHeader.vue';
import DsTable from 'dashboard/components-next/ds/DsTable.vue';
import {
  formatSchedulingErrorMessage,
  toIntegerNumeric,
} from 'dashboard/stores/scheduling/shared';
import { formatCurrency } from '../helpers';
import { useSchedulingReferencesStore } from 'dashboard/stores/scheduling/references';

const LIST_PAGE_SIZE = 25;
const ALL_CATEGORIES_VALUE = '';

const { t } = useI18n();
const referencesStore = useSchedulingReferencesStore();
const route = routeLocationKey ? inject(routeLocationKey, null) : null;
const currentAccountId = computed(() => route?.params?.accountId ?? null);
let pageDisposed = false;
let workspaceGeneration = 0;

const createPageContextGuard = () => {
  const accountId = currentAccountId.value;
  const pageGeneration = workspaceGeneration;
  const storeGuard = referencesStore.createContextGuard?.({
    workspaceId: accountId,
  });

  return () =>
    !pageDisposed &&
    pageGeneration === workspaceGeneration &&
    currentAccountId.value === accountId &&
    (storeGuard ? storeGuard() : true);
};

const productDrawerOpen = ref(false);
const searchQuery = ref('');
const selectedCategory = ref(ALL_CATEGORIES_VALUE);
const selectedItemType = ref('all');
const showInactive = ref(false);
const filterPopoverOpen = ref(false);
const activeSort = ref('name');
const activeOrdering = ref('');
const hasExplicitSort = ref(false);
const listCurrentPage = ref(1);
const actionProductId = ref(null);
const actionMenuStyle = ref({});

const productForm = reactive({
  id: null,
  name: '',
  itemType: 'product',
  code: '',
  article: '',
  category: '',
  uom: 'шт',
  price: 0,
  wholesalePrice: '',
  kaspiPrice: '',
  buyPrice: 0,
  minPrice: 0,
  stock: 0,
  reserve: 0,
  inTransit: 0,
  description: '',
  active: true,
});

const formatErrorMessage = error => formatSchedulingErrorMessage(error, t);

const pageErrorDescription = computed(() =>
  formatErrorMessage(referencesStore.ui.error)
);

const products = computed(() => referencesStore.products || []);

const categories = computed(() => {
  const unique = new Set();
  products.value.forEach(item => {
    if (item.category) unique.add(item.category);
  });
  return Array.from(unique).sort((a, b) => a.localeCompare(b, 'ru'));
});

const categoryMenuOptions = computed(() => [
  {
    value: ALL_CATEGORIES_VALUE,
    label: t('SCHEDULING.PRODUCTS.FILTERS.ALL_CATEGORIES'),
  },
  ...categories.value.map(cat => ({
    value: cat,
    label: cat,
  })),
]);

const selectedCategoryLabel = computed(() =>
  selectedCategory.value === ALL_CATEGORIES_VALUE
    ? t('SCHEDULING.PRODUCTS.FILTERS.CATEGORIES')
    : selectedCategory.value
);

const itemTypeFilterOptions = computed(() => [
  { value: 'all', label: t('SCHEDULING.PRODUCTS.FILTERS.ALL_TYPES') },
  { value: 'product', label: t('SCHEDULING.PRODUCTS.FILTERS.PRODUCTS') },
  { value: 'variant', label: t('SCHEDULING.PRODUCTS.FILTERS.VARIANTS') },
  { value: 'bundle', label: t('SCHEDULING.PRODUCTS.FILTERS.BUNDLES') },
]);

const activeFilterChips = computed(() => {
  const chips = [];
  if (selectedItemType.value !== 'all') {
    const match = itemTypeFilterOptions.value.find(
      option => option.value === selectedItemType.value
    );
    chips.push({
      key: 'itemType',
      label: match?.label || selectedItemType.value,
    });
  }
  if (showInactive.value) {
    chips.push({
      key: 'showInactive',
      label: t('SCHEDULING.PRODUCTS.FILTERS.SHOW_INACTIVE'),
    });
  }
  return chips;
});

const hasActiveSearchOrFilters = computed(
  () =>
    Boolean(searchQuery.value.trim()) ||
    selectedCategory.value !== ALL_CATEGORIES_VALUE ||
    selectedItemType.value !== 'all' ||
    showInactive.value
);

const productSortOptions = computed(() => [
  { value: 'name', label: t('SCHEDULING.PRODUCTS.TABLE.NAME') },
  { value: 'price', label: t('SCHEDULING.PRODUCTS.TABLE.PRICE') },
  { value: 'stock', label: t('SCHEDULING.PRODUCTS.TABLE.STOCK') },
]);

const handleSortChange = ({ sort, order }) => {
  activeSort.value = sort;
  activeOrdering.value = order;
  hasExplicitSort.value = true;
};

const filteredProducts = computed(() => {
  const query = searchQuery.value.trim().toLowerCase();

  const matching = products.value.filter(product => {
    if (!showInactive.value && !product.active) return false;
    if (
      selectedCategory.value !== ALL_CATEGORIES_VALUE &&
      product.category !== selectedCategory.value
    ) {
      return false;
    }
    if (
      selectedItemType.value !== 'all' &&
      product.itemType !== selectedItemType.value
    ) {
      return false;
    }
    if (!query) return true;

    const haystack = [
      product.name,
      product.code,
      product.article,
      product.category,
      product.description,
    ]
      .filter(Boolean)
      .join(' ')
      .toLowerCase();

    return haystack.includes(query);
  });

  if (!hasExplicitSort.value) return matching;
  const direction = activeOrdering.value === '-' ? -1 : 1;
  return [...matching].sort((a, b) => {
    if (activeSort.value === 'price') {
      return (Number(a.price || 0) - Number(b.price || 0)) * direction;
    }
    if (activeSort.value === 'stock') {
      const stockA = Number(a.availableNow ?? a.stock ?? 0);
      const stockB = Number(b.availableNow ?? b.stock ?? 0);
      return (stockA - stockB) * direction;
    }
    return (
      String(a.name || '').localeCompare(String(b.name || ''), 'ru') * direction
    );
  });
});

const showPaginationFooter = computed(
  () =>
    !referencesStore.ui.isLoadingProducts &&
    !referencesStore.ui.error &&
    filteredProducts.value.length > 0
);

const paginatedProducts = computed(() => {
  const startIndex = (listCurrentPage.value - 1) * LIST_PAGE_SIZE;
  return filteredProducts.value.slice(startIndex, startIndex + LIST_PAGE_SIZE);
});

watch(
  [
    searchQuery,
    selectedCategory,
    selectedItemType,
    showInactive,
    activeSort,
    activeOrdering,
  ],
  () => {
    listCurrentPage.value = 1;
  }
);

watch(
  () => filteredProducts.value.length,
  total => {
    const maxPage = Math.max(1, Math.ceil(total / LIST_PAGE_SIZE));
    if (listCurrentPage.value > maxPage) {
      listCurrentPage.value = maxPage;
    }
  }
);

const productColumns = computed(() => [
  {
    key: 'name',
    label: t('SCHEDULING.PRODUCTS.TABLE.NAME'),
    headerClass: 'w-[42%]',
    cellClass: 'py-1.5',
  },
  {
    key: 'category',
    label: t('SCHEDULING.PRODUCTS.TABLE.CATEGORY'),
    headerClass: 'w-[22%]',
  },
  {
    key: 'price',
    label: t('SCHEDULING.PRODUCTS.TABLE.PRICE'),
    numeric: true,
    align: 'end',
    headerClass: 'w-[17%]',
    cellClass: 'py-1.5',
  },
  {
    key: 'stock',
    label: t('SCHEDULING.PRODUCTS.TABLE.STOCK'),
    numeric: true,
    align: 'end',
    headerClass: 'w-[15%]',
    cellClass: 'py-1.5',
  },
  {
    key: 'actions',
    label: '',
    align: 'end',
    headerClass: 'w-12',
    cellClass: 'w-12',
  },
]);

const closeFilterPopover = () => {
  filterPopoverOpen.value = false;
};

const toggleFilterPopover = () => {
  filterPopoverOpen.value = !filterPopoverOpen.value;
};

const removeActiveFilter = key => {
  if (key === 'itemType') selectedItemType.value = 'all';
  if (key === 'showInactive') showInactive.value = false;
};

const resetPopoverFilters = () => {
  selectedItemType.value = 'all';
  showInactive.value = false;
};

const resetAllFilters = () => {
  searchQuery.value = '';
  selectedCategory.value = ALL_CATEGORIES_VALUE;
  selectedItemType.value = 'all';
  showInactive.value = false;
  filterPopoverOpen.value = false;
};

const closeProductMenuForRow = rowId => {
  if (actionProductId.value === rowId) {
    actionProductId.value = null;
  }
};

const toggleProductMenu = (row, event) => {
  const rect = event.currentTarget.getBoundingClientRect();
  actionMenuStyle.value = {
    top: `${Math.min(rect.bottom + 4, window.innerHeight - 140)}px`,
    left: `${Math.max(8, rect.right - 180)}px`,
    width: '180px',
    position: 'fixed',
    zIndex: 240,
  };
  actionProductId.value = actionProductId.value === row.id ? null : row.id;
};

const productActions = row => [
  { action: 'edit', value: row.id, label: t('SCHEDULING.GENERAL.EDIT') },
  {
    action: 'toggle',
    value: row.id,
    label: t(
      row.active
        ? 'SCHEDULING.GENERAL.DEACTIVATE'
        : 'SCHEDULING.GENERAL.ACTIVATE'
    ),
  },
  { action: 'delete', value: row.id, label: t('SCHEDULING.GENERAL.DELETE') },
];

const itemTypeSubtitleLabel = itemType => {
  if (itemType === 'variant') return t('SCHEDULING.PRODUCTS.TYPES.VARIANT');
  if (itemType === 'bundle') return t('SCHEDULING.PRODUCTS.TYPES.BUNDLE');
  return '';
};

const characteristicsSummary = product => {
  const list = Array.isArray(product.characteristics)
    ? product.characteristics
    : [];
  if (!list.length) return '';

  return list.map(ch => ch.value).join(' · ');
};

const productSubtitle = row => {
  const parts = [];
  if (row.code) parts.push(row.code);
  const typeLabel = itemTypeSubtitleLabel(row.itemType);
  if (typeLabel) parts.push(typeLabel);
  if (row.article && row.article !== row.code) parts.push(row.article);
  const chars = characteristicsSummary(row);
  if (chars) parts.push(chars);
  return parts.join(' · ');
};

const hasWholesalePrice = row =>
  row.wholesalePrice !== null &&
  row.wholesalePrice !== undefined &&
  String(row.wholesalePrice).trim() !== '' &&
  Number.isFinite(Number(row.wholesalePrice));

const wholesalePriceLabel = row =>
  `${t('SCHEDULING.PRODUCTS.WHOLESALE_SHORT')} ${formatCurrency(
    row.wholesalePrice
  )} ${t('SCHEDULING.PRODUCTS.CURRENCY_SYMBOL')}`;

const formatQuantity = value => {
  const num = Number(value || 0);
  return Number.isInteger(num) ? String(num) : num.toFixed(2);
};

const availableStock = row => Number(row.availableNow ?? row.stock ?? 0);

const stockSecondaryText = row => {
  const parts = [];
  if (Number(row.reserve) > 0) {
    parts.push(
      `${t('SCHEDULING.PRODUCTS.RESERVE_SHORT')} ${formatQuantity(row.reserve)}`
    );
  }
  if (Number(row.inTransit) > 0) {
    parts.push(
      `${t('SCHEDULING.PRODUCTS.IN_TRANSIT_SHORT')} ${formatQuantity(
        row.inTransit
      )}`
    );
  }
  return parts.join(' · ');
};

const resetProductForm = () => {
  Object.assign(productForm, {
    id: null,
    name: '',
    itemType: 'product',
    code: '',
    article: '',
    category: '',
    uom: 'шт',
    price: 0,
    wholesalePrice: '',
    kaspiPrice: '',
    buyPrice: 0,
    minPrice: 0,
    stock: 0,
    reserve: 0,
    inTransit: 0,
    description: '',
    active: true,
  });
};

const openCreateProduct = () => {
  resetProductForm();
  productDrawerOpen.value = true;
};

const openEditProduct = product => {
  Object.assign(productForm, {
    id: product.id,
    name: product.name || '',
    itemType: product.itemType || 'product',
    code: product.code || '',
    article: product.article || '',
    category: product.category || '',
    uom: product.uom || 'шт',
    price: product.price ?? 0,
    wholesalePrice: product.wholesalePrice ?? '',
    kaspiPrice: product.kaspiPrice ?? '',
    buyPrice: product.buyPrice ?? 0,
    minPrice: product.minPrice ?? 0,
    stock: Number(product.stock ?? 0),
    reserve: Number(product.reserve ?? 0),
    inTransit: Number(product.inTransit ?? 0),
    description: product.description || '',
    active: product.active ?? true,
  });
  productDrawerOpen.value = true;
};

const closeProductDrawer = () => {
  productDrawerOpen.value = false;
  resetProductForm();
};

const saveProduct = async () => {
  const isActive = createPageContextGuard();
  try {
    const stock = Number(productForm.stock || 0);
    const reserve = Number(productForm.reserve || 0);
    const inTransit = Number(productForm.inTransit || 0);

    const saved = await referencesStore.saveProduct({
      id: productForm.id,
      name: productForm.name.trim(),
      item_type: productForm.itemType,
      code: productForm.code.trim() || null,
      article: productForm.article.trim() || null,
      category: productForm.category.trim() || null,
      uom: productForm.uom.trim() || 'шт',
      price: toIntegerNumeric(productForm.price, 'price') || 0,
      wholesale_price:
        productForm.wholesalePrice !== ''
          ? toIntegerNumeric(productForm.wholesalePrice, 'wholesale_price')
          : null,
      kaspi_price:
        productForm.kaspiPrice !== ''
          ? toIntegerNumeric(productForm.kaspiPrice, 'kaspi_price')
          : null,
      buy_price: toIntegerNumeric(productForm.buyPrice, 'buy_price') || 0,
      min_price: toIntegerNumeric(productForm.minPrice, 'min_price') || 0,
      stock,
      reserve,
      in_transit: inTransit,
      quantity: stock - reserve + inTransit,
      description: productForm.description.trim() || null,
      active: productForm.active,
    });
    if (!isActive() || saved === null) return;

    useAlert(t('SCHEDULING.PRODUCTS.SUCCESS_SAVE'));
    closeProductDrawer();
  } catch (error) {
    if (isActive()) useAlert(formatErrorMessage(error));
  }
};

const toggleProductActive = async product => {
  const isActive = createPageContextGuard();
  try {
    const saved = await referencesStore.saveProduct({
      id: product.id,
      name: product.name,
      active: !product.active,
    });
    if (!isActive() || saved === null) return;
    useAlert(t('SCHEDULING.PRODUCTS.SUCCESS_SAVE'));
  } catch (error) {
    if (isActive()) useAlert(formatErrorMessage(error));
  }
};

const deleteProduct = async product => {
  const isActive = createPageContextGuard();
  try {
    const deleted = await referencesStore.deleteProduct(product.id);
    if (!isActive() || deleted === false) return;
    useAlert(t('SCHEDULING.PRODUCTS.SUCCESS_DELETE'));
  } catch (error) {
    if (isActive()) useAlert(formatErrorMessage(error));
  }
};

const loadPageData = async () => {
  referencesStore.syncWorkspaceContext?.(currentAccountId.value);
  await referencesStore.loadProducts({ include_inactive: true });
};

watch(currentAccountId, (nextAccountId, previousAccountId) => {
  if (nextAccountId !== previousAccountId) {
    workspaceGeneration += 1;
    actionProductId.value = null;
    filterPopoverOpen.value = false;
    closeProductDrawer();
    loadPageData();
  }
});

onMounted(loadPageData);

onBeforeUnmount(() => {
  pageDisposed = true;
  workspaceGeneration += 1;
  actionProductId.value = null;
  filterPopoverOpen.value = false;
  closeProductDrawer();
  referencesStore.invalidateContext?.();
});

const handleProductAction = (item, row) => {
  actionProductId.value = null;
  if (item.action === 'edit') openEditProduct(row);
  if (item.action === 'toggle') toggleProductActive(row);
  if (item.action === 'delete') deleteProduct(row);
};
</script>

<template>
  <section
    class="relative flex h-full w-full flex-col overflow-hidden bg-n-surface-1"
  >
    <SchedulingPageHeader :title="$t('SCHEDULING.PRODUCTS.TITLE')">
      <template #actions>
        <div class="flex min-w-0 flex-wrap items-center gap-2 sm:flex-nowrap">
          <SelectMenu
            v-if="categories.length"
            :model-value="selectedCategory"
            :options="categoryMenuOptions"
            :label="selectedCategoryLabel"
            size="sm"
            variant="solid"
            sub-menu-align="end"
            sub-menu-position="bottom"
            data-test="products-category-filter"
            @update:model-value="selectedCategory = $event"
          />
          <Input
            :model-value="searchQuery"
            type="search"
            size="sm"
            :placeholder="$t('SCHEDULING.PRODUCTS.SEARCH_PLACEHOLDER')"
            :custom-input-class="[
              '!h-8 bg-n-solid-1 ltr:!pl-3 ltr:!pr-8 !py-1 rtl:!pr-3 rtl:!pl-8',
            ]"
            class="w-56 min-w-0"
            data-test="products-search-input"
            @update:model-value="searchQuery = $event"
          >
            <template #suffix>
              <Icon
                icon="i-lucide-search"
                class="pointer-events-none absolute top-1/2 size-4 -translate-y-1/2 text-n-slate-10 dark:text-n-slate-11 ltr:right-2 rtl:left-2"
              />
            </template>
          </Input>
        </div>

        <div class="flex shrink-0 items-center gap-2">
          <OnClickOutside class="relative" @trigger="closeFilterPopover">
            <Button
              icon="i-lucide-list-filter"
              color="slate"
              size="sm"
              variant="ghost"
              class="relative w-8"
              :class="filterPopoverOpen ? 'bg-n-alpha-2' : ''"
              :aria-label="$t('SCHEDULING.PRODUCTS.FILTERS.BUTTON')"
              :aria-expanded="filterPopoverOpen"
              data-test="products-filter-trigger"
              @click.stop="toggleFilterPopover"
            >
              <div
                v-if="activeFilterChips.length"
                class="absolute top-0 right-0 size-2 rounded-full bg-n-brand-solid"
              />
            </Button>

            <Transition
              enter-active-class="transition duration-150 ease-out origin-top-right"
              enter-from-class="scale-95 opacity-0"
              enter-to-class="scale-100 opacity-100"
              leave-active-class="transition duration-100 ease-in origin-top-right"
              leave-from-class="scale-100 opacity-100"
              leave-to-class="scale-95 opacity-0"
            >
              <div
                v-if="filterPopoverOpen"
                data-test="products-filter-popover"
                class="absolute ltr:right-0 rtl:left-0 top-full z-40 mt-2 w-80 overflow-hidden rounded-xl border border-n-weak bg-n-solid-2 shadow-lg"
                @click.stop
              >
                <div class="flex flex-col gap-4 p-4">
                  <div class="flex flex-col gap-2">
                    <span class="text-xs font-medium text-n-slate-10">
                      {{ $t('SCHEDULING.PRODUCTS.ITEM_TYPE') }}
                    </span>
                    <div
                      class="flex flex-wrap gap-1.5"
                      role="radiogroup"
                      :aria-label="$t('SCHEDULING.PRODUCTS.ITEM_TYPE')"
                    >
                      <button
                        v-for="option in itemTypeFilterOptions"
                        :key="option.value"
                        type="button"
                        role="radio"
                        :aria-checked="selectedItemType === option.value"
                        :data-test="`products-type-option-${option.value}`"
                        class="rounded-lg border px-2.5 py-1 text-xs font-medium transition-colors"
                        :class="
                          selectedItemType === option.value
                            ? 'border-n-brand/40 bg-n-brand/10 text-n-brand'
                            : 'border-n-weak bg-n-surface-1 text-n-slate-11 hover:border-n-slate-6 hover:text-n-slate-12'
                        "
                        @click="selectedItemType = option.value"
                      >
                        {{ option.label }}
                      </button>
                    </div>
                  </div>

                  <label
                    class="!mb-0 flex cursor-pointer select-none items-center gap-2"
                  >
                    <Checkbox
                      v-model="showInactive"
                      data-test="products-show-inactive-checkbox"
                    />
                    <span class="text-sm text-n-slate-12">
                      {{ $t('SCHEDULING.PRODUCTS.FILTERS.SHOW_INACTIVE') }}
                    </span>
                  </label>
                </div>

                <div
                  class="flex items-center justify-between border-t border-n-weak px-4 py-2.5"
                >
                  <Button
                    size="xs"
                    color="slate"
                    variant="ghost"
                    :disabled="!activeFilterChips.length"
                    :label="$t('SCHEDULING.PRODUCTS.FILTERS.RESET')"
                    data-test="products-popover-reset"
                    @click="resetPopoverFilters"
                  />
                  <Button
                    size="xs"
                    color="slate"
                    variant="faded"
                    :label="$t('SCHEDULING.PRODUCTS.FILTERS.DONE')"
                    data-test="products-popover-done"
                    @click="closeFilterPopover"
                  />
                </div>
              </div>
            </Transition>
          </OnClickOutside>

          <CatalogSortMenu
            :active-sort="activeSort"
            :active-ordering="activeOrdering"
            :options="productSortOptions"
            data-test="products-sort-menu"
            @update:sort="handleSortChange"
          />

          <div class="h-4 w-px bg-n-weak" />

          <Button
            size="sm"
            icon="i-lucide-plus"
            :label="$t('SCHEDULING.PRODUCTS.ADD')"
            data-test="add-product-button"
            @click="openCreateProduct"
          />
        </div>
      </template>
    </SchedulingPageHeader>

    <div
      v-if="activeFilterChips.length"
      data-test="products-active-filters"
      class="flex shrink-0 flex-wrap items-center gap-1.5 border-b border-n-weak bg-n-surface-1 px-6 py-2"
    >
      <button
        v-for="chip in activeFilterChips"
        :key="chip.key"
        type="button"
        :data-test="`products-filter-chip-${chip.key}`"
        class="inline-flex max-w-56 items-center gap-1 rounded-md bg-n-brand/10 px-2 py-0.5 text-xs font-medium text-n-brand transition-colors hover:bg-n-brand/15"
        :aria-label="`${$t('SCHEDULING.PRODUCTS.FILTERS.REMOVE')}: ${chip.label}`"
        @click="removeActiveFilter(chip.key)"
      >
        <span class="truncate">{{ chip.label }}</span>
        <span class="i-lucide-x size-3 shrink-0" aria-hidden="true" />
      </button>
      <button
        type="button"
        data-test="products-reset-filters"
        class="px-1 py-0.5 text-xs font-medium text-n-slate-11 hover:text-n-slate-12"
        @click="resetPopoverFilters"
      >
        {{ $t('SCHEDULING.PRODUCTS.FILTERS.RESET') }}
      </button>
    </div>

    <main class="min-h-0 flex-1 overflow-auto bg-n-surface-1">
      <div
        v-if="referencesStore.ui.isLoadingProducts"
        class="flex justify-center px-6 py-16"
      >
        <Spinner class="!w-8 !h-8" />
      </div>

      <div v-else-if="referencesStore.ui.error" class="px-6 py-6">
        <SchedulingErrorState
          :title="$t('SCHEDULING.GENERAL.ERROR_TITLE')"
          :description="pageErrorDescription"
          @retry="referencesStore.loadProducts({ include_inactive: true })"
        />
      </div>

      <div v-else-if="filteredProducts.length === 0" class="px-6 py-6">
        <SchedulingEmptyState
          :title="
            hasActiveSearchOrFilters
              ? $t('SCHEDULING.PRODUCTS.FILTERS.EMPTY_FILTERED_TITLE')
              : $t('SCHEDULING.PRODUCTS.EMPTY_TITLE')
          "
          :description="
            hasActiveSearchOrFilters
              ? $t('SCHEDULING.PRODUCTS.FILTERS.EMPTY_FILTERED_DESCRIPTION')
              : $t('SCHEDULING.PRODUCTS.EMPTY_DESCRIPTION')
          "
          :action-label="
            hasActiveSearchOrFilters
              ? $t('SCHEDULING.PRODUCTS.FILTERS.RESET')
              : $t('SCHEDULING.PRODUCTS.ADD')
          "
          @action="
            hasActiveSearchOrFilters ? resetAllFilters() : openCreateProduct()
          "
        />
      </div>

      <div v-else class="w-full">
        <DsTable
          variant="workspace"
          data-test="products-table"
          :columns="productColumns"
          :rows="paginatedProducts"
          :show-empty-state="false"
          clickable-rows
          :caption="$t('SCHEDULING.PRODUCTS.TITLE')"
          @row-click="({ row }) => openEditProduct(row)"
        >
          <template #cell-name="{ row }">
            <div class="flex min-w-0 max-w-[26rem] flex-col">
              <div class="flex min-w-0 items-center gap-1.5">
                <span
                  :title="row.name"
                  class="truncate text-heading-3 leading-tight text-n-slate-12"
                >
                  {{ row.name }}
                </span>
                <span
                  v-if="!row.active"
                  data-test="product-hidden-badge"
                  class="shrink-0 rounded-md bg-n-alpha-2 px-1.5 py-0.5 text-[10px] font-medium text-n-slate-11"
                >
                  {{ $t('SCHEDULING.PRODUCTS.HIDDEN_BADGE') }}
                </span>
              </div>

              <p
                v-if="productSubtitle(row)"
                data-test="product-subtitle"
                :title="productSubtitle(row)"
                class="mb-0 mt-0.5 truncate text-label-small leading-tight text-n-slate-11"
              >
                {{ productSubtitle(row) }}
              </p>
            </div>
          </template>

          <template #cell-category="{ row }">
            <span
              class="block max-w-[16rem] truncate text-body-main text-n-slate-11"
              :title="row.category || ''"
            >
              {{ row.category || '—' }}
            </span>
          </template>

          <template #cell-price="{ row }">
            <div
              class="flex min-w-0 flex-col items-end whitespace-nowrap tabular-nums"
            >
              <span
                data-test="product-main-price"
                class="text-body-main font-medium leading-tight text-n-slate-12"
              >
                {{
                  `${formatCurrency(row.price)} ${$t('SCHEDULING.PRODUCTS.CURRENCY_SYMBOL')}`
                }}
              </span>
              <span
                v-if="hasWholesalePrice(row)"
                data-test="product-wholesale-price"
                class="mt-0.5 text-label-small leading-tight text-n-slate-11"
              >
                {{ wholesalePriceLabel(row) }}
              </span>
            </div>
          </template>

          <template #cell-stock="{ row }">
            <div
              class="flex min-w-0 flex-col items-end whitespace-nowrap tabular-nums"
            >
              <span
                data-test="product-stock-count"
                class="text-body-main font-medium leading-tight"
                :class="
                  availableStock(row) === 0
                    ? 'text-n-amber-11'
                    : 'text-n-slate-12'
                "
              >
                {{ formatQuantity(availableStock(row)) }}
                {{ row.uom || 'шт' }}
              </span>
              <span
                v-if="stockSecondaryText(row)"
                data-test="product-stock-secondary"
                class="mt-0.5 text-label-small leading-tight text-n-slate-11"
              >
                {{ stockSecondaryText(row) }}
              </span>
            </div>
          </template>

          <template #cell-actions="{ row }">
            <OnClickOutside
              class="relative flex justify-end"
              :options="{ ignore: ['.product-action-menu'] }"
              @click.stop
              @trigger="closeProductMenuForRow(row.id)"
            >
              <Button
                size="xs"
                variant="ghost"
                color="slate"
                icon="i-lucide-ellipsis"
                data-test="product-row-actions-trigger"
                class="transition-opacity duration-150"
                :class="
                  actionProductId === row.id
                    ? 'opacity-100'
                    : 'opacity-0 group-hover:opacity-100 focus-visible:opacity-100'
                "
                :aria-label="$t('SCHEDULING.GENERAL.EDIT')"
                @click.stop="toggleProductMenu(row, $event)"
              />
              <Teleport to="body">
                <DropdownMenu
                  v-if="actionProductId === row.id"
                  class="product-action-menu"
                  :style="actionMenuStyle"
                  :menu-items="productActions(row)"
                  @action="handleProductAction($event, row)"
                />
              </Teleport>
            </OnClickOutside>
          </template>
        </DsTable>
      </div>
    </main>

    <footer v-if="showPaginationFooter" class="shrink-0">
      <PaginationFooter
        compact
        data-test="products-pagination-footer"
        class="w-full"
        :current-page="listCurrentPage"
        :total-items="filteredProducts.length"
        :items-per-page="LIST_PAGE_SIZE"
        @update:current-page="listCurrentPage = $event"
      />
    </footer>

    <!-- Product Create / Edit Drawer -->
    <SchedulingDrawer
      v-model="productDrawerOpen"
      :title="
        productForm.id
          ? $t('SCHEDULING.PRODUCTS.EDIT')
          : $t('SCHEDULING.PRODUCTS.ADD')
      "
      :description="$t('SCHEDULING.PRODUCTS.DRAWER_SUBTITLE')"
      @close="closeProductDrawer"
    >
      <div class="flex flex-col gap-5">
        <SchedulingFormFieldGroup :title="$t('SCHEDULING.PRODUCTS.MAIN_GROUP')">
          <Input
            v-model="productForm.name"
            :label="$t('SCHEDULING.PRODUCTS.NAME')"
          />
          <div class="grid gap-3 md:grid-cols-2">
            <Input
              v-model="productForm.code"
              :label="$t('SCHEDULING.PRODUCTS.CODE')"
            />
            <Input
              v-model="productForm.article"
              :label="$t('SCHEDULING.PRODUCTS.ARTICLE')"
            />
          </div>
          <div class="grid gap-3 md:grid-cols-3">
            <div class="flex flex-col gap-1">
              <label class="text-xs font-medium text-n-slate-11">
                {{ $t('SCHEDULING.PRODUCTS.ITEM_TYPE') }}
              </label>
              <select
                v-model="productForm.itemType"
                class="!mb-0 !h-9 rounded-lg border border-n-weak bg-n-surface-1 py-0 pl-3 pr-7 text-sm text-n-slate-12"
              >
                <option value="product">
                  {{ $t('SCHEDULING.PRODUCTS.TYPES.PRODUCT') }}
                </option>
                <option value="variant">
                  {{ $t('SCHEDULING.PRODUCTS.TYPES.VARIANT') }}
                </option>
                <option value="bundle">
                  {{ $t('SCHEDULING.PRODUCTS.TYPES.BUNDLE') }}
                </option>
              </select>
            </div>
            <Input
              v-model="productForm.category"
              :label="$t('SCHEDULING.PRODUCTS.CATEGORY')"
            />
            <Input
              v-model="productForm.uom"
              :label="$t('SCHEDULING.PRODUCTS.UOM')"
            />
          </div>
          <TextArea
            v-model="productForm.description"
            :label="$t('SCHEDULING.PRODUCTS.DESCRIPTION')"
          />
        </SchedulingFormFieldGroup>

        <SchedulingFormFieldGroup
          :title="$t('SCHEDULING.PRODUCTS.PRICES_GROUP')"
        >
          <div class="grid gap-3 md:grid-cols-3">
            <SchedulingMoneyInput
              v-model="productForm.price"
              :label="$t('SCHEDULING.PRODUCTS.PRICE')"
            />
            <SchedulingMoneyInput
              v-model="productForm.wholesalePrice"
              :label="$t('SCHEDULING.PRODUCTS.WHOLESALE_PRICE')"
            />
            <SchedulingMoneyInput
              v-model="productForm.kaspiPrice"
              :label="$t('SCHEDULING.PRODUCTS.KASPI_PRICE')"
            />
          </div>
          <div class="grid gap-3 md:grid-cols-2">
            <SchedulingMoneyInput
              v-model="productForm.buyPrice"
              :label="$t('SCHEDULING.PRODUCTS.BUY_PRICE')"
            />
            <SchedulingMoneyInput
              v-model="productForm.minPrice"
              :label="$t('SCHEDULING.PRODUCTS.MIN_PRICE')"
            />
          </div>
        </SchedulingFormFieldGroup>

        <SchedulingFormFieldGroup
          :title="$t('SCHEDULING.PRODUCTS.STOCK_GROUP')"
        >
          <div class="grid gap-3 md:grid-cols-3">
            <Input
              v-model="productForm.stock"
              type="number"
              :label="$t('SCHEDULING.PRODUCTS.STOCK')"
            />
            <Input
              v-model="productForm.reserve"
              type="number"
              :label="$t('SCHEDULING.PRODUCTS.RESERVE')"
            />
            <Input
              v-model="productForm.inTransit"
              type="number"
              :label="$t('SCHEDULING.PRODUCTS.IN_TRANSIT')"
            />
          </div>
          <div class="flex items-center justify-between pt-2">
            <span class="text-sm text-n-slate-12">
              {{ $t('SCHEDULING.PRODUCTS.ACTIVE_LABEL') }}
            </span>
            <Switch v-model="productForm.active" />
          </div>
        </SchedulingFormFieldGroup>
      </div>

      <template #footer>
        <div class="flex items-center justify-end gap-2">
          <Button
            size="sm"
            variant="ghost"
            color="slate"
            :label="$t('SCHEDULING.GENERAL.CANCEL')"
            @click="closeProductDrawer"
          />
          <Button
            size="sm"
            :label="$t('SCHEDULING.GENERAL.SAVE')"
            :is-loading="referencesStore.ui.isSaving"
            @click="saveProduct"
          />
        </div>
      </template>
    </SchedulingDrawer>
  </section>
</template>
