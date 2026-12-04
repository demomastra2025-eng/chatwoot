require 'rails_helper'

RSpec.describe Telephony::Autodialer::Setting do
  subject(:setting) { build(:telephony_autodialer_setting) }

  let(:almaty) { ActiveSupport::TimeZone['Asia/Almaty'] }

  it 'starts disabled and sets the pilot defaults' do
    expect(setting).to have_attributes(enabled: false, lead_minutes: 120, retry_delay_minutes: 15, max_attempts: 2,
                                       concurrency_limit: 1, amd_enabled: false, allowlisted_numbers: [])
  end

  it 'uses the inclusive opening and exclusive closing boundaries in Almaty' do
    expect(setting.calling_hours?(almaty.local(2026, 12, 1, 8, 59, 59).utc)).to be false
    expect(setting.calling_hours?(almaty.local(2026, 12, 1, 9).utc)).to be true
    expect(setting.calling_hours?(almaty.local(2026, 12, 1, 19, 59, 59).utc)).to be true
    expect(setting.calling_hours?(almaty.local(2026, 12, 1, 20).utc)).to be false
    expect(setting.calling_hours?(almaty.local(2026, 12, 5, 12).utc)).to be false
    expect(setting.calling_hours?(almaty.local(2026, 12, 6, 12).utc)).to be false
  end

  it 'accepts narrower pilot hours and rejects wider hours and weekends' do
    setting.quiet_hours = { timezone: 'Asia/Almaty', days: [1, 3], starts_at: '10:00', ends_at: '18:30' }
    expect(setting).to be_valid
    expect(setting.calling_hours?(almaty.local(2026, 12, 2, 10))).to be true
    expect(setting.calling_hours?(almaty.local(2026, 12, 3, 10))).to be false

    setting.quiet_hours = setting.quiet_hours.merge('ends_at' => '20:01', 'days' => [1, 6])
    expect(setting).not_to be_valid
    expect(setting.errors[:quiet_hours]).to be_present
  end

  it 'limits the pilot to one channel and disables AMD' do
    setting.assign_attributes(concurrency_limit: 2, amd_enabled: true, retry_delay_minutes: 1)
    expect(setting).not_to be_valid
    expect(setting.errors.attribute_names).to include(:concurrency_limit, :amd_enabled, :retry_delay_minutes)
  end

  it 'requires an exact E.164 destination match when allowlisted' do
    setting.allowlisted_numbers = ['+12025550101']
    expect(setting.allows_number?('+12025550101')).to be true
    expect(setting.allows_number?('+12025550102')).to be false
    expect(setting.allows_number?('+12025550101@other/n')).to be false
  end
end
