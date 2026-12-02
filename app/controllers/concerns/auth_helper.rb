module AuthHelper
  def send_auth_headers(user)
    data = if user.multi_device_auth_allowed?
             user.with_lock { user.create_new_auth_token }
           else
             user.create_new_auth_token
           end
    response.headers[DeviseTokenAuth.headers_names[:'access-token']] = data['access-token']
    response.headers[DeviseTokenAuth.headers_names[:'token-type']]   = 'Bearer'
    response.headers[DeviseTokenAuth.headers_names[:client]]       = data['client']
    response.headers[DeviseTokenAuth.headers_names[:expiry]]       = data['expiry']
    response.headers[DeviseTokenAuth.headers_names[:uid]]          = data['uid']
  end
end
