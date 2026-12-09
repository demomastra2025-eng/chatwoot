require 'rails_helper'

RSpec.describe Captain::AiAgentProfile do
  let(:account) { create(:account) }
  let(:profile) { described_class.new(account) }

  it 'lends the name of the first enabled role without a custom profile' do
    create(:captain_assistant, account: account, name: 'Старый', active: false, created_at: 3.days.ago)
    create(:captain_assistant, account: account, name: 'Айлин', created_at: 2.days.ago)
    create(:captain_assistant, account: account, name: 'Новый', created_at: 1.day.ago)

    expect(profile.value).to include(display_name: 'Айлин', avatar_url: '', custom_name: false, custom_avatar: false)
  end

  it 'has an empty name without roles' do
    expect(profile.value[:display_name]).to eq('')
  end

  it 'stores the clinic name in the account settings and keeps the other settings' do
    create(:captain_assistant, account: account, name: 'Айлин')
    account.update!(settings: account.settings.to_h.merge('auto_resolve_after' => 600))

    value = profile.update!(display_name: '  Дана  ')

    expect(value).to include(display_name: 'Дана', custom_name: true)
    expect(account.reload.settings).to include('ai_agent_profile' => { 'display_name' => 'Дана' }, 'auto_resolve_after' => 600)
  end

  it 'rejects an empty or too long name' do
    expect { profile.update!(display_name: '   ') }.to raise_error(described_class::Invalid, 'display_name_required')
    expect { profile.update!(display_name: 'а' * 81) }.to raise_error(described_class::Invalid, 'display_name_too_long')
  end

  it 'attaches and purges the picture, falling back to the role avatar' do
    create(:captain_assistant, account: account)
    file = Rack::Test::UploadedFile.new(Rails.root.join('spec/assets/avatar.png'), 'image/png')

    value = profile.attach_avatar!(file)
    expect(value[:custom_avatar]).to be(true)
    expect(value[:avatar_url]).to be_present

    expect(profile.purge_avatar!).to include(custom_avatar: false, avatar_url: '')
  end

  it 'counts avatar bytes, credits a replacement and releases them on deletion' do
    file = -> { Rack::Test::UploadedFile.new(Rails.root.join('spec/assets/avatar.png'), 'image/png') }
    size = File.size(Rails.root.join('spec/assets/avatar.png'))
    account.update!(limits: { 'storage_bytes' => size })
    usage = AccountLimits::StorageUsageService.new(account: account)

    profile.attach_avatar!(file.call)
    old_blob_id = account.reload.ai_agent_avatar.blob.id
    expect(usage.active_storage_bytes).to eq(size)
    profile.attach_avatar!(file.call)
    expect(account.reload.ai_agent_avatar.blob.id).not_to eq(old_blob_id)
    expect(usage.active_storage_bytes).to eq(size)
    profile.purge_avatar!
    expect(usage.active_storage_bytes).to eq(0)
  end

  it 'preserves the existing avatar when a replacement exceeds the quota' do
    file = Rack::Test::UploadedFile.new(Rails.root.join('spec/assets/avatar.png'), 'image/png')
    profile.attach_avatar!(file)
    old_blob_id = account.reload.ai_agent_avatar.blob.id
    size = account.ai_agent_avatar.blob.byte_size
    account.logo.attach(io: StringIO.new('held'), filename: 'logo.png', content_type: 'image/png')
    account.update!(limits: { 'storage_bytes' => size })
    replacement = Rack::Test::UploadedFile.new(Rails.root.join('spec/assets/avatar.png'), 'image/png')

    expect { profile.attach_avatar!(replacement) }.to raise_error(described_class::Invalid, /Account storage limit exceeded/)
    expect(account.reload.ai_agent_avatar.blob.id).to eq(old_blob_id)
  end

  it 'rejects a picture of another type' do
    file = Rack::Test::UploadedFile.new(Rails.root.join('spec/assets/sample.pdf'), 'application/pdf')

    expect { profile.attach_avatar!(file) }.to raise_error(described_class::Invalid, 'avatar_type_not_supported')
  end
end
