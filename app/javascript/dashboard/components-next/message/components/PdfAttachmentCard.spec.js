import { flushPromises, mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const { fetchPdfBytesMock, renderPdfFirstPageThumbnailMock } = vi.hoisted(
  () => ({
    fetchPdfBytesMock: vi.fn(),
    renderPdfFirstPageThumbnailMock: vi.fn(),
  })
);

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    locale: { value: 'ru' },
    t: (key, params) => {
      if (key === 'CONVERSATION.PDF_VIEWER.PAGE_COUNT') {
        return `${params.count} стр.`;
      }
      if (key === 'CONVERSATION.PDF_VIEWER.SIZE_UNITS.MB') return 'МБ';
      if (key === 'CONVERSATION.PDF_VIEWER.SIZE_UNITS.KB') return 'КБ';
      if (key === 'CONVERSATION.PDF_VIEWER.SIZE_UNITS.B') return 'Б';
      if (key === 'CONVERSATION.PDF_VIEWER.SIZE_UNITS.GB') return 'ГБ';
      if (key === 'CONVERSATION.PDF_VIEWER.BADGE') return 'PDF';
      if (key === 'CONVERSATION.PDF_VIEWER.VIEW') return 'Смотреть';
      if (key === 'CONVERSATION.DOWNLOAD') return 'Скачать';
      return key;
    },
  }),
}));

vi.mock('../helpers/pdfAttachment', async importOriginal => {
  const actual = await importOriginal();
  return {
    ...actual,
    fetchPdfBytes: fetchPdfBytesMock,
    renderPdfFirstPageThumbnail: renderPdfFirstPageThumbnailMock,
  };
});

import PdfAttachmentCard from './PdfAttachmentCard.vue';
import {
  MAX_PDF_PREVIEW_BYTES,
  clearPdfPreviewCache,
} from '../helpers/pdfAttachment';

let observerCallback = null;
const observeMock = vi.fn();
const disconnectMock = vi.fn();

class MockIntersectionObserver {
  constructor(cb) {
    observerCallback = cb;
  }

  observe = observeMock;

  disconnect = disconnectMock;
}

