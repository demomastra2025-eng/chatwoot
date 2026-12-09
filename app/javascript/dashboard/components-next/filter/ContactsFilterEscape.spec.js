import { describe, expect, it, vi } from 'vitest';
import { defineComponent, h, nextTick, ref } from 'vue';
import { mount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';

import ContactsFilter from './ContactsFilter.vue';
import DsPreviewDrawer from 'dashboard/components-next/ds/DsPreviewDrawer.vue';
import { useKeyboardEvents } from 'dashboard/composables/useKeyboardEvents';
import enContact from 'dashboard/i18n/locale/en/contact.json';
import enDesignSystem from 'dashboard/i18n/locale/en/designSystem.json';

vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({ dispatch: vi.fn() }),
  useMapGetter: () => ref([]),
}));

vi.mock('dashboard/composables/store.js', () => ({
  useStore: () => ({ dispatch: vi.fn() }),
  useMapGetter: () => ref([]),
}));

vi.mock('dashboard/composables', () => ({
  useTrack: vi.fn(),
}));

const i18n = createI18n({
  legacy: false,
  locale: 'en',
  messages: {
    en: {
      ...enContact,
      ...enDesignSystem,
      COMBOBOX: {
        PLACEHOLDER: 'Select an option...',
        SEARCH_PLACEHOLDER: 'Search...',
        EMPTY_SEARCH_RESULTS: 'No results',
        EMPTY_STATE: 'No options',
      },
      FILTER: {
        ATTRIBUTES: {
          COUNTRY_NAME: 'Country name',
        },
        OPERATOR_LABELS: {
          equal_to: 'Equal to',
          not_equal_to: 'Not equal to',
          contains: 'Contains',
          does_not_contain: 'Does not contain',
          is_present: 'Is present',
          is_not_present: 'Is not present',
          is_greater_than: 'Greater than',
          is_less_than: 'Less than',
          days_before: 'Days before',
        },
        GROUPS: {
          STANDARD_FILTERS: 'Standard Filters',
          ADDITIONAL_FILTERS: 'Additional Filters',
          CUSTOM_ATTRIBUTES: 'Custom Attributes',
        },
        AND: 'AND',
        OR: 'OR',
      },
    },
  },
});

