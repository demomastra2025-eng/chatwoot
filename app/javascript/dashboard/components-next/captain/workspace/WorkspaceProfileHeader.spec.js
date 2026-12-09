/* eslint-disable vue/one-component-per-file */
import { describe, expect, it, vi } from 'vitest';
import { defineComponent, h } from 'vue';
import { mount } from '@vue/test-utils';

import WorkspaceProfileHeader from './WorkspaceProfileHeader.vue';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key, params) => (params ? `${key} ${JSON.stringify(params)}` : key),
    te: () => true,
  }),
}));

const AvatarStub = defineComponent({
  name: 'Avatar',
  props: {
    src: { type: String, default: '' },
    name: { type: String, default: '' },
    allowUpload: Boolean,
  },
  emits: ['upload', 'delete'],
  setup(props, { emit }) {
    return () =>
      h('button', {
        type: 'button',
        'data-testid': 'avatar',
        'data-src': props.src,
        'data-name': props.name,
        'data-allow-upload': props.allowUpload,
        onClick: () =>
          emit('upload', {
            file: new File(['x'], 'a.png', { type: 'image/png' }),
            url: 'blob:preview',
          }),
        onDblclick: () => emit('delete'),
      });
  },
});

const profile = { display_name: 'Айлин', avatar_url: 'https://x/a.png' };

const mountHeader = (props = {}) =>
  mount(WorkspaceProfileHeader, {
    props: { profile, ...props },
    global: { stubs: { Avatar: AvatarStub, Icon: true } },
  });

describe('WorkspaceProfileHeader', () => {
  it('shows compact header with avatar and editable name, without the top-right master toggle switch', () => {
    const wrapper = mountHeader({ canEdit: true });

    expect(wrapper.find('[data-testid="workspace-name"]').text()).toBe('Айлин');
    expect(wrapper.find('[data-testid="avatar"]').attributes('data-src')).toBe(
      'https://x/a.png'
    );
    expect(
      wrapper.find('[data-testid="workspace-master-switch"]').exists()
    ).toBe(false);
    expect(wrapper.find('[role="switch"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="workspace-status"]').exists()).toBe(
      false
    );
    expect(wrapper.find('[data-testid="workspace-edit-name"]').exists()).toBe(
      true
    );
    const edit = wrapper.findComponent('[data-testid="workspace-edit-name"]');
    expect(edit.props()).toMatchObject({
      icon: 'i-lucide-pencil',
      variant: 'ghost',
      size: 'xs',
      color: 'slate',
    });
    const html = wrapper.html();
    expect(html.indexOf('workspace-name')).toBeLessThan(
      html.indexOf('workspace-edit-name')
    );
  });

  it('has no name editor and no upload for a non-administrator', () => {
    const wrapper = mountHeader({ canEdit: false });

    expect(
      wrapper.find('[data-testid="workspace-master-switch"]').exists()
    ).toBe(false);
    expect(wrapper.find('[data-testid="workspace-edit-name"]').exists()).toBe(
      false
    );
    expect(
      wrapper.find('[data-testid="avatar"]').attributes('data-allow-upload')
    ).toBe('false');
  });

  it('edits the name in place and emits the trimmed value', async () => {
    const wrapper = mountHeader({ canEdit: true });

    await wrapper.find('[data-testid="workspace-edit-name"]').trigger('click');
    const input = wrapper.find('input[data-testid="workspace-name-input"]');
    expect(input.element.value).toBe('Айлин');

    await input.setValue('  Дана ');
    await wrapper.find('[data-testid="workspace-name-form"]').trigger('submit');

    expect(wrapper.emitted('saveName')).toEqual([['Дана']]);
  });

  it('does not emit an empty or unchanged name and closes on save', async () => {
    const wrapper = mountHeader({ canEdit: true });
    await wrapper.find('[data-testid="workspace-edit-name"]').trigger('click');
    const input = wrapper.find('input[data-testid="workspace-name-input"]');

    await input.setValue('   ');
    await wrapper.find('[data-testid="workspace-name-form"]').trigger('submit');
    expect(wrapper.emitted('saveName')).toBeUndefined();
    expect(wrapper.text()).toContain('CAPTAIN.WORKSPACE.NAME_REQUIRED');

    await input.setValue('Айлин');
    await wrapper.find('[data-testid="workspace-name-form"]').trigger('submit');
    expect(wrapper.emitted('saveName')).toBeUndefined();
    expect(wrapper.find('[data-testid="workspace-name-form"]').exists()).toBe(
      false
    );
  });

  it('closes the editor when the saved profile arrives', async () => {
    const wrapper = mountHeader({ canEdit: true });
    await wrapper.find('[data-testid="workspace-edit-name"]').trigger('click');
    await wrapper
      .find('input[data-testid="workspace-name-input"]')
      .setValue('Дана');
    await wrapper.find('[data-testid="workspace-name-form"]').trigger('submit');

    await wrapper.setProps({ savingName: true });
    await wrapper.setProps({ profile: { ...profile, display_name: 'Дана' } });
    await wrapper.setProps({ savingName: false });

    expect(wrapper.find('[data-testid="workspace-name-form"]').exists()).toBe(
      false
    );
    expect(wrapper.find('[data-testid="workspace-name"]').text()).toBe('Дана');
  });

  it('emits the picked avatar file and shows its preview until the save ends', async () => {
    const wrapper = mountHeader({ canEdit: true });

    await wrapper.find('[data-testid="avatar"]').trigger('click');

    expect(wrapper.emitted('uploadAvatar')?.[0]?.[0]).toBeInstanceOf(File);
    expect(wrapper.find('[data-testid="avatar"]').attributes('data-src')).toBe(
      'blob:preview'
    );

    await wrapper.setProps({ avatarBusy: true });
    await wrapper.setProps({ avatarBusy: false });
    expect(wrapper.find('[data-testid="avatar"]').attributes('data-src')).toBe(
      'https://x/a.png'
    );

    await wrapper.find('[data-testid="avatar"]').trigger('dblclick');
    expect(wrapper.emitted('deleteAvatar')).toHaveLength(1);
  });
});
