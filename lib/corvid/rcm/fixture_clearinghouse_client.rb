# frozen_string_literal: true

require "yaml"

require_relative "blank"
require_relative "clearinghouse_client"
require_relative "edi_835_reader"

module Corvid
  module Rcm
    # A `ClearinghouseClient` backed by synthetic 835 files and a canned
    # acknowledgment table. No network, no credentials, no clock skew — the
    # same inputs always produce the same outputs, so the posting and routing
    # logic can be tested against real X12 syntax without a payer connection.
    #
    # Validation and submission share one edit list (`rejection_edits`).
    # Validating does not record a submission; only `submit_claim` does.
    #
    # The 835 fixtures are parsed, not hand-built as hashes: if the reader
    # mis-parses a segment the tests fail, which is the point.
    class FixtureClearinghouseClient < ClearinghouseClient
      FIXTURE_DIR = File.expand_path("fixtures/835", __dir__)
      ACKNOWLEDGMENT_TABLE = File.expand_path("data/clearinghouse_acknowledgments.yml", __dir__)

      # Scenarios in a stable order — the order `fetch_remittances` returns.
      SCENARIOS = %w[
        clean_full_pay
        partial_pay_patient_responsibility
        denial_missing_information_co16
        denial_duplicate_co18
        denial_timely_filing_co29
        denial_medical_necessity_co50
        denial_bundled_co97
        denial_authorization_required_co197
        denial_unmapped_reason_code
      ].freeze

      # A front-door edit every clearinghouse runs: no billing provider NPI,
      # no claim. Modelled here so a rejection can be produced from a claim's
      # own content, not only from the canned table.
      MISSING_BILLING_NPI_EDIT = AcknowledgmentEdit.new(
        code: "A7:562",
        description: "Entity's National Provider Identifier (NPI) — the billing provider NPI is missing from the claim.",
        element: "NM1*85 billing provider",
        level: "claim"
      )

      def initialize(scenarios: SCENARIOS, fixture_dir: FIXTURE_DIR,
                     acknowledgment_table: ACKNOWLEDGMENT_TABLE, clock: -> { Time.now.utc })
        @scenarios = Array(scenarios)
        @fixture_dir = fixture_dir
        @clock = clock
        @table = YAML.safe_load_file(acknowledgment_table)
        @rejections = string_keyed_rejections(@table, acknowledgment_table)
        @submitted = []
      end

      # Every claim handed to `submit_claim`, in order. Phase 0's stand-in for
      # the submission event log (wave 2, with #507).
      attr_reader :submitted

      # Front-end edits for this claim, from the same list `submit_claim`
      # will apply. Does not append to `submitted`. `raw_reference` stays
      # nil: this client has no transport handle to return.
      #
      # If the edits cannot be computed (a broken canned table), the answer is
      # not valid with `ClaimValidation::INCOMPLETE_EDIT`, never valid; the
      # exception message and claim identifier are not repeated. `incomplete?`
      # separates "could not determine" from "determined no". `submit_claim`
      # still raises in that case.
      def validate_claim(claim)
        raise ArgumentError, "validate_claim expects a Claim" unless claim.is_a?(Claim)

        edits = begin
          rejection_edits(claim)
        rescue StandardError
          return ClaimValidation.new(
            claim_identifier: claim.identifier,
            valid: false,
            edits: [ ClaimValidation::INCOMPLETE_EDIT ],
            raw_reference: nil
          )
        end
        ClaimValidation.new(
          claim_identifier: claim.identifier,
          valid: edits.empty?,
          edits: edits,
          raw_reference: nil
        )
      end

      def submit_claim(claim)
        edits = rejection_edits(claim)
        @submitted << claim
        return acknowledgment(claim, :accepted, transaction_set: default_transaction_set) if edits.empty?

        acknowledgment(claim, :rejected,
                       transaction_set: transaction_set_for(claim),
                       edits: edits)
      end

      # An undated remittance is kept rather than filtered out: dropping one
      # because its date is unknown would be dropping money silently.
      def fetch_remittances(date_range: nil)
        @scenarios.map { |scenario| remittance(scenario) }.select do |rem|
          date_range.nil? || rem.payment_date.nil? || date_range.cover?(rem.payment_date)
        end
      end

      # One scenario by name, e.g. `client.remittance("denial_duplicate_co18")`.
      def remittance(scenario)
        path = fixture_path(scenario)
        raise ArgumentError, "no 835 fixture for scenario #{scenario.inspect}" unless File.exist?(path)

        Edi835Reader.read(path)
      end

      def scenarios
        @scenarios.dup
      end

      private

      def fixture_path(scenario)
        File.join(@fixture_dir, "#{scenario}.835")
      end

      def rejections
        @rejections
      end

      # Index `rejections` by each key's literal text as written in the YAML
      # file, so an unquoted `0012345`, `12_345`, `0x1F`, `1.50`, `NO` or `~`
      # matches a claim identifier spelled exactly that way and is never
      # re-read as an octal, a hex number, a float, a boolean or nil. The
      # values come from the safe-loaded table; the key texts come from the
      # parsed node tree, paired in file order. If the keys cannot be paired
      # one to one (a non-scalar key, an alias, or keys that collapse to one
      # value) construction raises ArgumentError with a fixed message that
      # names no key, and so does a pair of keys with the same literal text.
      # A table that is not a hash, or a `rejections` value that is not a
      # hash, is returned as it is, so `validate_claim` answers incomplete
      # and `submit_claim` raises when a claim is looked up in it.
      def string_keyed_rejections(table, path)
        raw = table.is_a?(Hash) ? table.fetch("rejections", {}) : nil
        return raw unless raw.is_a?(Hash)

        key_texts = literal_rejection_keys(path)
        raise ArgumentError, "rejection keys collide" unless key_texts && key_texts.size == raw.size

        indexed = {}
        key_texts.zip(raw.values) do |name, entry|
          raise ArgumentError, "rejection keys collide" if indexed.key?(name)

          indexed[name] = entry
        end
        indexed
      end

      # Literal key texts of the root `rejections` mapping, in file order, or
      # nil when any key is not a plain scalar.
      def literal_rejection_keys(path)
        root = Psych.parse_file(path).root
        return nil unless root.is_a?(Psych::Nodes::Mapping)

        value = root.children.each_slice(2).find do |key, _|
          key.is_a?(Psych::Nodes::Scalar) && key.value == "rejections"
        end&.last
        return nil unless value.is_a?(Psych::Nodes::Mapping)

        keys = value.children.each_slice(2).map(&:first)
        return nil unless keys.all?(Psych::Nodes::Scalar)

        keys.map(&:value)
      end

      def default_transaction_set
        @table.fetch("default_transaction_set", "277CA")
      end

      def transaction_set_for(claim)
        rejections.dig(claim.identifier.to_s, "transaction_set") || default_transaction_set
      end

      # One edit list for `validate_claim` and `submit_claim`: the two share
      # it, but where it cannot be computed `validate_claim` answers incomplete
      # and `submit_claim` raises. A claim is listed when its identifier's
      # string form equals a table key's literal text, indexed when the
      # client is built.
      #
      # A claim listed under `rejections` — the key is present, whatever its
      # value — must yield at least one edit, and every canned edit must
      # have a non-blank code and a non-blank description (`Blank.blank?`).
      # Otherwise this raises ArgumentError ("canned rejection has no usable
      # edit"), and that message does not include the claim identifier. A
      # missing `code` or `description` key still fails closed through
      # `Hash#fetch`. A claim that is not listed keeps the front-door rule:
      # a blank billing provider NPI (`Blank.blank?`) is the missing-NPI
      # edit, and any other claim is clean.
      def rejection_edits(claim)
        identifier = claim.identifier.to_s
        return front_door_edits(claim) unless rejections.key?(identifier)

        listed_rejection_edits(rejections.fetch(identifier))
      end

      def front_door_edits(claim)
        return [ MISSING_BILLING_NPI_EDIT ] if Blank.blank?(claim.billing_provider_npi)

        []
      end

      def listed_rejection_edits(entry)
        raw = entry.is_a?(Hash) ? entry["edits"] : nil
        raise_unusable_canned_rejection! if !raw.is_a?(Array) || raw.empty?

        raw.map { |edit| canned_edit(edit) }
      end

      def canned_edit(edit)
        raise_unusable_canned_rejection! unless edit.is_a?(Hash)

        code = edit.fetch("code")
        description = edit.fetch("description")
        if Blank.blank?(code) || Blank.blank?(description)
          raise_unusable_canned_rejection!
        end

        AcknowledgmentEdit.new(
          code: code,
          description: description,
          element: edit["element"],
          level: edit.fetch("level", "claim")
        )
      end

      def raise_unusable_canned_rejection!
        raise ArgumentError, "canned rejection has no usable edit"
      end

      def acknowledgment(claim, outcome, transaction_set:, edits: [])
        Acknowledgment.new(
          claim_identifier: claim.identifier,
          trace_number: "ACK-#{claim.identifier}",
          outcome: outcome,
          transaction_set: transaction_set,
          received_at: @clock.call,
          edits: edits
        )
      end
    end
  end
end
