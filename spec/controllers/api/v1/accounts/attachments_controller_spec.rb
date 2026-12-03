# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Api::V1::Accounts::AttachmentsController', type: :request do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }
  let(:message) { create(:message, account: account, inbox: inbox, conversation: conversation) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent_with_access) do
    user = create(:user, account: account, role: :agent)
    create(:inbox_member, inbox: inbox, user: user)
    user
  end
  let(:agent_without_access) do
    user = create(:user, account: account, role: :agent)
    InboxMember.where(inbox: inbox, user: user).delete_all
    user
  end

  let(:sample_pdf_bytes) { "%PDF-1.4\n1 0 obj\n<<>>\nendobj\n%%EOF\n" }

  def build_file_attachment(filename:, content_type:, bytes:, target_message: message, extension: nil)
    attachment = target_message.attachments.new(
      account_id: target_message.account_id,
      file_type: :file,
      extension: extension
    )
    attachment.file.attach(io: StringIO.new(bytes), filename: filename, content_type: content_type)
    attachment.save!
    attachment
  end

  describe 'GET /api/v1/accounts/:account_id/attachments/:id/preview' do
    let!(:pdf_attachment) do
      build_file_attachment(
        filename: 'contract-2026.pdf',
        content_type: 'application/pdf',
        bytes: sample_pdf_bytes
      )
    end

    it 'returns unauthorized for unauthenticated requests' do
      get "/api/v1/accounts/#{account.id}/attachments/#{pdf_attachment.id}/preview"

      expect(response).to have_http_status(:unauthorized)
    end

    it 'streams a valid PDF inline with strict security headers for authorized agents' do
      get "/api/v1/accounts/#{account.id}/attachments/#{pdf_attachment.id}/preview",
          headers: agent_with_access.create_new_auth_token

      expect(response).to have_http_status(:ok)
      expect(response.headers['Content-Type']).to start_with('application/pdf')
      expect(response.headers['Content-Disposition']).to include('inline', 'contract-2026.pdf')
      expect(response.headers['X-Content-Type-Options']).to eq('nosniff')
      expect(response.headers['Cache-Control']).to include('private')
      expect(response.headers['Content-Security-Policy']).to eq("default-src 'none'; sandbox")
      expect(response.body).to eq(sample_pdf_bytes)
    end

    it 'sets ETag and Last-Modified so Rack::ETag skips buffering and blob downloads exactly once' do
      download_calls = 0
      allow(ActiveStorage::Blob.service).to receive(:download).and_wrap_original do |original, *args, &block|
        download_calls += 1
        original.call(*args, &block)
      end

      get "/api/v1/accounts/#{account.id}/attachments/#{pdf_attachment.id}/preview",
          headers: agent_with_access.create_new_auth_token

      expect(response).to have_http_status(:ok)
      expect(response.headers['ETag']).to eq(%("#{pdf_attachment.file.blob.checksum}"))
      expect(response.headers['Last-Modified']).to eq(pdf_attachment.file.blob.created_at.httpdate)
      expect(response.body).to eq(sample_pdf_bytes)
      expect(download_calls).to eq(1)
    end

    it 'streams a PDF uploaded as application/octet-stream when extension and %PDF- signature match' do
      octet_pdf = build_file_attachment(
        filename: 'scan.pdf',
        content_type: 'application/octet-stream',
        bytes: "\xEF\xBB\xBF#{sample_pdf_bytes}"
      )

      get "/api/v1/accounts/#{account.id}/attachments/#{octet_pdf.id}/preview",
          headers: admin.create_new_auth_token

      expect(response).to have_http_status(:ok)
      expect(response.headers['Content-Type']).to start_with('application/pdf')
      expect(response.headers['Content-Disposition']).to include('inline')
      expect(response.headers['X-Content-Type-Options']).to eq('nosniff')
      expect(response.body.b).to eq("\xEF\xBB\xBF#{sample_pdf_bytes}".b)
    end

    it 'returns payload_too_large when PDF exceeds MAX_PREVIEW_BYTES' do
      pdf_attachment.file.blob.update!(byte_size: Api::V1::Accounts::AttachmentsController::MAX_PREVIEW_BYTES + 1)

      get "/api/v1/accounts/#{account.id}/attachments/#{pdf_attachment.id}/preview",
          headers: admin.create_new_auth_token

      expect(response).to have_http_status(:payload_too_large)
    end

    it 'forbids agents without conversation inbox/team access' do
      get "/api/v1/accounts/#{account.id}/attachments/#{pdf_attachment.id}/preview",
          headers: agent_without_access.create_new_auth_token

      expect(response).to have_http_status(:unauthorized)
    end

    it 'enforces tenant isolation across accounts' do
      other_account = create(:account)
      other_inbox = create(:inbox, account: other_account)
      other_conversation = create(:conversation, account: other_account, inbox: other_inbox)
      other_message = create(:message, account: other_account, inbox: other_inbox, conversation: other_conversation)
      other_pdf = build_file_attachment(
        filename: 'secret.pdf',
        content_type: 'application/pdf',
        bytes: sample_pdf_bytes,
        target_message: other_message
      )

      get "/api/v1/accounts/#{account.id}/attachments/#{other_pdf.id}/preview",
          headers: admin.create_new_auth_token

      expect(response).to have_http_status(:not_found)
    end

    it 'rejects HTML, SVG, XML, DOCX, spoofed PDFs, and HTML/SVG polyglots with 415' do
      html_attachment = build_file_attachment(
        filename: 'evil.html',
        content_type: 'text/html',
        bytes: '<html><script>alert(1)</script></html>'
      )
      svg_attachment = build_file_attachment(
        filename: 'evil.svg',
        content_type: 'image/svg+xml',
        bytes: '<svg xmlns="http://www.w3.org/2000/svg"></svg>'
      )
      docx_attachment = build_file_attachment(
        filename: 'doc.docx',
        content_type: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
        bytes: 'PK\x03\x04fake-docx'
      )
      spoofed_pdf = build_file_attachment(
        filename: 'spoof.pdf',
        content_type: 'application/octet-stream',
        bytes: '<html><script>alert(1)</script></html>'
      )
      html_polyglot = build_file_attachment(
        filename: 'polyglot.pdf',
        content_type: 'application/pdf',
        bytes: '<html><script>alert(1)</script><!-- %PDF-1.4 --></html>'
      )
      svg_polyglot = build_file_attachment(
        filename: 'polyglot-svg.pdf',
        content_type: 'application/pdf',
        bytes: '<svg onload=alert(1)><!-- %PDF-1.4 --></svg>'
      )

      auth_headers = admin.create_new_auth_token
      [html_attachment, svg_attachment, docx_attachment, spoofed_pdf, html_polyglot, svg_polyglot].each do |att|
        get "/api/v1/accounts/#{account.id}/attachments/#{att.id}/preview",
            headers: auth_headers

        expect(response).to have_http_status(:unsupported_media_type),
                            "Expected 415 for #{att.file.filename} (#{att.file.content_type}), got #{response.status}"
      end
    end

    it 'returns not_found for purged attachments' do
      pdf_attachment.update!(meta: { 'file_purged_at' => Time.current.iso8601 })

      get "/api/v1/accounts/#{account.id}/attachments/#{pdf_attachment.id}/preview",
          headers: admin.create_new_auth_token

      expect(response).to have_http_status(:not_found)
    end

    it 'returns not_found for attachments belonging to soft-deleted messages' do
      message.update!(content_attributes: { deleted: true })

      get "/api/v1/accounts/#{account.id}/attachments/#{pdf_attachment.id}/preview",
          headers: admin.create_new_auth_token

      expect(response).to have_http_status(:not_found)
    end
  end
end
