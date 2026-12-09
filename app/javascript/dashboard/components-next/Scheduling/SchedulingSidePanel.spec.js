import { h, nextTick, ref } from 'vue';
import { mount } from '@vue/test-utils';
import { describe, expect, it } from 'vitest';
import { createI18n } from 'vue-i18n';

import SchedulingSidePanel from './SchedulingSidePanel.vue';
import ComboBox from 'dashboard/components-next/combobox/ComboBox.vue';

const i18n = createI18n({
  legacy: false,
  locale: 'en',
  messages: {
    en: {
      SCHEDULING: {
        GENERAL: {
          CANCEL: 'Cancel',
          SAVE: 'Save',
        },
      },
      COMBOBOX: {
        PLACEHOLDER: 'Select option',
        SEARCH_PLACEHOLDER: 'Search...',
        EMPTY_SEARCH_RESULTS: 'No results',
      },
    },
  },
});

describe('SchedulingSidePanel ComboBox Escape handling (R4-M-01)', () => {
  it.each([
    ['mobile (390px branch)', 0],
    ['desktop branch', 1],
  ])(
    'closes only an open ComboBox on 1st Escape preserving draft and restoring focus, then closes panel on 2nd Escape (%s)',
    async (_label, slotIndex) => {
      const open = ref(true);
      const draftNote = ref('Appointment notes draft');

      const wrapper = mount(SchedulingSidePanel, {
        attachTo: document.body,
        props: {
          modelValue: open.value,
          title: 'New appointment',
          'onUpdate:modelValue': value => {
            open.value = value;
            wrapper.setProps({ modelValue: value });
          },
        },
        slots: {
          default: () => [
            h('input', {
              type: 'text',
              'data-testid': 'draft-note',
              value: draftNote.value,
              onInput: e => {
                draftNote.value = e.target.value;
              },
            }),
            h(ComboBox, {
              modelValue: '',
              options: [
                { value: 'doc-1', label: 'Dr. Aliya' },
                { value: 'doc-2', label: 'Dr. Timur' },
              ],
              placeholder: 'Select specialist',
            }),
          ],
        },
        global: {
          plugins: [i18n],
          stubs: {
            OnClickOutside: { template: '<div><slot /></div>' },
          },
        },
      });

      try {
        await nextTick();
        const comboWrappers = wrapper.findAllComponents(ComboBox);
        expect(comboWrappers.length).toBeGreaterThanOrEqual(2);

        const targetCombo = comboWrappers[slotIndex];
        const triggerButton = targetCombo.get('button');
        await triggerButton.trigger('click');
        await nextTick();

        const openDropdown = document.querySelector(
          '[data-ds-overlay-menu="true"]'
        );
        expect(openDropdown).not.toBeNull();
        const searchInput = openDropdown.querySelector('input');
        expect(searchInput).not.toBeNull();
        searchInput.focus();
        expect(document.activeElement).toBe(searchInput);

        // 1st Escape closes ONLY the ComboBox dropdown; panel stays open and draft is preserved
        searchInput.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'Escape',
            bubbles: true,
            cancelable: true,
          })
        );
        await nextTick();

        expect(
          document.querySelector('[data-ds-overlay-menu="true"]')
        ).toBeNull();
        expect(open.value).toBe(true);
        expect(wrapper.emitted('close')).toBeUndefined();
        expect(
          wrapper.findAll('[data-testid="draft-note"]')[slotIndex].element.value
        ).toBe('Appointment notes draft');
        expect(document.activeElement).toBe(triggerButton.element);

        // 2nd Escape closes the SchedulingSidePanel
        triggerButton.element.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'Escape',
            bubbles: true,
            cancelable: true,
          })
        );
        await nextTick();

        expect(open.value).toBe(false);
        expect(wrapper.emitted('close')).toHaveLength(1);
      } finally {
        wrapper.unmount();
      }
    }
  );
});
