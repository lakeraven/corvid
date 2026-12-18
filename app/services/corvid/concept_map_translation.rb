# frozen_string_literal: true

module Corvid
  # ConceptMap/$translate for the current tenant.
  #
  # Only maps with status "active" are consulted. Comparison is exact:
  # codes and systems are not stripped, case-folded, or coerced. A
  # string that contains a NUL byte is missing input and is not
  # queried. Queries go through Corvid::ConceptMap and
  # Corvid::ConceptMapElement, so the tenant default scope applies and
  # a missing tenant raises MissingTenantContextError.
  #
  # Known means at least one active map passes every supplied filter:
  # the code system in the requested direction, plus url and target
  # system when those were given. If none does, the outcome is
  # :unknown_system (the map could not be determined). No element for
  # a code on the maps that passed is outcome :no_mapping: no mapping
  # was recorded, never an equivalent match. An element with
  # equivalence unmatched or disjoint is returned, and if every match
  # is one of those the outcome is :unmatched. One other equivalence
  # makes the outcome :mapped.
  #
  # target_system and url nil mean the filter is not applied. A
  # non-string, blank, or NUL-containing value is :missing_input and
  # is not ignored. reverse must be exactly true or false. Each
  # outcome has one fixed message. The message never includes the
  # caller's code, system, or other input.
  class ConceptMapTranslation
    MESSAGES = {
      mapped: "A mapping was found.",
      missing_input: "The translation request is missing required input.",
      unknown_system: "No active concept map matches the code system and filters.",
      no_mapping: "No mapping is recorded for the code.",
      unmatched: "The code is recorded as unmatched."
    }.freeze

    NEGATIVE_EQUIVALENCES = %w[unmatched disjoint].freeze

    INVERSE_EQUIVALENCE = {
      "wider" => "narrower",
      "narrower" => "wider",
      "subsumes" => "specializes",
      "specializes" => "subsumes"
    }.freeze

    # url, then version with nil first, then element id.
    MATCH_ORDER = Arel.sql(
      "corvid_concept_maps.url ASC, corvid_concept_maps.version ASC NULLS FIRST, " \
      "corvid_concept_map_elements.id ASC"
    ).freeze

    Match = Data.define(:equivalence, :system, :code, :display, :source)
    Result = Data.define(:result, :outcome, :message, :matches)

    def self.translate(code:, system:, target_system: nil, url: nil, reverse: false)
      new(code, system, target_system, url, reverse).call
    end

    def initialize(code, system, target_system, url, reverse)
      @code = code
      @system = system
      @target_system = target_system
      @url = url
      @reverse = reverse
    end

    def call
      return finish(:missing_input, []) unless inputs_acceptable?
      return finish(:unknown_system, []) unless system_known?

      matches = build_matches
      finish(classify(matches), matches)
    end

    private

    def inputs_acceptable?
      present_string?(@code) && present_string?(@system) && boolean_reverse? &&
        optional_filter?(@target_system) && optional_filter?(@url)
    end

    def present_string?(value)
      value.instance_of?(::String) && !value.include?("\u0000") && !value.strip.empty?
    end

    def boolean_reverse?
      @reverse.equal?(true) || @reverse.equal?(false)
    end

    def optional_filter?(value)
      value.nil? || present_string?(value)
    end

    def system_known?
      filtered_maps.exists?
    end

    def active_for_system
      scope = Corvid::ConceptMap.where(status: "active")
      if @reverse
        scope.where(target_system: @system)
      else
        scope.where(source_system: @system)
      end
    end

    def filtered_maps
      scope = active_for_system
      scope = scope.where(url: @url) unless @url.nil?
      return scope if @target_system.nil?

      column = @reverse ? :source_system : :target_system
      scope.where(column => @target_system)
    end

    def build_matches
      matched_elements.map { |element| match_for(element) }
    end

    def matched_elements
      elements = Corvid::ConceptMapElement.where(concept_map_id: filtered_maps.select(:id))
      # Unmatched rows store a null target code, so a reverse lookup by
      # a present target code cannot return them.
      elements = if @reverse
        elements.where(target_code: @code)
      else
        elements.where(source_code: @code)
      end
      elements.joins(:concept_map).preload(:concept_map).order(MATCH_ORDER)
    end

    def match_for(element)
      map = element.concept_map
      if @reverse
        reverse_match(element, map)
      else
        forward_match(element, map)
      end
    end

    def forward_match(element, map)
      Match.new(
        equivalence: element.equivalence,
        system: map.target_system,
        code: element.target_code,
        display: element.target_display,
        source: map.url
      )
    end

    def reverse_match(element, map)
      Match.new(
        equivalence: invert_equivalence(element.equivalence),
        system: map.source_system,
        code: element.source_code,
        display: element.source_display,
        source: map.url
      )
    end

    def invert_equivalence(equivalence)
      INVERSE_EQUIVALENCE.fetch(equivalence, equivalence)
    end

    def classify(matches)
      return :no_mapping if matches.empty?
      return :mapped if matches.any? { |match| !NEGATIVE_EQUIVALENCES.include?(match.equivalence) }

      :unmatched
    end

    def finish(outcome, matches)
      Result.new(
        result: outcome == :mapped,
        outcome: outcome,
        message: MESSAGES.fetch(outcome),
        matches: matches.freeze
      ).freeze
    end
  end
end
