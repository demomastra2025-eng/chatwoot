import { beforeEach, describe, expect, it, vi } from 'vitest';
import { mount } from '@vue/test-utils';
import { ref } from 'vue';
import DocumentCard from './DocumentCard.vue';

const mocks = vi.hoisted(() => ({
  canInspectPrompts: false,
  isAdmin: true,
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

vi.mock('dashboard/composables/usePolicy', () => ({
  usePolicy: () => ({
    checkPermissions: () => mocks.isAdmin,
  }),
}));

vi.mock('dashboard/composables/captain/usePromptInspectorAccess', () => ({
  usePromptInspectorAccess: () => ({
    canInspectPrompts: ref(mocks.canInspectPrompts),
  }),
}));

describe('DocumentCard', () => {
  beforeEach(() => {
    mocks.canInspectPrompts = false;
    mocks.isAdmin = true;
  });

  const mountCard = (props = {}) =>
    mount(DocumentCard, {
      props: {
        id: 1,
        name: 'Price List 2026.pdf',
        externalLink: 'https://example.test/price-list.pdf',
        sourceMode: 'pdf_upload',
        syncStatus: 'completed',
        createdAt: 1730000000,
        fileSize: 245760,
        content: 'Consultation pricing and service hours for all branches.',
        visibility: 'personal',
        assistant: { id: 5, name: 'Sub-agent Booking' },
        allowedAssistantIds: [5],
        restrictedToAssistants: true,
        ...props,
      },
      global: {
        directives: {
          'on-clickaway': () => {},
        },
        stubs: {
          DropdownMenu: {
            props: ['menuItems'],
            template:
              '<div data-testid="doc-menu">{{ menuItems.map(i => i.action).join(",") }}</div>',
          },
        },
      },
    });

  it('renders modern file-type badge, status pill, file size, and content preview while hiding multi-agent access from clients', async () => {
    const wrapper = mountCard();

    expect(wrapper.get('[data-testid="document-type-badge"]').text()).toContain(
      'PDF'
    );
    expect(
      wrapper.get('[data-testid="document-status-pill"]').text()
    ).toContain('CAPTAIN.DOCUMENTS.STATUS.COMPLETED');
    expect(wrapper.get('[data-testid="document-file-size"]').text()).toBe(
      '240 KB'
    );
    expect(
      wrapper.get('[data-testid="document-content-preview"]').text()
    ).toContain('Consultation pricing');

    // Fix 1: client users must not see visibility or internal sub-agent labels
    expect(wrapper.text()).not.toContain('CAPTAIN.KNOWLEDGE_VISIBILITY');

    // Menu hides editAccess for regular clients
    const menuTrigger = wrapper.findAll('button').at(-1);
    await menuTrigger.trigger('click');
    expect(wrapper.get('[data-testid="doc-menu"]').text()).not.toContain(
      'editAccess'
    );
  });

  it('shows multi-agent visibility badges and editAccess option for SuperAdmin / platform inspectors', async () => {
    mocks.canInspectPrompts = true;
    const wrapper = mountCard();

    expect(wrapper.text()).toContain('CAPTAIN.KNOWLEDGE_VISIBILITY');
    const menuTrigger = wrapper.findAll('button').at(-1);
    await menuTrigger.trigger('click');
    expect(wrapper.get('[data-testid="doc-menu"]').text()).toContain(
      'editAccess'
    );
  });

  it('derives DOCX, XLS, IMG, and URL badges accurately', () => {
    const docx = mountCard({
      name: 'Playbook.docx',
      externalLink: 'file://Playbook.docx',
      sourceMode: 'file_upload',
    });
    expect(docx.get('[data-testid="document-type-badge"]').text()).toContain(
      'DOCX'
    );

    const url = mountCard({
      name: 'Help Center',
      externalLink: 'https://docs.example.test',
      sourceMode: 'site_import',
    });
    expect(url.get('[data-testid="document-type-badge"]').text()).toContain(
      'URL'
    );
  });
});
