require 'rails_helper'

RSpec.describe Telephony::Autodialer::AriEventStream do
  let(:uri) { URI('http://127.0.0.1:8088/ari/events?app=synthetic') }

  it 'performs the authenticated WebSocket upgrade and detects EOF after receiving an event' do
    client, server = Socket.pair(:UNIX, :STREAM)
    allow(Socket).to receive(:tcp).with(uri.host, uri.port, connect_timeout: 3).and_return(client)
    handshake = start_websocket_server(server)

    stream = described_class.new(uri, 'Basic ZmFrZTpmYWtl')
    expect(stream.next_event(1)).to eq('type' => 'StasisStart')
    expect(handshake.value).to match(%r{GET /ari/events\?app=synthetic HTTP/1\.1.*Authorization: Basic ZmFrZTpmYWtl}im)

    expect { stream.next_event(1) }.to raise_error(Telephony::Autodialer::AriClient::TransportError)
  ensure
    stream&.close
    client&.close unless client&.closed?
    handshake&.join
  end

  def start_websocket_server(socket)
    Thread.new do
      driver = WebSocket::Driver.server(socket)
      driver.on(:connect) do
        driver.start
        driver.text({ type: 'StasisStart' }.to_json)
      end
      inbound = socket.readpartial(4096)
      driver.parse(inbound)
      inbound
    ensure
      socket.close
    end
  end
end
