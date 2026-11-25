class Channels::WhatsappWeb::OutgoingEchoJob < ApplicationJob
  queue_as :whatsappweb_echo

  retry_on ActiveRecord::ConnectionTimeoutError, wait: 3.seconds, attempts: 10
  retry_on ActiveRecord::Deadlocked, wait: 2.seconds, attempts: 8

  def perform(channel_id, params = {})
    channel = Channel::WhatsappWeb.find_by(id: channel_id)
    return if channel.blank? || channel.inbox.blank?
    return unless channel.account.active?

    symbolized = params.deep_symbolize_keys
    return route_stale_echo(channel, symbolized) if stale_unpersisted_echo?(channel, symbolized)

    WhatsappWeb::IncomingMessageService.new(
      inbox: channel.inbox,
      params: symbolized,
      outgoing_echo: true
    ).perform
  rescue StandardError => e
    Rails.logger.error("[WHATSAPP WEB] Outgoing echo failed for channel #{channel_id}: #{e.message}")
    raise
  end

  private

  def stale_unpersisted_echo?(channel, params)
    return false if echo_message_persisted?(channel, params)

    stale_echo_timestamp?(channel, params)
  end

  def echo_message_persisted?(channel, params)
    source_id = params.dig(:key, :id).to_s
    source_id.present? && Message.exists?(source_id: source_id, inbox_id: channel.inbox.id)
  end

  def stale_echo_timestamp?(channel, params)
    msg_time = extract_echo_time(params)
    return supplied_echo_timestamp?(params) if msg_time.blank?

    msg_time < WhatsappWeb::IncomingEventService::LIVE_ECHO_MAX_AGE.ago ||
      (channel.created_at.present? && msg_time < channel.created_at.change(usec: 0))
  end

  def route_stale_echo(channel, params)
    msg_time = extract_echo_time(params)
    return if msg_time.blank? || pre_channel_outside_lookback?(channel, msg_time)

    WhatsappWeb::HistoryImportService.new(channel: channel, records: [params]).perform
  end

  def extract_echo_time(params)
    Whatsapp::ProviderTimestamp.time(params[:messageTimestamp]) ||
      Whatsapp::ProviderTimestamp.time(nested_echo_timestamp(params))
  end

  def supplied_echo_timestamp?(params)
    !params[:messageTimestamp].nil? || !nested_echo_timestamp(params).nil?
  end

  def nested_echo_timestamp(params)
    params[:message].is_a?(Hash) ? params[:message][:messageTimestamp] : nil
  end

  def pre_channel_outside_lookback?(channel, msg_time)
    return false if channel.created_at.blank? || msg_time >= channel.created_at.change(usec: 0)
    return true if channel.history_lookback_days.to_i <= 0

    msg_time < (channel.created_at - channel.history_lookback_days.days).change(usec: 0)
  end
end