describe('PdfAttachmentCard', () => {
  beforeEach(() => {
    clearPdfPreviewCache();
    observerCallback = null;
    observeMock.mockClear();
    disconnectMock.mockClear();
    fetchPdfBytesMock.mockReset();
    renderPdfFirstPageThumbnailMock.mockReset();
    vi.stubGlobal('IntersectionObserver', MockIntersectionObserver);
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  const mountCard = (attachment, extraProps = {}) =>
    mount(PdfAttachmentCard, {
      props: { attachment, ...extraProps },
      global: {
        stubs: {
          FileIcon: true,
          Icon: true,
          Spinner: true,
          PdfViewerModal: {
            name: 'PdfViewerModal',
            props: ['show', 'attachment'],
            template: '<div data-testid="stub-pdf-viewer-modal" />',
          },
        },
      },
    });

  it('lazily renders page 1 preview and page count only after IntersectionObserver triggers', async () => {
    fetchPdfBytesMock.mockResolvedValue(new Uint8Array([37, 80, 68, 70]));
    renderPdfFirstPageThumbnailMock.mockResolvedValue({
      thumbnailUrl: 'data:image/jpeg;base64,thumb',
      pageCount: 3,
    });

    const wrapper = mountCard({
      id: 101,
      accountId: 5,
      fileType: 'file',
      contentType: 'application/pdf',
      extension: 'pdf',
      fileSize: Math.round(1.4 * 1024 * 1024),
      dataUrl: 'https://app.test/rails/active_storage/blobs/contract.pdf',
    });

    expect(wrapper.find('[data-testid="pdf-preview-surface"]').exists()).toBe(
      true
    );
    expect(fetchPdfBytesMock).not.toHaveBeenCalled();

    observerCallback([{ isIntersecting: true }]);
    await flushPromises();

    expect(fetchPdfBytesMock).toHaveBeenCalledWith(
      '/api/v1/accounts/5/attachments/101/preview',
      expect.any(Object)
    );
    expect(wrapper.find('[data-testid="pdf-preview-image"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-testid="pdf-page-count"]').text()).toBe(
      '3 стр.'
    );
    expect(wrapper.find('[data-testid="pdf-file-size"]').text()).toBe('1,4 МБ');
    expect(wrapper.find('[data-testid="pdf-file-name"]').text()).toBe(
      'contract.pdf'
    );
  });

  it('skips thumbnail preview and shows clean fallback card for PDFs larger than 10 MB', async () => {
    const wrapper = mountCard({
      id: 102,
      accountId: 5,
      fileType: 'file',
      contentType: 'application/pdf',
      extension: 'pdf',
      fileSize: MAX_PDF_PREVIEW_BYTES + 512,
      dataUrl: 'https://app.test/rails/active_storage/blobs/heavy.pdf',
    });

    await flushPromises();

    expect(wrapper.find('[data-testid="pdf-preview-surface"]').exists()).toBe(
      false
    );
    expect(fetchPdfBytesMock).not.toHaveBeenCalled();
    expect(wrapper.find('[data-testid="pdf-view-button"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="pdf-download-button"]').exists()).toBe(
      true
    );
  });

  it('falls back cleanly when PDF preview rendering fails (corrupted/password-protected)', async () => {
    fetchPdfBytesMock.mockResolvedValue(new Uint8Array([37, 80, 68, 70]));
    const passwordErr = new Error('Password required');
    passwordErr.name = 'PasswordException';
    renderPdfFirstPageThumbnailMock.mockRejectedValue(passwordErr);

    const wrapper = mountCard({
      id: 103,
      accountId: 5,
      fileType: 'file',
      contentType: 'application/pdf',
      extension: 'pdf',
      fileSize: 2048,
      dataUrl: 'https://app.test/rails/active_storage/blobs/protected.pdf',
    });

    observerCallback([{ isIntersecting: true }]);
    await flushPromises();

    expect(wrapper.find('[data-testid="pdf-preview-surface"]').exists()).toBe(
      false
    );
    expect(wrapper.find('[data-testid="pdf-file-name"]').text()).toBe(
      'protected.pdf'
    );
    expect(wrapper.find('[data-testid="pdf-view-button"]').exists()).toBe(true);
  });

  it('opens the embedded PDF viewer on View click and emits download on Download click', async () => {
    const wrapper = mountCard({
      id: 104,
      accountId: 5,
      fileType: 'file',
      contentType: 'application/pdf',
      extension: 'pdf',
      fileSize: null,
      dataUrl: 'https://app.test/rails/active_storage/blobs/manual.pdf',
    });

    expect(wrapper.find('[data-testid="stub-pdf-viewer-modal"]').exists()).toBe(
      false
    );

    await wrapper.find('[data-testid="pdf-view-button"]').trigger('click');
    expect(wrapper.find('[data-testid="stub-pdf-viewer-modal"]').exists()).toBe(
      true
    );

    await wrapper.find('[data-testid="pdf-download-button"]').trigger('click');
    expect(wrapper.emitted('download')).toHaveLength(1);
  });

  it('avoids nested card chrome in embedded mode and allows wrapping action buttons without forced clipping', () => {
    const attachment = {
      id: 105,
      accountId: 5,
      fileType: 'file',
      contentType: 'application/pdf',
      extension: 'pdf',
      fileSize: 4096,
      dataUrl: 'https://app.test/rails/active_storage/blobs/embedded.pdf',
    };

    const embeddedWrapper = mountCard(attachment, { embedded: true });
    const embeddedRoot = embeddedWrapper.find(
      '[data-testid="pdf-attachment-card"]'
    );
    expect(embeddedRoot.classes()).not.toContain('bg-n-solid-2');
    expect(embeddedRoot.classes()).not.toContain('rounded-lg');
    expect(embeddedRoot.classes()).not.toContain('rounded-xl');

    const previewSurface = embeddedWrapper.find(
      '[data-testid="pdf-preview-surface"]'
    );
    expect(previewSurface.classes()).toContain('rounded-lg');

    const viewBtn = embeddedWrapper.find('[data-testid="pdf-view-button"]');
    const downloadBtn = embeddedWrapper.find(
      '[data-testid="pdf-download-button"]'
    );
    expect(viewBtn.classes()).toContain('flex-auto');
    expect(downloadBtn.classes()).toContain('flex-auto');
    expect(viewBtn.element.parentElement.classList.contains('flex-wrap')).toBe(
      true
    );

    const standaloneWrapper = mountCard(attachment, { embedded: false });
    const standaloneRoot = standaloneWrapper.find(
      '[data-testid="pdf-attachment-card"]'
    );
    expect(standaloneRoot.classes()).toContain('rounded-xl');
    expect(standaloneRoot.classes()).toContain('bg-n-solid-2');
  });
});
