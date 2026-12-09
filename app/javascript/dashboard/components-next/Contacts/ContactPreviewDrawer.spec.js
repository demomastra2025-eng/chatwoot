import { describe, expect, it, vi, beforeEach } from 'vitest';
import { ref } from 'vue';
import { mount, flushPromises } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';

import ContactPreviewDrawer from './ContactPreviewDrawer.vue';
import kkContact from 'dashboard/i18n/locale/kk/contact.json';
import ruContact from 'dashboard/i18n/locale/ru/contact.json';
import enContact from 'dashboard/i18n/locale/en/contact.json';
import enDesignSystem from 'dashboard/i18n/locale/en/designSystem.json';

const mockDispatch = vi.fn().mockResolvedValue(undefined);
const mockUseAlert = vi.fn();
const mockCopyTextToClipboard = vi.fn().mockResolvedValue(undefined);
const mockOpenPersonDialog = vi.fn().mockResolvedValue(undefined);

const attributeDefinitions = ref([
  {
    attributeKey: 'vip_tier',
    attributeDisplayName: 'VIP tier',
    attributeDisplayType: 'text',
  },
]);

vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({ dispatch: mockDispatch }),
  useMapGetter: key => {
    if (key === 'attributes/getAttributesByModel') {
      return ref(() => attributeDefinitions.value);
    }
    if (key === 'attributes/getContactAttributes') {
      return attributeDefinitions;
    }
    return ref({ isUpdating: false });
  },
}));

vi.mock('dashboard/composables', () => ({
  useAlert: (...args) => mockUseAlert(...args),
}));

vi.mock('dashboard/composables/useOpenPersonDialog', () => ({
  useOpenPersonDialog: () => ({ openPersonDialog: mockOpenPersonDialog }),
}));

vi.mock('shared/helpers/clipboard', () => ({
  copyTextToClipboard: (...args) => mockCopyTextToClipboard(...args),
}));

const i18n = createI18n({
  legacy: false,
  locale: 'en',
  messages: {
    en: {
      YES: 'Yes',
      NO: 'No',
      ...enContact,
      ...enDesignSystem,
    },
  },
});

const sampleContact = {
  id: 101,
  name: 'Amina Nur',
  email: 'amina@onelink.kz',
  phoneNumber: '+77015551122',
  thumbnail: '',
  ownerId: 7,
  additionalAttributes: {
    companyName: 'OneLink Tech',
    city: 'Almaty',
    countryCode: 'KZ',
  },
  customAttributes: {
    vip_tier: 'Gold',
    clinic_branch: 'Almaty Center',
    empty_attr: '',
  },
  owner: { id: 7, availableName: 'Aliya' },
  channels: [
    {
      id: 1,
      name: 'WhatsApp Main',
      channelType: 'Channel::Whatsapp',
      medium: 'whatsapp',
    },
  ],
};

const DialogStub = {
  name: 'Dialog',
  props: ['title', 'confirmButtonLabel', 'isLoading', 'disableConfirmButton'],
  emits: ['confirm', 'close'],
  data() {
    return { isOpen: false };
  },
  methods: {
    open() {
      this.isOpen = true;
    },
    close() {
      this.isOpen = false;
      this.$emit('close');
    },
  },
  template: `
    <div v-if="isOpen" data-test-id="quick-edit-dialog">
      <h2>{{ title }}</h2>
      <slot />
      <button type="button" data-test-id="quick-edit-confirm" @click="$emit('confirm')">
        {{ confirmButtonLabel }}
      </button>
    </div>
  `,
};

const ContactsFormStub = {
  name: 'ContactsForm',
  props: ['contactData'],
  emits: ['update'],
  computed: {
    isFormInvalid() {
      return false;
    },
  },
  methods: {
    resetValidation() {},
  },
  template: `
    <div data-test-id="contacts-form-stub">
      <button
        type="button"
        data-test-id="contacts-form-change"
        @click="$emit('update', { ...contactData, name: 'Amina Updated', customAttributes: { vip_tier: 'Platinum' } })"
      >
        Change
      </button>
    </div>
  `,
};

