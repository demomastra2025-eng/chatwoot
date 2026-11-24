# frozen_string_literal: true

class Integrations::Facebook::MessageCreator
  attr_reader :response

  def initialize(response)
    @response = response
  end

  def perform
    if reaction_event?
      process_reaction
      return
    end

    if agent_message_via_echo?
      create_agent_message
    else
      create_contact_message
    end
  end

  private

  def reaction_event?
    response.is_a?(Integrations::Facebook::MessageParser) && response.reaction.present?
  end

  def process_reaction
    page_ids = [response.recipient_id, response.sender_id].compact.uniq
    Channel::FacebookPage.where(page_id: page_ids).find_each do |page|
      ::Meta::MessageReactionService.new(
        inbox: page.inbox,
        messaging: response.raw_messaging,
        channel_identifier: page.page_id
      ).perform
    end
  end

  def agent_message_via_echo?
    # TODO : check and remove send_from_chatwoot_app if not working
    response.echo? && !response.sent_from_chatwoot_app?
    # this means that it is an agent message from page, but not sent from chatwoot.
    # User can send from fb page directly on mobile / web messenger, so this case should be handled as agent message
  end

  def create_agent_message
    Channel::FacebookPage.where(page_id: response.sender_id).each do |page|
      mb = Messages::Facebook::MessageBuilder.new(response, page.inbox, outgoing_echo: true)
      mb.perform
    end
  end

  def create_contact_message
    Channel::FacebookPage.where(page_id: response.recipient_id).each do |page|
      mb = Messages::Facebook::MessageBuilder.new(response, page.inbox)
      mb.perform
    end
  end
end
