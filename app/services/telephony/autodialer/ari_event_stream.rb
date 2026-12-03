require 'io/wait'
require 'socket'
require 'websocket/driver'

class Telephony::Autodialer::AriEventStream
  Error = Telephony::Autodialer::AriClient::TransportError
  HANDSHAKE_TIMEOUT = 3

  attr_reader :url

  def initialize(uri, authorization)
    @url = uri.to_s.sub(/\Ahttp:/, 'ws:')
    @messages = []
    @socket = Socket.tcp(uri.host, uri.port, connect_timeout: HANDSHAKE_TIMEOUT)
    setup_driver(authorization)
    handshake
  rescue Error, JSON::ParserError, IOError, SystemCallError, SocketError
    close
    raise Error, 'could not open ARI WebSocket'
  end

  def next_event(timeout)
    deadline = now + timeout
    poll(deadline) while @messages.empty? && now < deadline
    @messages.shift
  rescue JSON::ParserError, IOError, SystemCallError, SocketError
    raise Error, 'ARI WebSocket was interrupted'
  end

  def write(data)
    raise Error, 'ARI WebSocket write timeout' unless @socket.wait_writable(HANDSHAKE_TIMEOUT)

    @socket.write(data)
  end

  def close
    @socket&.close
  end

  private

  def setup_driver(authorization)
    @driver = WebSocket::Driver.client(self, max_length: 128.kilobytes)
    @driver.set_header('Authorization', authorization)
    @driver.on(:open) { @opened = true }
    @driver.on(:message) { |event| @messages << JSON.parse(event.data) }
    @driver.on(:error) { @closed = true }
    @driver.on(:close) { @closed = true }
  end

  def handshake
    @driver.start
    deadline = now + HANDSHAKE_TIMEOUT
    poll(deadline) until @opened || now >= deadline
    raise Error, 'ARI WebSocket handshake timeout' unless @opened
  end

  def poll(deadline)
    remaining = deadline - now
    @driver.parse(@socket.readpartial(16.kilobytes)) if remaining.positive? && @socket.wait_readable(remaining)
    raise Error, 'ARI WebSocket closed' if @closed
  end

  def now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
