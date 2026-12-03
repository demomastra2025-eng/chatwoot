import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key, locale: { value: 'ru' } }),
}));
vi.mock('dashboard/composables', () => ({ useAlert: vi.fn() }));
vi.mock('@chatwoot/utils', () => ({
  downloadFile: vi.fn(),
  getFileInfo: vi.fn(url =>
    url.endsWith('.docx')
      ? { base: 'report', type: 'docx', name: 'report.docx' }
      : { base: 'invoice', type: 'pdf', name: 'invoice.pdf' }
  ),
}));
vi.mock('dashboard/composables/useAttachmentAvailability', async () => {
  const { ref } = await import('vue');
  return {
    useAttachmentAvailability: () => ({
      isPurged: ref(false),
      refreshAfterMediaFailure: vi.fn(),
    }),
  };
});

import FileChip from './File.vue';

describe('File chip', () => {
  it('renders PdfAttachmentCard for PDF files and updates parsedText on replacement prop', async () => {
    const initialAttachment = {
      id: 1,
      fileType: 'file',
      extension: 'pdf',
      contentType: 'application/pdf',
      fileSize: null,
      dataUrl: 'https://example.test/old.pdf',
      parsedText: 'Old parsed text',
    };
    const wrapper = mount(FileChip, {
      props: { attachment: initialAttachment },
      global: {
        stubs: { FileIcon: true, Icon: true, PdfViewerModal: true },
        directives: { tooltip: {} },
      },
    });

    expect(wrapper.find('[data-testid="pdf-attachment-card"]').exists()).toBe(
      true
    );
    expect(wrapper.text()).toContain('Old parsed text');

    await wrapper.setProps({
      attachment: {
        ...initialAttachment,
        id: 2,
        dataUrl: 'https://example.test/new.pdf',
        parsedText: 'Updated parsed text',
      },
    });

    expect(wrapper.text()).toContain('Updated parsed text');
    expect(wrapper.text()).not.toContain('Old parsed text');
  });

  it('keeps existing compact chip layout for non-PDF files', () => {
    const wrapper = mount(FileChip, {
      props: {
        attachment: {
          id: 3,
          fileType: 'file',
          extension: 'docx',
          contentType:
            'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
          dataUrl: 'https://example.test/report.docx',
        },
      },
      global: {
        stubs: { FileIcon: true, Icon: true },
        directives: { tooltip: {} },
      },
    });

    expect(wrapper.find('[data-testid="pdf-attachment-card"]').exists()).toBe(
      false
    );
    expect(wrapper.text()).toContain('report.docx');
  });
});
