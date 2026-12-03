class ManifestController < ApplicationController
  def show
    response.headers['Cache-Control'] = 'no-cache'
    render content_type: 'application/json'
  end
end
