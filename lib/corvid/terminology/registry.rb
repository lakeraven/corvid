# frozen_string_literal: true

module Corvid
  module Terminology
    # In-memory url+version index. Empty until a host registers code systems.
    class Registry
      def initialize
        @by_key = {}
        @by_url = Hash.new { |map, url| map[url] = [] }
      end

      def register(code_system)
        key = version_key(code_system.url, code_system.version)
        if @by_key.key?(key)
          raise ArgumentError, "code system already registered: #{code_system.url}|#{code_system.version}"
        end

        @by_key[key] = code_system
        @by_url[code_system.url] << code_system
        code_system
      end

      def resolve(url, version = nil)
        versions = @by_url[url]
        raise ExpansionError.new(:unknown_code_system, url) if versions.empty?

        return only_version(url, versions) if version.nil?

        found = @by_key[version_key(url, version)]
        raise ExpansionError.new(:unknown_code_system_version, "#{url}|#{version}") if found.nil?

        found
      end

      private

      def only_version(url, versions)
        return versions.first if versions.size == 1

        raise ExpansionError.new(:ambiguous_code_system_version, url)
      end

      def version_key(url, version)
        [ url, version ].freeze
      end
    end
  end
end
