module MessageFilterHelpers
  extend ActiveSupport::Concern

  def reportable?
    incoming? || outgoing?
  end

  def webhook_sendable?
    incoming? || outgoing? || template?
  end

  def slack_hook_sendable?
    incoming? || outgoing? || template?
  end

  def notifiable?
    (incoming? || outgoing?) && !private?
  end

  def conversation_transcriptable?
    incoming? || outgoing?
  end

  def email_reply_summarizable?
    incoming? || outgoing? || input_csat?
  end

  def instagram_direct_message?
    return true if inbox&.instagram_direct?
    return false unless inbox&.facebook?

    attributes = conversation&.additional_attributes
    attributes.is_a?(Hash) && attributes['type'] == 'instagram_direct_message' && inbox.instagram?
  end

  def instagram_story_mention?
    inbox.instagram? && try(:content_attributes)[:image_type] == 'story_mention'
  end
end
