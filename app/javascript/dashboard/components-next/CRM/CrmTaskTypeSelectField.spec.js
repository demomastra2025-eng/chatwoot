import { flushPromises, mount } from '@vue/test-utils';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { defineComponent, h, reactive } from 'vue';
import { createI18n } from 'vue-i18n';
import en from 'dashboard/i18n/locale/en/crm.json';
import kk from 'dashboard/i18n/locale/kk/crm.json';
import ru from 'dashboard/i18n/locale/ru/crm.json';
import SchedulingSelectField from 'dashboard/components-next/Scheduling/SchedulingSelectField.vue';
import CrmTaskTypeSelectField from './CrmTaskTypeSelectField.vue';
import { CRM_TASK_TYPE_ICONS } from './taskTypeIcons';

const policy = vi.hoisted(() => ({ admin: true, asked: [] }));
const store = vi.hoisted(() => ({ current: null }));
const alerts = vi.hoisted(() => []);
vi.mock('dashboard/composables/usePolicy', () => ({
  usePolicy: () => ({
    checkPermissions: permissions => {
      policy.asked.push(permissions);
      return policy.admin;
    },
  }),
}));
vi.mock('dashboard/stores/crm/references', () => ({
  useCrmReferencesStore: () => store.current,
}));
vi.mock('dashboard/composables', () => ({
  useAlert: message => alerts.push(message),
}));

const types = () => [
  {
    id: 1,
    code: 'task',
    name: 'Task',
    icon: 'i-lucide-list-todo',
    active: true,
    default: true,
  },
  { id: 2, code: 'call', name: 'Call', icon: 'i-lucide-phone', active: true },
  { id: 7, code: 'demo', name: 'Демо', icon: 'i-lucide-star', active: true },
];
const options = [
  { value: 'task', label: 'Задача' },
  { value: 'call', label: 'Звонок' },
  { value: 'demo', label: 'Демо' },
];

const closeDropdown = vi.fn();
// Renders the option-action slot of every option like the real dropdown does.
const SchedulingSelectFieldStub = defineComponent({
  name: 'SchedulingSelectField',
  props: SchedulingSelectField.props,
  emits: SchedulingSelectField.emits,
  setup(props, { slots }) {
    return () =>
      h(
        'div',
        props.options.map(option =>
          h(
            'div',
            { 'data-option': option.value },
            slots['option-action']?.({ option, close: closeDropdown })
          )
        )
      );
  },
});

const mountField = (props = {}) =>
  mount(CrmTaskTypeSelectField, {
    props: { modelValue: 'task', options, label: 'Тип задачи', ...props },
    attrs: { class: 'crm-task-dialog-select-control' },
    global: {
      plugins: [createI18n({ legacy: false, locale: 'ru', messages: { ru } })],
      stubs: {
        SchedulingSelectField: SchedulingSelectFieldStub,
        teleport: true,
      },
    },
  });
const select = wrapper =>
  wrapper.findComponent({ name: 'SchedulingSelectField' });
const editor = wrapper => wrapper.find('[data-testid="crm-task-type-editor"]');
const editButton = (wrapper, code) =>
  wrapper.get(`[data-option="${code}"] [data-testid="crm-task-type-edit"]`);
const openEdit = (wrapper, code) => editButton(wrapper, code).trigger('click');

beforeEach(() => {
  policy.admin = true;
  policy.asked = [];
  alerts.splice(0);
  closeDropdown.mockClear();
  store.current = reactive({
    taskTypes: types(),
    ui: { isSavingTaskCatalog: false },
    saveTaskType: vi.fn(),
    deleteTaskType: vi.fn(),
  });
});

describe('task type field for regular users', () => {
  it('only selects types: no create, edit or delete controls', async () => {
    policy.admin = false;
    const wrapper = mountField();
    expect(policy.asked).toContainEqual([
      'administrator',
      'crm_settings_manage',
    ]);
    expect(select(wrapper).props()).toMatchObject({
      createOptionLabel: '',
      showCreateAlways: false,
      label: 'Тип задачи',
      modelValue: 'task',
      options,
    });
    expect(wrapper.find('[data-testid="crm-task-type-edit"]').exists()).toBe(
      false
    );
    select(wrapper).vm.$emit('update:modelValue', 'call');
    expect(wrapper.emitted('update:modelValue')).toEqual([['call']]);
  });

  it('hides management while the task is read-only', () => {
    const wrapper = mountField({ disabled: true });
    expect(select(wrapper).props('createOptionLabel')).toBe('');
    expect(wrapper.find('[data-testid="crm-task-type-edit"]').exists()).toBe(
      false
    );
  });
});

