# frozen_string_literal: true

require "socket"
require "uri"
require "json"

# Minimal HTTP server for ConceptMap/$translate contract tests (real TCP + Net::HTTP).
module StubTerminologyServer
  TRANSLATE_PATH = "/ConceptMap/$translate"

  HTTP_REASONS = {
    200 => "OK",
    301 => "Moved Permanently",
    302 => "Found",
    500 => "Internal Server Error"
  }.freeze

  module_function

  def parameters_resource(result: nil, matches: [])
    params = []
    unless result.nil?
      params << { "name" => "result", "valueBoolean" => result }
    end
    matches.each do |match|
      params << {
        "name" => "match",
        "part" => [
          { "name" => "equivalence", "valueCode" => match.fetch(:equivalence) },
          {
            "name" => "concept",
            "valueCoding" => {
              "system" => match.fetch(:system),
              "code" => match.fetch(:code)
            }
          }
        ]
      }
    end
    { "resourceType" => "Parameters", "parameter" => params }
  end

  def http_response(status, body, content_type: "application/fhir+json")
    reason = HTTP_REASONS.fetch(status, "Unknown")
    payload = body.is_a?(String) ? body : JSON.generate(body)
    header_lines = [
      "HTTP/1.1 #{status} #{reason}",
      "Content-Type: #{content_type}",
      "Content-Length: #{payload.bytesize}",
      "Connection: close",
      "",
      ""
    ].join("\r\n")
    header_lines + payload
  end

  class Session
    attr_reader :port, :requests, :base_url

    def initialize
      @requests = []
      @mutex = Mutex.new
      @handler = nil
      @hang_after_accept = false
      @server = TCPServer.new("127.0.0.1", 0)
      @port = @server.addr[1]
      @base_url = "http://127.0.0.1:#{@port}/fhir"
      @thread = Thread.new { accept_loop }
    end

    def hang_after_accept!
      @hang_after_accept = true
    end

    def on_request(&block)
      @handler = block
    end

    def stop
      @server.close unless @server.closed?
      @thread.kill unless @thread.join(1)
    end

    def request_count
      @mutex.synchronize { @requests.length }
    end

    private

    def accept_loop
      loop do
        client = @server.accept
        if @hang_after_accept
          Thread.new { hang_client(client) }
          next
        end
        Thread.new { serve_client(client) }
      rescue IOError
        break
      end
    end

    def hang_client(client)
      req = read_http_request(client)
      @mutex.synchronize { @requests << req }
      sleep
    rescue StandardError
      nil
    end

    def serve_client(client)
      req = read_http_request(client)
      @mutex.synchronize { @requests << req }
      response = dispatch(req)
      client.write(response) if response
    rescue StandardError
      nil
    ensure
      client.close unless client.closed?
    end

    def dispatch(req)
      if @handler
        @handler.call(req)
      else
        StubTerminologyServer.http_response(404, '{"error":"no handler"}', content_type: "application/json")
      end
    end

    def read_http_request(client)
      header_blob = +""
      while (line = client.gets)
        header_blob << line
        break if line == "\r\n"
      end
      lines = header_blob.lines
      request_line = lines.first&.chomp&.split(" ", 3) || []
      method = request_line[0]
      target = request_line[1] || "/"
      headers = {}
      lines.drop(1).each do |line|
        break if line == "\r\n"

        name, value = line.split(":", 2)
        next if value.nil?

        headers[name.strip.downcase] = value.strip
      end
      uri = URI.parse("http://127.0.0.1#{target}")
      query = uri.query ? URI.decode_www_form(uri.query).to_h : {}
      body = read_request_body(client, headers)
      {
        method: method,
        path: uri.path,
        query: query,
        target: target,
        headers: headers,
        body: body
      }
    end

    def read_request_body(client, headers)
      length = headers["content-length"]
      return "" if length.nil? || length.empty?

      bytes = length.to_i
      return "" if bytes <= 0

      client.read(bytes) || ""
    end
  end

  def start(&block)
    session = Session.new
    session.on_request(&block) if block
    session
  end

  def closed_port
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close
    port
  end
end
