# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "socket"

# End-to-end contract for bin/corvid_check_rpms (Mode 1 RPMS broker reachability check).
class CorvidCheckRpmsTest < Minitest::Test
  BIN = File.expand_path("../../bin/corvid_check_rpms", __dir__)
  STAGE_OK = /\A(dns|tcp|handshake) ok \d+ms\z/
  EXIT_CODES_HELP = %w[0 1 2 3 4 5 64].freeze

  def setup
    @servers = []
    @threads = []
  end

  def teardown
    @servers.each do |srv|
      srv.close unless srv.closed?
    rescue IOError
      nil
    end
    @threads.each do |th|
      th.kill unless th.join(1)
    end
  end

  def run_tool(*args, extra_env: nil)
    if extra_env
      Open3.capture3(ENV.to_h.merge(extra_env), RbConfig.ruby, BIN, *args)
    else
      Open3.capture3(RbConfig.ruby, BIN, *args)
    end
  end

  def combined(stdout, stderr)
    "#{stdout}#{stderr}"
  end

  def stdout_lines(stdout)
    stdout.lines.map(&:chomp)
  end

  def cia_connect_frame(port)
    port_s = port.to_s
    l_port = [ port_s.bytesize ].pack("C") + port_s
    "{CIA}\x7f1C\x03VER\x00\x032.0\x02LP\x00#{l_port}\x03UCI\x00\x00\x7f"
  end

  XWB_PREFIX = "[XWB]11304\nTCPConnect5".b.freeze

  def read_client_frame(socket, protocol)
    buf = +""
    loop do
      chunk = socket.readpartial(4096)
      buf << chunk
      case protocol
      when :cia
        break if buf.start_with?("{CIA}") && buf.end_with?("\x7f") && buf.bytesize > 12
      when :xwb
        break if buf.start_with?("[XWB]") && buf.end_with?("\x04")
      end
    rescue EOFError
      break
    rescue IO::WaitReadable
      IO.select([ socket ], nil, nil, 0.1)
      retry
    end
    buf
  end

  def drain_client(socket, into)
    loop do
      chunk = socket.read(4096)
      break if chunk.nil? || chunk.empty?

      into << chunk
    end
  rescue EOFError
    nil
  end

  # Returns [port, recorded] where recorded has :frame and :after (bytes after handshake frame).
  def start_fake_broker(protocol:, reply: nil)
    recorded = { frame: nil, after: +"" }
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    @servers << server

    thread = Thread.new do
      client = server.accept
    rescue IOError
      nil
    else
      begin
        recorded[:frame] = read_client_frame(client, protocol)
        client.write(reply) if reply
        drain_client(client, recorded[:after])
      ensure
        client.close
      end
    end
    @threads << thread

    [ port, recorded, thread, server ]
  end

  def start_fake_broker_custom(&handler)
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    @servers << server
    recorded = { frame: nil, after: +"" }

    thread = Thread.new do
      client = server.accept
    rescue IOError
      nil
    else
      begin
        handler.call(client, recorded)
        drain_client(client, recorded[:after]) unless recorded[:skip_drain]
      ensure
        client.close
      end
    end
    @threads << thread

    [ port, recorded, thread, server ]
  end

  def stop_broker(server, thread)
    server.close unless server.closed?
    thread.join(1)
  end

  def rpms_args(host, port, protocol, timeout: nil)
    args = [ "--host", host, "--port", port.to_s, "--protocol", protocol ]
    args.push("--timeout", timeout.to_s) if timeout
    args
  end

  def assert_last_stdout_line(stdout, prefix)
    lines = stdout_lines(stdout).reject(&:empty?)
    refute_empty lines
    assert lines.last.start_with?(prefix), "expected last line #{lines.last.inspect} to start with #{prefix.inspect}"
  end

  def assert_finishes_under(seconds)
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
    assert_operator elapsed, :<, seconds, "took #{elapsed.round(2)}s, expected under #{seconds}s"
  end

  def test_help_lists_options_and_exit_codes
    stdout, stderr, status = run_tool("--help")
    assert status.success?, combined(stdout, stderr)
    out = combined(stdout, stderr)
    %w[--host --port --protocol --timeout].each do |opt|
      assert_includes out, opt, "help must mention #{opt}"
    end
    EXIT_CODES_HELP.each do |code|
      assert_includes out, code, "help must mention exit code #{code}"
    end
  end

  def test_usage_errors_exit_64
    cases = [
      [],
      %w[--port 9100 --protocol cia],
      %w[--host 127.0.0.1 --protocol cia],
      %w[--host 127.0.0.1 --port 9100],
      %w[--host 127.0.0.1 --port 0 --protocol cia],
      %w[--host 127.0.0.1 --port 70000 --protocol cia],
      %w[--host 127.0.0.1 --port abc --protocol cia],
      %w[--host 127.0.0.1 --port 9100 --protocol bmx],
      %w[--host 127.0.0.1 --port 9100 --protocol cia --timeout 0],
      %w[--host 127.0.0.1 --port 9100 --protocol cia --timeout -1],
      %w[--host 127.0.0.1 --port 9100 --protocol cia --timeout 61],
      %w[--host 127.0.0.1 --port 9100 --protocol cia --timeout abc],
      %w[--host 127.0.0.1 --port 9100 --protocol cia --password x]
    ]

    cases.each do |args|
      stdout, stderr, status = run_tool(*args)
      out = combined(stdout, stderr)
      assert_equal 64, status.exitstatus, "args #{args.inspect}: #{out}"
      assert_match(/FAIL usage:/, out, "args #{args.inspect}")
    end
  end

  def test_usage_errors_never_print_ok_line
    cases = [
      [],
      %w[--host 127.0.0.1 --port 9100 --protocol cia --timeout 0]
    ]
    cases.each do |args|
      stdout, stderr, _status = run_tool(*args)
      combined(stdout, stderr).each_line do |line|
        refute line.start_with?("OK"), "usage run must not print OK line: #{line.inspect}"
      end
    end
  end

  def test_cia_accept_handshake
    port, recorded, thread, server = start_fake_broker(
      protocol: :cia,
      reply: "1\x00" + "0^0^1.1^0^0" + "\x7f"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert_equal 0, status.exitstatus, combined(stdout, stderr)
    assert_equal cia_connect_frame(port), recorded[:frame]
    %w[dns tcp handshake].each do |stage|
      assert stdout_lines(stdout).any? { |l| l.match?(STAGE_OK) && l.start_with?("#{stage} ok") },
             "missing #{stage} ok line in #{stdout.inspect}"
    end
    assert_last_stdout_line(stdout, "OK")
  end

  def test_cia_error_reply_exits_1
    port, _recorded, thread, server = start_fake_broker(
      protocol: :cia,
      reply: "1\x01" + "refused" + "\x7f"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert_equal 1, status.exitstatus, combined(stdout, stderr)
    assert_last_stdout_line(stdout, "FAIL")
    refute stdout_lines(stdout).any? { |l| l.start_with?("OK") }
  end

  def test_cia_accept_with_empty_data_exits_2
    port, _recorded, thread, server = start_fake_broker(protocol: :cia, reply: "1\x00\x7f")
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert_equal 2, status.exitstatus, combined(stdout, stderr)
  end

  def test_cia_wrong_sequence_echo_exits_2
    port, _recorded, thread, server = start_fake_broker(protocol: :cia, reply: "2\x00x\x7f")
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert_equal 2, status.exitstatus, combined(stdout, stderr)
  end

  def test_xwb_accept_handshake
    port, recorded, thread, server = start_fake_broker(
      protocol: :xwb,
      reply: "\x00\x00accept\x04"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "xwb"))
    stop_broker(server, thread)

    assert_equal 0, status.exitstatus, combined(stdout, stderr)
    frame = recorded[:frame]
    assert frame.start_with?(XWB_PREFIX), "frame must start with pinned prefix, got #{frame.bytesize} bytes"
    assert frame.end_with?("\x04"), "frame must end with \\x04"
    assert_last_stdout_line(stdout, "OK")
  end

  def test_xwb_security_refusal_exits_1
    port, _recorded, thread, server = start_fake_broker(
      protocol: :xwb,
      reply: "\x05nope!\x00\x04"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "xwb"))
    stop_broker(server, thread)

    assert_equal 1, status.exitstatus, combined(stdout, stderr)
    assert_last_stdout_line(stdout, "FAIL")
  end

  def test_xwb_non_accept_data_exits_2
    port, _recorded, thread, server = start_fake_broker(
      protocol: :xwb,
      reply: "\x00\x00reject\x04"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "xwb"))
    stop_broker(server, thread)

    assert_equal 2, status.exitstatus, combined(stdout, stderr)
  end

  def test_silent_broker_handshake_timeout_exits_3
    port, _recorded, thread, server = start_fake_broker_custom do |client, recorded|
      recorded[:frame] = read_client_frame(client, :cia)
      # deliberate silence until client closes
    end

    stdout, stderr, status = nil
    assert_finishes_under(5) do
      stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia", timeout: 0.5))
    end
    stop_broker(server, thread)

    assert_equal 3, status.exitstatus, combined(stdout, stderr)
    assert stdout_lines(stdout).any? { |l| l.start_with?("handshake FAIL") },
           "expected handshake FAIL line in #{stdout.inspect}"
    refute stdout_lines(stdout).any? { |l| l.start_with?("OK") }
  end

  def test_peer_closes_after_frame_exits_2
    port, _recorded, thread, server = start_fake_broker_custom do |client, recorded|
      recorded[:frame] = read_client_frame(client, :cia)
      client.close
      recorded[:skip_drain] = true
    end

    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia", timeout: 1))
    stop_broker(server, thread)

    assert_equal 2, status.exitstatus, combined(stdout, stderr)
  end

  def test_garbage_reply_without_terminator_exits_2_without_leaking_marker
    marker = "SYNTHETIC-MARKER-392"
    garbage = ("Z" * 100) + marker + ("Z" * (5000 - 100 - marker.length))

    port, _recorded, thread, server = start_fake_broker_custom do |client, recorded|
      recorded[:frame] = read_client_frame(client, :cia)
      client.write(garbage)
      sleep 10
    end

    stdout, stderr, status = nil
    assert_finishes_under(3) do
      stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia", timeout: 5))
    end
    stop_broker(server, thread)

    assert_equal 2, status.exitstatus, combined(stdout, stderr)
    refute_includes combined(stdout, stderr), marker
  end

  def test_wrong_protocol_cia_reply_to_xwb_client_fails
    port, _recorded, thread, server = start_fake_broker_custom do |client, _recorded|
      client.read(4096)
      client.write("1\x01x\x7f")
    end

    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "xwb", timeout: 1))
    stop_broker(server, thread)

    refute status.success?, combined(stdout, stderr)
    refute stdout_lines(stdout).any? { |l| l.start_with?("OK") }
  end

  def test_connection_refused_exits_4
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close

    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia", timeout: 1))

    assert_equal 4, status.exitstatus, combined(stdout, stderr)
    assert stdout_lines(stdout).any? { |l| l.start_with?("dns ok") }
    assert stdout_lines(stdout).any? { |l| l.start_with?("tcp FAIL") }
  end

  def test_name_resolution_failure_exits_5
    stdout, stderr, status = run_tool(*rpms_args("corvid-check-rpms.invalid", 9100, "cia", timeout: 1))

    assert_equal 5, status.exitstatus, combined(stdout, stderr)
    assert stdout_lines(stdout).any? { |l| l.start_with?("dns FAIL") }
    refute stdout_lines(stdout).any? { |l| l.start_with?("tcp ") }
  end

  def test_read_only_cia_accept_sends_no_further_bytes
    forbidden = [ "AUTH", "XUS", "AV CODE", "#BYE#" ]
    port, recorded, thread, server = start_fake_broker(
      protocol: :cia,
      reply: "1\x00" + "0^0^1.1^0^0" + "\x7f"
    )
    _stdout, _stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert status.success?
    assert_empty recorded[:after], "client must not send bytes after handshake"
    stream = recorded[:frame] + recorded[:after]
    forbidden.each do |needle|
      refute_includes stream, needle
    end
  end

  def test_read_only_xwb_accept_sends_no_further_bytes
    port, recorded, thread, server = start_fake_broker(
      protocol: :xwb,
      reply: "\x00\x00accept\x04"
    )
    _stdout, _stderr, status = run_tool(*rpms_args("127.0.0.1", port, "xwb"))
    stop_broker(server, thread)

    assert status.success?
    assert_empty recorded[:after]
    frame = recorded[:frame]
    assert_equal 1, frame.count("\x04"), "handshake frame must contain exactly one \\x04"
    refute_includes frame, "XUS"
  end

  def test_does_not_print_environment_values
    port, _recorded, thread, server = start_fake_broker(
      protocol: :cia,
      reply: "1\x00" + "0^0^1.1^0^0" + "\x7f"
    )
    sentinel = "sentinel-value-392"
    stdout, stderr, status = run_tool(
      *rpms_args("127.0.0.1", port, "cia"),
      extra_env: { "CORVID_CHECK_SENTINEL" => sentinel }
    )
    stop_broker(server, thread)

    assert status.success?, combined(stdout, stderr)
    refute_includes combined(stdout, stderr), sentinel
  end
end
