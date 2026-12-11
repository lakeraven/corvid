# frozen_string_literal: true

require "minitest/autorun"
require "minitest/mock"
require "open3"
require "socket"
require "fcntl"

# End-to-end contract for bin/corvid_check_rpms (Mode 1 RPMS broker reachability check).
class CorvidCheckRpmsTest < Minitest::Test
  BIN = File.expand_path("../../bin/corvid_check_rpms", __dir__)
  STAGE_OK = /\A(dns|tcp|handshake) ok \d+ms\z/
  EXIT_CODES_HELP = %w[0 1 2 3 4 5 64].freeze

  CIA_DISCONNECT = "{CIA}\x7f2D\x03UID\x00\x010\x7f".b.freeze
  CIA_DISCONNECT_UID_ONE = "\x03UID\x00\x011".b
  XWB_DISCONNECT = (
    "[XWB]10304" + "\x05" + "#BYE#" + "\x04"
  ).b.freeze

  XWB_CONNECT_127 = (
    "[XWB]1130" + "4" + "\x0aTCPConnect" + "5" + "0" + "009127.0.0.1" + "f" + "0" +
    "0010" + "f" + "0" + "012corvid-check" + "f" + "\x04"
  ).b.freeze

  CIA_ACCEPT_PAYLOAD = "1^0^1.1^^1"

  @check_rpms_script_loaded = false

  def setup
    @servers = []
    @threads = []
    @black_hole_fillers = []
    @black_hole_listener = nil
  end

  def teardown
    @black_hole_fillers.each do |sock|
      sock.close unless sock.closed?
    rescue IOError
      nil
    end
    @black_hole_fillers.clear
    if @black_hole_listener && !@black_hole_listener.closed?
      @black_hole_listener.close
    end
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

  def load_check_rpms_script
    return if self.class.instance_variable_get(:@check_rpms_script_loaded)

    saved_program_name = $PROGRAM_NAME
    $PROGRAM_NAME = "corvid_check_rpms_test"
    load BIN
    self.class.instance_variable_set(:@check_rpms_script_loaded, true)
  ensure
    $PROGRAM_NAME = saved_program_name if saved_program_name
  end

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

  def black_hole_tcp_port
    listener = Socket.new(Socket::AF_INET, Socket::SOCK_STREAM, 0)
    listener.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, 1)
    listener.bind(Addrinfo.tcp("127.0.0.1", 0))
    listener.listen(1)
    port = listener.local_address.ip_port
    @black_hole_listener = listener

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.0
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      probe = Socket.new(Socket::AF_INET, Socket::SOCK_STREAM, 0)
      probe.fcntl(Fcntl::F_SETFL, probe.fcntl(Fcntl::F_GETFL) | Fcntl::O_NONBLOCK)
      begin
        probe.connect_nonblock(Addrinfo.tcp("127.0.0.1", port))
        @black_hole_fillers << probe
      rescue IO::WaitWritable, Errno::EINPROGRESS
        @black_hole_fillers << probe
        ready = IO.select(nil, [ probe ], nil, 0.2)
        return port if ready.nil?
      rescue Errno::ECONNREFUSED, SystemCallError
        probe.close
        break
      end
    end

    nil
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

  def test_help_with_extra_arguments_exits_64
    stdout, stderr, status = run_tool("--help", "--host", "127.0.0.1")
    out = combined(stdout, stderr)
    assert_equal 64, status.exitstatus, out
    assert_match(/FAIL usage:/, out)
  end

  def test_short_help_with_extra_arguments_exits_64
    stdout, stderr, status = run_tool("-h", "--port", "9100")
    out = combined(stdout, stderr)
    assert_equal 64, status.exitstatus, out
    assert_match(/FAIL usage:/, out)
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
      %w[--host 127.0.0.1 --port 9100 --protocol cia --password x],
      %w[--ho 127.0.0.1 --port 9100 --protocol cia],
      %w[--he],
      %w[--version],
      %w[-v],
      [ "--host", " ", "--port", "9100", "--protocol", "cia" ],
      [ "--host", "a b", "--port", "9100", "--protocol", "cia" ],
      [ "--host", "127.0.0.1 ", "--port", "9100", "--protocol", "cia" ],
      %w[--host 127.0.0.1 --port 9100 --protocol cia --timeout 0.05],
      %w[--host 127.0.0.1 --port 9100 --protocol cia --timeout 1e1],
      %w[--host 127.0.0.1 --port 9100 --protocol cia --timeout 0x10],
      [ "--host", "127.0.0.1", "--port", "9100", "--protocol", "cia", "--timeout", " 5" ]
    ]

    cases.each do |args|
      stdout, stderr, status = run_tool(*args)
      out = combined(stdout, stderr)
      assert_equal 64, status.exitstatus, "args #{args.inspect}: #{out}"
      assert_match(/FAIL usage:/, out, "args #{args.inspect}")
    end

    server = TCPServer.new("127.0.0.1", 0)
    closed_port = server.addr[1]
    server.close

    completion_cases = [
      [ "--host", "127.0.0.1", "--port", closed_port.to_s, "--protocol", "cia",
        "--*-completion-bash=--p" ],
      [ "--*-completion-zsh" ],
      [ "--*-completion-bash=--h" ]
    ]
    completion_cases.each do |args|
      stdout, stderr, status = run_tool(*args)
      out = combined(stdout, stderr)
      assert_equal 64, status.exitstatus, "args #{args.inspect}: #{out}"
      assert_match(/FAIL usage:/, out, "args #{args.inspect}")
      out.each_line do |line|
        refute line.start_with?("dns "), "completion usage must not connect (dns): #{line.inspect}"
        refute line.start_with?("tcp "), "completion usage must not connect (tcp): #{line.inspect}"
      end
    end
  end

  def test_valid_timeout_boundaries_do_not_exit_64
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close

    %w[0.1 60].each do |timeout|
      stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia", timeout: timeout))
      out = combined(stdout, stderr)
      refute_equal 64, status.exitstatus, "timeout #{timeout} must not be usage error: #{out}"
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
      reply: "1\x00" + CIA_ACCEPT_PAYLOAD + "\x7f"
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

  def test_cia_accept_shape_valid_live_style_exits_0
    port, _recorded, thread, server = start_fake_broker(
      protocol: :cia,
      reply: "1\x00" + CIA_ACCEPT_PAYLOAD + "\x7f"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert_equal 0, status.exitstatus, combined(stdout, stderr)
    assert_last_stdout_line(stdout, "OK")
  end

  def test_cia_accept_non_ascii_in_payload_exits_2
    port, _recorded, thread, server = start_fake_broker(
      protocol: :cia,
      reply: "1\x00" + "\xff^0^1.1^^1" + "\x7f"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert_equal 2, status.exitstatus, combined(stdout, stderr)
  end

  def test_cia_accept_only_carets_exits_2
    port, _recorded, thread, server = start_fake_broker(protocol: :cia, reply: "1\x00^^^^\x7f")
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert_equal 2, status.exitstatus, combined(stdout, stderr)
  end

  def test_cia_accept_five_pieces_without_dotted_version_exits_2
    port, _recorded, thread, server = start_fake_broker(
      protocol: :cia,
      reply: "1\x00x^y^z^w^extra\x7f"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert_equal 2, status.exitstatus, combined(stdout, stderr)
  end

  def test_cia_accept_four_caret_fields_exits_2
    port, _recorded, thread, server = start_fake_broker(
      protocol: :cia,
      reply: "1\x000^1^1.1^0\x7f"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert_equal 2, status.exitstatus, combined(stdout, stderr)
  end

  def test_cia_accept_valid_five_field_shape_exits_0
    port, _recorded, thread, server = start_fake_broker(
      protocol: :cia,
      reply: "1\x000^1^1.1^0^1\x7f"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert_equal 0, status.exitstatus, combined(stdout, stderr)
    assert_last_stdout_line(stdout, "OK")
  end

  def test_cia_accept_zero_callback_auth_shape_exits_0
    port, _recorded, thread, server = start_fake_broker(
      protocol: :cia,
      reply: "1\x000^0^1.1^0^0\x7f"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert_equal 0, status.exitstatus, combined(stdout, stderr)
    assert_last_stdout_line(stdout, "OK")
  end

  def test_cia_accept_too_few_carets_exits_2
    port, _recorded, thread, server = start_fake_broker(
      protocol: :cia,
      reply: "1\x00" + "0^Access denied" + "\x7f"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert_equal 2, status.exitstatus, combined(stdout, stderr)
  end

  def test_cia_error_reply_exits_1
    port, recorded, thread, server = start_fake_broker(
      protocol: :cia,
      reply: "1\x01" + "refused" + "\x7f"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert_equal 1, status.exitstatus, combined(stdout, stderr)
    assert_last_stdout_line(stdout, "FAIL")
    refute stdout_lines(stdout).any? { |l| l.start_with?("OK") }
    assert_empty recorded[:after], "must not send disconnect after refusal"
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

  def test_cia_accept_broker_closes_before_disconnect_read_exits_0
    port, _recorded, thread, server = start_fake_broker_custom do |client, recorded|
      recorded[:frame] = read_client_frame(client, :cia)
      client.write("1\x00" + CIA_ACCEPT_PAYLOAD + "\x7f")
      client.close
      recorded[:skip_drain] = true
    end

    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert_equal 0, status.exitstatus, combined(stdout, stderr)
    assert_last_stdout_line(stdout, "OK")
  end

  def test_cia_accept_silent_after_disconnect_exits_0_quickly
    port, recorded, thread, server = start_fake_broker_custom do |client, recorded|
      recorded[:frame] = read_client_frame(client, :cia)
      client.write("1\x00" + CIA_ACCEPT_PAYLOAD + "\x7f")
      disconnect = client.read(64)
      recorded[:after] << disconnect if disconnect
      recorded[:skip_drain] = true
      sleep 10
    end

    stdout, stderr, status = nil
    assert_finishes_under(3) do
      stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia", timeout: 5))
    end
    stop_broker(server, thread)

    assert_equal 0, status.exitstatus, combined(stdout, stderr)
    assert_last_stdout_line(stdout, "OK")
    assert_equal CIA_DISCONNECT, recorded[:after]
  end

  def test_xwb_accept_handshake
    port, recorded, thread, server = start_fake_broker(
      protocol: :xwb,
      reply: "\x00\x00accept\x04"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "xwb"))
    stop_broker(server, thread)

    assert_equal 0, status.exitstatus, combined(stdout, stderr)
    assert_equal XWB_CONNECT_127, recorded[:frame]
    assert_last_stdout_line(stdout, "OK")
  end

  def test_xwb_security_refusal_exits_1
    port, recorded, thread, server = start_fake_broker(
      protocol: :xwb,
      reply: "\x05nope!\x00\x04"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "xwb"))
    stop_broker(server, thread)

    assert_equal 1, status.exitstatus, combined(stdout, stderr)
    assert_last_stdout_line(stdout, "FAIL")
    assert_empty recorded[:after], "must not send disconnect after refusal"
  end

  def test_xwb_non_accept_data_exits_1
    port, _recorded, thread, server = start_fake_broker(
      protocol: :xwb,
      reply: "\x00\x00reject\x04"
    )
    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "xwb"))
    stop_broker(server, thread)

    assert_equal 1, status.exitstatus, combined(stdout, stderr)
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
    fail_line = stdout_lines(stdout).find { |l| l.start_with?("handshake FAIL") }
    assert fail_line, "expected handshake FAIL line in #{stdout.inspect}"
    assert_includes fail_line, "closed"
  end

  def test_handshake_reset_after_cia_connect_exits_2
    port, _recorded, thread, server = start_fake_broker_custom do |client, recorded|
      recorded[:frame] = read_client_frame(client, :cia)
      client.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [ 1, 0 ].pack("ii"))
      client.close
      recorded[:skip_drain] = true
    end

    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia", timeout: 1))
    stop_broker(server, thread)

    out = combined(stdout, stderr)
    assert_equal 2, status.exitstatus, out
    assert stdout_lines(stdout).any? { |l| l.start_with?("handshake FAIL") },
           "expected handshake FAIL line in #{stdout.inspect}"
    refute_match(/unexpected error/i, out)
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

  def test_wrong_protocol_cia_reply_to_xwb_client_exits_2
    port, _recorded, thread, server = start_fake_broker_custom do |client, recorded|
      read_client_frame(client, :xwb)
      client.write("1\x01x\x7f")
      client.close
      recorded[:skip_drain] = true
    end

    stdout, stderr, status = run_tool(*rpms_args("127.0.0.1", port, "xwb", timeout: 1))
    stop_broker(server, thread)

    assert_equal 2, status.exitstatus, combined(stdout, stderr)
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

  def test_read_only_cia_accept_sends_disconnect_only
    forbidden = [ "AUTH", "XUS", "AV CODE" ]
    port, recorded, thread, server = start_fake_broker_custom do |client, recorded|
      recorded[:frame] = read_client_frame(client, :cia)
      client.write("1\x00" + CIA_ACCEPT_PAYLOAD + "\x7f")
      disconnect = client.read(64)
      recorded[:after] << disconnect if disconnect
      client.write("2\x00\x7f")
      recorded[:skip_drain] = true
    end

    _stdout, _stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert status.success?
    assert_equal CIA_DISCONNECT, recorded[:after]
    refute_includes recorded[:after], CIA_DISCONNECT_UID_ONE,
                    "disconnect must use UID 0, not session UID 1"
    stream = recorded[:frame] + recorded[:after]
    forbidden.each do |needle|
      refute_includes stream, needle
    end
  end

  def test_cia_bytes_after_connect_never_contain_uid_one_disconnect
    port, recorded, thread, server = start_fake_broker_custom do |client, recorded|
      recorded[:frame] = read_client_frame(client, :cia)
      client.write("1\x00" + CIA_ACCEPT_PAYLOAD + "\x7f")
      drain_client(client, recorded[:after])
    end

    _stdout, _stderr, status = run_tool(*rpms_args("127.0.0.1", port, "cia"))
    stop_broker(server, thread)

    assert status.success?
    refute_empty recorded[:after], "expected post-connect bytes including disconnect"
    refute_includes recorded[:after], CIA_DISCONNECT_UID_ONE,
                    "post-connect traffic must not use UID 1 on disconnect"
  end

  def test_read_only_xwb_accept_sends_disconnect_only
    port, recorded, thread, server = start_fake_broker(
      protocol: :xwb,
      reply: "\x00\x00accept\x04"
    )
    _stdout, _stderr, status = run_tool(*rpms_args("127.0.0.1", port, "xwb"))
    stop_broker(server, thread)

    assert status.success?
    assert_equal XWB_DISCONNECT, recorded[:after]
    refute recorded[:after].start_with?("[XWB]11302"),
           "disconnect must be a command chunk, not an RPC chunk"
    refute_includes recorded[:frame], "XUS"
    refute_includes recorded[:frame] + recorded[:after], "AUTH"
  end

  def test_source_has_no_environment_reference
    refute_match(/\bENV\b/, File.read(BIN))
  end

  def test_does_not_print_environment_values
    port, _recorded, thread, server = start_fake_broker(
      protocol: :cia,
      reply: "1\x00" + CIA_ACCEPT_PAYLOAD + "\x7f"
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

  def test_tcp_connect_all_addresses_timeout_exits_3
    load_check_rpms_script
    silent_port = black_hole_tcp_port
    skip "could not create a reliable TCP black hole within 1 second" if silent_port.nil?

    addresses = [
      Addrinfo.tcp("127.0.0.1", silent_port),
      Addrinfo.tcp("127.0.0.1", silent_port)
    ]
    reporter = CheckRpmsReporter.new
    tcp = CheckRpmsTcp.new(reporter)
    error = nil
    stdout = nil

    stdout, = capture_io do
      error = assert_raises(SystemExit) { tcp.connect(addresses, 0.3) }
    end

    assert_equal CheckRpmsStatus::TIMEOUT, error.status
    assert_match(/tcp FAIL/, stdout)
  end

  def test_tcp_connect_per_address_timeout_reaches_live_port
    load_check_rpms_script
    silent_port = black_hole_tcp_port
    skip "could not create a reliable TCP black hole within 1 second" if silent_port.nil?

    live_server = TCPServer.new("127.0.0.1", 0)
    live_port = live_server.addr[1]
    @servers << live_server
    accept_thread = Thread.new { live_server.accept }

    addresses = [
      Addrinfo.tcp("127.0.0.1", silent_port),
      Addrinfo.tcp("127.0.0.1", live_port)
    ]
    reporter = CheckRpmsReporter.new
    tcp = CheckRpmsTcp.new(reporter)
    socket = nil

    begin
      socket = tcp.connect(addresses, 0.5)
    rescue SystemExit => error
      flunk "expected a connected socket, but connect exited with status #{error.status}"
    end
    assert_instance_of Socket, socket
    assert_equal live_port, socket.remote_address.ip_port
  ensure
    accept_thread&.kill
    socket&.close unless socket.nil? || socket.closed?
  end

  def test_tcp_connect_continues_after_socket_new_failure
    load_check_rpms_script
    live_server = TCPServer.new("127.0.0.1", 0)
    live_port = live_server.addr[1]
    @servers << live_server
    accept_thread = Thread.new { live_server.accept }

    addresses = [
      Addrinfo.tcp("127.0.0.1", live_port),
      Addrinfo.tcp("127.0.0.1", live_port)
    ]
    reporter = CheckRpmsReporter.new
    tcp = CheckRpmsTcp.new(reporter)
    original_new = Socket.method(:new)
    calls = 0
    socket = nil

    socket = Socket.stub(
      :new,
      lambda do |*args, **kwargs, &block|
        calls += 1
        raise Errno::EAFNOSUPPORT, "synthetic" if calls == 1

        original_new.call(*args, **kwargs, &block)
      end
    ) do
      begin
        socket = tcp.connect(addresses, 2)
      rescue SystemExit => error
        flunk "expected a connected socket, but connect exited with status #{error.status}"
      end
    end

    assert_instance_of Socket, socket
    assert_equal live_port, socket.remote_address.ip_port
  ensure
    accept_thread&.kill
    socket&.close unless socket.nil? || socket.closed?
  end

  def test_tcp_connect_all_socket_new_failures_exit_4
    load_check_rpms_script
    live_server = TCPServer.new("127.0.0.1", 0)
    live_port = live_server.addr[1]
    @servers << live_server

    addresses = [
      Addrinfo.tcp("127.0.0.1", live_port),
      Addrinfo.tcp("127.0.0.1", live_port)
    ]
    reporter = CheckRpmsReporter.new
    tcp = CheckRpmsTcp.new(reporter)
    error = nil
    stdout = nil

    Socket.stub(:new, ->(*_args, **_kwargs, &_block) { raise Errno::EAFNOSUPPORT, "synthetic" }) do
      stdout, = capture_io do
        error = assert_raises(SystemExit) { tcp.connect(addresses, 0.5) }
      end
    end

    assert_equal CheckRpmsStatus::TCP, error.status
    assert_match(/tcp FAIL/, stdout)
  end

  def test_tcp_connect_empty_address_list_exits_5
    load_check_rpms_script
    reporter = CheckRpmsReporter.new
    tcp = CheckRpmsTcp.new(reporter)
    error = nil
    stdout = nil

    stdout, = capture_io do
      error = assert_raises(SystemExit) { tcp.connect([], 0.5) }
    end

    assert_equal CheckRpmsStatus::DNS, error.status
    assert_match(/no address/, stdout)
  end
end
