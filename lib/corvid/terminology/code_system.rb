# frozen_string_literal: true

module Corvid
  module Terminology
    # One version of a code system, indexed from a FHIR R4 CodeSystem resource.
    # A concept with no status property is unknown (active nil), never active.
    class CodeSystem
      class Concept
        attr_reader :code, :display, :active, :designations

        def initialize(code:, display:, active:, designations:)
          @code = code
          @display = display
          @active = active
          @designations = designations
        end
      end

      attr_reader :url, :version

      def self.from_fhir(hash)
        url = hash["url"]
        version = hash["version"]
        raise ArgumentError, "code system url is blank" if blank?(url)
        raise ExpansionError.new(:code_system_version_missing, url.to_s) if blank?(version)

        new(url.to_s, version.to_s, hash["concept"])
      end

      def self.blank?(value)
        value.nil? || value.to_s.strip.empty?
      end
      private_class_method :blank?

      def initialize(url, version, raw_concepts)
        @url = url
        @version = version
        @by_code = {}
        @ordered = []
        @roots = []
        @children = Hash.new { |map, key| map[key] = [] }
        ingest(raw_concepts, nil)
      end

      def concept(code)
        @by_code[code.to_s]
      end

      # Top-level concept records, in document order. Nested codes are still
      # returned by #concept and included in #all_concepts.
      def concepts
        @roots.map { |code| @by_code[code] }
      end

      def all_concepts
        @ordered.map { |code| @by_code[code] }
      end

      # Transitive child codes, excluding +code+ itself.
      def descendants_of(code)
        pending = @children[code.to_s].dup
        seen = {}
        result = []
        until pending.empty?
          child = pending.pop
          next if seen[child]

          seen[child] = true
          result << child
          pending.concat(@children[child])
        end
        result
      end

      private

      def ingest(raw_concepts, nesting_parent)
        Array(raw_concepts).each do |raw|
          ingest_one(raw, nesting_parent)
        end
      end

      def ingest_one(raw, nesting_parent)
        return unless raw.is_a?(Hash)

        code = raw["code"].to_s
        raise ArgumentError, "concept code is blank" if code.empty?

        store_concept(code, raw, nesting_parent)
        link_parent(nesting_parent, code)
        parent_codes(raw).each { |parent| link_parent(parent, code) }
        ingest(raw["concept"], code)
      end

      def store_concept(code, raw, nesting_parent)
        return if @by_code.key?(code)

        @by_code[code] = build_concept(code, raw)
        @ordered << code
        @roots << code if nesting_parent.nil?
      end

      def build_concept(code, raw)
        Concept.new(
          code: code,
          display: raw["display"],
          active: active_flag(raw),
          designations: designations_from(raw)
        )
      end

      def link_parent(parent, child)
        return if parent.nil? || parent.empty? || parent == child

        @children[parent] << child unless @children[parent].include?(child)
      end

      def parent_codes(raw)
        Array(raw["property"]).filter_map do |prop|
          next unless prop.is_a?(Hash) && prop["code"] == "parent"

          parent = prop["valueCode"].to_s
          parent unless parent.empty?
        end
      end

      def active_flag(raw)
        properties = Array(raw["property"]).select { |prop| prop.is_a?(Hash) }
        status = properties.find { |prop| prop["code"] == "status" && prop.key?("valueCode") }
        return status_active(status["valueCode"]) if status

        inactive = properties.find { |prop| prop["code"] == "inactive" && prop.key?("valueBoolean") }
        return if inactive.nil?

        boolean_active(inactive["valueBoolean"])
      end

      def status_active(value)
        case value
        when "active" then true
        when "retired", "inactive", "deprecated" then false
        end
      end

      def boolean_active(value)
        return unless value == true || value == false

        !value
      end

      def designations_from(raw)
        Array(raw["designation"]).filter_map do |item|
          deep_copy(item) if item.is_a?(Hash)
        end
      end

      def deep_copy(value)
        case value
        when Hash
          value.each_with_object({}) { |(key, nested), copy| copy[key.to_s] = deep_copy(nested) }
        when Array
          value.map { |nested| deep_copy(nested) }
        else
          value
        end
      end
    end
  end
end
