require 'rails_helper'

RSpec.describe 'Concurrent Medelement Hook PATCH API (QA R5 M2)', type: :request do
  self.use_transactional_tests = false

  def patch_hook_async(acc:, hook_rec:, auth:, payload:)
    Thread.new do
      session = ActionDispatch::Integration::Session.new(Rails.application)
      session.patch(
        api_v1_account_integrations_hook_path(account_id: acc.id, id: hook_rec.id),
        params: payload.to_json,
        headers: auth.merge('CONTENT_TYPE' => 'application/json')
      )
      session.response.status
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end
  end

  it 'preserves both secret_settings and settings fields across concurrent HookRuntimeLock updates' do
    acc = create(:account).tap { |r| r.enable_features!('scheduling') }
    hk = create(:integrations_hook, :medelement, account: acc)
    auth = create(:user, account: acc, role: :administrator).create_new_auth_token

    locked_in = Queue.new
    release_first = Queue.new
    first_ran = false
    mutex = Mutex.new
    orig_with_hook = Integrations::Medelement::HookRuntimeLock.method(:with_hook)

    allow(Integrations::Medelement::HookRuntimeLock).to receive(:with_hook) do |**kwargs, &blk|
      hold = mutex.synchronize { first_ran ? false : (first_ran = true) }
      orig_with_hook.call(**kwargs) do |locked|
        if hold
          locked_in << true
          release_first.pop
        end
        blk.call(locked)
      end
    end

    p1 = { secret_settings: { password: 'new-pass-m2' }, settings: { throttle_ms: 600 } }
    p2 = { secret_settings: { company_login: 'new-login-m2' }, settings: { sync_time_of_day: '11:30' } }
    t1 = patch_hook_async(acc: acc, hook_rec: hk, auth: auth, payload: p1)
    locked_in.pop
    t2 = patch_hook_async(acc: acc, hook_rec: hk, auth: auth, payload: p2)
    sleep 0.1
    release_first << true

    expect([t1.value, t2.value]).to eq([200, 200])
    expect(hk.reload.secret_settings).to include('password' => 'new-pass-m2', 'company_login' => 'new-login-m2')
    expect(hk.settings).to include('throttle_ms' => 600, 'sync_time_of_day' => '11:30')
  end
end
