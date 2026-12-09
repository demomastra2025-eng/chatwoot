class Instagram::BaseSendService < Base::SendOnChannelService
  pattr_initialize [:message!]

  private

  delegate :additional_attributes, to: :contact

  def perform_reply
    if quick_replies.present? && !Conversations::MessageWindowService.new(conversation).within_24_hour_window?
      return Messages::StatusUpdateService.new(message, 'failed', 'Instagram quick replies require an open 24-hour messaging window').perform
    end

    send_attachments if message.attachments.present?
    send_content if message.content.present?
  rescue StandardError => e
    handle_error(e)
  end

  def send_attachments
    message.attachments.each do |attachment|
      send_message(attachment_message_params(attachment))
    end
  end

  def send_content
    send_message(message_params)
  end

  def handle_error(error)
    ChatwootExceptionTracker.new(error, account: message.account, user: message.sender).capture_exception
  end

  def message_params
    params = {
      recipient: { id: contact.get_source_id(inbox.id) },
      message: {
        text: message.outgoing_content
      }
    }

    return merge_human_agent_tag(params) if quick_replies.empty?

    params[:message][:quick_replies] = quick_replies
    params
  end

  def quick_replies
    return [] unless message.input_select? && message.content.present?

    @quick_replies ||= Array(message.items).filter_map { |item| quick_reply(item) }.first(13)
  end

  def quick_reply(item)
    title = item['title'] if item.is_a?(Hash)
    return unless title.is_a?(String) && title.present?

    { content_type: 'text', title: title, payload: title }
  end

  def message_request_options(payload, query)
    return { body: payload, query: query } if payload.dig(:message, :quick_replies).blank?

    { body: payload.to_json, headers: { 'Content-Type' => 'application/json' }, query: query }
  end

  def attachment_message_params(attachment)
    params = {
      recipient: { id: contact.get_source_id(inbox.id) },
      message: {
        attachment: {
          type: attachment_type(attachment),
          payload: {
            url: attachment.download_url
          }
        }
      }
    }

    merge_human_agent_tag(params)
  end

  def process_response(response, message_content)
    parsed_response = response.parsed_response
    if response.success? && parsed_response['error'].blank?
      message.update!(source_id: parsed_response['message_id'])
      parsed_response
    else
      external_error = external_error(parsed_response)
      Rails.logger.error("Instagram response: #{external_error} : #{message_content}")
      Messages::StatusUpdateService.new(message, 'failed', external_error).perform
      nil
    end
  end

  def external_error(response)
    error_message = response.dig('error', 'message')
    error_code = response.dig('error', 'code')

    Meta::AuthorizationErrorHandler.handle(channel: channel, payload: response)

    "#{error_code} - #{error_message}"
  end

  def attachment_type(attachment)
    return attachment.file_type if %w[image audio video file].include? attachment.file_type

    'file'
  end

  # Methods to be implemented by child classes
  def send_message(message_content)
    raise NotImplementedError, 'Subclasses must implement send_message'
  end

  def merge_human_agent_tag(params)
    raise NotImplementedError, 'Subclasses must implement merge_human_agent_tag'
  end
end
