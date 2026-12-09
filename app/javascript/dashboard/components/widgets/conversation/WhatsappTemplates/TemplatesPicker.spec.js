import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';
import { createStore } from 'vuex';

import inboxes from 'dashboard/store/modules/inboxes';
import TemplatesPicker from './TemplatesPicker.vue';

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

const template = (name, extra = {}) => ({
  name,
  language: 'ru',
  status: 'APPROVED',
  category: 'UTILITY',
  components: [{ type: 'BODY', text: `${name} body` }],
  ...extra,
});

// The real inboxes getters: the picker must use the conversation getter,
// which drops templates an admin hid from conversations.
const buildStore = messageTemplates =>
  createStore({
    modules: {
      inboxes: {
        ...inboxes,
        state: () => ({
          ...(typeof inboxes.state === 'function'
            ? inboxes.state()
            : inboxes.state),
          records: [
            {
              id: 7,
              channel_type: 'Channel::Whatsapp',
              message_templates: messageTemplates,
            },
          ],
        }),
      },
    },
  });

const mountPicker = store =>
  mount(TemplatesPicker, {
    props: { inboxId: 7 },
    global: {
      plugins: [store],
      stubs: { FluentIcon: true, 'fluent-icon': true, Icon: true },
    },
  });

describe('TemplatesPicker', () => {
  it('lists only the templates visible in conversations', () => {
    const wrapper = mountPicker(
      buildStore([
        template('order_update'),
        template('automation_only', { visible_in_conversation_picker: false }),
      ])
    );

    expect(wrapper.text()).toContain('order_update');
    expect(wrapper.text()).not.toContain('automation_only');
  });

  it('shows the empty state when every template is hidden', () => {
    const wrapper = mountPicker(
      buildStore([
        template('automation_only', { visible_in_conversation_picker: false }),
      ])
    );

    // WhatsApp did approve it, so the sentence must not say nothing is approved
    expect(wrapper.text()).toContain(
      'WHATSAPP_TEMPLATES.PICKER.NO_TEMPLATES_TO_SEND'
    );
    expect(wrapper.text()).not.toContain(
      'WHATSAPP_TEMPLATES.PICKER.NO_APPROVED_TEMPLATES'
    );
    expect(wrapper.text()).not.toContain('automation_only');
  });

  it('lists only approved templates, never one WhatsApp has not approved', () => {
    const wrapper = mountPicker(
      buildStore([
        template('order_update'),
        template('waiting_one', { status: 'PENDING' }),
        template('appeal_one', { status: 'IN_APPEAL' }),
        template('refused_one', { status: 'REJECTED' }),
        template('paused_one', { status: 'PAUSED' }),
        template('stopped_one', { status: 'DISABLED' }),
      ])
    );

    expect(wrapper.text()).toContain('order_update');
    [
      'waiting_one',
      'appeal_one',
      'refused_one',
      'paused_one',
      'stopped_one',
    ].forEach(name => expect(wrapper.text()).not.toContain(name));
  });

  it('shows the empty state, not a list, while every template waits for review', () => {
    const wrapper = mountPicker(
      buildStore([
        template('waiting_one', { status: 'PENDING' }),
        template('waiting_two', { status: 'PENDING' }),
        template('waiting_three', { status: 'PENDING' }),
      ])
    );

    expect(wrapper.text()).not.toContain('waiting_');
    expect(wrapper.text()).toContain(
      'WHATSAPP_TEMPLATES.PICKER.NO_APPROVED_TEMPLATES'
    );
    expect(wrapper.text()).toContain(
      'WHATSAPP_TEMPLATES.PICKER.TEMPLATES_IN_REVIEW'
    );
  });
  it('filters by body and selects a keyboard result', async () => {
    const first = template('first', {
      components: [{ type: 'BODY', text: 'Appointment reminder' }],
    });
    const second = template('second', {
      components: [{ type: 'BODY', text: 'Payment received' }],
    });
    const wrapper = mountPicker(buildStore([first, second]));
    const search = wrapper.get('input[type="search"]');
    await search.setValue('Payment');
    expect(
      wrapper.findAll('[data-testid="whatsapp-template-item"]')
    ).toHaveLength(1);
    await search.trigger('keydown', { key: 'Enter' });
    expect(wrapper.emitted('onSelect')[0][0].name).toBe('second');
    await search.setValue('');
    await search.trigger('keydown', { key: 'ArrowDown' });
    await search.trigger('keydown', { key: 'ArrowUp' });
    await search.trigger('keydown', { key: 'Enter' });
    expect(wrapper.emitted('onSelect')[1][0].name).toBe('first');
    wrapper.unmount();
  });
  it('leaves Enter on the sync control to its own button', () => {
    const wrapper = mountPicker(buildStore([template('first')]));
    const event = new KeyboardEvent('keydown', {
      key: 'Enter',
      bubbles: true,
      cancelable: true,
    });
    wrapper
      .get('[data-testid="whatsapp-templates-refresh"]')
      .element.dispatchEvent(event);
    expect(event.defaultPrevented).toBe(false);
    expect(wrapper.emitted('onSelect')).toBeUndefined();
    wrapper.unmount();
  });
  it('selects the row reached through keyboard focus', async () => {
    const wrapper = mountPicker(
      buildStore([template('first'), template('second')])
    );
    const second = wrapper.findAll('[data-testid="whatsapp-template-item"]')[1];
    await second.trigger('focus');
    await second.trigger('keydown', { key: 'Enter' });
    expect(wrapper.emitted('onSelect')[0][0].name).toBe('second');
    wrapper.unmount();
  });

  it('displays display_name as primary title, filters by it, and emits original system template name', async () => {
    const aliased = template('booking_confirmation_v2', {
      display_name: 'Подтверждение записи',
    });
    const plain = template('order_update');
    const wrapper = mountPicker(buildStore([aliased, plain]));

    expect(wrapper.text()).toContain('Подтверждение записи');
    expect(wrapper.text()).toContain('booking_confirmation_v2');

    const search = wrapper.get('input[type="search"]');
    await search.setValue('Подтверждение');
    const items = wrapper.findAll('[data-testid="whatsapp-template-item"]');
    expect(items).toHaveLength(1);

    await items[0].trigger('click');
    expect(wrapper.emitted('onSelect')[0][0].name).toBe(
      'booking_confirmation_v2'
    );
    expect(wrapper.emitted('onSelect')[0][0].display_name).toBe(
      'Подтверждение записи'
    );
    wrapper.unmount();
  });
});
