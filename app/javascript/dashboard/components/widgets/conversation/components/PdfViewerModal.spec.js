import { flushPromises, mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const { fetchPdfBytesMock, loadPdfJsMock, renderPdfPageToCanvasMock } =
  vi.hoisted(() => ({
    fetchPdfBytesMock: vi.fn(),
    loadPdfJsMock: vi.fn(),
    renderPdfPageToCanvasMock: vi.fn(),
  }));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    locale: { value: 'ru' },
    t: (key, params) => {
      if (key === 'CONVERSATION.PDF_VIEWER.PAGE_INDICATOR') {
        return `Стр. ${params.current} из ${params.total}`;
      }
      if (key === 'CONVERSATION.PDF_VIEWER.PAGE_COUNT') {
        return `${params.count} стр.`;
      }
      if (key === 'CONVERSATION.PDF_VIEWER.SIZE_UNITS.MB') return 'МБ';
      if (key === 'CONVERSATION.PDF_VIEWER.SIZE_UNITS.KB') return 'КБ';
      if (key === 'CONVERSATION.PDF_VIEWER.SIZE_UNITS.B') return 'Б';
      if (key === 'CONVERSATION.PDF_VIEWER.SIZE_UNITS.GB') return 'ГБ';
      return key;
    },
  }),
}));

vi.mock(
  'dashboard/components-next/message/helpers/pdfAttachment',
  async importOriginal => {
    const actual = await importOriginal();
    return {
      ...actual,
      fetchPdfBytes: fetchPdfBytesMock,
      loadPdfJs: loadPdfJsMock,
      renderPdfPageToCanvas: renderPdfPageToCanvasMock,
    };
  }
);

import PdfViewerModal from './PdfViewerModal.vue';

const createMockPdfDoc = (numPages = 3, pageSizes = {}) => {
  const destroy = vi.fn().mockResolvedValue(undefined);
  const getPage = vi.fn().mockImplementation(async pageNum => {
    const dims = pageSizes[pageNum] || { width: 600, height: 800 };
    return {
      pageNumber: pageNum,
      getViewport: ({ scale }) => ({
        width: dims.width * scale,
        height: dims.height * scale,
      }),
      cleanup: vi.fn(),
    };
  });
  return { numPages, getPage, destroy };
};

