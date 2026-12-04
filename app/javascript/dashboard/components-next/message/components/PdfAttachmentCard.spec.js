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
          NextButton: false,
          FileIcon: true,
          Icon: true,
          Spinner: {
            name: 'Spinner',
            template: '<span data-testid="spinner" />',
          },
          PdfViewerModal: {
            name: 'PdfViewerModal',
            props: ['show', 'attachment'],
            template: '<div data-testid="stub-pdf-viewer-modal" />',
          },
        },
      },
    });

  it('lazily renders compact h-28 preview with bottom-right page badge and single footer row', async () => {
    fetchPdfBytesMock.mockResolvedValue(new Uint8Array([37, 80, 68, 70]));
    renderPdfFirstPageThumbnailMock.mockResolvedValue({
      thumbnailUrl: 'data:image/jpeg;base64,thumb',
      pageCount: 8,
    });

    const wrapper = mountCard({
      id: 101,
      accountId: 5,
      fileType: 'file',
      contentType: 'application/pdf',
      extension: 'pdf',
      fileSize: 966 * 1024,
      dataUrl: 'https://app.test/rails/active_storage/blobs/contract.pdf',
    });

    const previewSurface = wrapper.find('[data-testid="pdf-preview-surface"]');
    expect(previewSurface.exists()).toBe(true);
    expect(previewSurface.classes()).toContain('h-28');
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
    expect(previewSurface.find('[data-testid="pdf-page-count"]').text()).toBe(
      '8 стр.'
    );
    expect(wrapper.find('[data-testid="pdf-file-meta"]').text()).not.toContain(
      '8 стр.'
    );
    expect(wrapper.find('[data-testid="pdf-file-size"]').text()).toBe('966 КБ');
    expect(wrapper.find('[data-testid="pdf-file-name"]').text()).toBe(
      'contract.pdf'
    );
    expect(wrapper.find('[data-testid="pdf-view-button"]').exists()).toBe(
      false
    );
  });

  it('skips thumbnail preview and keeps clickable footer + icon download for PDFs larger than 10 MB', async () => {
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
    expect(wrapper.find('[data-testid="pdf-view-button"]').exists()).toBe(
      false
    );
    expect(wrapper.find('[data-testid="pdf-footer-trigger"]').exists()).toBe(
      true
    );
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
    expect(wrapper.find('[data-testid="pdf-view-button"]').exists()).toBe(
      false
    );
    expect(wrapper.find('[data-testid="pdf-footer-trigger"]').exists()).toBe(
      true
    );
  });

  it('opens PdfViewerModal on preview click AND footer click, and handles compact download icon + spinner', async () => {
    const attachment = {
      id: 104,
      accountId: 5,
      fileType: 'file',
      contentType: 'application/pdf',
      extension: 'pdf',
      fileSize: 4096,
      dataUrl: 'https://app.test/rails/active_storage/blobs/manual.pdf',
    };

    const wrapper = mountCard(attachment);
    expect(wrapper.find('[data-testid="stub-pdf-viewer-modal"]').exists()).toBe(
      false
    );

    await wrapper.find('[data-testid="pdf-preview-surface"]').trigger('click');
    expect(wrapper.find('[data-testid="stub-pdf-viewer-modal"]').exists()).toBe(
      true
    );

    const footerWrapper = mountCard(attachment);
    await footerWrapper
      .find('[data-testid="pdf-footer-trigger"]')
      .trigger('click');
    expect(
      footerWrapper.find('[data-testid="stub-pdf-viewer-modal"]').exists()
    ).toBe(true);

    const downloadBtn = wrapper.find('[data-testid="pdf-download-button"]');
    expect(downloadBtn.text()).toBe('');
    expect(downloadBtn.attributes('aria-label')).toBe('Скачать');
    expect(downloadBtn.classes()).toEqual(
      expect.arrayContaining(['h-8', 'w-8'])
    );

    await downloadBtn.trigger('click');
    expect(wrapper.emitted('download')).toHaveLength(1);

    await wrapper.setProps({ isDownloading: true });
    expect(downloadBtn.attributes('disabled')).toBeDefined();
    expect(downloadBtn.find('[data-testid="spinner"]').exists()).toBe(true);
  });

  it('avoids nested card chrome in embedded mode and keeps compact width without bottom button row', () => {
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
    expect(embeddedRoot.classes()).toContain('sm:w-[18rem]');
    expect(embeddedRoot.classes()).not.toContain('bg-n-solid-2');
    expect(embeddedRoot.classes()).not.toContain('rounded-lg');
    expect(embeddedRoot.classes()).not.toContain('rounded-xl');

    const previewSurface = embeddedWrapper.find(
      '[data-testid="pdf-preview-surface"]'
    );
    expect(previewSurface.classes()).toContain('rounded-lg');
    expect(previewSurface.classes()).toContain('h-28');
    expect(
      embeddedWrapper.find('[data-testid="pdf-view-button"]').exists()
    ).toBe(false);

    const standaloneWrapper = mountCard(attachment, { embedded: false });
    const standaloneRoot = standaloneWrapper.find(
      '[data-testid="pdf-attachment-card"]'
    );
    expect(standaloneRoot.classes()).toContain('rounded-xl');
    expect(standaloneRoot.classes()).toContain('bg-n-solid-2');
  });

  it('prevents anchor navigation and stops bubbling when preview, filename, or download is clicked inside a link wrapper', async () => {
    const attachment = {
      id: 106,
      accountId: 5,
      fileType: 'file',
      contentType: 'application/pdf',
      extension: 'pdf',
      fileSize: 4096,
      dataUrl: 'https://app.test/rails/active_storage/blobs/search-result.pdf',
    };
    const onAnchorClick = vi.fn();
    const onDownload = vi.fn();

    const mountWrapped = () =>
      mount(
        {
          components: { PdfAttachmentCard },
          setup() {
            return { attachment, onAnchorClick, onDownload };
          },
          template: `
            <a href="/app/accounts/5/conversations/99" @click="onAnchorClick">
              <PdfAttachmentCard :attachment="attachment" @download="onDownload" />
            </a>
          `,
        },
        {
          global: {
            stubs: {
              PdfViewerModal: {
                template: '<div data-testid="stub-pdf-viewer-modal" />',
              },
              FileIcon: true,
              Icon: true,
              Spinner: { template: '<span data-testid="spinner" />' },
              NextButton: {
                props: ['label', 'disabled', 'isLoading'],
                template: `
                  <button type="button" :disabled="disabled">
                    <span v-if="isLoading" data-testid="spinner" />
                    {{ label }}
                  </button>
                `,
              },
            },
            directives: {
              tooltip: () => {},
            },
          },
        }
      );

    // 1. Clicking preview surface opens modal without triggering anchor navigation
    const previewWrapper = mountWrapped();
    const previewClick = new MouseEvent('click', {
      bubbles: true,
      cancelable: true,
    });
    previewWrapper
      .find('[data-testid="pdf-preview-surface"]')
      .element.dispatchEvent(previewClick);
    await flushPromises();
    expect(previewClick.defaultPrevented).toBe(true);
    expect(onAnchorClick).not.toHaveBeenCalled();
    expect(
      previewWrapper.find('[data-testid="stub-pdf-viewer-modal"]').exists()
    ).toBe(true);

    // 2. Clicking filename inside footer trigger opens modal without triggering anchor navigation
    const footerWrapper = mountWrapped();
    const footerClick = new MouseEvent('click', {
      bubbles: true,
      cancelable: true,
    });
    footerWrapper
      .find('[data-testid="pdf-file-name"]')
      .element.dispatchEvent(footerClick);
    await flushPromises();
    expect(footerClick.defaultPrevented).toBe(true);
    expect(onAnchorClick).not.toHaveBeenCalled();
    expect(
      footerWrapper.find('[data-testid="stub-pdf-viewer-modal"]').exists()
    ).toBe(true);

    // 3. Clicking download button emits download without triggering anchor navigation
    const downloadWrapper = mountWrapped();
    const downloadClick = new MouseEvent('click', {
      bubbles: true,
      cancelable: true,
    });
    downloadWrapper
      .find('[data-testid="pdf-download-button"]')
      .element.dispatchEvent(downloadClick);
    await flushPromises();
    expect(downloadClick.defaultPrevented).toBe(true);
    expect(onAnchorClick).not.toHaveBeenCalled();
    expect(onDownload).toHaveBeenCalledTimes(1);
    expect(
      downloadWrapper.find('[data-testid="stub-pdf-viewer-modal"]').exists()
    ).toBe(false);
  });
});
