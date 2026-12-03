# frozen_string_literal: true

class Api::V1::Accounts::AttachmentsController < Api::V1::Accounts::BaseController
  ALLOWED_PDF_CONTENT_TYPES = %w[application/pdf application/x-pdf].freeze
  BINARY_FALLBACK_CONTENT_TYPES = %w[application/octet-stream binary/octet-stream].freeze
  PDF_MAGIC_REGEX = /\A(?:\xEF\xBB\xBF)?[\r\n\t ]*%PDF-\d+\.\d+/n
  PDF_MAGIC_SCAN_BYTES = 64
  MAX_PREVIEW_BYTES = 50.megabytes

  def preview
    attachment = find_authorized_attachment
    return head :not_found unless attachment

    error_status = pdf_preview_error_status(attachment)
    return head error_status if error_status

    stream_inline_pdf(attachment.file.blob)
  rescue ActiveStorage::FileNotFoundError
    head :not_found
  end

  private

  def find_authorized_attachment
    attachment = Current.account.attachments.includes(:message, file_attachment: :blob).find(params[:id])
    message = attachment.message
    return nil if message.blank? || message.content_attributes.to_h['deleted'].present?

    conversation = message.conversation
    return nil unless conversation

    authorize conversation, :show?
    attachment
  end

  def pdf_preview_error_status(attachment)
    return :not_found if attachment.file_purged? || !attachment.file.attached?
    return :unsupported_media_type unless previewable_pdf?(attachment)

    blob = attachment.file.blob
    return :unprocessable_content if blob.byte_size.to_i <= 0
    return :payload_too_large if blob.byte_size.to_i > MAX_PREVIEW_BYTES
    return :unsupported_media_type unless valid_pdf_signature?(blob)

    nil
  end

  def previewable_pdf?(attachment)
    return false unless attachment.file?

    content_type = normalized_content_type(attachment.file.blob.content_type)
    return true if ALLOWED_PDF_CONTENT_TYPES.include?(content_type)

    attached_extension(attachment) == 'pdf' && BINARY_FALLBACK_CONTENT_TYPES.include?(content_type)
  end

  def normalized_content_type(content_type)
    content_type.to_s.split(';').first.to_s.strip.downcase
  end

  def attached_extension(attachment)
    (attachment.extension.presence || File.extname(attachment.file.filename.to_s).delete_prefix('.')).to_s.downcase
  end

  def valid_pdf_signature?(blob)
    last_byte = [blob.byte_size - 1, PDF_MAGIC_SCAN_BYTES - 1].min
    header = blob.download_chunk(0..last_byte).to_s.b
    header.match?(PDF_MAGIC_REGEX)
  end

  def stream_inline_pdf(blob)
    apply_pdf_preview_headers(blob)
    self.status = :ok
    self.response_body = Enumerator.new do |yielder|
      blob.download { |chunk| yielder << chunk }
    end
  end

  def apply_pdf_preview_headers(blob)
    self.content_type = 'application/pdf'
    response.headers.merge!(
      'Content-Disposition' => ActionDispatch::Http::ContentDisposition.format(
        disposition: 'inline',
        filename: blob.filename.sanitized
      ),
      'Content-Length' => blob.byte_size.to_s,
      'ETag' => preview_etag(blob),
      'Last-Modified' => (blob.created_at || Time.current).httpdate,
      'X-Content-Type-Options' => 'nosniff',
      'Cache-Control' => 'private, max-age=300',
      'Content-Security-Policy' => "default-src 'none'; sandbox"
    )
  end

  def preview_etag(blob)
    token = blob.checksum.presence || Digest::SHA256.hexdigest("#{blob.key}:#{blob.byte_size}")
    %("#{token}")
  end
end
