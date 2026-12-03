require 'rails_helper'

# rubocop:disable RSpec/DescribeClass
describe 'Session Store Configuration' do
  # rubocop:enable RSpec/DescribeClass

  let(:session_options) { Rails.application.config.session_options }

  it 'uses cookie_store as the session store' do
    expect(Rails.application.config.session_store).to eq(ActionDispatch::Session::CookieStore)
  end

  it 'sets the session key' do
    expect(session_options[:key]).to eq(ENV.fetch('SESSION_COOKIE_NAME') { ENV.fetch('ONELINK_SESSION_COOKIE_NAME', '_chatwoot_session') })
  end

  it 'sets same_site to lax' do
    expect(session_options[:same_site]).to eq(:lax)
  end

  it 'sets httponly to true' do
    expect(session_options[:httponly]).to be(true)
  end

  it 'sets secure flag based on FORCE_SSL' do
    expected_secure = ActiveModel::Type::Boolean.new.cast(ENV.fetch('FORCE_SSL', false))
    expect(session_options[:secure]).to eq(expected_secure)
  end

  context 'when evaluating the session store initializer' do
    let(:config) { instance_double(Rails::Application::Configuration) }
    let(:middleware) { instance_double(Rails::Configuration::MiddlewareStackProxy) }
    let(:initializer) { Rails.root.join('config/initializers/session_store.rb') }

    around do |example|
      with_modified_env(
        'SESSION_COOKIE_NAME' => nil, 'ONELINK_SESSION_COOKIE_NAME' => nil,
        'ONELINK_LEGACY_SESSION_COOKIE_BRIDGE' => nil, 'FORCE_SSL' => nil
      ) { example.run }
    end

    before do
      root = Rails.root
      allow(Rails.application).to receive(:config).and_return(config)
      allow(config).to receive(:root).and_return(root)
      allow(config).to receive(:middleware).and_return(middleware)
      allow(config).to receive(:session_store)
      allow(middleware).to receive(:insert_before)
    end

    {
      'default' => [{}, '_chatwoot_session'],
      'legacy chatwoot' => [{ 'ONELINK_SESSION_COOKIE_NAME' => '_chatwoot_session' }, '_chatwoot_session'],
      'legacy onelink' => [{ 'ONELINK_SESSION_COOKIE_NAME' => '_onelink_session' }, '_onelink_session'],
      'neutral' => [{ 'SESSION_COOKIE_NAME' => '_app_session' }, '_app_session'],
      'conflicting names' => [{ 'SESSION_COOKIE_NAME' => '_app_session', 'ONELINK_SESSION_COOKIE_NAME' => '_onelink_session' }, '_app_session'],
      'precedence' => [{ 'SESSION_COOKIE_NAME' => '_app_session', 'ONELINK_SESSION_COOKIE_NAME' => 'invalid' }, '_app_session'],
      'new legacy key' => [{ 'SESSION_COOKIE_NAME' => '_onelink_session' }, '_onelink_session']
    }.each do |name, (environment, key)|
      it "configures #{name} with the expected cookie and middleware" do
        ENV.update(environment)
        load initializer
        expect(config).to have_received(:session_store).with(
          :cookie_store, key: key, same_site: :lax, secure: false, httponly: true, path: '/'
        )
        if key == '_app_session'
          expect(middleware).not_to have_received(:insert_before)
        else
          expect(middleware).to have_received(:insert_before).with(
            ActionDispatch::Session::CookieStore, Onelink::SessionCookieMigration,
            primary_key: key, cookie_options: { same_site: :lax, secure: false, httponly: true, path: '/' }, bridge: true
          )
        end
      end
    end

    invalid_values = ['', ' ', '_unsupported_session'].freeze
    %w[SESSION_COOKIE_NAME ONELINK_SESSION_COOKIE_NAME].each do |variable|
      invalid_values.each do |value|
        it "rejects #{variable}=#{value.inspect}" do
          ENV[variable] = value
          expect { load initializer }.to raise_error(RuntimeError, 'Unsupported session cookie name')
          expect(config).not_to have_received(:session_store)
          expect(middleware).not_to have_received(:insert_before)
        end
      end
    end

    it 'preserves secure cookies when FORCE_SSL is true' do
      ENV.update('SESSION_COOKIE_NAME' => '_app_session', 'FORCE_SSL' => 'true')
      load initializer
      expect(config).to have_received(:session_store).with(
        :cookie_store, key: '_app_session', same_site: :lax, secure: true, httponly: true, path: '/'
      )
    end

    %w[false true 1 yes on].each do |flag|
      it "preserves legacy bridge parsing for #{flag}" do
        ENV.update('ONELINK_SESSION_COOKIE_NAME' => '_onelink_session', 'ONELINK_LEGACY_SESSION_COOKIE_BRIDGE' => flag)
        load initializer
        expect(middleware).to have_received(:insert_before).with(
          ActionDispatch::Session::CookieStore, Onelink::SessionCookieMigration,
          primary_key: '_onelink_session', cookie_options: anything, bridge: flag != 'false'
        )
      end
    end

    it 'does not require or configure the legacy bridge in neutral mode' do
      ENV.update('SESSION_COOKIE_NAME' => '_app_session', 'ONELINK_LEGACY_SESSION_COOKIE_BRIDGE' => 'false')
      # An isolated receiver also catches a require when the constant is already loaded.
      receiver = Object.new
      allow(receiver).to receive(:require)
      receiver.instance_eval(initializer.read, initializer.to_s)
      expect(receiver).not_to have_received(:require)
      expect(middleware).not_to have_received(:insert_before)
    end
  end

  context 'with neutral CookieStore requests' do
    def session_stack(key)
      endpoint = lambda do |env|
        request = ActionDispatch::Request.new(env)
        request.reset_session if request.path == '/logout'
        request.session[:identity] = 'signed-in' if request.path == '/login'
        [200, {}, [request.session[:identity].to_s]]
      end
      store = ActionDispatch::Session::CookieStore.new(
        endpoint, key: key, same_site: :lax, secure: true, httponly: true, path: '/'
      )
      ActionDispatch::Cookies.new(store)
    end

    def session_request(stack, path, cookie = '')
      env = Rails.application.env_config.merge(Rack::MockRequest.env_for("https://example.test#{path}"))
      env['HTTP_COOKIE'] = cookie
      status, headers, body = stack.call(env)
      [status, headers, body.each.to_a.join]
    end

    %w[_chatwoot_session _onelink_session].each do |legacy_key|
      it "ignores encrypted #{legacy_key} cookies" do
        _, legacy_headers, = session_request(session_stack(legacy_key), '/login')
        cookie = Array(legacy_headers['set-cookie']).first.split(';').first
        expect(session_request(session_stack('_app_session'), '/', cookie).last).to eq('')
      end
    end

    it 'issues a protected neutral cookie and clears its identity on logout' do
      stack = session_stack('_app_session')
      _, headers, body = session_request(stack, '/login')
      cookie = Array(headers['set-cookie']).first
      expect(body).to eq('signed-in')
      expect(cookie.downcase).to include('_app_session=', 'secure', 'httponly', 'samesite=lax', 'path=/')
      cookie = cookie.split(';').first
      expect(session_request(stack, '/', cookie).last).to eq('signed-in')
      _, logout_headers, logout_body = session_request(stack, '/logout', cookie)
      expect(logout_body).to eq('')
      cleared_cookie = Array(logout_headers['set-cookie']).first.split(';').first
      expect(session_request(stack, '/', cleared_cookie).last).to eq('')
    end
  end
end
