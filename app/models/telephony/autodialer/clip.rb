class Telephony::Autodialer::Clip < ApplicationRecord
  self.table_name = 'telephony_autodialer_clips'

  MEDIA_PURPOSE = 'autodialer_media'.freeze
  SAMPLE_RATE = 8_000
  CHANNELS = 1
  BITS_PER_SAMPLE = 16

  belongs_to :account, inverse_of: :autodialer_clips
  has_one_attached :audio

  before_create :lock_account_for_create

  def ready?
    sha256.present? && audio.attached?
  end

  def metadata
    {
      language: language, cache_key: input_sha256, sha256: sha256, duration_ms: duration_ms,
      sample_rate: SAMPLE_RATE, channels: CHANNELS, bits_per_sample: BITS_PER_SAMPLE
    }
  end

  def wav_bytes
    audio.blob.open(&:read)
  end

  private

  def lock_account_for_create
    Account.lock('FOR KEY SHARE').find(account_id)
  end
end
