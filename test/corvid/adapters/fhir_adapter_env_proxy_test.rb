# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "net/http"
require "socket"
require "uri"
require "corvid/adapters/fhir_adapter"

# Spec for corvid#1233: cleartext loopback FHIR calls must not honour ENV
# http_proxy / HTTP_PROXY when no explicit proxy_uri is configured.
class Corvid::Adapters::FhirAdapterEnvProxyTest < Minitest::Test
  SYNTHETIC_TOKEN = "synthetic-bearer-spec-1233"
  PATIENT_ID = "pt-spec-1233"
  FHIR_PATH = "/fhir"
  READ_WAIT = 2

  def setup
    @env_snapshot = %w[http_proxy HTTP_PROXY https_proxy HTTPS_PROXY no_proxy NO_PROXY].to_h do |key|
      [ key, ENV[key] ]
    end
    @servers = []
    @threads = []
  end

  def teardown
    @servers.each { |srv| srv.close unless srv.closed? }
    @threads.each { |thr| thr.join(2) }
    @env_snapshot.each { |key, value| restore_env(key, value) }
  end

  # --- positive control -------------------------------------------------------

  def test_plain_net_http_honours_env_proxy_for_ipv4_mapped_loopback_literal
    proxy_bytes = start_proxy_listener
    apply_env_proxy(@proxy_url)

    target_port = 19_933
    uri = URI("http://[::ffff:127.0.0.1]:#{target_port}/")
    Net::HTTP.get_response(uri)

    wait_for_listener(@proxy_thread)
    refute_empty proxy_bytes,
                 "positive control: ENV http_proxy must route Net::HTTP to the proxy listener"
  end

  # --- requirement A: direct loopback, no env proxy ---------------------------

  def test_http_127_0_0_1_loopback_skips_env_proxy
    assert_loopback_request_direct_to_peer(
      base_url: "http://127.0.0.1:%<port>d#{FHIR_PATH}",
      peer_bind: "127.0.0.1"
    )
  end

  def test_http_ipv4_mapped_loopback_literal_skips_env_proxy
    assert_loopback_request_direct_to_peer(
      base_url: "http://[::ffff:127.0.0.1]:%<port>d#{FHIR_PATH}",
      peer_bind: "127.0.0.1"
    )
  end

  def test_http_ipv6_loopback_literal_skips_env_proxy
    unless ipv6_loopback_available?
      skip "IPv6 loopback (::1) is not available on this host"
    end

    assert_loopback_request_direct_to_peer(
      base_url: "http://[::1]:%<port>d#{FHIR_PATH}",
      peer_bind: "::1"
    )
  end

  def test_http_localhost_domain_skips_env_proxy
    host = "app.localhost"
    resolve = resolves_to_loopback?(host)

    proxy_bytes = start_proxy_listener
    apply_env_proxy(@proxy_url)

    peer_bytes, peer_port = start_peer_listener("127.0.0.1")
    base_url = format("http://%s:%d%s", host, peer_port, FHIR_PATH)
    adapter = build_adapter(base_url)
    adapter.find_patient(PATIENT_ID)

    wait_for_listener(@peer_thread)

    assert_empty proxy_bytes,
                 "proxy listener must not receive cleartext credentials for #{host}"
    return unless resolve

    assert_peer_received_token(peer_bytes)
  end

  # --- requirement B: https honours env proxy ---------------------------------

  def test_https_keeps_environment_proxy
    proxy_bytes = start_proxy_listener
    apply_https_env_proxy(@proxy_url)

    adapter = Corvid::Adapters::FhirAdapter.new(
      base_url: "https://fhir.example.test/fhir",
      bearer_token: SYNTHETIC_TOKEN,
      open_timeout: READ_WAIT,
      read_timeout: READ_WAIT
    )

    assert_raises(OpenSSL::SSL::SSLError) do
      adapter.find_patient(PATIENT_ID)
    end

    wait_for_listener(@proxy_thread)
    assert_match(/CONNECT fhir\.example\.test:443 HTTP\/1\./i, proxy_bytes)
    refute_includes proxy_bytes, "Authorization"
    refute_includes proxy_bytes, SYNTHETIC_TOKEN
  end

  # --- requirement D: explicit IPv6 loopback proxy_uri ------------------------

  def test_explicit_ipv6_loopback_proxy_uri_over_cleartext_is_usable
    unless ipv6_loopback_available?
      skip "IPv6 loopback (::1) is not available on this host"
    end

    proxy_bytes = start_proxy_listener(bind_host: "::1")
    _peer_bytes, peer_port = start_peer_listener("127.0.0.1")
    base_url = "http://127.0.0.1:#{peer_port}#{FHIR_PATH}"

    adapter = Corvid::Adapters::FhirAdapter.new(
      base_url: base_url,
      bearer_token: SYNTHETIC_TOKEN,
      allow_insecure_http: true,
      proxy_uri: @proxy_url,
      open_timeout: READ_WAIT,
      read_timeout: READ_WAIT
    )

    begin
      adapter.find_patient(PATIENT_ID)
    rescue *Corvid::Adapters::FhirAdapter::CLINICAL_READ_ERRORS
      # Recording proxy returns an empty body; the read may fail after the proxy logs the request.
    end

    wait_for_listener(@proxy_thread)

    absolute = "http://127.0.0.1:#{peer_port}#{FHIR_PATH}/Patient/#{PATIENT_ID}"
    assert_match(
      /GET #{Regexp.escape(absolute)} HTTP\/1\./i,
      proxy_bytes,
      "proxy listener must receive absolute URL request"
    )
  end

  # --- requirement C: explicit non-loopback proxy_uri -------------------------

  def test_explicit_non_loopback_proxy_uri_refused_before_any_byte_sent
    proxy_bytes = start_proxy_listener
    apply_env_proxy(@proxy_url)

    assert_raises(Corvid::Adapters::FhirAdapter::InsecureTransportError) do
      Corvid::Adapters::FhirAdapter.new(
        base_url: "http://127.0.0.1:8080#{FHIR_PATH}",
        bearer_token: SYNTHETIC_TOKEN,
        allow_insecure_http: true,
        proxy_uri: "http://proxy.example.com:3128"
      )
    end

    sleep 0.2
    assert_empty proxy_bytes, "proxy listener must not receive bytes when construction refuses"
  end

  private

  def build_adapter(base_url)
    Corvid::Adapters::FhirAdapter.new(
      base_url: base_url,
      bearer_token: SYNTHETIC_TOKEN,
      allow_insecure_http: true,
      open_timeout: READ_WAIT,
      read_timeout: READ_WAIT
    )
  end

  def assert_loopback_request_direct_to_peer(base_url:, peer_bind:)
    proxy_bytes = start_proxy_listener
    apply_env_proxy(@proxy_url)

    peer_bytes, peer_port = start_peer_listener(peer_bind)
    url = format(base_url, port: peer_port)
    adapter = build_adapter(url)
    adapter.find_patient(PATIENT_ID)

    wait_for_listener(@peer_thread)

    assert_empty proxy_bytes, "proxy listener must not receive cleartext credentials for #{url}"
    assert_peer_received_token(peer_bytes)
  end

  def assert_peer_received_token(peer_bytes)
    refute_empty peer_bytes, "peer must receive the FHIR request"
    assert_match(
      /Authorization:\s+Bearer\s+#{Regexp.escape(SYNTHETIC_TOKEN)}/i,
      peer_bytes,
      "peer request must carry the synthetic bearer token"
    )
  end

  def start_proxy_listener(bind_host: "127.0.0.1")
    @proxy_bytes = +""
    @proxy_url = start_recording_listener(@proxy_bytes, bind_host: bind_host, peer: false)
    @proxy_bytes
  end

  def start_peer_listener(bind_host)
    peer_bytes = +""
    port = start_recording_listener(peer_bytes, bind_host: bind_host, peer: true)
    [ peer_bytes, port ]
  end

  def start_recording_listener(into, bind_host: "127.0.0.1", peer: false)
    server = TCPServer.new(bind_host, 0)
    port = server.addr[1]
    @servers << server

    thread = Thread.new do
      client = server.accept
    rescue IOError
      nil
    else
      begin
        read_http_request(client, into)
        if into.start_with?("CONNECT ")
          client.write("HTTP/1.1 200 Connection established\r\n\r\n")
        else
          body = peer ? patient_response_body : ""
          client.write(minimal_http_response(body))
        end
      ensure
        client.close
      end
    end
    if peer
      @peer_thread = thread
    else
      @proxy_thread = thread
    end
    @threads << thread

    if peer
      port
    elsif bind_host == "::1"
      "http://[::1]:#{port}"
    else
      "http://127.0.0.1:#{port}"
    end
  end

  def read_http_request(io, into, timeout: READ_WAIT)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until into.include?("\r\n\r\n")
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      break if remaining <= 0

      readable, = IO.select([ io ], nil, nil, remaining)
      break unless readable

      into << io.readpartial(4096)
    end
  rescue EOFError, Errno::ECONNRESET, IOError
    nil
  end

  def wait_for_listener(thread)
    thread.join(READ_WAIT + 1)
  end

  def patient_response_body
    JSON.generate(
      "resourceType" => "Patient",
      "id" => PATIENT_ID,
      "name" => [ { "family" => "SYNTH", "given" => [ "SPEC" ] } ],
      "birthDate" => "1990-01-01",
      "gender" => "unknown"
    )
  end

  def minimal_http_response(body)
    "HTTP/1.1 200 OK\r\n" \
      "Content-Type: application/fhir+json\r\n" \
      "Content-Length: #{body.bytesize}\r\n" \
      "Connection: close\r\n\r\n#{body}"
  end

  def apply_env_proxy(proxy_url)
    ENV["http_proxy"] = proxy_url
    ENV["HTTP_PROXY"] = proxy_url
    ENV.delete("no_proxy")
    ENV.delete("NO_PROXY")
  end

  def apply_https_env_proxy(proxy_url)
    ENV["http_proxy"] = proxy_url
    ENV["HTTP_PROXY"] = proxy_url
    ENV["https_proxy"] = proxy_url
    ENV["HTTPS_PROXY"] = proxy_url
    ENV.delete("no_proxy")
    ENV.delete("NO_PROXY")
  end

  def restore_env(key, value)
    if value.nil?
      ENV.delete(key)
    else
      ENV[key] = value
    end
  end

  def ipv6_loopback_available?
    server = TCPServer.new("::1", 0)
    port = server.addr[1]
    thread = Thread.new do
      client = server.accept
      client.write("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
      client.close
    rescue IOError
      nil
    end
    response = Net::HTTP.get_response(URI("http://[::1]:#{port}/"))
    thread.join(READ_WAIT)
    server.close
    response.is_a?(Net::HTTPSuccess)
  rescue SystemCallError, SocketError
    false
  end

  def resolves_to_loopback?(host)
    Addrinfo.getaddrinfo(host, nil, nil, :STREAM).any? do |info|
      info.ipv4_loopback? || info.ipv6_loopback?
    end
  rescue SocketError
    false
  end
end
