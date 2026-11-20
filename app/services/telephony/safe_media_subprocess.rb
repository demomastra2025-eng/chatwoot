# frozen_string_literal: true

require 'etc'

module Telephony::SafeMediaSubprocess
  DEFAULT_TIMEOUT_SECONDS = 15.0
  MAX_STREAM_HALF_BYTES = 1_048_576

  module_function

  def run(*cmd, timeout_seconds: DEFAULT_TIMEOUT_SECONDS)
    pinned = Llm::OpenRouterAudioInput.pin_ffmpeg_args(cmd)
    out, err, status = spawn_and_collect(pinned, timeout_seconds)
    pinned != cmd && !status&.success? && err.to_s.start_with?('taskset:') ? spawn_and_collect(cmd, timeout_seconds) : [out, err, status]
  end

  def spawn_and_collect(cmd, timeout_seconds)
    out_r, out_w = IO.pipe(binmode: true)
    err_r, err_w = IO.pipe(binmode: true)
    pid = Process.spawn(*cmd, in: File::NULL, out: out_w, err: err_w, pgroup: true)
    close_ios(out_w, err_w)
    result = collect_output(pid, out_r, err_r, timeout_seconds)
    reaped = true
    result
  rescue SystemCallError
    [nil, nil, nil]
  ensure
    close_ios(out_r, out_w, err_r, err_w)
    kill_group(pid) if pid && !reaped
  end

  def truncated?(stream)
    stream.instance_variable_defined?(:@safe_media_truncated) && stream.instance_variable_get(:@safe_media_truncated) == true
  end

  def collect_output(pid, out_r, err_r, timeout_seconds)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_seconds.to_f
    buffers = { out_r => { head: +''.b, tail: +''.b, truncated: false }, err_r => { head: +''.b, tail: +''.b, truncated: false } }
    drain_until_eof(buffers, deadline) ? reap_before_deadline(pid, buffers, out_r, err_r, deadline) : kill_group(pid)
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

  def append_chunk(buf, chunk)
    rest = fill_head(buf[:head], chunk)
    return if rest.empty?

    tail = (buf[:tail] << rest)
    return unless tail.bytesize > MAX_STREAM_HALF_BYTES

    buf[:truncated] = true
    tail.slice!(0, tail.bytesize - MAX_STREAM_HALF_BYTES) if tail.bytesize >= MAX_STREAM_HALF_BYTES * 2
  end

  def fill_head(head, chunk)
    return chunk if head.bytesize >= MAX_STREAM_HALF_BYTES

    room = [MAX_STREAM_HALF_BYTES - head.bytesize, chunk.bytesize].min
    head << chunk.byteslice(0, room)
    chunk.byteslice(room, chunk.bytesize - room)
  end

  def finalize_buffer(buf)
    tail = buf[:tail].bytesize > MAX_STREAM_HALF_BYTES ? buf[:tail].byteslice(-MAX_STREAM_HALF_BYTES, MAX_STREAM_HALF_BYTES) : buf[:tail]
    out = (buf[:truncated] ? join_truncated(buf[:head], tail) : "#{buf[:head]}#{tail}").force_encoding(Encoding::UTF_8).scrub
    out.instance_variable_set(:@safe_media_truncated, true) if buf[:truncated]
    out
  end

  def join_truncated(head, tail)
    h_idx = head.rindex("\n".b)
    t_idx = tail.index("\n".b)
    clean_head = h_idx ? head.byteslice(0, h_idx + 1) : head
    clean_tail = t_idx ? tail.byteslice(t_idx + 1, tail.bytesize - t_idx - 1) : tail
    clean_head.empty? || clean_head.end_with?("\n".b) || clean_tail.empty? ? "#{clean_head}#{clean_tail}" : "#{clean_head}\n#{clean_tail}"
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
    begin
      Process.kill('KILL', -pid)
    rescue Errno::ESRCH
      nil
    end
    Process.waitpid(pid)
    [nil, nil, nil]
  rescue Errno::ECHILD, Errno::ESRCH
    [nil, nil, nil]
  end

  def close_ios(*ios)
    ios.compact.each { |io| io.close unless io.closed? }
  end
end