describe('ContactsFilter nested FilterSelect Escape ordering (R3-L-01)', () => {
  it('closes only FilterSelect on 1st Escape preserving filter draft, ContactsFilter on 2nd Escape, and drawer on 3rd Escape', async () => {
    const draftFilters = ref([
      {
        attributeKey: 'name',
        filterOperator: 'equal_to',
        values: 'Aliya',
        queryOperator: 'and',
        attributeModel: 'standard',
      },
    ]);

    const drawer = mount(DsPreviewDrawer, {
      props: { open: true, title: 'Preview' },
      global: { plugins: [i18n] },
      attachTo: document.body,
    });

    const filterWrapper = mount(ContactsFilter, {
      props: {
        modelValue: draftFilters.value,
        'onUpdate:modelValue': val => {
          draftFilters.value = val;
        },
      },
      global: { plugins: [i18n] },
      attachTo: document.body,
    });

    try {
      // Open the field FilterSelect dropdown inside ConditionRow
      const filterSelectTrigger = filterWrapper.findAll('ul button')[0];
      await filterSelectTrigger.trigger('click');
      await filterWrapper.vm.$nextTick();

      // Both ContactsFilter root (1) and nested FilterSelect DropdownContainer (1) are marked open
      expect(
        filterWrapper.findAll('[data-ds-overlay-menu="true"]').length
      ).toBe(2);

      // 1st Escape closes ONLY FilterSelect; ContactsFilter stays open and draft is preserved
      window.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })
      );
      await filterWrapper.vm.$nextTick();
      await drawer.vm.$nextTick();

      expect(
        filterWrapper.findAll('[data-ds-overlay-menu="true"]').length
      ).toBe(1);
      expect(filterWrapper.emitted('close')).toBeFalsy();
      expect(draftFilters.value[0].values).toBe('Aliya');
      expect(drawer.emitted('close')).toBeFalsy();

      // Dynamically add a 2nd filter row and open its FilterSelect to verify reverse listener order too
      const addFilterButton = filterWrapper
        .findAll('button')
        .find(btn =>
          btn
            .text()
            .includes(enContact.CONTACTS_LAYOUT.FILTER.BUTTONS.ADD_FILTER)
        );
      await addFilterButton.trigger('click');
      await filterWrapper.vm.$nextTick();

      const rowButtons = filterWrapper.findAll('ul button');
      await rowButtons[rowButtons.length - 2].trigger('click');
      await filterWrapper.vm.$nextTick();
      expect(
        filterWrapper.findAll('[data-ds-overlay-menu="true"]').length
      ).toBe(2);

      // Escape again closes ONLY the newly added row's FilterSelect
      window.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })
      );
      await filterWrapper.vm.$nextTick();
      expect(
        filterWrapper.findAll('[data-ds-overlay-menu="true"]').length
      ).toBe(1);
      expect(filterWrapper.emitted('close')).toBeFalsy();
      expect(draftFilters.value).toHaveLength(2);

      // 2nd Escape closes ContactsFilter (drawer stays open)
      window.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })
      );
      await filterWrapper.vm.$nextTick();
      await drawer.vm.$nextTick();

      expect(filterWrapper.emitted('close')).toHaveLength(1);
      expect(drawer.emitted('close')).toBeFalsy();

      // Unmount ContactsFilter (as ContactListHeaderWrapper does on close), 3rd Escape closes drawer
      filterWrapper.unmount();
      window.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })
      );
      await drawer.vm.$nextTick();

      expect(drawer.emitted('close')).toHaveLength(1);
    } finally {
      if (filterWrapper.exists()) filterWrapper.unmount();
      drawer.unmount();
    }
  });

  it('restores focus to #toggleContactsFilterButton on Escape and does not steal focus on outside click (R5-L-01)', async () => {
    const toggleButton = document.createElement('button');
    toggleButton.id = 'toggleContactsFilterButton';
    toggleButton.textContent = 'Filter';
    const externalSearch = document.createElement('input');
    externalSearch.type = 'search';
    document.body.append(toggleButton, externalSearch);

    const draftFilters = ref([
      {
        attributeKey: 'name',
        filterOperator: 'equal_to',
        values: 'Aliya',
        queryOperator: 'and',
        attributeModel: 'standard',
      },
    ]);

    toggleButton.focus();
    const filterWrapper = mount(ContactsFilter, {
      props: {
        modelValue: draftFilters.value,
        'onUpdate:modelValue': val => {
          draftFilters.value = val;
        },
      },
      global: { plugins: [i18n] },
      attachTo: document.body,
    });

    try {
      const valueInput = filterWrapper.find('input').element;
      valueInput.focus();
      expect(document.activeElement).toBe(valueInput);

      // Escape closes ContactsFilter and restores focus to #toggleContactsFilterButton
      valueInput.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Escape',
          bubbles: true,
          cancelable: true,
        })
      );
      expect(filterWrapper.emitted('close')).toHaveLength(1);
      // Mirror ContactListHeaderWrapper unmounting ContactsFilter on close
      filterWrapper.unmount();
      await nextTick();

      expect(document.activeElement).toBe(toggleButton);
      expect(document.activeElement).not.toBe(document.body);

      // Mount again and verify external focus / outside click does NOT steal focus back to trigger
      const filterWrapper2 = mount(ContactsFilter, {
        props: {
          modelValue: draftFilters.value,
          'onUpdate:modelValue': val => {
            draftFilters.value = val;
          },
        },
        global: { plugins: [i18n] },
        attachTo: document.body,
      });

      try {
        externalSearch.focus();
        externalSearch.dispatchEvent(
          new MouseEvent('pointerdown', { bubbles: true })
        );
        externalSearch.dispatchEvent(
          new MouseEvent('click', { bubbles: true })
        );
        await nextTick();
        expect(document.activeElement).toBe(externalSearch);
      } finally {
        if (filterWrapper2.exists()) filterWrapper2.unmount();
      }
    } finally {
      if (filterWrapper.exists()) filterWrapper.unmount();
      toggleButton.remove();
      externalSearch.remove();
    }
  });

  it('closes Country search DropdownContainer before useKeyboardEvents blurs input, restoring trigger focus and preserving normal hotkeys (R5-L-02)', async () => {
    const toggleButton = document.createElement('button');
    toggleButton.id = 'toggleContactsFilterButton';
    toggleButton.textContent = 'Filter';
    const externalInput = document.createElement('input');
    externalInput.type = 'text';
    document.body.append(toggleButton, externalInput);

    const previousKeyboardLayout = window.cw_keyboard_layout;
    window.cw_keyboard_layout = 'QWERTY';

    const escapeHotkey = vi.fn();
    const normalHotkey = vi.fn();

    const KeyboardEventsHost = defineComponent({
      name: 'KeyboardEventsHost',
      setup() {
        useKeyboardEvents({
          Escape: escapeHotkey,
          'Alt+KeyL': normalHotkey,
        });
        return () => h('div');
      },
    });

    const hostWrapper = mount(KeyboardEventsHost, {
      attachTo: document.body,
    });
    // Flush async useDetectKeyboardLayout inside useKeyboardEvents onMounted
    await new Promise(resolve => {
      setTimeout(resolve, 0);
    });

    const drawer = mount(DsPreviewDrawer, {
      props: { open: true, title: 'Preview' },
      global: { plugins: [i18n] },
      attachTo: document.body,
    });

    const draftFilters = ref([
      {
        attributeKey: 'country_code',
        filterOperator: 'equal_to',
        values: '',
        queryOperator: 'and',
        attributeModel: 'additional',
      },
    ]);

    toggleButton.focus();
    const filterWrapper = mount(ContactsFilter, {
      props: {
        modelValue: draftFilters.value,
        'onUpdate:modelValue': val => {
          draftFilters.value = val;
        },
      },
      global: { plugins: [i18n] },
      attachTo: document.body,
    });

    try {
      // Open Country dropdown ("Select an option...") inside ConditionRow
      const countryTrigger = filterWrapper
        .findAll('button')
        .find(btn => btn.text().includes('Select an option...'));
      expect(countryTrigger).toBeDefined();
      await countryTrigger.trigger('click');
      await filterWrapper.vm.$nextTick();

      const countrySearchInput = filterWrapper.find(
        '[data-ds-overlay-menu="true"] input'
      );
      expect(countrySearchInput.exists()).toBe(true);
      countrySearchInput.element.focus();
      await countrySearchInput.setValue('Kaz');
      expect(document.activeElement).toBe(countrySearchInput.element);
      expect(
        filterWrapper.findAll('[data-ds-overlay-menu="true"]').length
      ).toBe(2);

      const searchBlurSpy = vi.spyOn(countrySearchInput.element, 'blur');

      // 1st Escape on Country search input closes ONLY the country dropdown,
      // prevents useKeyboardEvents from blurring to BODY, and restores focus to "Select an option..."
      countrySearchInput.element.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Escape',
          bubbles: true,
          cancelable: true,
        })
      );
      await filterWrapper.vm.$nextTick();
      await drawer.vm.$nextTick();

      expect(
        filterWrapper.findAll('[data-ds-overlay-menu="true"]').length
      ).toBe(1);
      expect(filterWrapper.emitted('close')).toBeFalsy();
      expect(drawer.emitted('close')).toBeFalsy();
      expect(escapeHotkey).not.toHaveBeenCalled();
      expect(searchBlurSpy).not.toHaveBeenCalled();
      expect(document.activeElement).toBe(countryTrigger.element);
      expect(document.activeElement).not.toBe(document.body);

      // 2nd Escape closes ContactsFilter and restores focus to #toggleContactsFilterButton
      countryTrigger.element.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Escape',
          bubbles: true,
          cancelable: true,
        })
      );
      expect(filterWrapper.emitted('close')).toHaveLength(1);
      expect(drawer.emitted('close')).toBeFalsy();
      filterWrapper.unmount();
      await nextTick();

      expect(document.activeElement).toBe(toggleButton);
      expect(document.activeElement).not.toBe(document.body);

      // 3rd Escape closes DsPreviewDrawer
      toggleButton.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Escape',
          bubbles: true,
          cancelable: true,
        })
      );
      await drawer.vm.$nextTick();
      expect(drawer.emitted('close')).toHaveLength(1);

      // Normal useKeyboardEvents hotkeys continue working cleanly when no dropdown is open
      document.body.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'l',
          code: 'KeyL',
          altKey: true,
          bubbles: true,
          cancelable: true,
        })
      );
      expect(normalHotkey).toHaveBeenCalledTimes(1);

      // Regular inputs outside dropdowns still blur on Escape via useKeyboardEvents
      externalInput.focus();
      expect(document.activeElement).toBe(externalInput);
      externalInput.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Escape',
          bubbles: true,
          cancelable: true,
        })
      );
      expect(document.activeElement).not.toBe(externalInput);
    } finally {
      if (filterWrapper.exists()) filterWrapper.unmount();
      drawer.unmount();
      hostWrapper.unmount();
      toggleButton.remove();
      externalInput.remove();
      window.cw_keyboard_layout = previousKeyboardLayout;
    }
  });
});