const mountDrawer = (contact = sampleContact) =>
  mount(ContactPreviewDrawer, {
    props: { contact },
    global: {
      plugins: [i18n],
      directives: { tooltip: () => {} },
      stubs: {
        Avatar: { template: '<span />', props: ['name', 'size', 'src'] },
        Dialog: DialogStub,
        ContactsForm: ContactsFormStub,
      },
    },
  });

describe('ContactPreviewDrawer', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('renders pinned right preview drawer with properties, filled custom attributes, and no conversations or notes tabs', () => {
    const wrapper = mountDrawer();

    const drawer = wrapper.find('[data-test-id="ds-preview-drawer"]');
    expect(drawer.exists()).toBe(true);
    expect(drawer.classes()).toContain('lg:w-[390px]');
    expect(drawer.find('[role="tablist"]').exists()).toBe(false);
    expect(
      drawer.find('[data-test-id="contact-drawer-tab-conversations"]').exists()
    ).toBe(false);
    expect(
      drawer.find('[data-test-id="contact-drawer-tab-notes"]').exists()
    ).toBe(false);

    expect(drawer.text()).toContain('Amina Nur');
    expect(drawer.text()).toContain('+77015551122');
    expect(drawer.text()).toContain('amina@onelink.kz');
    expect(drawer.text()).toContain('OneLink Tech');
    expect(drawer.text()).toContain('Almaty, Kazakhstan');
    expect(drawer.text()).toContain('Aliya');
    expect(drawer.text()).toContain('WhatsApp Main');

    const customSection = drawer.find(
      '[data-test-id="contact-drawer-custom-attributes"]'
    );
    expect(customSection.exists()).toBe(true);
    expect(customSection.text()).toContain('VIP tier');
    expect(customSection.text()).toContain('Gold');
    expect(customSection.text()).toContain('Almaty Center');
    expect(customSection.text()).not.toContain('empty_attr');
  });

  it('never resolves empty, null, or undefined countryCode to Zimbabwe', () => {
    const emptyCountryCases = [
      { ...sampleContact, additionalAttributes: {} },
      {
        ...sampleContact,
        additionalAttributes: { countryCode: '', country: '' },
      },
      {
        ...sampleContact,
        additionalAttributes: { countryCode: null, city: 'Almaty' },
      },
      {
        ...sampleContact,
        additionalAttributes: { countryCode: undefined },
      },
      {
        ...sampleContact,
        additionalAttributes: { countryCode: 'ZZZ' },
      },
    ];

    emptyCountryCases.forEach(contact => {
      const wrapper = mountDrawer(contact);
      expect(wrapper.text()).not.toContain('Zimbabwe');
      wrapper.unmount();
    });

    const cityOnlyWrapper = mountDrawer({
      ...sampleContact,
      additionalAttributes: { city: 'Astana', countryCode: '' },
    });
    expect(cityOnlyWrapper.text()).toContain('Astana');
    expect(cityOnlyWrapper.text()).not.toContain('Zimbabwe');
    cityOnlyWrapper.unmount();
  });

  it('supports quick edit directly from the preview drawer including custom attributes', async () => {
    const wrapper = mountDrawer();

    await wrapper.find('[data-test-id="contact-drawer-edit"]').trigger('click');
    await flushPromises();

    expect(wrapper.find('[data-test-id="quick-edit-dialog"]').exists()).toBe(
      true
    );

    await wrapper
      .find('[data-test-id="contacts-form-change"]')
      .trigger('click');
    await wrapper.find('[data-test-id="quick-edit-confirm"]').trigger('click');
    await flushPromises();

    expect(mockDispatch).toHaveBeenCalledWith(
      'contacts/update',
      expect.objectContaining({
        id: 101,
        name: 'Amina Updated',
        ownerId: 7,
        customAttributes: { vip_tier: 'Platinum' },
      })
    );
    expect(mockUseAlert).toHaveBeenCalledWith(
      enContact.CONTACTS_LAYOUT.CARD.EDIT_DETAILS_FORM.SUCCESS_MESSAGE
    );
    expect(wrapper.find('[data-test-id="quick-edit-dialog"]').exists()).toBe(
      false
    );
  });

  it('emits openProfile, opens chat via person dialog, and emits close on close button', async () => {
    const wrapper = mountDrawer();

    await wrapper
      .find('[data-test-id="contact-drawer-open-profile"]')
      .trigger('click');
    expect(wrapper.emitted('openProfile')).toEqual([[101]]);

    await wrapper
      .find('[data-test-id="contact-drawer-open-chat"]')
      .trigger('click');
    await flushPromises();
    expect(mockOpenPersonDialog).toHaveBeenCalledWith(101);

    await wrapper
      .find('[data-test-id="ds-preview-drawer-close"]')
      .trigger('click');
    expect(wrapper.emitted('close')).toHaveLength(1);
  });

  it('does not close a newly opened edit session B when an earlier in-flight save A resolves (R2-L-01)', async () => {
    let resolveSaveA;
    let resolveSaveB;
    mockDispatch
      .mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveSaveA = resolve;
          })
      )
      .mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveSaveB = resolve;
          })
      );

    const wrapper = mountDrawer();

    await wrapper.find('[data-test-id="contact-drawer-edit"]').trigger('click');
    await flushPromises();
    expect(wrapper.find('[data-test-id="quick-edit-dialog"]').exists()).toBe(
      true
    );

    await wrapper
      .find('[data-test-id="contacts-form-change"]')
      .trigger('click');
    await wrapper.find('[data-test-id="quick-edit-confirm"]').trigger('click');

    await wrapper.find('[data-test-id="contact-drawer-edit"]').trigger('click');
    await flushPromises();
    expect(wrapper.find('[data-test-id="quick-edit-dialog"]').exists()).toBe(
      true
    );

    resolveSaveA();
    await flushPromises();
    expect(wrapper.find('[data-test-id="quick-edit-dialog"]').exists()).toBe(
      true
    );

    await wrapper.find('[data-test-id="quick-edit-confirm"]').trigger('click');
    resolveSaveB();
    await flushPromises();
    expect(wrapper.find('[data-test-id="quick-edit-dialog"]').exists()).toBe(
      false
    );
  });

  it('uses >= 4.5:1 semantic secondary text color text-n-slate-11 on field labels (L-03)', () => {
    const wrapper = mountDrawer();
    expect(wrapper.html()).not.toContain('text-n-slate-10');
    const labels = wrapper.findAll('dt');
    expect(labels.length).toBeGreaterThan(0);
    labels.forEach(dt => {
      expect(dt.classes()).toContain('text-n-slate-11');
    });
  });

  it('does not render drawer when contact is null', () => {
    const wrapper = mountDrawer(null);
    expect(wrapper.find('[data-test-id="ds-preview-drawer"]').exists()).toBe(
      false
    );
  });

  it('uses concise non-clipping footer CTA copy across ru/kk/en with balanced footer button classes', () => {
    expect(ruContact.CONTACTS_LAYOUT.DRAWER.OPEN_FULL_PROFILE).toBe(
      'Открыть карточку'
    );
    expect(kkContact.CONTACTS_LAYOUT.DRAWER.OPEN_FULL_PROFILE).toBe(
      'Карточканы ашу'
    );
    expect(enContact.CONTACTS_LAYOUT.DRAWER.OPEN_FULL_PROFILE).toBe(
      'Open profile'
    );

    const wrapper = mountDrawer();
    const editBtn = wrapper.find('[data-test-id="contact-drawer-edit"]');
    const openProfileBtn = wrapper.find(
      '[data-test-id="contact-drawer-open-profile"]'
    );
    expect(editBtn.classes()).toContain('shrink-0');
    expect(openProfileBtn.classes()).toContain('flex-1');
    expect(openProfileBtn.classes()).toContain('min-w-0');
  });
});
