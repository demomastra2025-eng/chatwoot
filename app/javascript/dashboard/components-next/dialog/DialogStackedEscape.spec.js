import { h, nextTick } from 'vue';
import { mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { createI18n } from 'vue-i18n';
import { createStore } from 'vuex';

import Dialog from './Dialog.vue';
import ComboBox from 'dashboard/components-next/combobox/ComboBox.vue';
import TagMultiSelectComboBox from 'dashboard/components-next/combobox/TagMultiSelectComboBox.vue';

const i18n = createI18n({
  legacy: false,
  locale: 'en',
  messages: {
    en: {
      DIALOG: {
        BUTTONS: {
          CANCEL: 'Cancel',
          CONFIRM: 'Confirm',
          CLOSE: 'Close',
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

const store = createStore({
  modules: {
    accounts: {
      namespaced: true,
      getters: {
        isRTL: () => false,
      },
    },
  },
});

const dispatchBrowserEscape = (target, onUncanceledTopDialog) => {
  const event = new KeyboardEvent('keydown', {
    key: 'Escape',
    bubbles: true,
    cancelable: true,
  });
  target.dispatchEvent(event);
  // Mirror Chromium native top-layer <dialog> Escape cancel when keydown is not prevented
  if (!event.defaultPrevented && onUncanceledTopDialog) {
    onUncanceledTopDialog();
  }
  return event;
};

describe('Stacked Dialog Escape ordering with ComboBox (R4-L-01)', () => {
  let originalShowModal;
  let originalClose;

  beforeEach(() => {
    originalShowModal = HTMLDialogElement.prototype.showModal;
    originalClose = HTMLDialogElement.prototype.close;

    Object.defineProperty(HTMLDialogElement.prototype, 'showModal', {
      configurable: true,
      writable: true,
      value() {
        this.setAttribute('open', '');
      },
    });
    Object.defineProperty(HTMLDialogElement.prototype, 'close', {
      configurable: true,
      writable: true,
      value() {
        this.removeAttribute('open');
        this.dispatchEvent(new Event('close'));
      },
    });
  });

  afterEach(() => {
    Object.defineProperty(HTMLDialogElement.prototype, 'showModal', {
      configurable: true,
      writable: true,
      value: originalShowModal,
    });
    Object.defineProperty(HTMLDialogElement.prototype, 'close', {
      configurable: true,
      writable: true,
      value: originalClose,
    });
    document.body.innerHTML = '';
  });

  it.each([
    ['ComboBox', ComboBox, { modelValue: '' }],
    ['TagMultiSelectComboBox', TagMultiSelectComboBox, { modelValue: [] }],
  ])(
    'closes only %s in the topmost Dialog on 1st Escape and closes the topmost Dialog on 2nd Escape',
    async (_name, ComboComponent, extraProps) => {
      const lowerDialog = mount(Dialog, {
        attachTo: document.body,
        props: { title: 'Lower Dialog' },
        slots: {
          default:
            '<button type="button" data-testid="lower-btn">Lower</button>',
        },
        global: { plugins: [i18n, store] },
      });

      const topDialog = mount(Dialog, {
        attachTo: document.body,
        props: { title: 'Top Dialog' },
        slots: {
          default: () =>
            h(ComboComponent, {
              ...extraProps,
              options: [
                { value: 'a', label: 'Alpha' },
                { value: 'b', label: 'Beta' },
              ],
            }),
        },
        global: { plugins: [i18n, store] },
      });

      try {
        lowerDialog.vm.open();
        await nextTick();
        topDialog.vm.open();
        await nextTick();

        const dialogs = Array.from(document.querySelectorAll('dialog[open]'));
        expect(dialogs).toHaveLength(2);
        const topDialogEl = dialogs[1];

        const comboTrigger = topDialogEl.querySelector('form button');
        comboTrigger.click();
        await nextTick();

        const searchInput = topDialogEl.querySelector(
          '.dashboard-combobox-dropdown input'
        );
        expect(searchInput).not.toBeNull();
        searchInput.focus();
        expect(document.activeElement).toBe(searchInput);
        expect(
          document.querySelector('[data-ds-overlay-menu="true"]')
        ).not.toBeNull();

        // 1st Escape closes ONLY the ComboBox in topDialog, keeps topDialog open, restores trigger focus
        const firstEsc = dispatchBrowserEscape(searchInput, () =>
          topDialogEl.close()
        );
        await nextTick();

        expect(firstEsc.defaultPrevented).toBe(true);
        expect(
          document.querySelector('[data-ds-overlay-menu="true"]')
        ).toBeNull();
        expect(topDialogEl.hasAttribute('open')).toBe(true);
        expect(topDialog.emitted('close')).toBeUndefined();
        expect(lowerDialog.emitted('close')).toBeUndefined();
        expect(document.activeElement).toBe(comboTrigger);

        // 2nd Escape is not prevented so topDialog closes while lowerDialog remains open
        const secondEsc = dispatchBrowserEscape(comboTrigger, () =>
          topDialogEl.close()
        );
        await nextTick();

        expect(secondEsc.defaultPrevented).toBe(false);
        expect(topDialogEl.hasAttribute('open')).toBe(false);
        expect(topDialog.emitted('close')).toHaveLength(1);
        expect(dialogs[0].hasAttribute('open')).toBe(true);
        expect(lowerDialog.emitted('close')).toBeUndefined();
      } finally {
        topDialog.unmount();
        lowerDialog.unmount();
      }
    }
  );

  it('gives priority to the most recently opened Dialog even when it precedes the lower Dialog in DOM order', async () => {
    // Mounted first in DOM, but opened SECOND (so it is topmost in browser top layer)
    const earlierDomDialog = mount(Dialog, {
      attachTo: document.body,
      props: { title: 'Opened Second (Topmost)' },
      slots: {
        default: () =>
          h(ComboBox, {
            modelValue: '',
            options: [{ value: 'x', label: 'X-Ray' }],
          }),
      },
      global: { plugins: [i18n, store] },
    });

    // Mounted second in DOM, opened FIRST (so it sits underneath)
    const laterDomDialog = mount(Dialog, {
      attachTo: document.body,
      props: { title: 'Opened First (Lower)' },
      slots: {
        default: '<p>Lower dialog</p>',
      },
      global: { plugins: [i18n, store] },
    });

    try {
      laterDomDialog.vm.open();
      await nextTick();
      earlierDomDialog.vm.open();
      await nextTick();

      const dialogs = Array.from(document.querySelectorAll('dialog[open]'));
      expect(dialogs).toHaveLength(2);
      const topDialogEl = dialogs[0];

      const comboTrigger = topDialogEl.querySelector('form button');
      comboTrigger.click();
      await nextTick();

      const searchInput = topDialogEl.querySelector(
        '.dashboard-combobox-dropdown input'
      );
      searchInput.focus();

      const firstEsc = dispatchBrowserEscape(searchInput, () =>
        topDialogEl.close()
      );
      await nextTick();

      expect(firstEsc.defaultPrevented).toBe(true);
      expect(
        document.querySelector('[data-ds-overlay-menu="true"]')
      ).toBeNull();
      expect(topDialogEl.hasAttribute('open')).toBe(true);
      expect(document.activeElement).toBe(comboTrigger);
    } finally {
      earlierDomDialog.unmount();
      laterDomDialog.unmount();
    }
  });

  it('still blocks an open ComboBox inside a lower Dialog from stealing Escape from the topmost Dialog', async () => {
    const lowerDialog = mount(Dialog, {
      attachTo: document.body,
      props: { title: 'Lower Dialog' },
      slots: {
        default: () =>
          h(ComboBox, {
            modelValue: '',
            options: [{ value: 'a', label: 'Alpha' }],
          }),
      },
      global: { plugins: [i18n, store] },
    });

    const topDialog = mount(Dialog, {
      attachTo: document.body,
      props: { title: 'Top Dialog' },
      slots: {
        default: '<button type="button" data-testid="top-btn">Top</button>',
      },
      global: { plugins: [i18n, store] },
    });

    try {
      lowerDialog.vm.open();
      await nextTick();

      const lowerDialogEl = document.querySelector('dialog[open]');
      lowerDialogEl.querySelector('form button').click();
      await nextTick();
      expect(
        lowerDialogEl.querySelector('[data-ds-overlay-menu="true"]')
      ).not.toBeNull();

      // Open top dialog above the lower dialog
      topDialog.vm.open();
      await nextTick();
      const dialogs = Array.from(document.querySelectorAll('dialog[open]'));
      const topDialogEl = dialogs[1];
      const topBtn = topDialogEl.querySelector('[data-testid="top-btn"]');
      topBtn.focus();

      // Escape must NOT be stolen by lowerDialog's ComboBox; it must cancel topDialog
      const esc = dispatchBrowserEscape(topBtn, () => topDialogEl.close());
      await nextTick();

      expect(esc.defaultPrevented).toBe(false);
      expect(topDialogEl.hasAttribute('open')).toBe(false);
      expect(topDialog.emitted('close')).toHaveLength(1);
      expect(
        lowerDialogEl.querySelector('[data-ds-overlay-menu="true"]')
      ).not.toBeNull();
    } finally {
      topDialog.unmount();
      lowerDialog.unmount();
    }
  });
});