describe('PdfViewerModal', () => {
  beforeEach(() => {
    fetchPdfBytesMock.mockReset();
    loadPdfJsMock.mockReset();
    renderPdfPageToCanvasMock.mockReset();
    renderPdfPageToCanvasMock.mockImplementation((page, canvas, { scale }) => {
      const vp = page.getViewport({ scale });
      canvas.width = Math.floor(vp.width);
      canvas.height = Math.floor(vp.height);
      return {
        promise: Promise.resolve(),
        cancel: vi.fn(),
      };
    });
    vi.stubGlobal('IntersectionObserver', undefined);
    vi.stubGlobal('ResizeObserver', undefined);
    document.body.style.overflow = '';
    document.documentElement.style.overflow = '';
    document.body.style.overscrollBehavior = '';
    document.documentElement.style.overscrollBehavior = '';
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  const mountModal = (props = {}) =>
    mount(PdfViewerModal, {
      props: {
        show: true,
        attachment: {
          id: 77,
          accountId: 9,
          fileType: 'file',
          extension: 'pdf',
          contentType: 'application/pdf',
          fileSize: 204800,
          dataUrl: 'https://app.test/rails/active_storage/blobs/agreement.pdf',
        },
        ...props,
      },
      global: {
        directives: { tooltip: {} },
        stubs: {
          TeleportWithDirection: { template: '<div><slot /></div>' },
          'woot-modal': {
            props: ['show'],
            emits: ['close', 'update:show'],
            template: '<div v-if="show"><slot /></div>',
          },
          FileIcon: true,
          Icon: true,
          Spinner: true,
        },
      },
    });

  it('loads PDF, navigates pages, adjusts zoom, uses approved outline/ghost variants, and destroys PDFDocumentProxy on close', async () => {
    const mockDoc = createMockPdfDoc(3);
    fetchPdfBytesMock.mockResolvedValue(new Uint8Array([37, 80, 68, 70]));
    loadPdfJsMock.mockResolvedValue({
      getDocument: vi.fn(() => ({
        promise: Promise.resolve(mockDoc),
        destroy: vi.fn(),
      })),
    });

    const wrapper = mountModal();
    await flushPromises();

    expect(fetchPdfBytesMock).toHaveBeenCalledWith(
      '/api/v1/accounts/9/attachments/77/preview',
      expect.any(Object)
    );
    expect(
      wrapper.find('[data-testid="pdf-viewer-page-indicator"]').text()
    ).toBe('Стр. 1 из 3');
    expect(wrapper.emitted('loaded')?.[0]?.[0]).toEqual({ numPages: 3 });

    // HIGH-4: Fit-width button uses approved outline/ghost + aria-pressed (never faded)
    const fitWidthBtn = wrapper.find('[data-testid="pdf-viewer-fit-width"]');
    expect(fitWidthBtn.attributes('aria-pressed')).toBe('true');
    expect(fitWidthBtn.classes().join(' ')).not.toContain('bg-n-slate-9/10');

    // HIGH-3: Zoom layout uses w-max min-w-full and mx-auto on slots (no left-edge clip)
    const pagesContainer = wrapper.find('[data-testid="pdf-viewer-pages"]');
    expect(pagesContainer.classes()).toContain('w-max');
    expect(pagesContainer.classes()).toContain('min-w-full');
    expect(pagesContainer.classes()).not.toContain('items-center');
    const firstSlot = wrapper.find('[data-pdf-page="1"]');
    expect(firstSlot.classes()).toContain('mx-auto');
    expect(firstSlot.find('canvas').classes()).not.toContain('max-w-full');

    await wrapper.find('[data-testid="pdf-viewer-next"]').trigger('click');
    await flushPromises();
    expect(
      wrapper.find('[data-testid="pdf-viewer-page-indicator"]').text()
    ).toBe('Стр. 2 из 3');

    await wrapper.find('[data-testid="pdf-viewer-prev"]').trigger('click');
    await flushPromises();
    expect(
      wrapper.find('[data-testid="pdf-viewer-page-indicator"]').text()
    ).toBe('Стр. 1 из 3');

    const initialZoomText = wrapper
      .find('[data-testid="pdf-viewer-zoom-level"]')
      .text();
    await wrapper.find('[data-testid="pdf-viewer-zoom-in"]').trigger('click');
    await flushPromises();
    expect(
      wrapper.find('[data-testid="pdf-viewer-zoom-level"]').text()
    ).not.toBe(initialZoomText);
    expect(fitWidthBtn.attributes('aria-pressed')).toBe('false');

    await fitWidthBtn.trigger('click');
    await flushPromises();
    expect(wrapper.find('[data-testid="pdf-viewer-zoom-level"]').text()).toBe(
      initialZoomText
    );
    expect(fitWidthBtn.attributes('aria-pressed')).toBe('true');

    await wrapper.find('[data-testid="pdf-viewer-close"]').trigger('click');
    await flushPromises();

    expect(wrapper.emitted('close')).toHaveLength(1);
    expect(mockDoc.destroy).toHaveBeenCalledTimes(1);
  });

  it('closes on Escape key and destroys PDFDocumentProxy safely on rapid close', async () => {
    let resolveDoc;
    const deferredDoc = new Promise(resolve => {
      resolveDoc = resolve;
    });
    const mockDoc = createMockPdfDoc(2);

    fetchPdfBytesMock.mockResolvedValue(new Uint8Array([37, 80, 68, 70]));
    loadPdfJsMock.mockResolvedValue({
      getDocument: vi.fn(() => ({
        promise: deferredDoc,
        destroy: vi.fn(),
      })),
    });

    const wrapper = mountModal();
    await flushPromises();

    document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }));
    await flushPromises();

    expect(wrapper.emitted('close')).toHaveLength(1);

    resolveDoc(mockDoc);
    await flushPromises();

    expect(mockDoc.destroy).toHaveBeenCalledTimes(1);
  });

  it('shows error banner on load failure, password banner on PasswordException, and 413 banner on Payload Too Large', async () => {
    fetchPdfBytesMock.mockRejectedValueOnce(new Error('Network failure'));

    const wrapper = mountModal();
    await flushPromises();

    expect(wrapper.find('[data-testid="pdf-viewer-error"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-testid="pdf-viewer-retry"]').exists()).toBe(
      true
    );
    expect(wrapper.text()).toContain('CONVERSATION.PDF_VIEWER.LOAD_ERROR');

    // HIGH-1: 413 Payload Too Large shows dedicated message + download action without Retry
    const tooLargeErr = new Error('Payload Too Large');
    tooLargeErr.status = 413;
    fetchPdfBytesMock.mockRejectedValueOnce(tooLargeErr);

    await wrapper.find('[data-testid="pdf-viewer-retry"]').trigger('click');
    await flushPromises();

    expect(wrapper.text()).toContain('CONVERSATION.PDF_VIEWER.TOO_LARGE_ERROR');
    expect(wrapper.find('[data-testid="pdf-viewer-retry"]').exists()).toBe(
      false
    );

    // Password-protected error
    const passwordErr = new Error('Encrypted');
    passwordErr.name = 'PasswordException';
    fetchPdfBytesMock.mockResolvedValueOnce(new Uint8Array([37, 80, 68, 70]));
    loadPdfJsMock.mockResolvedValueOnce({
      getDocument: vi.fn(() => ({
        promise: Promise.reject(passwordErr),
        destroy: vi.fn(),
      })),
    });

    await wrapper.setProps({
      attachment: {
        id: 78,
        accountId: 9,
        fileType: 'file',
        extension: 'pdf',
        contentType: 'application/pdf',
        fileSize: 204800,
        dataUrl: 'https://app.test/rails/active_storage/blobs/protected.pdf',
      },
    });
    await flushPromises();

    expect(wrapper.text()).toContain(
      'CONVERSATION.PDF_VIEWER.PASSWORD_PROTECTED_ERROR'
    );
    expect(wrapper.find('[data-testid="pdf-viewer-retry"]').exists()).toBe(
      false
    );
  });

  it('evicts distant canvases even for <=12 page PDFs and zeroes canvases on zoom change (HIGH-3)', async () => {
    const mockDoc = createMockPdfDoc(6);
    fetchPdfBytesMock.mockResolvedValue(new Uint8Array([37, 80, 68, 70]));
    loadPdfJsMock.mockResolvedValue({
      getDocument: vi.fn(() => ({
        promise: Promise.resolve(mockDoc),
        destroy: vi.fn(),
      })),
    });

    const wrapper = mountModal();
    await flushPromises();

    const page1Canvas = wrapper.find('[data-pdf-page="1"] canvas').element;
    expect(page1Canvas.width).toBeGreaterThan(0);

    // Navigate to page 5 (distance from page 1 is 4 > MAX_RENDER_DISTANCE=2)
    await wrapper.find('[data-testid="pdf-viewer-next"]').trigger('click');
    await wrapper.find('[data-testid="pdf-viewer-next"]').trigger('click');
    await wrapper.find('[data-testid="pdf-viewer-next"]').trigger('click');
    await wrapper.find('[data-testid="pdf-viewer-next"]').trigger('click');
    await flushPromises();

    expect(page1Canvas.width).toBe(0);
    expect(page1Canvas.height).toBe(0);

    // Zoom change zeroes previously rendered off-screen canvases too
    const page2Canvas = wrapper.find('[data-pdf-page="2"] canvas').element;
    page2Canvas.width = 500;
    page2Canvas.height = 700;
    await wrapper.find('[data-testid="pdf-viewer-zoom-in"]').trigger('click');
    await flushPromises();
    expect(page2Canvas.width).toBe(0);
    expect(page2Canvas.height).toBe(0);
  });

  it('preserves independent aspect ratios for landscape pages mixed with portrait pages (HIGH-3)', async () => {
    const mockDoc = createMockPdfDoc(2, {
      1: { width: 600, height: 800 },
      2: { width: 900, height: 500 },
    });
    fetchPdfBytesMock.mockResolvedValue(new Uint8Array([37, 80, 68, 70]));
    loadPdfJsMock.mockResolvedValue({
      getDocument: vi.fn(() => ({
        promise: Promise.resolve(mockDoc),
        destroy: vi.fn(),
      })),
    });

    const wrapper = mountModal();
    await flushPromises();

    const slot1 = wrapper.find('[data-pdf-page="1"]').element;
    const slot2 = wrapper.find('[data-pdf-page="2"]').element;

    const w1 = parseInt(slot1.style.width, 10);
    const h1 = parseInt(slot1.style.height, 10);
    const w2 = parseInt(slot2.style.width, 10);
    const h2 = parseInt(slot2.style.height, 10);

    expect(h1).toBeGreaterThan(w1); // portrait
    expect(w2).toBeGreaterThan(h2); // landscape
  });

  it('prevents duplicate parallel render of page 1 with IntersectionObserver and shows page error state with retry (MEDIUM-5)', async () => {
    let ioCallback = null;
    class MockIO {
      constructor(cb) {
        ioCallback = cb;
      }

      observe = vi.fn(el => {
        if (el.dataset.pdfPage === '1') {
          Promise.resolve().then(() => {
            ioCallback?.([{ target: el, isIntersecting: true }]);
          });
        }
      });

      disconnect = vi.fn();
    }
    vi.stubGlobal('IntersectionObserver', MockIO);

    const mockDoc = createMockPdfDoc(2);
    fetchPdfBytesMock.mockResolvedValue(new Uint8Array([37, 80, 68, 70]));
    loadPdfJsMock.mockResolvedValue({
      getDocument: vi.fn(() => ({
        promise: Promise.resolve(mockDoc),
        destroy: vi.fn(),
      })),
    });

    // First render of page 1 fails with non-cancel error; retry succeeds
    renderPdfPageToCanvasMock
      .mockReturnValueOnce({
        promise: Promise.reject(new Error('GPU error')),
        cancel: vi.fn(),
      })
      .mockReturnValueOnce({
        promise: Promise.resolve(),
        cancel: vi.fn(),
      });

    const wrapper = mountModal();
    await flushPromises();

    // Must only have rendered page 1 ONCE (no duplicate parallel render)
    const page1Slot = wrapper.find('[data-pdf-page="1"]');
    expect(renderPdfPageToCanvasMock).toHaveBeenCalledTimes(1);
    expect(page1Slot.find('[data-testid="pdf-page-error"]').exists()).toBe(
      true
    );
    expect(page1Slot.find('[data-testid="pdf-page-spinner"]').exists()).toBe(
      false
    );

    await page1Slot.find('[data-testid="pdf-page-retry"]').trigger('click');
    await flushPromises();

    expect(renderPdfPageToCanvasMock).toHaveBeenCalledTimes(2);
    expect(wrapper.find('[data-testid="pdf-page-error"]').exists()).toBe(false);
  });

  it('closes on backdrop click, ignores clicks on page cards, and locks/restores background scroll (MEDIUM-6)', async () => {
    document.body.style.overflow = 'auto';
    document.documentElement.style.overflow = 'scroll';

    const mockDoc = createMockPdfDoc(2);
    fetchPdfBytesMock.mockResolvedValue(new Uint8Array([37, 80, 68, 70]));
    loadPdfJsMock.mockResolvedValue({
      getDocument: vi.fn(() => ({
        promise: Promise.resolve(mockDoc),
        destroy: vi.fn(),
      })),
    });

    const wrapper = mountModal();
    await flushPromises();

    expect(document.body.style.overflow).toBe('hidden');
    expect(document.documentElement.style.overflow).toBe('hidden');

    // Clicking a PDF page slot must NOT close modal
    await wrapper.find('[data-pdf-page="1"]').trigger('click');
    expect(wrapper.emitted('close')).toBeUndefined();

    // Clicking empty backdrop closes modal and restores scroll styles
    await wrapper.find('[data-testid="pdf-viewer-backdrop"]').trigger('click');
    await flushPromises();

    expect(wrapper.emitted('close')).toHaveLength(1);
    expect(document.body.style.overflow).toBe('auto');
    expect(document.documentElement.style.overflow).toBe('scroll');
  });

  it('watches snake_case data_url changes and does not hijack Ctrl/Cmd zoom hotkeys (LOW-9)', async () => {
    const mockDoc = createMockPdfDoc(2);
    fetchPdfBytesMock.mockResolvedValue(new Uint8Array([37, 80, 68, 70]));
    loadPdfJsMock.mockResolvedValue({
      getDocument: vi.fn(() => ({
        promise: Promise.resolve(mockDoc),
        destroy: vi.fn(),
      })),
    });

    const wrapper = mountModal({
      attachment: {
        file_type: 'file',
        extension: 'pdf',
        content_type: 'application/pdf',
        data_url: '/rails/active_storage/blobs/v1.pdf',
      },
    });
    await flushPromises();

    expect(fetchPdfBytesMock).toHaveBeenCalledTimes(1);

    // Ctrl/Cmd + '+' / '-' / '0' must NOT change viewer zoom or call preventDefault
    const initialZoom = wrapper
      .find('[data-testid="pdf-viewer-zoom-level"]')
      .text();
    const ctrlPlus = new KeyboardEvent('keydown', {
      key: '+',
      ctrlKey: true,
      cancelable: true,
    });
    const cmdMinus = new KeyboardEvent('keydown', {
      key: '-',
      metaKey: true,
      cancelable: true,
    });
    const ctrlZero = new KeyboardEvent('keydown', {
      key: '0',
      ctrlKey: true,
      cancelable: true,
    });
    document.dispatchEvent(ctrlPlus);
    document.dispatchEvent(cmdMinus);
    document.dispatchEvent(ctrlZero);
    await flushPromises();

    expect(ctrlPlus.defaultPrevented).toBe(false);
    expect(cmdMinus.defaultPrevented).toBe(false);
    expect(ctrlZero.defaultPrevented).toBe(false);
    expect(wrapper.find('[data-testid="pdf-viewer-zoom-level"]').text()).toBe(
      initialZoom
    );

    // Updating snake_case data_url triggers reload
    await wrapper.setProps({
      attachment: {
        file_type: 'file',
        extension: 'pdf',
        content_type: 'application/pdf',
        data_url: '/rails/active_storage/blobs/v2.pdf',
      },
    });
    await flushPromises();

    expect(fetchPdfBytesMock).toHaveBeenCalledTimes(2);
  });

  it('cancels stale render task cleanly without clobbering newer active render task on rapid zoom (MEDIUM-5)', async () => {
    let rejectFirstRender;
    const firstCancel = vi.fn(() => {
      const err = new Error('Cancelled');
      err.name = 'RenderingCancelledException';
      rejectFirstRender(err);
    });
    const firstPromise = new Promise((_, reject) => {
      rejectFirstRender = reject;
    });

    const secondCancel = vi.fn();
    let resolveSecondRender;
    const secondPromise = new Promise(resolve => {
      resolveSecondRender = resolve;
    });

    renderPdfPageToCanvasMock
      .mockReturnValueOnce({
        promise: firstPromise,
        cancel: firstCancel,
      })
      .mockReturnValueOnce({
        promise: secondPromise,
        cancel: secondCancel,
      });

    const mockDoc = createMockPdfDoc(1);
    fetchPdfBytesMock.mockResolvedValue(new Uint8Array([37, 80, 68, 70]));
    loadPdfJsMock.mockResolvedValue({
      getDocument: vi.fn(() => ({
        promise: Promise.resolve(mockDoc),
        destroy: vi.fn(),
      })),
    });

    const wrapper = mountModal();
    await flushPromises();

    expect(renderPdfPageToCanvasMock).toHaveBeenCalledTimes(1);

    // Trigger rapid zoom while first render is still pending
    await wrapper.find('[data-testid="pdf-viewer-zoom-in"]').trigger('click');
    await flushPromises();

    expect(firstCancel).toHaveBeenCalledTimes(1);
    expect(renderPdfPageToCanvasMock).toHaveBeenCalledTimes(2);
    expect(wrapper.find('[data-testid="pdf-page-error"]').exists()).toBe(false);

    // Closing now must cancel the second active render task (proving first's finally did not delete it)
    await wrapper.find('[data-testid="pdf-viewer-close"]').trigger('click');
    expect(secondCancel).toHaveBeenCalledTimes(1);
    resolveSecondRender();
    await flushPromises();
  });

  it('selects last page at scroll bottom, page 1 at scroll top, and protects programmatic goToPage from intermediate scroll rollback (BUG-1)', async () => {
    const mockDoc = createMockPdfDoc(3, {
      1: { width: 612, height: 792 },
      2: { width: 792, height: 612 },
      3: { width: 612, height: 792 },
    });
    fetchPdfBytesMock.mockResolvedValue(new Uint8Array([37, 80, 68, 70]));
    loadPdfJsMock.mockResolvedValue({
      getDocument: vi.fn(() => ({
        promise: Promise.resolve(mockDoc),
        destroy: vi.fn(),
      })),
    });

    const wrapper = mountModal();
    await flushPromises();

    const backdrop = wrapper.find('[data-testid="pdf-viewer-backdrop"]');
    const mainEl = backdrop.element;
    const page1El = wrapper.find('[data-pdf-page="1"]').element;
    const page2El = wrapper.find('[data-pdf-page="2"]').element;
    const page3El = wrapper.find('[data-pdf-page="3"]').element;

    // Simulate mobile 390x844 geometry where page 2 is closer to focusY even at maxScrollTop
    let mockScrollTop = 0;
    Object.defineProperty(mainEl, 'clientHeight', {
      configurable: true,
      value: 699,
    });
    Object.defineProperty(mainEl, 'scrollHeight', {
      configurable: true,
      value: 1262,
    });
    Object.defineProperty(mainEl, 'scrollTop', {
      configurable: true,
      get: () => mockScrollTop,
      set: v => {
        mockScrollTop = v;
      },
    });
    mainEl.getBoundingClientRect = () => ({ top: 56, height: 699 });
    // At bottom, page 2 center=124 (dist to focusY=266 is 142) vs page 3 center=523 (dist=257)
    page1El.getBoundingClientRect = () => ({ top: -450, height: 432 });
    page2El.getBoundingClientRect = () => ({ top: -43, height: 334 });
    page3El.getBoundingClientRect = () => ({ top: 307, height: 432 });

    // Programmatic Next 1 -> 2 -> 3 must NOT roll back during intermediate scroll events
    await wrapper.find('[data-testid="pdf-viewer-next"]').trigger('click');
    mockScrollTop = 1; // intermediate scroll near top during smooth scrollIntoView
    await backdrop.trigger('scroll');
    expect(
      wrapper.find('[data-testid="pdf-viewer-page-indicator"]').text()
    ).toBe('Стр. 2 из 3');

    await wrapper.find('[data-testid="pdf-viewer-next"]').trigger('click');
    mockScrollTop = 500; // intermediate scroll before reaching maxScrollTop
    await backdrop.trigger('scroll');
    expect(
      wrapper.find('[data-testid="pdf-viewer-page-indicator"]').text()
    ).toBe('Стр. 3 из 3');
    expect(
      wrapper.find('[data-testid="pdf-viewer-next"]').attributes('disabled')
    ).toBeDefined();

    // After scrollend at maxScrollTop, scroll event keeps last page (boundary guard)
    mockScrollTop = 563; // 563 + 699 === 1262 (scrollHeight)
    await backdrop.trigger('scrollend');
    await backdrop.trigger('scroll');
    expect(
      wrapper.find('[data-testid="pdf-viewer-page-indicator"]').text()
    ).toBe('Стр. 3 из 3');
    expect(
      wrapper.find('[data-testid="pdf-viewer-next"]').attributes('disabled')
    ).toBeDefined();

    // Prev 3 -> 2 -> 1 stays protected during smooth scroll
    await wrapper.find('[data-testid="pdf-viewer-prev"]').trigger('click');
    mockScrollTop = 562; // still near bottom during smooth scroll up
    await backdrop.trigger('scroll');
    expect(
      wrapper.find('[data-testid="pdf-viewer-page-indicator"]').text()
    ).toBe('Стр. 2 из 3');

    // User wheel cancels programmatic lock and manual scroll to top selects page 1
    await backdrop.trigger('wheel');
    mockScrollTop = 0;
    await backdrop.trigger('scroll');
    expect(
      wrapper.find('[data-testid="pdf-viewer-page-indicator"]').text()
    ).toBe('Стр. 1 из 3');
    expect(
      wrapper.find('[data-testid="pdf-viewer-prev"]').attributes('disabled')
    ).toBeDefined();

    // Manual scroll all the way to bottom reaches last page cleanly
    mockScrollTop = 561; // within 2px threshold of 1262 - 699 = 563
    await backdrop.trigger('scroll');
    expect(
      wrapper.find('[data-testid="pdf-viewer-page-indicator"]').text()
    ).toBe('Стр. 3 из 3');
  });

  it('fits every page of a mixed portrait+landscape PDF within viewport width on desktop and mobile without overflow or re-render on scroll (BUG-2)', async () => {
    let resizeCallback = null;
    const MockRO = vi.fn().mockImplementation(cb => {
      resizeCallback = cb;
      return {
        observe: vi.fn(),
        disconnect: vi.fn(),
      };
    });
    vi.stubGlobal('ResizeObserver', MockRO);

    const mockDoc = createMockPdfDoc(3, {
      1: { width: 612, height: 792 },
      2: { width: 792, height: 612 },
      3: { width: 612, height: 792 },
    });
    fetchPdfBytesMock.mockResolvedValue(new Uint8Array([37, 80, 68, 70]));
    loadPdfJsMock.mockResolvedValue({
      getDocument: vi.fn(() => ({
        promise: Promise.resolve(mockDoc),
        destroy: vi.fn(),
      })),
    });

    const wrapper = mountModal();
    await flushPromises();

    // Desktop 1440px (px-6 = 48px => inner content width 1392px)
    resizeCallback([{ contentRect: { width: 1392 } }]);
    await flushPromises();
    // Navigate to page 3 so all 3 pages render and populate pageDimensions
    await wrapper.find('[data-testid="pdf-viewer-next"]').trigger('click');
    await flushPromises();
    await wrapper.find('[data-testid="pdf-viewer-next"]').trigger('click');
    await flushPromises();

    const getSlotWidth = pageNum =>
      Number.parseInt(
        wrapper.find(`[data-pdf-page="${pageNum}"]`).element.style.width,
        10
      );

    expect(getSlotWidth(1)).toBeLessThanOrEqual(1360);
    expect(getSlotWidth(2)).toBeLessThanOrEqual(1360);
    expect(getSlotWidth(3)).toBeLessThanOrEqual(1360);
    // Portrait and landscape fit cleanly to the same available width (no 1807px expansion)
    expect(Math.abs(getSlotWidth(1) - getSlotWidth(2))).toBeLessThanOrEqual(2);

    // Mobile 390px (px-3 = 24px => inner content width 366px, availableFitWidth = 334px)
    resizeCallback([{ contentRect: { width: 366 } }]);
    await flushPromises();
    await wrapper.find('[data-testid="pdf-viewer-prev"]').trigger('click');
    await flushPromises();
    await wrapper.find('[data-testid="pdf-viewer-prev"]').trigger('click');
    await flushPromises();

    expect(getSlotWidth(1)).toBeLessThanOrEqual(334);
    expect(getSlotWidth(2)).toBeLessThanOrEqual(334);
    expect(getSlotWidth(3)).toBeLessThanOrEqual(334);
    // Landscape page 2 must NOT clamp to 0.5 (396px > 366px)
    expect(getSlotWidth(2)).toBeLessThan(366);

    // Manual zoom switches to uniform scale and fit-width resets scrollLeft to 0
    const mainEl = wrapper.find('[data-testid="pdf-viewer-backdrop"]').element;
    mainEl.scrollLeft = 120;
    await wrapper.find('[data-testid="pdf-viewer-zoom-in"]').trigger('click');
    await flushPromises();
    expect(getSlotWidth(2)).toBeGreaterThan(getSlotWidth(1));

    await wrapper.find('[data-testid="pdf-viewer-fit-width"]').trigger('click');
    await flushPromises();
    expect(mainEl.scrollLeft).toBe(0);
    expect(getSlotWidth(2)).toBeLessThanOrEqual(334);
  });

  it('sets initial autofocus on Close button and restricts header tooltips to hover-only triggers (LOW)', async () => {
    const tooltipBindings = new Map();
    const mockDoc = createMockPdfDoc(1);
    fetchPdfBytesMock.mockResolvedValue(new Uint8Array([37, 80, 68, 70]));
    loadPdfJsMock.mockResolvedValue({
      getDocument: vi.fn(() => ({
        promise: Promise.resolve(mockDoc),
        destroy: vi.fn(),
      })),
    });

    const wrapper = mount(PdfViewerModal, {
      props: {
        show: true,
        attachment: {
          id: 77,
          accountId: 9,
          fileType: 'file',
          extension: 'pdf',
          contentType: 'application/pdf',
          fileSize: 204800,
          dataUrl: 'https://app.test/rails/active_storage/blobs/agreement.pdf',
        },
      },
      global: {
        directives: {
          tooltip: {
            mounted(el, binding) {
              tooltipBindings.set(el.dataset.testid, binding.value);
            },
          },
        },
        stubs: {
          TeleportWithDirection: { template: '<div><slot /></div>' },
          'woot-modal': {
            props: ['show'],
            emits: ['close', 'update:show'],
            template: '<div v-if="show"><slot /></div>',
          },
          FileIcon: true,
          Icon: true,
          Spinner: true,
        },
      },
    });
    await flushPromises();

    const closeBtn = wrapper.find('[data-testid="pdf-viewer-close"]');
    const downloadBtn = wrapper.find('[data-testid="pdf-viewer-download"]');

    expect(closeBtn.attributes('autofocus')).toBeDefined();
    expect(downloadBtn.attributes('autofocus')).toBeUndefined();
    expect(tooltipBindings.get('pdf-viewer-download')).toEqual(
      expect.objectContaining({ triggers: ['hover'] })
    );
    expect(tooltipBindings.get('pdf-viewer-close')).toEqual(
      expect.objectContaining({ triggers: ['hover'] })
    );
  });
});
