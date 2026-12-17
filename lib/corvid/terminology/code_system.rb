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

      attr_reader :url, :version, :content, :hierarchy_meaning

      def self.from_fhir(hash)
        url = hash["url"]
        version = hash["version"]
        raise ArgumentError, "code system url is blank" if blank?(url)
        raise ExpansionError.new(:code_system_version_missing, url.to_s) if blank?(version)

        new(
          url.to_s,
          version.to_s,
          hash["concept"],
          content: hash["content"],
          hierarchy_meaning: hash["hierarchyMeaning"]
        )
      end

      def self.blank?(value)
        value.nil? || value.to_s.strip.empty?
      end
      private_class_method :blank?

      def initialize(url, version, raw_concepts, content: nil, hierarchy_meaning: nil)
        @url = url
        @version = version
        @content = content
        @hierarchy_meaning = hierarchy_meaning
        @by_code = {}
        @ordered = []
        @roots = []
        @children = {}
        ingest(raw_concepts, nil)
        assert_references!
        assert_no_cycle!
      end

      # True only when content is exactly "complete". Absent content is not complete.
      def complete?
        content == "complete"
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
        pending = child_list(code.to_s).dup
        seen = {}
        result = []
        until pending.empty?
          child = pending.pop
          next if seen[child]

          seen[child] = true
          result << child
          pending.concat(child_list(child))
        end
        result
      end

      private

      def ingest(raw_concepts, nesting_parent)
        return if raw_concepts.nil?
        return raw_concepts.each { |raw| ingest_one(raw, nesting_parent) } if raw_concepts.is_a?(Array)

        label = nesting_parent || "concept"
        raise ArgumentError, "concept is not an array: #{label}"
      end

      def ingest_one(raw, nesting_parent)
        raise ArgumentError, "concept entry is not an object: #{raw.inspect}" unless raw.is_a?(Hash)

        code = string_code!(raw["code"])
        assert_property_list!(raw, code)
        store_concept(code, raw, nesting_parent)
        link_parent(nesting_parent, code)
        referenced_codes(raw, "parent").each { |parent| link_parent(parent, code) }
        referenced_codes(raw, "child").each { |child| link_parent(code, child) }
        ingest(raw["concept"], code)
      end

      def store_concept(code, raw, nesting_parent)
        raise ArgumentError, "duplicate concept code: #{code}" if @by_code.key?(code)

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

      def assert_property_list!(raw, code)
        return unless raw.key?("property")

        properties = raw["property"]
        return if properties.is_a?(Array) && properties.all? { |prop| prop.is_a?(Hash) }

        raise ArgumentError, "concept property is not an array of objects: #{code}"
      end

      def link_parent(parent, child)
        return if parent.nil? || parent.empty?

        add_child(parent, child)
      end

      def add_child(parent, child)
        children = (@children[parent] ||= [])
        children << child unless children.include?(child)
      end

      def child_list(code)
        @children.fetch(code, [])
      end

      def referenced_codes(raw, property_code)
        Array(raw["property"]).filter_map do |prop|
          next unless prop.is_a?(Hash) && prop["code"] == property_code

          code_reference(prop, property_code)
        end
      end

      def code_reference(prop, property_code)
        has_code = prop.key?("valueCode")
        has_coding = prop.key?("valueCoding")
        raise ArgumentError, "#{property_code} property is missing a code" unless has_code || has_coding
        raise ArgumentError, "#{property_code} property has multiple codes" if has_code && has_coding
        return string_code!(prop["valueCode"]) if has_code

        coding_code!(prop["valueCoding"])
      end

      def coding_code!(coding)
        raise ArgumentError, "concept code is not an object: #{coding.inspect}" unless coding.is_a?(Hash)

        string_code!(coding["code"])
      end

      def string_code!(code)
        return code if code.is_a?(String) && !code.empty?

        raise ArgumentError, "concept code is not a string: #{code.inspect}"
      end

      def assert_references!
        @children.each do |parent, children|
          assert_defined_code!(parent)
          children.each { |child| assert_defined_code!(child) }
        end
      end

      def assert_defined_code!(code)
        return if @by_code.key?(code)

        raise ArgumentError, "concept code is not defined: #{code}"
      end

      def assert_no_cycle!
        state = {}
        @by_code.each_key { |code| walk_hierarchy(code, state) }
      end

      def walk_hierarchy(code, state)
        return if state[code] == :done
        raise ArgumentError, "concept code cycles: #{code}" if state[code] == :open

        state[code] = :open
        child_list(code).each { |child| walk_hierarchy(child, state) }
        state[code] = :done
      end

      def active_flag(raw)
        properties = hash_properties(raw)
        statuses = properties.select { |prop| prop["code"] == "status" }
        inactives = properties.select { |prop| prop["code"] == "inactive" }
        return nil if statuses.size > 1 || inactives.size > 1

        status_value = statuses.empty? ? nil : read_status(statuses.first)
        inactive_value = inactives.empty? ? nil : read_inactive(inactives.first)
        combine_active(status_value, inactive_value, statuses.size, inactives.size)
      end

      def hash_properties(raw)
        Array(raw["property"]).select { |prop| prop.is_a?(Hash) }
      end

      def read_status(prop)
        return nil unless prop.key?("valueCode")

        status_active(prop["valueCode"])
      end

      def read_inactive(prop)
        return nil unless prop.key?("valueBoolean")

        boolean_active(prop["valueBoolean"])
      end

      def combine_active(status_value, inactive_value, status_count, inactive_count)
        if status_count == 1 && inactive_count == 1
          return nil unless status_value == inactive_value

          return status_value
        end
        return status_value if status_count == 1
        return inactive_value if inactive_count == 1

        nil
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
