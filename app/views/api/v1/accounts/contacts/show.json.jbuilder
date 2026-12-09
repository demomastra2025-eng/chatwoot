json.payload do
  json.partial!(
    'api/v1/models/contact',
    formats: [:json],
    resource: @contact,
    with_contact_inboxes: @include_contact_inboxes,
    contact_channels: @contact_channels_by_contact_id&.fetch(@contact.id, [])
  )
end
