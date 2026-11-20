# frozen_string_literal: true

module Telephony::SafeMediaSubprocess
  DEFAULT_TIMEOUT_SECONDS = 15.0
  MAX_STREAM_HALF_BYTES = 1_048_576

  module_function

  def run(*cmd, timeout_seconds: DEFAULT_TIMEOUT_SECONDS)
    out_r, out_w = IO.pipe(binmode: true)
    err_r, err_w = IO.pipe(binmode: true)
    pid = Process.spawn(*cmd, in: File::NULL, out: out_w, err: err_w, pgroup: true)
    close_ios(out_w, err_w)
    collect_output(pid, out_r, err_r, timeout_seconds)
  rescue SystemCallError
    [nil, nil, nil]
  ensure
    close_ios(out_r, out_w, err_r, err_w)
  end

  def collect_output(pid, out_r, err_r, timeout_seconds)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_seconds.to_f
    buffers = { out_r => new_buffer, err_r => new_buffer }
    return kill_group(pid) unless drain_until_eof(buffers, deadline)

    reap_before_deadline(pid, buffers, out_r, err_r, deadline)
  end

  def drain_until_eof(buffers, deadline)
    open_ios = buffers.keys
    until open_ios.empty?
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return false if remaining <= 0

      ready, = IO.select(open_ios, nil, nil, [remaining, 0.2].min)
      Array(ready).each { |io| read_chunks(io, buffers[io], open_ios) }
    end
    true
  end

  def read_chunks(io, buf, open_ios)
    loop { append_chunk(buf, io.read_nonblock(16_384)) }
  rescue IO::WaitReadable
    nil
  rescue IOError, SystemCallError
    open_ios.delete(io)
  end

  def new_buffer
    { head: +'', tail: +'', truncated: false }
  end

  def append_chunk(buf, chunk)
    if buf[:head].bytesize < MAX_STREAM_HALF_BYTES
      room = MAX_STREAM_HALF_BYTES - buf[:head].bytesize
      buf[:head] << chunk.byteslice(0, room)
      chunk = chunk.byteslice(room, chunk.bytesize - room)
    end
    return if chunk.blank?

    buf[:truncated] = true
    combined = buf[:tail] + chunk
    buf[:tail] = combined.bytesize > MAX_STREAM_HALF_BYTES ? combined.byteslice(-MAX_STREAM_HALF_BYTES, MAX_STREAM_HALF_BYTES) : combined
  end

  def finalize_buffer(buf)
    raw = buf[:truncated] ? "#{buf[:head]}\n#{buf[:tail]}" : buf[:head]
    raw.force_encoding(Encoding::UTF_8).scrub
  end

  def reap_before_deadline(pid, buffers, out_r, err_r, deadline)
    loop do
      _, status = Process.waitpid2(pid, Process::WNOHANG)
      return [finalize_buffer(buffers[out_r]), finalize_buffer(buffers[err_r]), status] if status
      return kill_group(pid) if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep(0.01)
    end
  end

  def kill_group(pid)
    Process.kill('KILL', -pid)
    Process.waitpid(pid)
    [nil, nil, nil]
  rescue Errno::ESRCH, Errno::ECHILD
    [nil, nil, nil]
  end

  def close_ios(*ios)
    ios.compact.each { |io| io.close unless io.closed? }
  end
end