describe('inline task type management for admins', () => {
  it('passes field classes to the select only, not to the management controls', () => {
    const wrapper = mountField();
    expect(select(wrapper).classes()).toContain(
      'crm-task-dialog-select-control'
    );
    expect(wrapper.classes()).not.toContain('crm-task-dialog-select-control');
  });

  it('offers a create row at the bottom and a named create for an unknown search', async () => {
    const wrapper = mountField();
    expect(select(wrapper).props()).toMatchObject({
      createOptionLabel: 'Создать тип',
      showCreateAlways: true,
    });
    select(wrapper).vm.$emit('search', 'Демо');
    await flushPromises();
    expect(select(wrapper).props('createOptionLabel')).toBe('');
    select(wrapper).vm.$emit('search', 'Повторный визит');
    await flushPromises();
    expect(select(wrapper).props()).toMatchObject({
      createOptionLabel: 'Создать',
      showCreateAlways: false,
    });
    select(wrapper).vm.$emit('open');
    await flushPromises();
    expect(select(wrapper).props('showCreateAlways')).toBe(true);
  });

  it('creates a type with an icon, refreshes the store and selects it', async () => {
    const created = {
      id: 9,
      code: 'povtornyy_vizit',
      name: 'Повторный визит',
      icon: 'i-lucide-bell',
      active: true,
    };
    store.current.saveTaskType.mockImplementation(async () => {
      store.current.taskTypes.push(created);
      return created;
    });
    const wrapper = mountField();
    select(wrapper).vm.$emit('create', 'Повторный визит');
    await flushPromises();

    expect(editor(wrapper).text()).toContain('Новый тип задачи');
    const name = wrapper.get('input[data-testid="crm-task-type-name"]');
    expect(name.element.value).toBe('Повторный визит');
    const icons = wrapper
      .get('[data-testid="crm-task-type-icons"]')
      .findAll('button');
    expect(icons).toHaveLength(CRM_TASK_TYPE_ICONS.length);
    icons.forEach(icon => expect(icon.attributes('type')).toBe('button'));
    expect(icons[0].attributes('aria-pressed')).toBe('true');
    const bell = CRM_TASK_TYPE_ICONS.indexOf('i-lucide-bell');
    await icons[bell].trigger('click');
    await flushPromises();
    const updatedIcons = wrapper
      .get('[data-testid="crm-task-type-icons"]')
      .findAll('button');
    expect(updatedIcons[bell].attributes('aria-pressed')).toBe('true');
    expect(icons[bell].attributes('aria-label')).toBe(`Иконка ${bell + 1}`);
    expect(wrapper.find('[data-testid="crm-task-type-delete"]').exists()).toBe(
      false
    );

    await wrapper.get('[data-testid="crm-task-type-save"]').trigger('click');
    await flushPromises();

    expect(store.current.saveTaskType).toHaveBeenCalledWith({
      active: true,
      color: '#6366F1',
      icon: 'i-lucide-bell',
      name: 'Повторный визит',
    });
    expect(store.current.taskTypes.map(type => type.code)).toContain(
      'povtornyy_vizit'
    );
    expect(wrapper.emitted('update:modelValue')).toEqual([['povtornyy_vizit']]);
    expect(editor(wrapper).exists()).toBe(false);
    expect(alerts).toEqual(['Тип задачи сохранён']);
  });

  it('saves with Enter in the name without submitting the parent form', async () => {
    store.current.saveTaskType.mockResolvedValue({ id: 10, code: 'x' });
    const wrapper = mountField();
    select(wrapper).vm.$emit('create', '');
    await flushPromises();
    const name = wrapper.get('input[data-testid="crm-task-type-name"]');
    expect(name.element.value).toBe('');
    expect(
      wrapper.get('[data-testid="crm-task-type-save"]').attributes('disabled')
    ).toBeDefined();
    await name.setValue('Визит');
    const enter = new KeyboardEvent('keydown', {
      key: 'Enter',
      bubbles: true,
      cancelable: true,
    });
    name.element.dispatchEvent(enter);
    await flushPromises();
    expect(enter.defaultPrevented).toBe(true);
    expect(store.current.saveTaskType).toHaveBeenCalledTimes(1);
  });

  it('has no permanent edit link under the field', () => {
    const wrapper = mountField();
    const links = wrapper.findAll(
      ':scope > button, :scope > [data-testid="crm-task-type-edit"]'
    );
    expect(links).toHaveLength(0);
    expect(wrapper.text()).not.toContain('Изменить тип');
    expect(editor(wrapper).exists()).toBe(false);
  });

  it('shows an edit button in every type row of the dropdown', () => {
    const wrapper = mountField();
    const edits = wrapper.findAll('[data-testid="crm-task-type-edit"]');
    expect(edits).toHaveLength(3);
    edits.forEach(edit => expect(edit.attributes('type')).toBe('button'));
    expect(editButton(wrapper, 'call').attributes('aria-label')).toBe(
      'Изменить тип «Звонок»'
    );
  });

  it('edits a type from its dropdown row: closes the dropdown, saves name and icon', async () => {
    store.current.saveTaskType.mockImplementation(async payload => ({
      ...store.current.taskTypes[2],
      ...payload,
    }));
    const wrapper = mountField({ modelValue: 'task' });
    const click = new MouseEvent('click', { bubbles: true, cancelable: true });
    const stop = vi.spyOn(click, 'stopPropagation');
    editButton(wrapper, 'demo').element.dispatchEvent(click);
    await flushPromises();
    expect(stop).toHaveBeenCalled();
    expect(closeDropdown).toHaveBeenCalledTimes(1);
    expect(wrapper.emitted('update:modelValue')).toBeUndefined();

    expect(editor(wrapper).text()).toContain('Изменить тип задачи');
    const name = wrapper.get('input[data-testid="crm-task-type-name"]');
    expect(name.element.value).toBe('Демо');
    const pressed = wrapper.find(
      '[data-testid="crm-task-type-icons"] button[aria-pressed="true"]'
    );
    expect(pressed.attributes('aria-label')).toBe(
      `Иконка ${CRM_TASK_TYPE_ICONS.indexOf('i-lucide-star') + 1}`
    );
    await name.setValue('Демо клиенту');
    await wrapper.get('[data-testid="crm-task-type-save"]').trigger('click');
    await flushPromises();
    expect(store.current.saveTaskType).toHaveBeenCalledWith({
      id: 7,
      color: '#0D9488',
      icon: 'i-lucide-star',
      name: 'Демо клиенту',
    });
    expect(wrapper.emitted('update:modelValue')).toEqual([['demo']]);
  });

  it('closes only the editor with Escape, not the parent dialog', async () => {
    const wrapper = mountField({ modelValue: 'demo' });
    const parent = vi.fn();
    wrapper.element.addEventListener('keydown', parent);
    await openEdit(wrapper, 'demo');
    const name = wrapper.get('input[data-testid="crm-task-type-name"]');
    const esc = new KeyboardEvent('keydown', {
      key: 'Escape',
      bubbles: true,
      cancelable: true,
    });
    const stop = vi.spyOn(esc, 'stopPropagation');
    name.element.dispatchEvent(esc);
    await flushPromises();
    expect(esc.defaultPrevented).toBe(true);
    expect(stop).toHaveBeenCalled();
    expect(parent).not.toHaveBeenCalled();
    expect(editor(wrapper).exists()).toBe(false);
  });

  it('does not offer delete for seeded system types', async () => {
    const wrapper = mountField({ modelValue: 'call' });
    await openEdit(wrapper, 'call');
    expect(wrapper.find('[data-testid="crm-task-type-delete"]').exists()).toBe(
      false
    );
  });

  it('deletes a custom type and falls back to the default type', async () => {
    store.current.deleteTaskType.mockImplementation(async ({ id }) => {
      store.current.taskTypes = store.current.taskTypes.filter(
        type => type.id !== id
      );
      return [];
    });
    const wrapper = mountField({ modelValue: 'demo' });
    await openEdit(wrapper, 'demo');
    const remove = wrapper.get('[data-testid="crm-task-type-delete"]');
    expect(remove.attributes('type')).toBe('button');
    await remove.trigger('click');
    await flushPromises();
    expect(store.current.deleteTaskType).toHaveBeenCalledWith({ id: 7 });
    expect(wrapper.emitted('update:modelValue')).toEqual([['task']]);
    expect(editor(wrapper).exists()).toBe(false);
    expect(alerts).toEqual(['Тип задачи удалён']);
  });

  it('hides a type that is in use instead of deleting it', async () => {
    store.current.deleteTaskType.mockRejectedValue({
      response: { status: 422, data: { code: 'TASK_TYPE_IN_USE' } },
    });
    store.current.saveTaskType.mockImplementation(async ({ id, active }) => {
      const type = store.current.taskTypes.find(item => item.id === id);
      type.active = active;
      return type;
    });
    const wrapper = mountField({ modelValue: 'demo' });
    await openEdit(wrapper, 'demo');
    await wrapper.get('[data-testid="crm-task-type-delete"]').trigger('click');
    await flushPromises();
    expect(store.current.deleteTaskType).toHaveBeenCalledWith({ id: 7 });
    expect(store.current.saveTaskType).toHaveBeenCalledWith({
      id: 7,
      active: false,
    });
    expect(alerts).toEqual(['Тип уже используется, поэтому скрыт из списка']);
    expect(wrapper.emitted('update:modelValue')).toEqual([['task']]);
    expect(editor(wrapper).exists()).toBe(false);
  });

  it('keeps the editor open when hiding an in-use type fails', async () => {
    store.current.deleteTaskType.mockRejectedValue({
      response: { status: 422, data: { code: 'TASK_TYPE_IN_USE' } },
    });
    store.current.saveTaskType.mockRejectedValue({
      response: { status: 500, data: { error: 'Сервер недоступен' } },
    });
    const wrapper = mountField({ modelValue: 'demo' });
    await openEdit(wrapper, 'demo');
    await wrapper.get('[data-testid="crm-task-type-delete"]').trigger('click');
    await flushPromises();
    expect(store.current.saveTaskType).toHaveBeenCalledWith({
      id: 7,
      active: false,
    });
    expect(alerts).toEqual(['Сервер недоступен']);
    expect(editor(wrapper).exists()).toBe(true);
    expect(wrapper.emitted('update:modelValue')).toBeUndefined();
  });

  it('keeps the editor open on other delete errors', async () => {
    store.current.deleteTaskType.mockRejectedValue({
      response: { status: 422, data: { code: 'SOMETHING_ELSE' } },
    });
    const wrapper = mountField({ modelValue: 'demo' });
    await openEdit(wrapper, 'demo');
    await wrapper.get('[data-testid="crm-task-type-delete"]').trigger('click');
    await flushPromises();
    expect(store.current.saveTaskType).not.toHaveBeenCalled();
    expect(alerts).toHaveLength(1);
    expect(editor(wrapper).exists()).toBe(true);
    expect(wrapper.emitted('update:modelValue')).toBeUndefined();
  });

  it('allows selecting a color from the palette when editing and keeps the selected check icon visible', async () => {
    store.current.saveTaskType.mockImplementation(async payload => ({
      ...store.current.taskTypes[2],
      ...payload,
    }));
    const wrapper = mountField({ modelValue: 'demo' });
    const selectField = select(wrapper);
    expect(selectField.props('hideSelectedCheck')).toBe(false);
    await openEdit(wrapper, 'demo');
    const swatches = wrapper.findAll(
      '[data-testid="crm-task-type-colors"] button'
    );
    expect(swatches.length).toBeGreaterThan(3);
    await swatches[2].trigger('click');
    await wrapper.get('[data-testid="crm-task-type-save"]').trigger('click');
    await flushPromises();
    expect(store.current.saveTaskType).toHaveBeenCalledWith({
      id: 7,
      color: '#6366F1',
      icon: 'i-lucide-star',
      name: 'Демо',
    });
  });

  it('closes the editor with cancel without saving', async () => {
    const wrapper = mountField({ modelValue: 'demo' });
    await openEdit(wrapper, 'demo');
    const cancel = editor(wrapper)
      .findAll('button')
      .find(button => button.text() === 'Отмена');
    await cancel.trigger('click');
    expect(editor(wrapper).exists()).toBe(false);
    expect(store.current.saveTaskType).not.toHaveBeenCalled();
  });
});

describe('task type manager translations', () => {
  it.each([en, ru, kk])('ships every key without raw paths', messages => {
    const keys = [
      'CREATE',
      'CREATE_NAMED',
      'NEW_TITLE',
      'EDIT_TITLE',
      'EDIT',
      'HIDDEN',
      'NAME',
      'ICON',
      'ICON_OPTION',
      'COLOR',
      'COLOR_OPTION',
      'DELETE',
      'SAVED',
      'DELETED',
    ];
    keys.forEach(key => {
      expect(messages.CRM.TASKS.TYPE_MANAGER[key]).toEqual(expect.any(String));
      expect(messages.CRM.TASKS.TYPE_MANAGER[key]).not.toContain('CRM.');
    });
    expect(messages.CRM.ERRORS.TASK_TYPE_IN_USE).toEqual(expect.any(String));
    expect(messages.CRM.SETTINGS.TASK_SETTINGS).toBeUndefined();
    expect(messages.CRM.SETTINGS.TASK_CATALOGS).toBeUndefined();
  });
});
