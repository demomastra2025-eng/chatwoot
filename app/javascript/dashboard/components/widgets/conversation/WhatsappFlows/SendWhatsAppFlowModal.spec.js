import { mount } from '@vue/test-utils';
import { createStore } from 'vuex';
import { nextTick } from 'vue';
import Modal from 'dashboard/components/Modal.vue';
import ComboBox from 'dashboard/components-next/combobox/ComboBox.vue';
import SendWhatsAppFlowModal from './SendWhatsAppFlowModal.vue';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: key => {
      if (key === 'CONVERSATION.WHATSAPP_FLOWS.MODAL.DEFAULT_BODY') {
        return 'Default body text';
      }
      if (key === 'CONVERSATION.WHATSAPP_FLOWS.MODAL.DEFAULT_CTA') {
        return 'Open';
      }
      return key;
    },
  }),
}));

const createMockStore = (flowsByInbox = {}, configsByInbox = {}) =>
  createStore({
    modules: {
      inboxes: {
        namespaced: true,
        getters: {
          getWhatsAppFlows: () => inboxId => flowsByInbox[inboxId] || [],
          getWhatsAppFlowsConfig: () => inboxId =>
            configsByInbox[inboxId] || {},
        },
      },
    },
  });

const mountModal = ({ inboxId = 10, sessionToken = 'tok-1', store }) =>
  mount(SendWhatsAppFlowModal, {
    props: {
      show: true,
      inboxId,
      sessionToken,
    },
    global: {
      plugins: [store],
      stubs: {
        'woot-modal': { template: '<div><slot /></div>' },
        'woot-modal-header': { template: '<div />' },
        ComboBox: {
          props: ['modelValue', 'options'],
          emits: ['update:modelValue'],
          template: '<select :value="modelValue" />',
        },
        TextArea: {
          props: ['modelValue'],
          emits: ['update:modelValue'],
          template: '<textarea :value="modelValue" />',
        },
        Input: {
          props: ['modelValue'],
          emits: ['update:modelValue'],
          template: '<input :value="modelValue" />',
        },
        Button: {
          props: ['label'],
          emits: ['click'],
          template:
            '<button type="button" @click="$emit(\'click\')">{{ label }}</button>',
        },
      },
    },
  });

describe('SendWhatsAppFlowModal', () => {
  it('resets selected flow and form state when inboxId changes on a reused modal instance', async () => {
    const store = createMockStore({
      10: [{ id: 601, name: 'Clinic Booking', status: 'PUBLISHED' }],
      20: [{ id: 602, name: 'Sales Intake', status: 'PUBLISHED' }],
    });

    const wrapper = mountModal({
      inboxId: 10,
      sessionToken: 'session-1',
      store,
    });

    await wrapper
      .find('[data-testid="send-whatsapp-flow-submit"]')
      .trigger('click');
    expect(
      wrapper.emitted('onSend')[0][0].contentAttributes.whatsapp_payload.flow
        .flow_id
    ).toBe('601');
    expect(wrapper.emitted('onSend')[0][1]).toBe('session-1');

    // Change inboxId on the same mounted modal instance without closing/remounting
    await wrapper.setProps({ inboxId: 20 });
    await nextTick();

    await wrapper
      .find('[data-testid="send-whatsapp-flow-submit"]')
      .trigger('click');

    expect(wrapper.emitted('onSend')).toHaveLength(2);
    expect(
      wrapper.emitted('onSend')[1][0].contentAttributes.whatsapp_payload.flow
        .flow_id
    ).toBe('602');
    expect(wrapper.emitted('onSend')[1][1]).toBe('session-1');
  });

  it('clears selected flow when inboxId switches to an inbox without published flows', async () => {
    const store = createMockStore({
      10: [{ id: 601, name: 'Clinic Booking', status: 'PUBLISHED' }],
      30: [{ id: 603, name: 'Draft Flow', status: 'DRAFT' }],
    });

    const wrapper = mountModal({
      inboxId: 10,
      sessionToken: 'session-2',
      store,
    });

    await wrapper.setProps({ inboxId: 30 });
    await nextTick();

    expect(
      wrapper.find('[data-testid="no-published-flows-notice"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-testid="send-whatsapp-flow-submit"]').exists()
    ).toBe(false);
    expect(wrapper.emitted('onSend')).toBeUndefined();
  });

  it('closes open flow ComboBox on 1st Escape preserving typed draft message and closes modal on 2nd Escape (R4-M-01)', async () => {
    const store = createMockStore({
      10: [
        { id: 601, name: 'Clinic Booking', status: 'PUBLISHED' },
        { id: 602, name: 'Sales Intake', status: 'PUBLISHED' },
      ],
    });

    const wrapper = mount(SendWhatsAppFlowModal, {
      attachTo: document.body,
      props: {
        show: true,
        inboxId: 10,
        sessionToken: 'session-esc',
      },
      global: {
        plugins: [store],
        components: {
          WootModal: Modal,
        },
        stubs: {
          WootModal: false,
          'woot-modal-header': { template: '<h2>Send WhatsApp Flow</h2>' },
          OnClickOutside: { template: '<div><slot /></div>' },
        },
      },
    });

    try {
      await nextTick();
      expect(wrapper.find('[role="dialog"]').exists()).toBe(true);
      const textarea = wrapper.get('textarea');
      await textarea.setValue('Custom unsaved WhatsApp draft');
      expect(textarea.element.value).toBe('Custom unsaved WhatsApp draft');

      // Open the first ComboBox (flow selector)
      const flowComboTrigger = wrapper
        .findAllComponents(ComboBox)[0]
        .get('button');
      await flowComboTrigger.trigger('click');
      await nextTick();

      const searchInput = document.querySelector(
        '.dashboard-combobox-dropdown input'
      );
      expect(searchInput).not.toBeNull();
      searchInput.focus();
      expect(document.activeElement).toBe(searchInput);

      // 1st Escape closes ONLY the ComboBox dropdown and preserves draft + focus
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
      expect(wrapper.emitted('cancel')).toBeUndefined();
      expect(wrapper.emitted('update:show')).toBeUndefined();
      expect(wrapper.get('textarea').element.value).toBe(
        'Custom unsaved WhatsApp draft'
      );
      expect(document.activeElement).toBe(flowComboTrigger.element);

      // 2nd Escape closes the modal
      flowComboTrigger.element.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Escape',
          bubbles: true,
          cancelable: true,
        })
      );
      await nextTick();

      expect(wrapper.emitted('cancel')?.length).toBeGreaterThanOrEqual(1);
      expect(wrapper.emitted('update:show')).toEqual([[false]]);
    } finally {
      wrapper.unmount();
    }
  });
});
