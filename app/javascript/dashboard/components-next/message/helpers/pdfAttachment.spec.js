import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  MAX_CANVAS_DIMENSION,
  MAX_CANVAS_PIXELS,
  MAX_PDF_PREVIEW_BYTES,
  canLazyPreviewPdf,
  fetchPdfBytes,
  formatPdfFileSize,
  getAttachmentExtension,
  getAttachmentFileName,
  isPayloadTooLargeError,
  isPdfAttachment,
  renderPdfPageToCanvas,
  resolvePdfPreviewUrl,
} from './pdfAttachment';

describe('pdfAttachment helpers', () => {
  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
    delete window.axios;
    delete window.chatwootConfig;
    window.history.replaceState({}, '', '/');
  });

  describe('isPdfAttachment', () => {
    it('detects PDFs by content type and by .pdf extension with octet-stream', () => {
      expect(
        isPdfAttachment({
          fileType: 'file',
          contentType: 'application/pdf',
          dataUrl: 'https://app.test/rails/active_storage/blobs/doc',
        })
      ).toBe(true);

      expect(
        isPdfAttachment({
          fileType: 'file',
          contentType: 'application/octet-stream',
          extension: 'pdf',
          dataUrl: 'https://app.test/rails/active_storage/blobs/scan.pdf',
        })
      ).toBe(true);

      expect(
        isPdfAttachment({
          file_type: 'file',
          data_url: 'https://app.test/rails/active_storage/blobs/invoice.PDF',
        })
      ).toBe(true);
    });

    it('rejects non-PDF files and spoofed HTML with .pdf extension', () => {
      expect(
        isPdfAttachment({
          fileType: 'file',
          extension: 'docx',
          contentType:
            'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
          dataUrl: 'https://app.test/doc.docx',
        })
      ).toBe(false);

      expect(
        isPdfAttachment({
          fileType: 'file',
          extension: 'xlsx',
          contentType:
            'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
          dataUrl: 'https://app.test/table.xlsx',
        })
      ).toBe(false);

      expect(
        isPdfAttachment({
          fileType: 'file',
          extension: 'zip',
          contentType: 'application/zip',
          dataUrl: 'https://app.test/archive.zip',
        })
      ).toBe(false);

      expect(
        isPdfAttachment({
          fileType: 'file',
          extension: 'pdf',
          contentType: 'text/html',
          dataUrl: 'https://app.test/fake.pdf',
        })
      ).toBe(false);

      expect(
        isPdfAttachment({
          fileType: 'image',
          contentType: 'image/png',
          dataUrl: 'https://app.test/photo.png',
        })
      ).toBe(false);
    });
  });

  describe('canLazyPreviewPdf', () => {
    it('allows preview only for PDFs with known size up to 10 MB', () => {
      const basePdf = {
        fileType: 'file',
        contentType: 'application/pdf',
        dataUrl: 'https://app.test/doc.pdf',
      };

      expect(
        canLazyPreviewPdf({ ...basePdf, fileSize: MAX_PDF_PREVIEW_BYTES })
      ).toBe(true);
      expect(
        canLazyPreviewPdf({ ...basePdf, fileSize: MAX_PDF_PREVIEW_BYTES + 1 })
      ).toBe(false);
      expect(canLazyPreviewPdf({ ...basePdf, fileSize: null })).toBe(false);
      expect(canLazyPreviewPdf({ ...basePdf, fileSize: 0 })).toBe(false);
      expect(canLazyPreviewPdf(basePdf)).toBe(false);
    });
  });

  describe('formatPdfFileSize', () => {
    it('formats file sizes for RU/KK and EN locales', () => {
      const ruUnits = { B: 'Б', KB: 'КБ', MB: 'МБ', GB: 'ГБ' };
      const enUnits = { B: 'B', KB: 'KB', MB: 'MB', GB: 'GB' };

      expect(
        formatPdfFileSize(Math.round(1.4 * 1024 * 1024), {
          locale: 'ru',
          units: ruUnits,
        })
      ).toBe('1,4 МБ');

      expect(
        formatPdfFileSize(Math.round(1.4 * 1024 * 1024), {
          locale: 'en',
          units: enUnits,
        })
      ).toBe('1.4 MB');

      expect(formatPdfFileSize(0, { locale: 'ru', units: ruUnits })).toBe('');
    });
  });

  describe('filename, extension, and preview URL resolution', () => {
    it('decodes Cyrillic filenames and ignores query strings', () => {
      const attachment = {
        dataUrl:
          'https://app.test/rails/active_storage/blobs/%D0%94%D0%BE%D0%B3%D0%BE%D0%B2%D0%BE%D1%80.pdf?disposition=inline',
      };
      expect(getAttachmentFileName(attachment, 'Document.pdf')).toBe(
        'Договор.pdf'
      );
      expect(getAttachmentExtension(attachment)).toBe('pdf');
    });

    it('uses same-origin account attachment preview endpoint when id and accountId exist', () => {
      expect(
        resolvePdfPreviewUrl({
          id: 42,
          accountId: 7,
          dataUrl: 'https://cdn.example.com/rails/active_storage/blobs/a.pdf',
        })
      ).toBe('/api/v1/accounts/7/attachments/42/preview');
    });

    it('falls back to extractAccountIdFromPath when attachment accountId is missing or empty', () => {
      window.history.replaceState({}, '', '/app/accounts/19/conversations/88');

      expect(
        resolvePdfPreviewUrl({
          id: 42,
          dataUrl: 'https://cdn.example.com/signed.pdf',
        })
      ).toBe('/api/v1/accounts/19/attachments/42/preview');

      expect(
        resolvePdfPreviewUrl(
          {
            id: 42,
            accountId: '',
            account_id: '   ',
            dataUrl: 'https://cdn.example.com/signed.pdf',
          },
          ''
        )
      ).toBe('/api/v1/accounts/19/attachments/42/preview');
    });
  });

  describe('fetchPdfBytes security and error handling', () => {
    it('uses window.axios for same-origin and configured apiHost URLs', async () => {
      const pdfBytes = new Uint8Array([37, 80, 68, 70]).buffer;
      const axiosGet = vi.fn().mockResolvedValue({ data: pdfBytes });
      window.axios = { get: axiosGet };
      window.chatwootConfig = { apiHost: 'https://api.onelink.test' };

      const fetchSpy = vi.fn();
      vi.stubGlobal('fetch', fetchSpy);

      const result1 = await fetchPdfBytes(
        '/api/v1/accounts/1/attachments/2/preview'
      );
      expect(result1).toBeInstanceOf(Uint8Array);
      expect(axiosGet).toHaveBeenCalledTimes(1);
      expect(fetchSpy).not.toHaveBeenCalled();

      const result2 = await fetchPdfBytes(
        'https://api.onelink.test/api/v1/accounts/1/attachments/2/preview'
      );
      expect(result2).toBeInstanceOf(Uint8Array);
      expect(axiosGet).toHaveBeenCalledTimes(2);
      expect(fetchSpy).not.toHaveBeenCalled();
    });

    it('never sends window.axios Devise headers to cross-origin URLs and uses credential-less fetch', async () => {
      const pdfBytes = new Uint8Array([37, 80, 68, 70]).buffer;
      const axiosGet = vi.fn();
      window.axios = { get: axiosGet };
      window.chatwootConfig = { apiHost: 'https://api.onelink.test' };

      const fetchSpy = vi.fn().mockResolvedValue({
        ok: true,
        arrayBuffer: vi.fn().mockResolvedValue(pdfBytes),
      });
      vi.stubGlobal('fetch', fetchSpy);

      const bytes = await fetchPdfBytes(
        'https://s3.external.example/presigned/doc.pdf'
      );
      expect(bytes).toBeInstanceOf(Uint8Array);
      expect(axiosGet).not.toHaveBeenCalled();
      expect(fetchSpy).toHaveBeenCalledWith(
        'https://s3.external.example/presigned/doc.pdf',
        expect.objectContaining({ credentials: 'omit' })
      );
    });

    it('attaches HTTP status code on fetch errors and detects 413 Payload Too Large', async () => {
      const fetchSpy = vi.fn().mockResolvedValue({
        ok: false,
        status: 413,
      });
      vi.stubGlobal('fetch', fetchSpy);

      await expect(
        fetchPdfBytes('/api/v1/accounts/1/attachments/99/preview')
      ).rejects.toSatisfy(error => isPayloadTooLargeError(error));

      expect(isPayloadTooLargeError({ response: { status: 413 } })).toBe(true);
      expect(isPayloadTooLargeError({ response: { status: 500 } })).toBe(false);
    });
  });

  describe('renderPdfPageToCanvas memory cap', () => {
    it('caps canvas pixel area and dimensions for iOS Safari safety at high zoom and DPR', () => {
      const renderMock = vi
        .fn()
        .mockReturnValue({ promise: Promise.resolve() });
      const fakePage = {
        getViewport: ({ scale }) => ({
          width: 612 * scale,
          height: 792 * scale,
        }),
        render: renderMock,
      };
      const fakeCanvas = {
        width: 0,
        height: 0,
        style: {},
        getContext: vi.fn().mockReturnValue({}),
      };

      renderPdfPageToCanvas(fakePage, fakeCanvas, {
        scale: 3,
        devicePixelRatio: 3,
      });

      expect(fakeCanvas.width * fakeCanvas.height).toBeLessThanOrEqual(
        MAX_CANVAS_PIXELS
      );
      expect(fakeCanvas.width).toBeLessThanOrEqual(MAX_CANVAS_DIMENSION);
      expect(fakeCanvas.height).toBeLessThanOrEqual(MAX_CANVAS_DIMENSION);
      expect(fakeCanvas.style.width).toBe('1836px');
      expect(fakeCanvas.style.height).toBe('2376px');
      expect(renderMock).toHaveBeenCalledTimes(1);
    });
  });
});
