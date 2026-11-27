require 'rails_helper'

RSpec.describe 'Captain::AccountSettings instagram_noise_filter', type: :request do
  let(:account) { create(:account) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:settings_path) { "/api/v1/accounts/#{account.id}/captain/settings" }

  it 'defaults all instagram_noise_filter flags to false with empty inbox_overrides' do
    settings = Captain::AccountSettings.new(account)

    expect(settings.section('conversation')['instagram_noise_filter']).to eq(
      'ignore_story_mentions' => false,
      'ignore_empty_reels' => false,
      'ignore_emoji_story_replies' => false,
      'ignore_all_story_replies' => false,
      'inbox_overrides' => {}
    )
    expect(settings.instagram_noise_filter_for(313)).to eq(
      'ignore_story_mentions' => false,
      'ignore_empty_reels' => false,
      'ignore_emoji_story_replies' => false,
      'ignore_all_story_replies' => false
    )
  end

  it 'supports account-level updates, per-inbox overrides, partial patches, and clearing overrides' do
    headers = admin.create_new_auth_token

    patch settings_path, params: {
      conversation: {
        instagram_noise_filter: {
          ignore_story_mentions: true,
          ignore_empty_reels: true,
          inbox_overrides: {
            '313' => { ignore_emoji_story_replies: true, ignore_empty_reels: false }
          }
        }
      }
    }, headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    settings = Captain::AccountSettings.new(account.reload)
    expect(settings.instagram_noise_filter_for(313)).to eq(
      'ignore_story_mentions' => true,
      'ignore_empty_reels' => false,
      'ignore_emoji_story_replies' => true,
      'ignore_all_story_replies' => false
    )
    expect(settings.instagram_noise_filter_for(315)).to eq(
      'ignore_story_mentions' => true,
      'ignore_empty_reels' => true,
      'ignore_emoji_story_replies' => false,
      'ignore_all_story_replies' => false
    )

    patch settings_path, params: {
      conversation: { instagram_noise_filter: { ignore_all_story_replies: true } }
    }, headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(Captain::AccountSettings.new(account.reload).section('conversation').dig('instagram_noise_filter', 'inbox_overrides'))
      .to eq('313' => { 'ignore_emoji_story_replies' => true, 'ignore_empty_reels' => false })

    patch settings_path, params: {
      conversation: { instagram_noise_filter: { inbox_overrides: {} } }
    }, headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(Captain::AccountSettings.new(account.reload).section('conversation').dig('instagram_noise_filter', 'inbox_overrides'))
      .to eq({})
  end

  it 'validates types, unknown flags, and positive integer inbox_id keys without mutating saved settings' do
    headers = admin.create_new_auth_token

    invalid_payloads = [
      [{ conversation: { instagram_noise_filter: 'yes' } }, 'conversation.instagram_noise_filter', 'invalid_type'],
      [{ conversation: { instagram_noise_filter: { ignore_story_mentions: 'true' } } },
       'conversation.instagram_noise_filter.ignore_story_mentions', 'invalid_type'],
      [{ conversation: { instagram_noise_filter: { unknown_flag: true } } },
       'conversation.instagram_noise_filter.unknown_flag', 'unknown_field'],
      [{ conversation: { instagram_noise_filter: { inbox_overrides: [] } } },
       'conversation.instagram_noise_filter.inbox_overrides', 'invalid_type'],
      [{ conversation: { instagram_noise_filter: { inbox_overrides: { '0' => { ignore_empty_reels: true } } } } },
       'conversation.instagram_noise_filter.inbox_overrides.0', 'invalid_value'],
      [{ conversation: { instagram_noise_filter: { inbox_overrides: { '-3' => { ignore_empty_reels: true } } } } },
       'conversation.instagram_noise_filter.inbox_overrides.-3', 'invalid_value'],
      [{ conversation: { instagram_noise_filter: { inbox_overrides: { 'abc' => { ignore_empty_reels: true } } } } },
       'conversation.instagram_noise_filter.inbox_overrides.abc', 'invalid_value'],
      [{ conversation: { instagram_noise_filter: { inbox_overrides: { '313' => 'on' } } } },
       'conversation.instagram_noise_filter.inbox_overrides.313', 'invalid_type'],
      [{ conversation: { instagram_noise_filter: { inbox_overrides: { '313' => { bad_flag: true } } } } },
       'conversation.instagram_noise_filter.inbox_overrides.313.bad_flag', 'unknown_field'],
      [{ conversation: { instagram_noise_filter: { inbox_overrides: { '313' => { ignore_empty_reels: 1 } } } } },
       'conversation.instagram_noise_filter.inbox_overrides.313.ignore_empty_reels', 'invalid_type']
    ]

    invalid_payloads.each do |payload, expected_field, expected_code|
      patch settings_path, params: payload, headers: headers, as: :json

      expect(response).to have_http_status(:unprocessable_entity), "expected 422 for #{payload.inspect}"
      expect(response.parsed_body['errors']).to include(include('field' => expected_field, 'code' => expected_code))
    end

    expect(account.reload.settings.to_h[Captain::AccountSettings::KEY]).to be_nil
  end

  it 'projects valid instagram_noise_filter fields in Accounts::PublicSettings while stripping unknown keys' do
    raw = {
      Captain::AccountSettings::KEY => {
        'conversation' => {
          'message_collapse_window_seconds' => 15,
          'instagram_noise_filter' => {
            'ignore_story_mentions' => true,
            'ignore_empty_reels' => false,
            'ignore_emoji_story_replies' => true,
            'ignore_all_story_replies' => false,
            'secret_archive' => 'hidden',
            'inbox_overrides' => {
              '313' => { 'ignore_empty_reels' => true, 'secret_nested' => 'hidden' },
              'not_an_id' => { 'ignore_empty_reels' => true }
            }
          }
        }
      }
    }
    # rubocop:disable Rails/SkipsModelValidations -- simulating historical or smuggled keys in stored JSON
    account.update_column(:settings, raw)
    # rubocop:enable Rails/SkipsModelValidations

    projected = Accounts::PublicSettings.for(account.reload, user: admin)

    expect(projected.dig('captain_agent_settings', 'conversation', 'instagram_noise_filter')).to eq(
      'ignore_story_mentions' => true,
      'ignore_empty_reels' => false,
      'ignore_emoji_story_replies' => true,
      'ignore_all_story_replies' => false,
      'inbox_overrides' => {
        '313' => { 'ignore_empty_reels' => true }
      }
    )
  end
end
