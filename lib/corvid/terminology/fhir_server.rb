# frozen_string_literal: true

require "net/http"
require "openssl"
require "uri"
require "zlib"

module Corvid
  module Terminology
    class FhirServer
      UNREACHABLE = [
        SocketError, SystemCallError, IOError, OpenSSL::OpenSSLError, Net::ProtocolError,
        Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error
      ].freeze
      private_constant :UNREACHABLE

      def self.configured
        config = Corvid.configuration
        uri = base_uri(config.terminology_translate_url)
        timeout = config.terminology_translate_timeout
        [ uri, timeout ] if uri && valid_timeout?(timeout)
      end

      def self.request(uri, timeout, req)
        http = Net::HTTP.new(uri.hostname, uri.port)
        http.use_ssl = uri.scheme == "https"
        http.verify_mode = OpenSSL::SSL::VERIFY_PEER
        http.max_retries = 0
        http.open_timeout = http.read_timeout = http.write_timeout = timeout
        http.request(req)
      rescue Timeout::Error
        :timeout
      rescue *UNREACHABLE
        :unreachable
      end

      def self.base_uri(url)
        return unless url.is_a?(String) && url.valid_encoding? && !url.strip.empty?

        uri = URI.parse(url)
        host_ok = uri.hostname.is_a?(String) && uri.hostname.valid_encoding? && !uri.hostname.strip.empty?
        return unless uri.is_a?(URI::HTTP) && host_ok
        return if uri.query || uri.fragment || uri.userinfo

        uri
      rescue URI::Error, EncodingError
        nil
      end
      private_class_method :base_uri

      def self.valid_timeout?(timeout)
        timeout.is_a?(Numeric) && timeout.real? && timeout.finite? && timeout.positive?
      end
      private_class_method :valid_timeout?
    end
  end
end
