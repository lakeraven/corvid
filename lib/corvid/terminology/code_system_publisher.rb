# frozen_string_literal: true

require "json"
require "uri"
require "corvid/terminology/fhir_server"

module Corvid
  module Terminology
    class CodeSystemPublisher
      Result = Data.define(:status, :reason)

      def publish(code_system)
        configured = FhirServer.configured
        return fail_with(:not_configured) unless configured

        uri, timeout = configured
        found = lookup(uri, timeout, code_system)
        found.is_a?(Result) ? found : decide(found, uri, timeout, code_system)
      end

      private

      def lookup(base, timeout, code_system)
        response = FhirServer.request(resource_uri(base, code_system), timeout,
                                      Net::HTTP::Get.new(resource_uri(base, code_system), "Accept" => "application/fhir+json"))
        return fail_with(response) if response.is_a?(Symbol)
        return fail_with(:http_error) unless response.is_a?(Net::HTTPSuccess)

        parse_bundle(response.body.to_s)
      end

      def decide(entries, base, timeout, code_system)
        matches = matching_systems(entries, code_system)
        return fail_with(:ambiguous) if matches.size > 1
        return Result.new(status: :unchanged, reason: nil) if matches.one? && matches.first["concept"] == code_system["concept"]

        put(base, timeout, code_system)
      end

      def put(base, timeout, code_system)
        req = Net::HTTP::Put.new(resource_uri(base, code_system))
        req["Content-Type"] = "application/fhir+json"
        req.body = JSON.generate(code_system)
        response = FhirServer.request(resource_uri(base, code_system), timeout, req)
        return fail_with(response) if response.is_a?(Symbol)
        return Result.new(status: :published, reason: nil) if [ 200, 201 ].include?(response.code.to_i)

        fail_with(:http_error)
      end

      def parse_bundle(body)
        resource = JSON.parse(body)
        return fail_with(:malformed_response) unless resource.is_a?(Hash) && resource["resourceType"] == "Bundle"

        entries = resource["entry"]
        return [] if entries.nil?

        entries.is_a?(Array) ? entries : fail_with(:malformed_response)
      rescue JSON::ParserError
        fail_with(:malformed_response)
      end

      def matching_systems(entries, code_system)
        entries.filter_map do |entry|
          resource = entry["resource"] if entry.is_a?(Hash)
          next unless resource.is_a?(Hash) && resource["resourceType"] == "CodeSystem"
          next unless resource["url"] == code_system["url"] && resource["version"] == code_system["version"]

          resource
        end
      end

      def resource_uri(base, code_system)
        uri = base.dup
        uri.path = "#{base.path.chomp('/')}/CodeSystem"
        uri.query = URI.encode_www_form("url" => code_system["url"], "version" => code_system["version"])
        uri
      end

      def fail_with(reason)
        Result.new(status: :could_not_publish, reason:)
      end
    end
  end
end
