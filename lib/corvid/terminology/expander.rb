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

      Entry = Struct.new(
        :system, :version, :code, :display, :active, :designations,
        keyword_init: true
      ) do
        def identity
          [ system, version, code ]
        end

        def to_contains(include_designations)
          body = { "system" => system, "version" => version, "code" => code, "display" => display }
          body["inactive"] = true if active == false
          body["designation"] = designations if include_designations && designations.any?
          body
        end
      end

      def initialize(registry:, max_expansion_size: DEFAULT_MAX_EXPANSION_SIZE)
        raise ArgumentError, "registry is required" if registry.nil?

        @registry = registry
        @max_expansion_size = max_expansion_size
      end

      def expand(value_set = nil, url: nil, filter: nil, count: nil, offset: 0,
                 active_only: false, include_designations: false)
        active_only = flag!(active_only, "activeOnly")
        include_designations = flag!(include_designations, "includeDesignations")
        validate_page!(count, offset)
        matched, used = gather(value_set, url)
        matched = sort_entries(narrow(matched, filter, active_only))
        page = slice_page(matched, count, offset)
        assemble(value_set, url, matched, page, used, filter, count, offset, active_only, include_designations)
      end

      private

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
          fail!(:invalid_parameter, "valueSet") unless value_set.is_a?(Hash)
          compose_entries(value_set, used)
        end
        [ entries, used.uniq ]
      end

      def implicit_entries(url, used)
        text = url.to_s
        isa = ISA_URL.match(text)
        return isa_entries(isa[1], used) if isa
        return all_entries(resolve_system(SNOMED_SYSTEM, nil, used)) if ALL_URL.match?(text)

        fail!(:unknown_value_set, text)
      end

      def isa_entries(code, used)
        cs = resolve_system(SNOMED_SYSTEM, nil, used)
        fail!(:unknown_code, "#{cs.url}|#{code}") if cs.concept(code).nil?

        ([ code ] + cs.descendants_of(code)).uniq.map { |item| entry_for(cs, item) }
      end

      def compose_entries(value_set, used)
        compose = value_set["compose"]
        fail!(:unsupported_compose, "compose") unless compose.is_a?(Hash)

        included = union_entries(clause_list(compose, "include", used))
        excluded = union_entries(clause_list(compose, "exclude", used))
        subtract_entries(included, excluded)
      end

      def clause_list(compose, key, used)
        return [] if key == "exclude" && !compose.key?("exclude")

        clauses = compose[key]
        fail!(:unsupported_compose, key) unless clauses.is_a?(Array)
        clauses.map { |clause| clause_entries(clause, used) }
      end

      def clause_entries(clause, used)
        validate_clause!(clause)
        cs = resolve_system(clause["system"].to_s, clause_version(clause), used)
        sets = filter_sets(cs, clause)
        listed = concept_set(cs, clause)
        sets << listed if listed
        return all_entries(cs) if sets.empty?

        intersect_entries(sets)
      end

      def validate_clause!(clause)
        fail!(:unsupported_compose, "include") unless clause.is_a?(Hash)
        fail!(:unsupported_compose, "valueSet") if clause.key?("valueSet")
        fail!(:unsupported_compose, "system") if clause["system"].to_s.empty?
      end

      def clause_version(clause)
        clause.key?("version") ? clause["version"] : nil
      end

      def filter_sets(cs, clause)
        return [] unless clause.key?("filter")

        filters = clause["filter"]
        fail!(:unsupported_filter, "filter") unless filters.is_a?(Array)
        filters.map { |filter| entries_for_filter(cs, filter) }
      end

      def entries_for_filter(cs, filter)
        fail!(:unsupported_filter, "filter") unless filter.is_a?(Hash)

        property = filter["property"].to_s
        op = filter["op"].to_s
        value = filter["value"].to_s
        unless property == "concept" && (op == "is-a" || op == "descendent-of")
          fail!(:unsupported_filter, "#{property} #{op}")
        end
        fail!(:unknown_code, "#{cs.url}|#{value}") if cs.concept(value).nil?

        codes = cs.descendants_of(value)
        codes = [ value, *codes ] if op == "is-a"
        codes.uniq.map { |code| entry_for(cs, code) }
      end

      # Listed codes intersect filter results: a code must satisfy both.
      def concept_set(cs, clause)
        return nil unless clause.key?("concept")

        listed = clause["concept"]
        fail!(:unsupported_compose, "concept") unless listed.is_a?(Array)
        listed.map { |item| required_code(cs, item) }.uniq.map { |code| entry_for(cs, code) }
      end

      def required_code(cs, item)
        code = item.is_a?(Hash) ? item["code"].to_s : ""
        fail!(:unknown_code, "#{cs.url}|#{code}") if cs.concept(code).nil?
        code
      end

      def all_entries(cs)
        cs.all_concepts.map { |concept| entry_for(cs, concept.code) }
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
        sets.each { |entries| entries.each { |entry| by_code[entry.code] ||= entry } }
        shared.map { |code| by_code[code] }
      end

      def union_entries(lists)
        by_key = {}
        lists.each { |list| list.each { |entry| by_key[entry.identity] ||= entry } }
        by_key.values
      end

      def subtract_entries(included, excluded)
        keys = excluded.to_h { |entry| [ entry.identity, true ] }
        included.reject { |entry| keys[entry.identity] }
      end

      def narrow(entries, filter, active_only)
        filtered = apply_filter(entries, filter)
        assert_known_status!(filtered) if active_only
        active_only ? filtered.select(&:active) : filtered
      end

      def apply_filter(entries, filter)
        return entries if filter.nil?
        fail!(:invalid_parameter, "filter") unless filter.is_a?(String)

        needle = filter.downcase
        entries.select { |entry| entry.display.to_s.downcase.include?(needle) }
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
        window = entries.drop(offset)
        count.nil? ? window : window.first(count)
      end

      def assert_affordable!(total, count, offset)
        if count.nil?
          remaining = [ total - offset, 0 ].max
          return if remaining <= @max_expansion_size

          fail!(:too_costly, "offset #{offset} selects #{remaining}")
        end
        return if count <= @max_expansion_size

        fail!(:too_costly, "count #{count}")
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
          "identifier" => identifier_for(value_set, url, filter, count, offset, active_only, include_designations, used),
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

      def identifier_for(value_set, url, filter, count, offset, active_only, include_designations, used)
        payload = {
          "source" => value_set ? canonicalize(value_set["compose"]) : url,
          "filter" => filter,
          "count" => count,
          "offset" => offset,
          "active_only" => active_only,
          "include_designations" => include_designations,
          "systems" => used.sort
        }
        "urn:corvid:expansion:#{Digest::SHA256.hexdigest(JSON.generate(canonicalize(payload)))}"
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
