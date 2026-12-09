import { describe, expect, it, vi } from 'vitest';
import { shallowMount } from '@vue/test-utils';
import EditContact from './EditContact.vue';
import ContactForm from './ContactForm.vue';

describe('EditContact', () => {
  it('opens a centered modal and saves the existing owner field', async () => {
    const dispatch = vi.fn().mockResolvedValue(null);
    const contact = { id: 14, name: 'Алия', owner_id: 7 };
    const wrapper = shallowMount(EditContact, {
      props: { show: true, contact },
      global: {
        mocks: {
          $store: {
            getters: { 'contacts/getUIFlags': {} },
            dispatch,
          },
          $t: key => key,
        },
        stubs: {
          'woot-modal': {
            template: '<div><slot /></div>',
            props: ['show', 'modalType'],
          },
          'woot-modal-header': true,
          ContactForm: {
            name: 'ContactForm',
            template: '<div />',
            props: ['contact', 'inProgress', 'onSubmit'],
          },
        },
      },
    });

    expect(wrapper.html()).toContain('modal-type="centered"');
    expect(
      wrapper.findComponent({ name: 'ContactForm' }).props('contact').owner_id
    ).toBe(7);
    await wrapper.vm.onSubmit({ ...contact, owner_id: 9 });
    expect(dispatch).toHaveBeenCalledWith('contacts/update', {
      ...contact,
      owner_id: 9,
    });
  });
});

describe('ContactForm custom attributes', () => {
  it('renders custom attributes section and includes edited custom attributes in submit payload', async () => {
    const onSubmit = vi.fn().mockResolvedValue(null);
    const dispatch = vi.fn().mockResolvedValue(null);
    const wrapper = shallowMount(ContactForm, {
      props: {
        contact: {
          id: 21,
          name: 'Алия',
          email: 'aliya@example.kz',
          phone_number: '',
          additional_attributes: {},
          custom_attributes: { vip_tier: 'Gold' },
        },
        onSubmit,
      },
      global: {
        mocks: {
          $store: {
            getters: {
              'agents/getVerifiedAgents': [{ id: 7, name: 'Динара' }],
              'attributes/getAttributesByModel': () => [
                {
                  attribute_key: 'vip_tier',
                  attribute_display_name: 'VIP tier',
                  attribute_display_type: 'text',
                },
              ],
            },
            dispatch,
          },
          $t: key => key,
        },
        stubs: {
          Avatar: true,
          ComboBox: true,
          Checkbox: true,
          NextButton: true,
          'woot-input': true,
          'woot-phone-input': true,
        },
      },
    });

    await wrapper.vm.$nextTick();
    const customSection = wrapper.find(
      '[data-test-id="contact-form-custom-attributes"]'
    );
    expect(customSection.exists()).toBe(true);
    const input = customSection.find('input');
    expect(input.element.value).toBe('Gold');
    await input.setValue('Platinum');

    const payload = wrapper.vm.getContactObject();
    expect(payload.custom_attributes).toEqual({ vip_tier: 'Platinum' });
  });
});
