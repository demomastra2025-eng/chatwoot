import en from 'dashboard/i18n/locale/en/generalSettings.json';
import { flushPromises, mount } from '@vue/test-utils';
import WorkspaceOutOfOfficeSettings from './WorkspaceOutOfOfficeSettings.vue';

const { dispatch, alert } = vi.hoisted(() => ({
  dispatch: vi.fn(),
  alert: vi.fn(),
}));
vi.mock('dashboard/composables', () => ({ useAlert: alert }));
vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({ dispatch }),
}));
const account = () => ({
  id: 10,
  settings: {
    workspace_working_hours: Array(7).fill({}),
    workspace_breaks: [
      { title: 'Lunch', start_time: '13:00', end_time: '14:00', days: [1, 2] },
    ],
    workspace_out_of_office: { enabled: true, message: 'Company offline' },
  },
});
const wrappers = [];
const render = props => {
  const wrapper = mount(WorkspaceOutOfOfficeSettings, {
    props: { account: account(), ...props },
  });
  wrappers.push(wrapper);
  return wrapper;
};
beforeEach(() => {
  dispatch.mockClear();
  alert.mockClear();
  dispatch.mockImplementation((_action, payload) =>
    Promise.resolve({
      settings: { workspace_out_of_office: payload.workspace_out_of_office },
    })
  );
});
afterEach(() => wrappers.splice(0).forEach(wrapper => wrapper.unmount()));

describe('WorkspaceOutOfOfficeSettings', () => {
  it('saves one common offline message next to the company schedule', async () => {
    const wrapper = render();
    await wrapper
      .get('#workspace-out-of-office-message')
      .setValue(' New reply ');
    await wrapper
      .get('[data-test="workspace-out-of-office-save"]')
      .trigger('click');
    await flushPromises();
    expect(dispatch).toHaveBeenCalledOnce();
    expect(dispatch).toHaveBeenCalledWith('accounts/update', {
      id: 10,
      workspace_out_of_office: {
        enabled: true,
        message: 'New reply',
        break_enabled: false,
        break_message: '',
      },
    });
  });

  it('cannot enable replies before the common schedule is saved', () => {
    const wrapper = render({ account: { id: 10, settings: {} } });
    const switches = wrapper.findAll('[role="switch"]');
    expect(switches).toHaveLength(2);
    expect(switches[0].attributes('disabled')).toBeDefined();
    expect(switches[1].attributes('disabled')).toBeDefined();
    expect(wrapper.text()).toContain('Save the company working hours first.');
  });

  it('can turn replies off while preserving the message', async () => {
    const wrapper = render();
    await wrapper.findAll('[role="switch"]')[0].trigger('click');
    expect(wrapper.find('#workspace-out-of-office-message').exists()).toBe(
      false
    );
    await wrapper
      .get('[data-test="workspace-out-of-office-save"]')
      .trigger('click');
    await flushPromises();
    expect(dispatch).toHaveBeenCalledWith('accounts/update', {
      id: 10,
      workspace_out_of_office: {
        enabled: false,
        message: 'Company offline',
        break_enabled: false,
        break_message: '',
      },
    });
  });

  it('saves a separate break auto-reply message and validates blank break text', async () => {
    const wrapper = render();
    const breakSwitch = wrapper.findAll('[role="switch"]')[1];
    await breakSwitch.trigger('click');
    await wrapper
      .get('[data-test="workspace-out-of-office-save"]')
      .trigger('click');
    expect(dispatch).not.toHaveBeenCalled();
    expect(wrapper.text()).toContain('Add a break reply message.');

    await wrapper
      .get('#workspace-break-message')
      .setValue(' We are on lunch break ');
    await wrapper
      .get('[data-test="workspace-out-of-office-save"]')
      .trigger('click');
    await flushPromises();
    expect(dispatch).toHaveBeenCalledWith('accounts/update', {
      id: 10,
      workspace_out_of_office: {
        enabled: true,
        message: 'Company offline',
        break_enabled: true,
        break_message: 'We are on lunch break',
      },
    });
  });

  it('shows a hint when break reply is enabled without configured schedule breaks', async () => {
    const wrapper = render({
      account: {
        id: 10,
        settings: {
          workspace_working_hours: Array(7).fill({}),
          workspace_breaks: [],
          workspace_out_of_office: {
            enabled: true,
            message: 'Company offline',
            break_enabled: true,
            break_message: 'On lunch',
          },
        },
      },
    });
    expect(wrapper.text()).toContain(
      en.GENERAL_SETTINGS.OUT_OF_OFFICE.BREAK_SCHEDULE_HINT
    );
  });

  it('preserves edits when another section refreshes the account', async () => {
    const wrapper = render();
    await wrapper
      .get('#workspace-out-of-office-message')
      .setValue('Unsaved offline text');
    await wrapper.setProps({
      account: { ...account(), name: 'Changed elsewhere' },
    });
    expect(wrapper.get('#workspace-out-of-office-message').element.value).toBe(
      'Unsaved offline text'
    );
  });

  it('does not submit an enabled blank reply', async () => {
    const wrapper = render();
    await wrapper.get('#workspace-out-of-office-message').setValue('');
    await wrapper
      .get('[data-test="workspace-out-of-office-save"]')
      .trigger('click');
    expect(dispatch).not.toHaveBeenCalled();
    expect(wrapper.text()).toContain('Add a reply message.');
  });

  it('does not report success when an older server ignores the field', async () => {
    dispatch.mockResolvedValueOnce({ settings: {} });
    const wrapper = render();
    await wrapper
      .get('[data-test="workspace-out-of-office-save"]')
      .trigger('click');
    await flushPromises();
    expect(alert).toHaveBeenCalledWith(en.GENERAL_SETTINGS.OUT_OF_OFFICE.ERROR);
    expect(wrapper.get('#workspace-out-of-office-message').element.value).toBe(
      'Company offline'
    );
  });

  it('blocks duplicate saves and restores the form after failure', async () => {
    let reject;
    dispatch.mockImplementationOnce(
      () =>
        new Promise((_resolve, failure) => {
          reject = failure;
        })
    );
    const wrapper = render();
    const save = wrapper.get('[data-test="workspace-out-of-office-save"]');
    save.element.click();
    save.element.click();
    expect(dispatch).toHaveBeenCalledOnce();
    reject(new Error('offline'));
    await flushPromises();
    expect(save.attributes('disabled')).toBeUndefined();
    await save.trigger('click');
    await flushPromises();
    expect(dispatch).toHaveBeenCalledTimes(2);
  });

  it('keeps the controls read-only for employees', () => {
    const wrapper = render({ disabled: true });
    const switches = wrapper.findAll('[role="switch"]');
    expect(switches[0].attributes('disabled')).toBeDefined();
    expect(switches[1].attributes('disabled')).toBeDefined();
    expect(
      wrapper.get('#workspace-out-of-office-message').element.disabled
    ).toBe(true);
    expect(
      wrapper.find('[data-test="workspace-out-of-office-save"]').exists()
    ).toBe(false);
  });
});
