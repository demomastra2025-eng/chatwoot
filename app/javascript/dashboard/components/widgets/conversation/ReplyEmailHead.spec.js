import { describe, expect, it } from 'vitest';
import { nextTick } from 'vue';
import { mount } from '@vue/test-utils';

import ReplyEmailHead from './ReplyEmailHead.vue';
import WootInput from 'dashboard/components-next/input/Input.vue';

const WootInputStub = {
  name: 'WootInput',
  props: ['modelValue', 'placeholder', 'type'],
  emits: ['update:modelValue', 'input', 'blur'],
  template: `
    <div>
      <input
        :value="modelValue"
        :type="type"
        :placeholder="placeholder"
        @input="e => { $emit('input', e.target.value); $emit('update:modelValue', e.target.value); }"
        @blur="$emit('blur')"
      />
    </div>
  `,
};

const ButtonStub = {
  name: 'ButtonV4',
  props: ['label', 'icon', 'variant', 'color', 'size'],
  emits: ['click'],
  template: `<button type="button" :data-variant="variant" :data-color="color" :data-size="size" @click="$emit('click')"><slot>{{ label }}</slot></button>`,
};

const mountHead = (props = {}) =>
  mount(ReplyEmailHead, {
    props: {
      toEmails: 'client@example.com',
      ccEmails: '',
      bccEmails: '',
      subject: 'Invoice #42',
      conversationId: 10,
      ...props,
    },
    global: {
      stubs: {
        'woot-input': WootInputStub,
        NextInput: WootInputStub,
        ButtonV4: ButtonStub,
        Transition: { template: '<div><slot /></div>' },
      },
      mocks: {
        $t: (key, params) => {
          if (key === 'CONVERSATION.REPLYBOX.EMAIL_HEAD.CC_BADGE') {
            return `CC: ${params.count}`;
          }
          if (key === 'CONVERSATION.REPLYBOX.EMAIL_HEAD.BCC_BADGE') {
            return `BCC: ${params.count}`;
          }
          return key;
        },
      },
    },
  });

