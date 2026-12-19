# frozen_string_literal: true

require "digest"
require "json"
require "time"

module Corvid
  module Terminology
    # Expands a ValueSet compose, or a SNOMED implicit value set URL, against
    # a Registry. An expansion that cannot be completed raises ExpansionError.
    class Expander
      DEFAULT_MAX_EXPANSION_SIZE = 10_000
      SNOMED_SYSTEM = "http://snomed.info/sct"
      ISA_URL = /\A#{Regexp.escape(SNOMED_SYSTEM)}\?fhir_vs=isa\/([^\/?#]+)\z/
      ALL_URL = /\A#{Regexp.escape(SNOMED_SYSTEM)}\?fhir_vs\z/
      COMPOSE_KEYS = %w[include exclude inactive].freeze
      CLAUSE_KEYS = %w[system version concept filter].freeze
      CONCEPT_KEYS = %w[code display].freeze
      FILTER_KEYS = %w[property op value].freeze
      UNKNOWN_STATUS_URL = "urn:corvid:terminology:concept-status-unknown"

      Entry = Struct.new(
        :system, :version, :code, :display, :active, :designations,
        keyword_init: true
      ) do
        def identity
          [ system, version, code ]
        end

        def code_key
          [ system, code ]
        end

        def to_contains(include_designations)
          body = {
            "system" => deep_copy(system),
            "version" => deep_copy(version),
            "code" => deep_copy(code),
            "display" => deep_copy(display)
          }
          body["inactive"] = true if active == false
          body["extension"] = unknown_status_extension if active.nil?
          body["designation"] = deep_copy(designations) if include_designations && designations.any?
          body
        end

        def unknown_status_extension
          [ { "url" => UNKNOWN_STATUS_URL, "valueBoolean" => true } ]
        end

        private

        # Contains rows must not share strings or designation objects with the
        # registry or the caller's ValueSet. Mutating a result cannot change
        # a later expansion.
        def deep_copy(value)
          case value
          when String
            value.dup
          when Hash
            value.each_with_object({}) do |(key, nested), copy|
              copy[deep_copy(key)] = deep_copy(nested)
            end
          when Array
            value.map { |nested| deep_copy(nested) }
          else
            value
          end
        end
      end

      def initialize(registry:, max_expansion_size: DEFAULT_MAX_EXPANSION_SIZE)
        @registry = registry
        @max_expansion_size = max_expansion_size
      end

      def expand(value_set = nil, url: nil, filter: nil, count: nil, offset: 0,
                 active_only: false, include_designations: false)
        ensure_registry!
        active_only = flag!(active_only, "activeOnly")
        include_designations = flag!(include_designations, "includeDesignations")
        validate_page!(count, offset)
        filter = omit_blank_filter(filter)
        matched, used = gather(value_set, url)
        active_only = compose_active_only(value_set, active_only)
        matched = sort_entries(narrow(matched, filter, active_only))
        page = slice_page(matched, count, offset)
        assemble(value_set, url, matched, page, used, filter, count, offset, active_only, include_designations)
      end

      private

      def ensure_registry!
        fail!(:unknown_code_system, "no terminology registry configured") if @registry.nil?
      end

      def flag!(value, name)
        return value if value == true || value == false

        fail!(:invalid_parameter, name)
      end

      def validate_page!(count, offset)
        fail!(:invalid_parameter, "offset") unless offset.is_a?(Integer) && offset >= 0
        return if count.nil? || (count.is_a?(Integer) && count >= 0)

        fail!(:invalid_parameter, "count")
      end

      def gather(value_set, url)
        used = []
        entries = if value_set.nil?
          implicit_entries(url, used)
        else
          explicit_entries(value_set, used)
        end
        [ entries, used.uniq ]
      end

      def explicit_entries(value_set, used)
        fail!(:invalid_parameter, "valueSet") unless value_set.is_a?(Hash)
        fail!(:invalid_parameter, "resourceType") unless value_set["resourceType"] == "ValueSet"
        compose_entries(value_set, used)
      end

      def implicit_entries(url, used)
        text = url.to_s
        isa = ISA_URL.match(text)
        return isa_entries(isa[1], used) if isa
        return implicit_all_entries(used) if ALL_URL.match?(text)

        fail!(:unknown_value_set, text)
      end

      def implicit_all_entries(used)
        cs = resolve_system(SNOMED_SYSTEM, nil, used)
        assert_complete!(cs)
        all_entries(cs)
      end

      def isa_entries(code, used)
        cs = resolve_system(SNOMED_SYSTEM, nil, used)
        assert_complete!(cs)
        assert_isa_hierarchy!(cs)
        fail!(:unknown_code, "#{cs.url}|#{code}") if cs.concept(code).nil?

        ([ code ] + cs.descendants_of(code)).uniq.map { |item| entry_for(cs, item) }
      end

      def compose_entries(value_set, used)
        compose = value_set["compose"]
        fail!(:unsupported_compose, "compose") unless compose.is_a?(Hash)
        assert_allowed!(compose, COMPOSE_KEYS)
        assert_inactive_flag!(compose)
        included = union_entries(clause_list(compose, "include", used))
        excluded = union_entries(clause_list(compose, "exclude", used))
        subtract_entries(included, excluded)
      end

      def assert_inactive_flag!(compose)
        return unless compose.key?("inactive")

        flag = compose["inactive"]
        fail!(:unsupported_compose, "inactive") unless flag == true || flag == false
      end

      def compose_active_only(value_set, active_only)
        return active_only unless value_set.is_a?(Hash)

        compose = value_set["compose"]
        return active_only unless compose.is_a?(Hash) && compose["inactive"] == false

        true
      end

      def clause_list(compose, key, used)
        return [] if key == "exclude" && !compose.key?("exclude")

        clauses = compose[key]
        fail!(:unsupported_compose, key) unless clauses.is_a?(Array)
        fail!(:unsupported_compose, key) if clauses.empty?
        clauses.map { |clause| clause_entries(clause, used) }
      end

      def clause_entries(clause, used)
        validate_clause!(clause)
        cs = resolve_system(clause["system"].to_s, clause_version(clause), used)
        filters = filter_list(clause)
        assert_complete!(cs) if filters.any? || !clause.key?("concept")
        listed = concept_set(cs, clause)
        sets = filters.map { |filter| entries_for_filter(cs, filter) }
        sets << listed if listed
        return all_entries(cs) if sets.empty?

        intersect_entries(sets)
      end

      def validate_clause!(clause)
        fail!(:unsupported_compose, "include") unless clause.is_a?(Hash)
        assert_allowed!(clause, CLAUSE_KEYS)
        fail!(:unsupported_compose, "system") if clause["system"].to_s.empty?
      end

      def clause_version(clause)
        return nil unless clause.key?("version")

        version = clause["version"]
        fail!(:unsupported_compose, "version") unless version.is_a?(String) && !version.empty?
        version
      end

      def assert_allowed!(hash, allowed)
        extra = hash.keys.map(&:to_s) - allowed
        fail!(:unsupported_compose, extra.first) if extra.any?
      end

      def filter_list(clause)
        return [] unless clause.key?("filter")

        filters = clause["filter"]
        fail!(:unsupported_filter, "filter") unless filters.is_a?(Array)
        fail!(:unsupported_compose, "filter") if filters.empty?
        filters
      end

      def entries_for_filter(cs, filter)
        fail!(:unsupported_filter, "filter") unless filter.is_a?(Hash)
        assert_allowed!(filter, FILTER_KEYS)
        property = filter["property"].to_s
        op = filter["op"].to_s
        value = filter_value!(filter["value"])
        unless property == "concept" && (op == "is-a" || op == "descendent-of")
          fail!(:unsupported_filter, "#{property} #{op}")
        end
        assert_isa_hierarchy!(cs)
        fail!(:unknown_code, "#{cs.url}|#{value}") if cs.concept(value).nil?

        codes = cs.descendants_of(value)
        codes = [ value, *codes ] if op == "is-a"
        codes.uniq.map { |code| entry_for(cs, code) }
      end

      def filter_value!(value)
        fail!(:unsupported_compose, "value") unless value.is_a?(String) && !value.empty?
        value
      end

      # Listed codes intersect filter results: a code must satisfy both.
      def concept_set(cs, clause)
        return nil unless clause.key?("concept")

        listed = clause["concept"]
        fail!(:unsupported_compose, "concept") unless listed.is_a?(Array)
        fail!(:unsupported_compose, "concept") if listed.empty?
        listed.map { |item| entry_for_listed(cs, item) }
      end

      def entry_for_listed(cs, item)
        code = required_code(cs, item)
        apply_display(entry_for(cs, code), item)
      end

      def required_code(cs, item)
        fail!(:unsupported_compose, "concept") unless item.is_a?(Hash)
        assert_allowed!(item, CONCEPT_KEYS)
        code = item["code"]
        fail!(:unsupported_compose, "code") unless code.is_a?(String) && !code.empty?
        fail!(:unknown_code, "#{cs.url}|#{code}") if cs.concept(code).nil?
        code
      end

      def apply_display(entry, item)
        return entry unless item.key?("display")

        display = item["display"]
        fail!(:unsupported_compose, "display") unless display.is_a?(String)
        entry_with_display(entry, display)
      end

      def entry_with_display(entry, display)
        Entry.new(
          system: entry.system,
          version: entry.version,
          code: entry.code,
          display: display.dup,
          active: entry.active,
          designations: entry.designations
        )
      end

      def all_entries(cs)
        cs.all_concepts.map { |concept| entry_for(cs, concept.code) }
      end

      def assert_complete!(cs)
        return if cs.complete?

        fail!(:incomplete_code_system, "#{cs.url}|#{cs.version}")
      end

      def assert_isa_hierarchy!(cs)
        return if cs.hierarchy_meaning == "is-a"

        fail!(:unsupported_filter, "hierarchyMeaning")
      end

      def entry_for(cs, code)
        concept = cs.concept(code)
        fail!(:unknown_code, "#{cs.url}|#{code}") if concept.nil?

        Entry.new(
          system: cs.url,
          version: cs.version,
          code: concept.code,
          display: concept.display,
          active: concept.active,
          designations: concept.designations
        )
      end

      def resolve_system(url, version, used)
        cs = @registry.resolve(url, version)
        used << "#{cs.url}|#{cs.version}"
        cs
      end

      def intersect_entries(sets)
        shared = sets.map { |entries| entries.map(&:code).uniq }.reduce(:&)
        return [] if shared.nil? || shared.empty?

        by_code = {}
        sets.each { |entries| entries.each { |entry| by_code[entry.code] = entry } }
        shared.map { |code| by_code[code] }
      end

      def union_entries(lists)
        by_key = {}
        lists.each { |list| list.each { |entry| by_key[entry.identity] ||= entry } }
        by_key.values
      end

      # Exclusion is by system and code. A different version still removes the
      # code, so an exclude never leaves a wider expansion than the include.
      def subtract_entries(included, excluded)
        keys = excluded.to_h { |entry| [ entry.code_key, true ] }
        included.reject { |entry| keys[entry.code_key] }
      end

      def narrow(entries, filter, active_only)
        filtered = apply_filter(entries, filter)
        assert_known_status!(filtered) if active_only
        active_only ? filtered.select(&:active) : filtered
      end

      def omit_blank_filter(filter)
        return nil if filter.nil?

        text = utf8_parameter!(filter, "filter")
        text.match?(/\A\p{White_Space}*\z/) ? nil : filter
      end

      def apply_filter(entries, filter)
        return entries if filter.nil?

        needle = utf8_parameter!(filter, "filter").downcase
        entries.select { |entry| display_text(entry).include?(needle) }
      end

      def display_text(entry)
        utf8_parameter!(entry.display.to_s, "filter").downcase
      end

      def utf8_parameter!(value, name)
        fail!(:invalid_parameter, name) unless value.is_a?(String)

        text = value.dup.force_encoding(Encoding::UTF_8)
        fail!(:invalid_parameter, name) unless text.valid_encoding?
        text
      end

      def assert_known_status!(entries)
        unknown = entries.find { |entry| entry.active.nil? }
        return if unknown.nil?

        fail!(:concept_status_unknown, "#{unknown.system}|#{unknown.code}")
      end

      def sort_entries(entries)
        entries.sort_by { |entry| [ entry.system, entry.code, entry.version ] }
      end

      def slice_page(entries, count, offset)
        assert_affordable!(entries.size, count, offset)
        # Compare first. drop/first convert offset to a long and raise RangeError when it does not fit.
        return [] if offset >= entries.size

        window = entries.drop(offset)
        count.nil? ? window : window.first(count)
      end

      def assert_affordable!(total, count, offset)
        return assert_unbounded!(total, offset) if count.nil?
        return if count <= @max_expansion_size

        fail!(:too_costly, "count #{count}")
      end

      def assert_unbounded!(total, offset)
        remaining = offset >= total ? 0 : total - offset
        return if remaining <= @max_expansion_size

        fail!(:too_costly, "offset #{offset} selects #{remaining}")
      end

      def assemble(value_set, url, matched, page, used, filter, count, offset, active_only, include_designations)
        result = { "resourceType" => "ValueSet" }
        copy_metadata(result, value_set, url)
        result["expansion"] = expansion_body(
          value_set, url, matched, page, used, filter, count, offset, active_only, include_designations
        )
        result
      end

      def copy_metadata(result, value_set, url)
        if value_set
          %w[url version name status].each do |field|
            result[field] = value_set[field] if value_set.key?(field)
          end
          return
        end

        result["url"] = url
        result["status"] = "active"
      end

      def expansion_body(value_set, url, matched, page, used, filter, count, offset, active_only, include_designations)
        {
          "identifier" => identifier_for(value_set, url, filter, active_only, include_designations, used),
          "timestamp" => Time.now.utc.iso8601,
          "total" => matched.size,
          "offset" => offset,
          "parameter" => parameters_for(used, active_only, include_designations, offset, count, filter),
          "contains" => page.map { |entry| entry.to_contains(include_designations) }
        }
      end

      def parameters_for(used, active_only, include_designations, offset, count, filter)
        list = used.sort.map { |uri| { "name" => "used-codesystem", "valueUri" => uri } }
        list << { "name" => "activeOnly", "valueBoolean" => active_only }
        list << { "name" => "includeDesignations", "valueBoolean" => include_designations }
        list << { "name" => "offset", "valueInteger" => offset }
        list << { "name" => "count", "valueInteger" => count } unless count.nil?
        list << { "name" => "filter", "valueString" => filter } unless filter.nil?
        list
      end

      def identifier_for(value_set, url, filter, active_only, include_designations, used)
        payload = canonicalize(identifier_payload(value_set, url, filter, active_only, include_designations, used))
        assert_utf8_tree!(payload)
        "urn:corvid:expansion:#{Digest::SHA256.hexdigest(JSON.generate(payload))}"
      rescue JSON::GeneratorError, EncodingError
        fail!(:invalid_parameter, "valueSet")
      end

      def identifier_payload(value_set, url, filter, active_only, include_designations, used)
        {
          "source" => value_set ? value_set["compose"] : url,
          "url" => value_set ? value_set["url"] : url,
          "version" => value_set ? value_set["version"] : nil,
          "filter" => filter,
          "active_only" => active_only,
          "include_designations" => include_designations,
          "systems" => used.sort
        }
      end

      def assert_utf8_tree!(value)
        case value
        when String
          fail!(:invalid_parameter, "valueSet") unless utf8_text?(value)
        when Hash
          value.each do |key, nested|
            assert_utf8_tree!(key)
            assert_utf8_tree!(nested)
          end
        when Array
          value.each { |nested| assert_utf8_tree!(nested) }
        end
      end

      def utf8_text?(value)
        value.dup.force_encoding(Encoding::UTF_8).valid_encoding?
      end

      def canonicalize(value)
        case value
        when Hash
          value.sort_by { |key, _| key.to_s }.each_with_object({}) do |(key, nested), copy|
            copy[key.to_s] = canonicalize(nested)
          end
        when Array
          value.map { |nested| canonicalize(nested) }
        else
          value
        end
      end

      def fail!(reason, detail = nil)
        raise ExpansionError.new(reason, detail)
      end
    end
  end
end
