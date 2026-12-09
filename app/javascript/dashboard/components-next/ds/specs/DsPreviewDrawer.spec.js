import { h, nextTick } from 'vue';
import { mount } from '@vue/test-utils';
import { describe, expect, it } from 'vitest';
import { createI18n } from 'vue-i18n';
import { createStore } from 'vuex';
import DsPreviewDrawer from '../DsPreviewDrawer.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import ComboBox from 'dashboard/components-next/combobox/ComboBox.vue';
import TagMultiSelectComboBox from 'dashboard/components-next/combobox/TagMultiSelectComboBox.vue';
import ContactMoreActions from 'dashboard/components-next/Contacts/ContactsHeader/components/ContactMoreActions.vue';
import ContactSortMenu from 'dashboard/components-next/Contacts/ContactsHeader/components/ContactSortMenu.vue';
import CompanySortMenu from 'dashboard/components-next/Companies/CompaniesHeader/components/CompanySortMenu.vue';
import enContact from 'dashboard/i18n/locale/en/contact.json';
import enCompanies from 'dashboard/i18n/locale/en/companies.json';
import enDesignSystem from 'dashboard/i18n/locale/en/designSystem.json';

const i18n = createI18n({
  legacy: false,
  locale: 'en',
  messages: {
    en: {
      ...enContact,
      ...enCompanies,
      ...enDesignSystem,
      DIALOG: {
        BUTTONS: {
          CANCEL: 'Cancel',
          CONFIRM: 'Confirm',
          CLOSE: 'Close',
        },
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

describe('DsPreviewDrawer', () => {
  it('does not render when closed', () => {
    const wrapper = mount(DsPreviewDrawer, {
      props: { open: false, title: 'Preview' },
    });

    expect(wrapper.find('[data-test-id="ds-preview-drawer"]').exists()).toBe(
      false
    );
  });

  it('renders header, tabs, body, footer and closes on button click or Escape', async () => {
    const wrapper = mount(DsPreviewDrawer, {
      props: {
        open: true,
        title: 'Aliya Nurlanova',
        subtitle: 'Almaty',
      },
      slots: {
        tabs: '<div>Tabs</div>',
        default: '<div>Body content</div>',
        footer: '<button type="button">Open full profile</button>',
      },
    });

    const drawer = wrapper.get('[data-test-id="ds-preview-drawer"]');
    expect(drawer.classes()).toEqual(
      expect.arrayContaining(['border-s', 'border-n-weak', 'lg:w-[390px]'])
    );
    expect(wrapper.text()).toContain('Aliya Nurlanova');
    expect(wrapper.text()).toContain('Almaty');
    expect(wrapper.text()).toContain('Tabs');
    expect(wrapper.text()).toContain('Body content');
    expect(wrapper.text()).toContain('Open full profile');

    await wrapper
      .get('[data-test-id="ds-preview-drawer-close"]')
      .trigger('click');
    expect(wrapper.emitted('close')).toHaveLength(1);

    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }));
    expect(wrapper.emitted('close')).toHaveLength(2);

    wrapper.unmount();
  });

  it('ignores Escape when already handled or when a top-level modal dialog is open', async () => {
    const wrapper = mount(DsPreviewDrawer, {
      props: { open: true, title: 'Preview' },
    });

    const preventedEvent = new KeyboardEvent('keydown', {
      key: 'Escape',
      cancelable: true,
    });
    preventedEvent.preventDefault();
    window.dispatchEvent(preventedEvent);
    expect(wrapper.emitted('close')).toBeFalsy();

    const modal = document.createElement('dialog');
    modal.setAttribute('open', '');
    document.body.appendChild(modal);
    try {
      window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }));
      expect(wrapper.emitted('close')).toBeFalsy();
    } finally {
      modal.remove();
    }

    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }));
    expect(wrapper.emitted('close')).toHaveLength(1);

    wrapper.unmount();
  });

  it('restores focus to the triggering element when closed', async () => {
    const trigger = document.createElement('button');
    trigger.type = 'button';
    trigger.textContent = 'Open drawer';
    document.body.appendChild(trigger);
    trigger.focus();
    expect(document.activeElement).toBe(trigger);

    const wrapper = mount(DsPreviewDrawer, {
      props: { open: false, title: 'Preview' },
      attachTo: document.body,
    });

    try {
      await wrapper.setProps({ open: true });
      const closeBtn = wrapper.get('[data-test-id="ds-preview-drawer-close"]');
      closeBtn.element.focus();
      expect(document.activeElement).toBe(closeBtn.element);

      await wrapper.setProps({ open: false });
      await wrapper.vm.$nextTick();
      expect(document.activeElement).toBe(trigger);
    } finally {
      wrapper.unmount();
      trigger.remove();
    }
  });

  it('does not steal focus from an external search input when closed programmatically (R2-M-01)', async () => {
    const rowButton = document.createElement('button');
    rowButton.type = 'button';
    rowButton.textContent = 'Amina Nur';
    const searchInput = document.createElement('input');
    searchInput.type = 'search';
    document.body.appendChild(rowButton);
    document.body.appendChild(searchInput);

    const wrapper = mount(DsPreviewDrawer, {
      props: { open: false, title: 'Preview' },
      attachTo: document.body,
    });

    try {
      rowButton.focus();
      expect(document.activeElement).toBe(rowButton);

      await wrapper.setProps({ open: true });

      // User moves focus to the search input while preview is open
      searchInput.focus();
      expect(document.activeElement).toBe(searchInput);

      // Programmatic close (e.g. debounced search, sort, or pagination)
      await wrapper.setProps({ open: false });
      await wrapper.vm.$nextTick();

      expect(document.activeElement).toBe(searchInput);
    } finally {
      wrapper.unmount();
      rowButton.remove();
      searchInput.remove();
    }
  });

  it.each([
    ['ContactSortMenu', ContactSortMenu],
    ['CompanySortMenu', CompanySortMenu],
  ])(
    'closes only an open %s on first Escape and closes drawer on second Escape (L-01)',
    async (_name, SortMenuComponent) => {
      // Mount drawer first to also verify reverse mount-order safety
      const drawer = mount(DsPreviewDrawer, {
        props: { open: true, title: 'Preview' },
        global: { plugins: [i18n] },
        attachTo: document.body,
      });
      const sortMenu = mount(SortMenuComponent, {
        global: {
          plugins: [i18n],
          directives: { 'on-clickaway': () => {} },
        },
        attachTo: document.body,
      });

      try {
        await sortMenu.find('button').trigger('click');
        expect(sortMenu.find('[data-ds-overlay-menu="true"]').exists()).toBe(
          true
        );

        // First Escape closes only the sort menu, not the preview drawer
        window.dispatchEvent(
          new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })
        );
        await sortMenu.vm.$nextTick();
        await drawer.vm.$nextTick();

        expect(sortMenu.find('[data-ds-overlay-menu="true"]').exists()).toBe(
          false
        );
        expect(drawer.emitted('close')).toBeFalsy();

        // Second Escape closes the preview drawer
        window.dispatchEvent(
          new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })
        );
        await drawer.vm.$nextTick();

        expect(drawer.emitted('close')).toHaveLength(1);
      } finally {
        sortMenu.unmount();
        drawer.unmount();
      }
    }
  );

  it('closes drawer immediately on Escape when mounted ComboBox and TagMultiSelectComboBox are closed (L-01)', async () => {
    const drawer = mount(DsPreviewDrawer, {
      props: { open: true, title: 'Preview' },
      global: { plugins: [i18n] },
      attachTo: document.body,
    });
    const comboBox = mount(ComboBox, {
      props: {
        modelValue: '',
        options: [
          { value: 'acme', label: 'Acme Corp' },
          { value: 'beta', label: 'Beta LLC' },
        ],
        placeholder: 'All companies',
      },
      global: { plugins: [i18n] },
      attachTo: document.body,
    });
    const tagBox = mount(TagMultiSelectComboBox, {
      props: {
        modelValue: [],
        options: [{ value: 'vip', label: 'VIP' }],
        placeholder: 'Select tags',
      },
      global: { plugins: [i18n] },
      attachTo: document.body,
    });

    try {
      expect(
        document.querySelector('[data-ds-overlay-menu="true"]')
      ).toBeNull();

      window.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })
      );
      await drawer.vm.$nextTick();

      expect(drawer.emitted('close')).toHaveLength(1);
    } finally {
      tagBox.unmount();
      comboBox.unmount();
      drawer.unmount();
    }
  });

  it('closes open ComboBox on 1st Escape restoring focus to trigger button, and closes drawer on 2nd Escape (L-01)', async () => {
    const drawer = mount(DsPreviewDrawer, {
      props: { open: true, title: 'Preview' },
      global: { plugins: [i18n] },
      attachTo: document.body,
    });
    const comboBox = mount(ComboBox, {
      props: {
        modelValue: '',
        options: [
          { value: 'acme', label: 'Acme Corp' },
          { value: 'beta', label: 'Beta LLC' },
        ],
        placeholder: 'All companies',
      },
      global: { plugins: [i18n] },
      attachTo: document.body,
    });

    try {
      const triggerButton = comboBox.get('button');
      await triggerButton.trigger('click');
      await comboBox.vm.$nextTick();

      const searchInput = document.querySelector(
        '.dashboard-combobox-dropdown input'
      );
      expect(searchInput).not.toBeNull();
      searchInput.focus();
      expect(document.activeElement).toBe(searchInput);
      expect(
        document.querySelector('[data-ds-overlay-menu="true"]')
      ).not.toBeNull();

      // 1st Escape closes ComboBox and returns focus to trigger button
      window.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })
      );
      await comboBox.vm.$nextTick();
      await drawer.vm.$nextTick();

      expect(
        document.querySelector('[data-ds-overlay-menu="true"]')
      ).toBeNull();
      expect(document.activeElement).toBe(triggerButton.element);
      expect(drawer.emitted('close')).toBeFalsy();

      // 2nd Escape closes the preview drawer
      window.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })
      );
      await drawer.vm.$nextTick();

      expect(drawer.emitted('close')).toHaveLength(1);
    } finally {
      comboBox.unmount();
      drawer.unmount();
    }
  });

  it('closes ContactMoreActions menu immediately on action selection so 1st Escape reaches the opened modal dialog (R3-L-01)', async () => {
    const dialog = document.createElement('dialog');
    dialog.setAttribute('open', 'true');
    document.body.appendChild(dialog);

    const moreActions = mount(ContactMoreActions, {
      global: {
        plugins: [i18n],
        directives: { 'on-clickaway': () => {} },
      },
      attachTo: document.body,
    });

    try {
      // Open menu
      await moreActions.get('button').trigger('click');
      expect(moreActions.find('[data-ds-overlay-menu="true"]').exists()).toBe(
        true
      );

      // Select "Add contact" — menu closes immediately and emits add
      const menuButtons = moreActions.findAll('button');
      await menuButtons[1].trigger('click');
      await moreActions.vm.$nextTick();

      expect(moreActions.emitted('add')).toHaveLength(1);
      expect(moreActions.find('[data-ds-overlay-menu="true"]').exists()).toBe(
        false
      );

      // 1st Escape is NOT intercepted by ContactMoreActions, allowing dialog to handle it
      const escEvent = new KeyboardEvent('keydown', {
        key: 'Escape',
        cancelable: true,
      });
      window.dispatchEvent(escEvent);
      expect(escEvent.defaultPrevented).toBe(false);
    } finally {
      moreActions.unmount();
      dialog.remove();
    }
  });

  it('closes nested SelectMenu on 1st Escape, ContactSortMenu on 2nd Escape, and drawer on 3rd Escape (R3-L-01)', async () => {
    const drawer = mount(DsPreviewDrawer, {
      props: { open: true, title: 'Preview' },
      global: { plugins: [i18n] },
      attachTo: document.body,
    });
    const sortMenu = mount(ContactSortMenu, {
      global: {
        plugins: [i18n],
        directives: { 'on-clickaway': () => {} },
      },
      attachTo: document.body,
    });

    try {
      // Open sort popover
      await sortMenu.find('button').trigger('click');
      await sortMenu.vm.$nextTick();
      // Open first nested SelectMenu inside sort popover
      const buttons = sortMenu.findAll('button');
      await buttons[1].trigger('click');
      await sortMenu.vm.$nextTick();

      expect(sortMenu.findAll('[data-ds-overlay-menu="true"]').length).toBe(2);

      // 1st Escape closes only SelectMenu
      window.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })
      );
      await sortMenu.vm.$nextTick();
      expect(sortMenu.findAll('[data-ds-overlay-menu="true"]').length).toBe(1);
      expect(drawer.emitted('close')).toBeFalsy();

      // 2nd Escape closes ContactSortMenu
      window.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })
      );
      await sortMenu.vm.$nextTick();
      expect(sortMenu.findAll('[data-ds-overlay-menu="true"]').length).toBe(0);
      expect(drawer.emitted('close')).toBeFalsy();

      // 3rd Escape closes DsPreviewDrawer
      window.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })
      );
      await drawer.vm.$nextTick();
      expect(drawer.emitted('close')).toHaveLength(1);
    } finally {
      sortMenu.unmount();
      drawer.unmount();
    }
  });

  it('updates return-focus target when switching directly from row A to row B while open (R3-L-02)', async () => {
    const rowA = document.createElement('button');
    rowA.textContent = 'Row A';
    const rowB = document.createElement('button');
    rowB.textContent = 'Row B';
    document.body.append(rowA, rowB);

    rowA.focus();
    const wrapper = mount(DsPreviewDrawer, {
      props: { open: false, title: 'Preview', focusKey: null },
      global: { plugins: [i18n] },
      attachTo: document.body,
    });

    try {
      // Open A
      await wrapper.setProps({ open: true, title: 'Row A', focusKey: 'a' });
      // Select B while drawer stays open
      rowB.focus();
      await wrapper.setProps({ open: true, title: 'Row B', focusKey: 'b' });

      // Close via drawer close button -> focus lands on row B, not row A
      await wrapper
        .get('[data-test-id="ds-preview-drawer-close"]')
        .trigger('click');
      await wrapper.setProps({ open: false, focusKey: null });
      await wrapper.vm.$nextTick();

      expect(document.activeElement).toBe(rowB);
    } finally {
      wrapper.unmount();
      rowA.remove();
      rowB.remove();
    }
  });

  it('closes nested ComboBox inside DsPreviewDrawer on 1st Escape from search input restoring trigger focus, and closes drawer on 2nd Escape (R4-M-01)', async () => {
    const drawer = mount(DsPreviewDrawer, {
      props: { open: true, title: 'Preview' },
      slots: {
        default: () =>
          h(ComboBox, {
            modelValue: '',
            options: [
              { value: 'acme', label: 'Acme Corp' },
              { value: 'beta', label: 'Beta LLC' },
            ],
            placeholder: 'Select company',
          }),
      },
      global: { plugins: [i18n] },
      attachTo: document.body,
    });

    try {
      const comboBox = drawer.findComponent(ComboBox);
      const triggerButton = comboBox.get('button');
      await triggerButton.trigger('click');
      await drawer.vm.$nextTick();

      const searchInput = document.querySelector(
        '.dashboard-combobox-dropdown input'
      );
      expect(searchInput).not.toBeNull();
      searchInput.focus();
      expect(document.activeElement).toBe(searchInput);

      // 1st Escape from ComboBox search input closes ONLY the dropdown and restores trigger focus
      searchInput.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Escape',
          bubbles: true,
          cancelable: true,
        })
      );
      await drawer.vm.$nextTick();

      expect(
        document.querySelector('[data-ds-overlay-menu="true"]')
      ).toBeNull();
      expect(document.activeElement).toBe(triggerButton.element);
      expect(drawer.emitted('close')).toBeFalsy();

      // 2nd Escape from the focused trigger button closes the preview drawer
      triggerButton.element.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Escape',
          bubbles: true,
          cancelable: true,
        })
      );
      await drawer.vm.$nextTick();

      expect(drawer.emitted('close')).toHaveLength(1);
    } finally {
      drawer.unmount();
    }
  });

  it.each([
    ['ContactSortMenu', ContactSortMenu],
    ['CompanySortMenu', CompanySortMenu],
  ])(
    'restores focus to %s trigger button on 2nd Escape after closing nested SelectMenu (R5-L-01)',
    async (_name, SortComponent) => {
      const drawer = mount(DsPreviewDrawer, {
        props: { open: true, title: 'Preview' },
        global: { plugins: [i18n] },
        attachTo: document.body,
      });
      const sortMenu = mount(SortComponent, {
        global: {
          plugins: [i18n],
          directives: { 'on-clickaway': () => {} },
        },
        attachTo: document.body,
      });

      try {
        const triggerButton = sortMenu.find('button').element;
        triggerButton.focus();
        await sortMenu.find('button').trigger('click');
        await sortMenu.vm.$nextTick();

        // Open nested field SelectMenu and focus one of its option buttons
        const fieldSelectTrigger = sortMenu.findAll('button')[1].element;
        fieldSelectTrigger.focus();
        await sortMenu.findAll('button')[1].trigger('click');
        await sortMenu.vm.$nextTick();

        const nestedOptionButton = sortMenu
          .findAll('[data-ds-overlay-menu="true"]')[1]
          .find('button').element;
        nestedOptionButton.focus();
        expect(document.activeElement).toBe(nestedOptionButton);

        // 1st Escape closes nested SelectMenu and returns focus to its trigger button
        nestedOptionButton.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'Escape',
            bubbles: true,
            cancelable: true,
          })
        );
        await sortMenu.vm.$nextTick();
        expect(sortMenu.findAll('[data-ds-overlay-menu="true"]').length).toBe(
          1
        );
        expect(document.activeElement).toBe(fieldSelectTrigger);
        expect(drawer.emitted('close')).toBeFalsy();

        // 2nd Escape closes SortMenu and returns focus to Sort trigger button (NOT document.body)
        fieldSelectTrigger.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'Escape',
            bubbles: true,
            cancelable: true,
          })
        );
        await sortMenu.vm.$nextTick();
        expect(sortMenu.findAll('[data-ds-overlay-menu="true"]').length).toBe(
          0
        );
        expect(document.activeElement).toBe(triggerButton);
        expect(document.activeElement).not.toBe(document.body);
        expect(drawer.emitted('close')).toBeFalsy();

        // 3rd Escape closes DsPreviewDrawer
        triggerButton.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'Escape',
            bubbles: true,
            cancelable: true,
          })
        );
        await drawer.vm.$nextTick();
        expect(drawer.emitted('close')).toHaveLength(1);
      } finally {
        sortMenu.unmount();
        drawer.unmount();
      }
    }
  );

  it('does not steal focus from an external input when SortMenu closes (R5-L-01)', async () => {
    const externalInput = document.createElement('input');
    document.body.appendChild(externalInput);
    const sortMenu = mount(ContactSortMenu, {
      global: {
        plugins: [i18n],
        directives: { 'on-clickaway': () => {} },
      },
      attachTo: document.body,
    });

    try {
      await sortMenu.find('button').trigger('click');
      await sortMenu.vm.$nextTick();

      externalInput.focus();
      expect(document.activeElement).toBe(externalInput);

      externalInput.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Escape',
          bubbles: true,
          cancelable: true,
        })
      );
      await sortMenu.vm.$nextTick();

      expect(sortMenu.findAll('[data-ds-overlay-menu="true"]').length).toBe(0);
      expect(document.activeElement).toBe(externalInput);
    } finally {
      sortMenu.unmount();
      externalInput.remove();
    }
  });

  it('restores focus to ContactMoreActions trigger button after Escape closes Add contact dialog or menu (R5-L-01)', async () => {
    const originalShowModal = HTMLDialogElement.prototype.showModal;
    const originalClose = HTMLDialogElement.prototype.close;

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
        // Mirror Chromium resetting focus to BODY when an unmounted trigger was captured
        if (document.activeElement && this.contains(document.activeElement)) {
          document.activeElement.blur?.();
        }
        this.dispatchEvent(new Event('close'));
      },
    });

    const addDialog = mount(Dialog, {
      props: { title: 'Add contact' },
      slots: {
        default: '<input data-testid="add-contact-name" type="text" />',
      },
      global: { plugins: [i18n, store] },
      attachTo: document.body,
    });

    const moreActions = mount(ContactMoreActions, {
      props: {
        onAdd: () => addDialog.vm.open(),
      },
      global: {
        plugins: [i18n],
        directives: { 'on-clickaway': () => {} },
      },
      attachTo: document.body,
    });

    try {
      const triggerButton = moreActions.get('button').element;

      // Case A: Escape directly on ContactMoreActions menu restores focus to trigger button
      triggerButton.focus();
      await moreActions.get('button').trigger('click');
      await moreActions.vm.$nextTick();
      const firstMenuItem = moreActions.findAll('button')[1].element;
      firstMenuItem.focus();
      firstMenuItem.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Escape',
          bubbles: true,
          cancelable: true,
        })
      );
      await moreActions.vm.$nextTick();
      expect(moreActions.find('[data-ds-overlay-menu="true"]').exists()).toBe(
        false
      );
      expect(document.activeElement).toBe(triggerButton);

      // Case B: Open "Add contact" dialog from ContactMoreActions menu, then Escape closes dialog
      await moreActions.get('button').trigger('click');
      await moreActions.vm.$nextTick();
      const addContactItem = moreActions.findAll('button')[1];
      addContactItem.element.focus();
      await addContactItem.trigger('click');
      await nextTick();

      const dialogEl = document.querySelector('dialog[open]');
      expect(dialogEl).not.toBeNull();
      const nameInput = dialogEl.querySelector(
        '[data-testid="add-contact-name"]'
      );
      nameInput.focus();
      expect(document.activeElement).toBe(nameInput);

      // Escape closes the native dialog and restores focus to ContactMoreActions trigger button
      const escEvent = new KeyboardEvent('keydown', {
        key: 'Escape',
        bubbles: true,
        cancelable: true,
      });
      nameInput.dispatchEvent(escEvent);
      expect(escEvent.defaultPrevented).toBe(false);
      dialogEl.close();
      await nextTick();

      expect(addDialog.emitted('close')).toHaveLength(1);
      expect(document.activeElement).toBe(triggerButton);
      expect(document.activeElement).not.toBe(document.body);
    } finally {
      moreActions.unmount();
      addDialog.unmount();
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
    }
  });
});
