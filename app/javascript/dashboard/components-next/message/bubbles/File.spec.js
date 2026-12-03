import { ref } from 'vue';
import { mount } from '@vue/test-utils';
import { beforeEach, describe, expect, it, vi } from 'vitest';

const { downloadFileMock, currentAttachments } = vi.hoisted(() => ({
  downloadFileMock: vi.fn(),
  currentAttachments: { value: [] },
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key, locale: { value: 'ru' } }),
}));
vi.mock('dashboard/composables', () => ({ useAlert: vi.fn() }));
vi.mock('@chatwoot/utils', () => ({ downloadFile: downloadFileMock }));
vi.mock('dashboard/composables/useAttachmentAvailability', async () => {
  const { ref: vueRef } = await import('vue');
  return {
    useAttachmentAvailability: () => ({
      isPurged: vueRef(false),
      refreshAfterMediaFailure: vi.fn(),
    }),
  };
});
vi.mock('../provider.js', () => ({
  useMessageContext: () => ({
    attachments: ref(currentAttachments.value),
    sender: ref({ name: 'Agent' }),
  }),
}));

import FileBubble from './File.vue';

describe('File bubble', () => {
  beforeEach(() => {
    downloadFileMock.mockReset();
  });

  const mountBubble = attachment => {
    currentAttachments.value = [attachment];
    return mount(FileBubble, {
      global: {
        mocks: { $t: key => key },
        stubs: {
          BaseBubble: {
            template: '<div data-testid="base-bubble"><slot /></div>',
          },
          BaseAttachmentBubble: {
            props: ['content', 'action'],
            template:
              '<div data-testid="base-attachment-bubble">{{ content }}</div>',
          },
          PdfAttachmentCard: {
            props: ['attachment', 'embedded', 'isDownloading'],
            emits: ['download'],
            template:
              '<div data-testid="pdf-attachment-card-stub" @click="$emit(\'download\')" />',
          },
          FileIcon: true,
          Icon: true,
        },
      },
    });
  };

  it('renders PdfAttachmentCard inside BaseBubble for PDF files', async () => {
    const wrapper = mountBubble({
      id: 1,
      accountId: 2,
      fileType: 'file',
      extension: 'pdf',
      contentType: 'application/pdf',
      fileSize: 4096,
      dataUrl: 'https://app.test/rails/active_storage/blobs/doc.pdf',
    });

    expect(
      wrapper.find('[data-testid="pdf-attachment-card-stub"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-testid="base-attachment-bubble"]').exists()
    ).toBe(false);

    await wrapper
      .find('[data-testid="pdf-attachment-card-stub"]')
      .trigger('click');
    expect(downloadFileMock).toHaveBeenCalledWith({
      url: 'https://app.test/rails/active_storage/blobs/doc.pdf',
      type: 'file',
      extension: 'pdf',
    });
  });

  it('preserves BaseAttachmentBubble without regressions for non-PDF files', () => {
    const wrapper = mountBubble({
      id: 2,
      accountId: 2,
      fileType: 'file',
      extension: 'docx',
      contentType:
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      fileSize: 4096,
      dataUrl: 'https://app.test/rails/active_storage/blobs/spec.docx',
    });

    expect(
      wrapper.find('[data-testid="base-attachment-bubble"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-testid="pdf-attachment-card-stub"]').exists()
    ).toBe(false);
    expect(wrapper.text()).toContain('spec.docx');
  });
});