describe('ReplyEmailHead', () => {
  it('shows flat To and Subject without a duplicate summary and reveals copy rows', async () => {
    const wrapper = mountHead();
    expect(wrapper.find('[data-test-id="email-head-summary"]').exists()).toBe(
      false
    );
    expect(
      wrapper.find('[data-test-id="email-head-to-input"]').attributes('variant')
    ).toBe('flat');
    expect(
      wrapper
        .find('[data-test-id="email-head-subject-input"]')
        .attributes('variant')
    ).toBe('flat');
    expect(wrapper.find('[data-test-id="email-head-cc-input"]').exists()).toBe(
      false
    );
    expect(wrapper.find('[data-test-id="email-head-bcc-input"]').exists()).toBe(
      false
    );
    await wrapper.find('[data-test-id="email-head-add-cc"]').trigger('click');
    await wrapper.find('[data-test-id="email-head-add-bcc"]').trigger('click');
    expect(wrapper.find('[data-test-id="email-head-cc-input"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-test-id="email-head-bcc-input"]').exists()).toBe(
      true
    );
    expect(wrapper.find('.email-field-row').classes()).not.toContain(
      'input-group'
    );
  });

  it('automatically shows populated copy rows', () => {
    const wrapper = mountHead({
      ccEmails: 'copy@example.test',
      bccEmails: 'hidden@example.test',
    });
    expect(wrapper.find('[data-test-id="email-head-cc-input"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-test-id="email-head-bcc-input"]').exists()).toBe(
      true
    );
  });
  it('shows editable Subject even when recipients are collapsed', () => {
    const wrapper = mountHead();
    expect(
      wrapper.find('[data-test-id="email-head-subject-input"]').exists()
    ).toBe(true);
  });

  it('auto-expands when validation fails on validate() for invalid To, CC, or BCC', async () => {
    const wrapper = mountHead({
      toEmails: 'client@example.com',
      ccEmails: 'not-an-email',
      bccEmails: '',
    });

    expect(wrapper.find('[data-test-id="email-head-fields"]').exists()).toBe(
      true
    );

    const isValid = wrapper.vm.validate();
    await nextTick();

    expect(isValid).toBe(false);
    expect(wrapper.find('[data-test-id="email-head-fields"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-test-id="email-head-cc-error"]').exists()).toBe(
      true
    );
  });

  it('auto-expands and reveals BCC field when BCC validation fails', async () => {
    const wrapper = mountHead({
      toEmails: 'client@example.com',
      ccEmails: '',
      bccEmails: 'broken-bcc',
    });

    const isValid = wrapper.vm.validate();
    await nextTick();

    expect(isValid).toBe(false);
    expect(wrapper.find('[data-test-id="email-head-fields"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-test-id="email-head-bcc-error"]').exists()).toBe(
      true
    );
  });

  it('emits updated To, CC, BCC, and Subject values', async () => {
    const wrapper = mountHead();

    const addCc = wrapper.find('[data-test-id="email-head-add-cc"]');
    if (addCc.exists()) await addCc.trigger('click');
    await nextTick();
    await wrapper.find('[data-test-id="email-head-add-bcc"]').trigger('click');
    await nextTick();

    await wrapper
      .find('[data-test-id="email-head-to-input"] input')
      .setValue('new@example.com');
    await wrapper
      .find('[data-test-id="email-head-cc-input"] input')
      .setValue('cc@example.com');
    await wrapper
      .find('[data-test-id="email-head-bcc-input"] input')
      .setValue('bcc@example.com');
    await wrapper
      .find('[data-test-id="email-head-subject-input"] input')
      .setValue('Re: Updated Subject');

    expect(wrapper.emitted('update:toEmails')?.at(-1)).toEqual([
      'new@example.com',
    ]);
    expect(wrapper.emitted('update:ccEmails')?.at(-1)).toEqual([
      'cc@example.com',
    ]);
    expect(wrapper.emitted('update:bccEmails')?.at(-1)).toEqual([
      'bcc@example.com',
    ]);
    expect(wrapper.emitted('update:subject')?.at(-1)).toEqual([
      'Re: Updated Subject',
    ]);
    expect(wrapper.vm.validate()).toBe(true);
  });

  it('rejects empty comma segments in To and BCC and auto-expands with error', async () => {
    const toWrapper = mountHead({
      toEmails: 'person@example.test, ,audit@example.test',
    });

    expect(toWrapper.vm.validate()).toBe(false);
    await nextTick();
    expect(toWrapper.find('[data-test-id="email-head-fields"]').exists()).toBe(
      true
    );
    expect(
      toWrapper.find('[data-test-id="email-head-to-error"]').exists()
    ).toBe(true);

    const bccWrapper = mountHead({
      toEmails: 'client@example.test',
      bccEmails: 'person@example.test, ,audit@example.test',
    });

    expect(bccWrapper.vm.validate()).toBe(false);
    await nextTick();
    expect(bccWrapper.find('[data-test-id="email-head-fields"]').exists()).toBe(
      true
    );
    expect(
      bccWrapper.find('[data-test-id="email-head-bcc-input"]').exists()
    ).toBe(true);
    expect(
      bccWrapper.find('[data-test-id="email-head-bcc-error"]').exists()
    ).toBe(true);
  });

  it('rejects addresses containing internal spaces in CC and auto-expands', async () => {
    const wrapper = mountHead({
      toEmails: 'client@example.test',
      ccEmails: 'new user@example.test',
    });

    expect(wrapper.vm.validate()).toBe(false);
    await nextTick();
    expect(wrapper.find('[data-test-id="email-head-fields"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-test-id="email-head-cc-error"]').exists()).toBe(
      true
    );
  });

  it('does not emit update events on validate() when values were not edited', () => {
    const wrapper = mountHead({
      toEmails: 'client@example.test',
      ccEmails: 'cc@example.test',
      bccEmails: '',
      subject: 'Invoice #42',
    });

    expect(wrapper.vm.validate()).toBe(true);
    expect(wrapper.emitted('update:toEmails')).toBeUndefined();
    expect(wrapper.emitted('update:ccEmails')).toBeUndefined();
    expect(wrapper.emitted('update:bccEmails')).toBeUndefined();
    expect(wrapper.emitted('update:subject')).toBeUndefined();
  });

  it('emits live values immediately on first input without blur when mounted with real WootInput', async () => {
    const wrapper = mount(ReplyEmailHead, {
      props: {
        toEmails: 'initial-to@example.test',
        ccEmails: 'initial-cc@example.test',
        bccEmails: 'initial-bcc@example.test',
        subject: 'Initial subject',
        conversationId: 20,
      },
      global: {
        stubs: {
          'woot-input': WootInput,
          NextInput: WootInput,
          ButtonV4: ButtonStub,
          Transition: { template: '<div><slot /></div>' },
        },
        mocks: {
          $t: key => key,
        },
      },
    });

    const addCc = wrapper.find('[data-test-id="email-head-add-cc"]');
    if (addCc.exists()) await addCc.trigger('click');
    await nextTick();

    // Edit each field WITHOUT triggering blur
    await wrapper
      .find('[data-test-id="email-head-to-input"] input')
      .setValue('live-to@example.test');
    await wrapper
      .find('[data-test-id="email-head-cc-input"] input')
      .setValue('live-cc@example.test');
    await wrapper
      .find('[data-test-id="email-head-bcc-input"] input')
      .setValue('live-bcc@example.test');
    await wrapper
      .find('[data-test-id="email-head-subject-input"] input')
      .setValue('Live subject');

    expect(wrapper.emitted('update:toEmails')).toEqual([
      ['live-to@example.test'],
    ]);
    expect(wrapper.emitted('update:ccEmails')).toEqual([
      ['live-cc@example.test'],
    ]);
    expect(wrapper.emitted('update:bccEmails')).toEqual([
      ['live-bcc@example.test'],
    ]);
    expect(wrapper.emitted('update:subject')).toEqual([['Live subject']]);
  });

  it('keeps untouched fields clean on focus and blur without edits', async () => {
    const wrapper = mount(ReplyEmailHead, {
      props: {
        toEmails: 'clean-to@example.test',
        ccEmails: 'clean-cc@example.test',
        bccEmails: 'clean-bcc@example.test',
        subject: 'Clean subject',
        conversationId: 21,
      },
      global: {
        stubs: {
          'woot-input': WootInput,
          NextInput: WootInput,
          ButtonV4: ButtonStub,
          Transition: { template: '<div><slot /></div>' },
        },
        mocks: {
          $t: key => key,
        },
      },
    });

    const addCc = wrapper.find('[data-test-id="email-head-add-cc"]');
    if (addCc.exists()) await addCc.trigger('click');
    await nextTick();

    await wrapper
      .find('[data-test-id="email-head-bcc-input"] input')
      .trigger('blur');

    expect(wrapper.emitted('update:toEmails')).toBeUndefined();
    expect(wrapper.emitted('update:ccEmails')).toBeUndefined();
    expect(wrapper.emitted('update:bccEmails')).toBeUndefined();
    expect(wrapper.emitted('update:subject')).toBeUndefined();
  });
});
