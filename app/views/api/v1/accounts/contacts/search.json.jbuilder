json.meta do
  json.count @contacts_count
  json.current_page @current_page
  json.has_more @has_more
end

json.payload do
  json.array! @contacts do |contact|
    json.partial!(
      'api/v1/models/contact',
      formats: [:json],
      resource: contact,
      with_contact_inboxes: @include_contact_inboxes,
      contact_channels: @contact_channels_by_contact_id&.fetch(contact.id, [])
    )
  end
end
