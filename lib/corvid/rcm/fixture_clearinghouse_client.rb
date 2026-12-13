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
        @table, @rejections = load_table(acknowledgment_table)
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
      # still raises in that case. An identifier that is blank or not readable
      # as UTF-8 raises ArgumentError instead: there is no claim to name.
      def validate_claim(claim)
        raise ArgumentError, "validate_claim expects a Claim" unless claim.is_a?(Claim)

        identifier = normalize_identifier(claim.identifier)
        edits = begin
          rejection_edits(claim, identifier)
        rescue StandardError
          return ClaimValidation.new(
            claim_identifier: identifier,
            valid: false,
            edits: [ ClaimValidation::INCOMPLETE_EDIT ],
            raw_reference: nil
          )
        end
        ClaimValidation.new(
          claim_identifier: identifier,
          valid: edits.empty?,
          edits: edits,
          raw_reference: nil
        )
      end

      # Raises ArgumentError for a blank or unreadable identifier, and for a
      # listed claim whose canned rejection is unusable; records nothing then.
      def submit_claim(claim)
        identifier = normalize_identifier(claim.identifier)
        edits = rejection_edits(claim, identifier)
        ack = if edits.empty?
          acknowledgment(identifier, :accepted, transaction_set: default_transaction_set)
        else
          acknowledgment(identifier, :rejected, transaction_set: transaction_set_for(identifier), edits: edits)
        end
        @submitted << claim
        ack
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

      # Read the table once and index `rejections` by claim identifier.
      #
      # The file is read as UTF-8 (one leading BOM dropped) and must be
      # exactly one YAML document. Every node is checked, so any tag and any
      # alias is refused wherever it sits. Every key under `rejections` must
      # be a quoted, untagged string (`"CLM-RJ-0001":`), so the safe loader
      # returns it as written and never re-reads an unquoted `0012345`,
      # `0x1F`, `1.50`, `NO` or `~` as a number, boolean or nil. Claims are
      # looked up by key, never by position.
      #
      # The table is refused at construction with `ArgumentError` and one fixed
      # message (no key, value or path) when it cannot be read, is not valid
      # UTF-8 or one document, has a tag or alias, or when: the root is not a
      # mapping; a root key is `<<`, tagged, not a scalar, or a repeated
      # `rejections`; the `rejections` value is not a mapping; or a
      # `rejections` key is unquoted, `<<`, not a scalar, or repeated.
      # A missing `rejections` key, or an empty mapping, lists no claim.
      # The loaded table is deep-frozen.
      def load_table(path)
        text = File.binread(path).force_encoding(Encoding::UTF_8).delete_prefix("\uFEFF")
        refuse_table! unless text.valid_encoding?

        documents = Psych.parse_stream(text).children
        refuse_table! unless documents.size == 1

        root = documents.first.root
        refuse_unplain_nodes!(root)
        loaded = YAML.safe_load(text)
        refuse_table! unless plain_mapping?(root) && loaded.is_a?(Hash)

        keys = root.children.each_slice(2).map(&:first)
        refuse_table! unless keys.all? { |key| plain_scalar?(key) && key.value != "<<" }

        entries = keys.each_index.select { |i| keys[i].value == "rejections" }
        refuse_table! if entries.size > 1

        rejections = entries.empty? ? {} : index_rejections(root.children[(entries.first * 2) + 1], loaded["rejections"])
        [ deep_freeze(loaded), rejections ]
      rescue StandardError, SystemStackError
        refuse_table!
      end

      # Iterative, so a deeply nested table cannot overflow the stack.
      def refuse_unplain_nodes!(root)
        stack = [ root ]
        until stack.empty?
          node = stack.pop
          refuse_table! if node.is_a?(Psych::Nodes::Alias) || !node.tag.nil?
          stack.concat(node.children) if node.respond_to?(:children) && node.children
        end
      end

      def deep_freeze(value)
        case value
        when Hash then value.each { |key, item| [ deep_freeze(key), deep_freeze(item) ] }
        when Array then value.each { |item| deep_freeze(item) }
        end
        value.freeze
      end

      def index_rejections(node, rejections)
        refuse_table! unless plain_mapping?(node) && rejections.is_a?(Hash)

        keys = node.children.each_slice(2).map(&:first)
        refuse_table! unless keys.all? { |key| quoted_scalar?(key) && key.value != "<<" }

        names = keys.map(&:value)
        refuse_table! unless names.uniq.size == names.size
        refuse_table! unless rejections.keys.all?(String) && rejections.keys.sort == names.sort
        rejections
      end

      def plain_mapping?(node)
        node.is_a?(Psych::Nodes::Mapping) && node.tag.nil?
      end

      def plain_scalar?(node)
        node.is_a?(Psych::Nodes::Scalar) && node.tag.nil?
      end

      def quoted_scalar?(node)
        plain_scalar?(node) && [ Psych::Nodes::Scalar::SINGLE_QUOTED, Psych::Nodes::Scalar::DOUBLE_QUOTED ].include?(node.style)
      end

      def refuse_table!
        raise ArgumentError, "rejection table cannot be read", cause: nil
      end

      def default_transaction_set
        @table.fetch("default_transaction_set", "277CA")
      end

      def transaction_set_for(identifier)
        rejections.dig(identifier, "transaction_set") || default_transaction_set
      end

      # The identifier as a valid UTF-8 string, or ArgumentError (fixed
      # message, identifier not repeated) when it is unreadable or blank.
      def normalize_identifier(value)
        text = value.to_s
        text = if text.encoding == Encoding::BINARY
          text.dup.force_encoding(Encoding::UTF_8)
        else
          text.encode(Encoding::UTF_8)
        end
        return text if text.valid_encoding? && !Blank.blank?(text)

        raise ArgumentError, "claim identifier must be non-blank text readable as UTF-8"
      rescue EncodingError
        raise ArgumentError, "claim identifier must be non-blank text readable as UTF-8", cause: nil
      end

      # One edit list for `validate_claim` and `submit_claim`: the two share
      # it, but where it cannot be computed `validate_claim` answers incomplete
      # and `submit_claim` raises. A claim is listed when its normalised
      # identifier equals a table key, indexed when the client is built.
      #
      # A claim listed under `rejections` — the key is present, whatever its
      # value — must yield at least one edit. Every canned edit needs a String
      # `code` and `description` that are not blank (`Blank.blank?`), a nil or
      # String `element`, a String `level` if given, and a non-blank String
      # `transaction_set` on the entry if given; its code must not be
      # `ClaimValidation::INCOMPLETE_CODE`. Otherwise this raises
      # ArgumentError ("canned rejection has no usable edit"), and that
      # message does not include the claim identifier. A missing `code` or
      # `description` key still fails closed through `Hash#fetch`. A claim
      # that is not listed keeps the front-door rule: a blank billing provider
      # NPI (`Blank.blank?`) is the missing-NPI edit, and any other claim is
      # clean.
      def rejection_edits(claim, identifier = normalize_identifier(claim.identifier))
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

        set = entry["transaction_set"]
        raise_unusable_canned_rejection! if entry.key?("transaction_set") && !(set.is_a?(String) && !Blank.blank?(set))

        raw.map { |edit| canned_edit(edit) }
      end

      def canned_edit(edit)
        raise_unusable_canned_rejection! unless edit.is_a?(Hash)

        code = edit.fetch("code")
        description = edit.fetch("description")
        element = edit["element"]
        level = edit.fetch("level", "claim")
        usable = [ code, description ].all? { |text| text.is_a?(String) && !Blank.blank?(text) } &&
                 code != ClaimValidation::INCOMPLETE_CODE &&
                 (element.nil? || element.is_a?(String)) && level.is_a?(String)
        raise_unusable_canned_rejection! unless usable

        AcknowledgmentEdit.new(code: code, description: description, element: element, level: level)
      end

      def raise_unusable_canned_rejection!
        raise ArgumentError, "canned rejection has no usable edit"
      end

      def acknowledgment(identifier, outcome, transaction_set:, edits: [])
        Acknowledgment.new(
          claim_identifier: identifier,
          trace_number: "ACK-#{identifier}",
          outcome: outcome,
          transaction_set: transaction_set,
          received_at: @clock.call,
          edits: edits
        )
      end
    end
  end
end
