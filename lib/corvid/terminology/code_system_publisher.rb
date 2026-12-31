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
        headers = { "Accept" => "application/fhir+json", "Cache-Control" => "no-cache" }
        response = FhirServer.request(resource_uri(base, code_system), timeout,
                                      Net::HTTP::Get.new(resource_uri(base, code_system), headers))
        return fail_with(response) if response.is_a?(Symbol)
        return fail_with(:http_error) unless response.code.to_i == 200

        parse_bundle(response.body.to_s)
      end

      def decide(bundle, base, timeout, code_system)
        entries = bundle["entry"]
        entries = [] if entries.nil?
        return fail_with(:malformed_response) unless entries.is_a?(Array)

        matches = matching_systems(entries, code_system)
        return fail_with(:ambiguous) if matches.size > 1
        return fail_with(:malformed_response) if next_page?(bundle)
        return Result.new(status: :unchanged, reason: nil) if matches.one? && same_copy?(matches.first, code_system)

        put(base, timeout, code_system)
      end

      def put(base, timeout, code_system)
        req = Net::HTTP::Put.new(resource_uri(base, code_system))
        req["Content-Type"] = "application/fhir+json"
        req["Prefer"] = "return=representation"
        req.body = JSON.generate(code_system)
        response = FhirServer.request(resource_uri(base, code_system), timeout, req)
        confirm_put(response, code_system)
      end

      def confirm_put(response, code_system)
        return fail_with(:outcome_unknown) if response.is_a?(Symbol)
        return fail_with(:http_error) unless [ 200, 201 ].include?(response.code.to_i)
        return Result.new(status: :published, reason: nil) if echoed_system?(response.body.to_s, code_system)

        fail_with(:outcome_unknown)
      end

      def echoed_system?(body, code_system)
        resource = JSON.parse(body)
        resource.is_a?(Hash) && resource["resourceType"] == "CodeSystem" &&
          resource["url"] == code_system["url"] && resource["version"] == code_system["version"] &&
          same_copy?(resource, code_system)
      rescue JSON::ParserError
        false
      end

      def parse_bundle(body)
        resource = JSON.parse(body)
        return fail_with(:malformed_response) unless resource.is_a?(Hash) && resource["resourceType"] == "Bundle"

        resource
      rescue JSON::ParserError
        fail_with(:malformed_response)
      end

      def next_page?(bundle)
        links = bundle["link"]
        links.is_a?(Array) && links.any? { |link| link.is_a?(Hash) && link["relation"] == "next" }
      end

      def matching_systems(entries, code_system)
        entries.filter_map do |entry|
          resource = entry["resource"] if entry.is_a?(Hash)
          next unless resource.is_a?(Hash) && resource["resourceType"] == "CodeSystem"
          next unless resource["url"] == code_system["url"] && resource["version"] == code_system["version"]

          resource
        end
      end

      def same_copy?(stored, code_system)
        stored["status"] == code_system["status"] && stored["content"] == code_system["content"] &&
          concept_keys(stored["concept"]) == concept_keys(code_system["concept"])
      end

      def concept_keys(concepts)
        concepts.map { |concept| concept_key(concept) }.sort_by { |key| key.map(&:to_s) } if concepts.is_a?(Array)
      end

      def concept_key(concept)
        return [] unless concept.is_a?(Hash)

        statuses = Array(concept["property"]).filter_map do |prop|
          prop["valueCode"] if prop.is_a?(Hash) && prop["code"] == "status"
        end
        [ concept["code"], concept["display"], statuses, concept_keys(concept["concept"]) ]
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
