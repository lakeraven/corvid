# frozen_string_literal: true

require "net/http"
require "uri"
require "json"
require "openssl"
require "zlib"

module Corvid
  module Terminology
    # Translator adapter for a FHIR R4 terminology server's ConceptMap/$translate.
    #
    # Reads +terminology_translate_url+ (the server's FHIR base URL) and
    # +terminology_translate_timeout+ on every call and sends exactly one GET.
    # Any unexpected status or body yields :could_not_determine, never :no_match.
    class FhirTranslateClient
      EQUIVALENCES = %w[
        relatedto equivalent equal wider subsumes narrower specializes inexact unmatched disjoint
      ].freeze
      UNUSABLE = %w[unmatched disjoint].freeze
      # R4 leaves the direction of these server-defined for reverse=true, so reverse calls report nil.
      DIRECTIONAL = %w[wider narrower subsumes specializes].freeze

      UNREACHABLE_ERRORS = [
        SocketError, SystemCallError, IOError, OpenSSL::OpenSSLError, Net::ProtocolError,
        Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error
      ].freeze

      class Malformed < StandardError; end
      private_constant :Malformed

      def translate(code:, system:, target_system:, reverse: false)
        config = Corvid.configuration
        uri = base_uri(config.terminology_translate_url)
        timeout = config.terminology_translate_timeout
        return failure(:not_configured) unless uri && valid_timeout?(timeout)

        query = { code: code, system: system, targetsystem: target_system }
        query[:reverse] = "true" if reverse
        uri.path = "#{uri.path.chomp('/')}/ConceptMap/$translate"
        uri.query = URI.encode_www_form(query)
        interpret(fetch(uri, timeout), target_system, reverse)
      end

      private

      def failure(reason)
        Translator::Result.undetermined(reason)
      end

      def base_uri(url)
        return unless Translator.present_string?(url)

        uri = URI.parse(url)
        return unless uri.is_a?(URI::HTTP) && Translator.present_string?(uri.hostname)
        return if uri.query || uri.fragment || uri.userinfo

        uri
      rescue URI::Error, EncodingError
        nil
      end

      def valid_timeout?(timeout)
        timeout.is_a?(Numeric) && timeout.real? && timeout.finite? && timeout.positive?
      end

      # Returns the response, or the failure reason symbol.
      def fetch(uri, timeout)
        http = Net::HTTP.new(uri.hostname, uri.port)
        http.use_ssl = uri.scheme == "https"
        http.verify_mode = OpenSSL::SSL::VERIFY_PEER
        http.max_retries = 0 # Net::HTTP otherwise retries idempotent GETs.
        http.open_timeout = http.read_timeout = http.write_timeout = timeout
        http.request(Net::HTTP::Get.new(uri, "Accept" => "application/fhir+json"))
      rescue Timeout::Error
        :timeout
      rescue *UNREACHABLE_ERRORS
        :unreachable
      end

      def interpret(response, target_system, reverse)
        return failure(response) if response.is_a?(Symbol)
        return failure(:http_error) unless response.is_a?(Net::HTTPSuccess)

        matches = parse(response.body.to_s, target_system)
        if reverse
          matches.each { |match| match[:equivalence] = nil if DIRECTIONAL.include?(match[:equivalence]) }
        end
        Translator::Result.from_matches(matches)
      rescue JSON::ParserError, Malformed
        failure(:malformed_response)
      end

      def parse(body, target_system)
        resource = JSON.parse(body)
        ensure!(resource.is_a?(Hash) && resource["resourceType"] == "Parameters")
        parameters = objects!(resource["parameter"])
        found = only!(parameters, "result")["valueBoolean"]
        ensure!(found.equal?(true) || found.equal?(false))
        matches = named(parameters, "match").filter_map { |match| parse_match(match, target_system) }
        ensure!(found == matches.any?)
        matches
      end

      # Returns the usable match, or nil for an unmatched/disjoint one.
      # R4 allows only an unmatched match to omit its concept.
      def parse_match(match, target_system)
        parts = objects!(match["part"])
        equivalence = only!(parts, "equivalence")["valueCode"]
        ensure!(EQUIVALENCES.include?(equivalence))
        return if equivalence == "unmatched" && named(parts, "concept").empty?

        coding = only!(parts, "concept")["valueCoding"]
        ensure!(coding.is_a?(Hash) && coding.values_at("system", "code").all? { |v| Translator.present_string?(v) })
        return if UNUSABLE.include?(equivalence)

        ensure!(coding["system"] == target_system)
        { code: coding["code"], system: coding["system"], equivalence: equivalence }
      end

      def objects!(list)
        ensure!(list.is_a?(Array) && list.all?(Hash))
        list
      end

      def named(list, name)
        list.select { |entry| entry["name"] == name }
      end

      def only!(list, name)
        entries = named(list, name)
        ensure!(entries.one?)
        entries.first
      end

      def ensure!(condition)
        raise Malformed unless condition
      end
    end
  end
end
