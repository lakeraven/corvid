# frozen_string_literal: true

require "bigdecimal"
require "date"
require "yaml"

require_relative "clearinghouse_client"
require_relative "edi_835_reader"
require_relative "yaml_table"

module Corvid
  module Rcm
    # A `ClearinghouseClient` backed by synthetic 835 files, a canned
    # acknowledgment table, and canned 277 claim-status answers. No network,
    # no credentials, no clock skew — the same inputs always produce the same
    # outputs, so posting, routing, and status checks can be exercised against
    # real X12 shapes without a payer connection.
    #
    # The 835 fixtures are parsed, not hand-built as hashes: if the reader
    # mis-parses a segment the tests fail, which is the point.
    #
    # `submit_claim` returns the immediate front-door acknowledgment and
    # records a later one. The immediate `received_at` is the first call to
    # the injected clock; the later `received_at` is a second call made after
    # that. Each call must return a Time. Both acknowledgments, and both
    # clock readings, are computed before anything is recorded. A submit that
    # raises records nothing. `fetch_acknowledgments` returns those later
    # acknowledgments in submission order and does not read the clock. A
    # canned row is a delayed rejection only when `delayed_rejection` is
    # literal true. That claim stays accepted at the front door — the
    # clearinghouse took the claim — and is rejected later with the payer's
    # 277CA edits. A quoted "false" or "yes" is rejected at submit. A
    # front-door rejection, such as a missing billing provider NPI, is
    # rejected immediately and the later acknowledgment repeats it. A delayed
    # rejection is still subject to that front-door rule. Any claim listed
    # under rejections must yield at least one edit, each a hash with a
    # non-blank string code and description; otherwise submit raises and
    # records nothing. Rejection keys that are not strings are refused when
    # the client is built. The acknowledgment table is loaded deep-frozen
    # (`YAML.safe_load_file` with `freeze: true`). Each acknowledgment edit's
    # code, description, element, and level are frozen strings copied from
    # that table, so neither an immediate nor a later acknowledgment shares a
    # mutable string with it. `submitted` returns a frozen copy of the log,
    # and the later trace suffix comes from an internal counter. A claim
    # identifier that is not a non-blank string is refused before the clock
    # is read, and a later `received_at` earlier than the immediate one is
    # refused before anything is recorded; both fail closed. The identifier
    # is read once, then copied and frozen at the start of `submit_claim`, and
    # that copy drives every lookup, trace number, and acknowledgment in the
    # submit, so a caller changing its own String cannot rewrite an
    # acknowledgment. `received_at` is stored as a frozen copy. `submitted`
    # keeps the caller's own claim objects (as on main), so it reflects later
    # changes the caller makes to them.
    #
    # The clock must respond to `call`, or the client is not built.
    # `check_claim_status` is stricter than `submit_claim`: its reading must
    # be exactly a Time, not a subclass.
    class FixtureClearinghouseClient < ClearinghouseClient
      FIXTURE_DIR = File.expand_path("fixtures/835", __dir__)
      ACKNOWLEDGMENT_TABLE = File.expand_path("data/clearinghouse_acknowledgments.yml", __dir__)
      CLAIM_STATUS_TABLE = File.expand_path("data/clearinghouse_claim_statuses.yml", __dir__)

      # Decimal strings with two fractional digits. A YAML float would already
      # have been rounded before we ever saw it, so anything else is refused.
      DECIMAL_AMOUNT = /\A(?:0|[1-9]\d*)\.\d{2}\z/
      ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/
      CANNED_STATUS_FIELDS = %w[
        payer_control_number category category_code status_code paid_amount paid_date
      ].freeze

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

      # Fixed text. A corrupt rejection row must not echo a claim id or
      # anything from the patient into the error. Delayed rows keep their
      # own message.
      DELAYED_REJECTION_EDIT_MESSAGE =
        "delayed rejection requires one or more edits, each with a non-blank code and description"
      REJECTION_EDIT_MESSAGE =
        "rejection requires one or more edits, each with a non-blank code and description"

      # Fixed text. A clock reading that is not a Time must not be stored.
      CLOCK_MUST_RETURN_TIME_MESSAGE = "clock must return a Time"
      CLOCK_MUST_BE_CALLABLE_MESSAGE = "clock must respond to call"

      # Fixed text. An identifier that cannot be matched to a table row must
      # never read as accepted, so it is refused before anything else runs.
      BLANK_CLAIM_IDENTIFIER_MESSAGE = "claim identifier must be a non-blank string"

      # Fixed text. A later acknowledgment stamped before the immediate one
      # could hide a later rejection from a `since:` poller, so it is refused.
      CLOCK_WENT_BACKWARDS_MESSAGE = "clock went backwards between acknowledgments"

      # Fixed text. A non-string rejections key must not be echoed; YAML
      # reads an unquoted number as an Integer.
      REJECTIONS_KEYS_MUST_BE_STRINGS_MESSAGE = "rejections keys must be strings"

      # What one submit reads from the caller's claim: a frozen identifier
      # copy and the billing NPI, taken once.
      ClaimSnapshot = Data.define(:identifier, :billing_provider_npi)
      private_constant :ClaimSnapshot

      def initialize(scenarios: SCENARIOS, fixture_dir: FIXTURE_DIR,
                     acknowledgment_table: ACKNOWLEDGMENT_TABLE,
                     claim_statuses: CLAIM_STATUS_TABLE, clock: -> { Time.now.utc })
        @scenarios = Array(scenarios)
        @fixture_dir = fixture_dir
        raise ArgumentError, CLOCK_MUST_BE_CALLABLE_MESSAGE unless clock.respond_to?(:call)

        @clock = clock
        @table = YAML.safe_load_file(acknowledgment_table, freeze: true)
        assert_rejection_keys_are_strings!
        @claim_statuses = load_claim_statuses(claim_statuses)
        @submitted = []
        @later_acknowledgments = []
        @later_trace_count = 0
      end

      # Claims `submit_claim` recorded, in order. A frozen copy of the
      # internal log, so clearing the result does not clear the log. Phase
      # 0's stand-in for the submission event log (wave 2, with #507). A
      # submit that raises records nothing.
      def submitted
        @submitted.dup.freeze
      end

      # Returns the immediate front-door acknowledgment and keeps the later
      # one for `fetch_acknowledgments`. The listed-rejection check, both
      # acknowledgments, and both clock readings finish before the log or
      # the later list changes. A submit that raises records nothing.
      def submit_claim(submitted_claim)
        identifier = submitted_claim.identifier
        assert_identifier_is_usable!(identifier)
        claim = ClaimSnapshot.new(
          identifier: identifier.dup.freeze,
          billing_provider_npi: submitted_claim.billing_provider_npi
        )
        assert_listed_rejection_has_usable_edits!(claim)
        immediate = immediate_acknowledgment(claim)
        later = later_acknowledgment(claim, immediate)
        assert_clock_did_not_go_backwards!(immediate, later)
        @submitted << submitted_claim
        @later_acknowledgments << later
        @later_trace_count += 1
        immediate
      end

      # Later acknowledgments recorded by `submit_claim`, in submission order.
      # Does not read the clock; each `received_at` was stamped at submit.
      def fetch_acknowledgments(since: nil)
        ensure_since_is_time!(since)
        selected_later_acknowledgments(since).dup
      end

      # An undated remittance is kept rather than filtered out: dropping one
      # because its date is unknown would be dropping money silently.
      def fetch_remittances(date_range: nil)
        @scenarios.map { |scenario| remittance(scenario) }.select do |rem|
          date_range.nil? || rem.payment_date.nil? || date_range.cover?(rem.payment_date)
        end
      end

      # The canned 277 for an identifier with a row, matched exactly. An
      # identifier with no row is :undetermined with nil codes, amounts and
      # dates: the fixture could not determine the status, and a missing row
      # is not an answer that the payer has no such claim. Only an explicit
      # not_found row (CLM-ST-UNKNOWN) answers :not_found. `as_of` is one
      # reading of the injected clock through `read_status_clock`, which
      # refuses anything but a plain Time (stricter than submit's rule);
      # ClaimStatus stores a frozen copy of it. Each answer is built afresh
      # through ClaimStatus, so no two answers share a Date or Time object.
      # `raw_reference` is always nil. A claim identifier that
      # ClaimStatus.non_blank_string? refuses raises before the clock is read,
      # with a message that does not echo it. The lookup uses a plain copy of
      # the identifier, so the caller's object cannot steer it.
      def check_claim_status(claim_identifier)
        reject_bad_identifier!(claim_identifier)
        identifier = String.new(claim_identifier).freeze
        canned = @claim_statuses[identifier]
        return undetermined_status(identifier) if canned.nil?

        canned.with(as_of: read_status_clock, raw_reference: nil)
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
        @table.fetch("rejections", {})
      end

      def default_transaction_set
        @table.fetch("default_transaction_set", "277CA")
      end

      def transaction_set_for(claim)
        rejections.dig(claim.identifier.to_s, "transaction_set") || default_transaction_set
      end

      # One check for every claim listed under rejections. The row value does
      # not matter: a null row, no edits, or an edit that is not a hash with
      # a non-blank string code and description fails closed and records
      # nothing. Delayed rows keep their own fixed message. Neither message
      # names the claim.
      def assert_listed_rejection_has_usable_edits!(claim)
        return unless listed_rejection?(claim)
        return if usable_edits?(raw_edits(claim))

        raise ArgumentError, rejection_edit_message(claim)
      end

      def assert_identifier_is_usable!(identifier)
        return if non_blank_string?(identifier)

        raise ArgumentError, BLANK_CLAIM_IDENTIFIER_MESSAGE
      end

      def assert_clock_did_not_go_backwards!(immediate, later)
        return unless later.received_at < immediate.received_at

        raise ArgumentError, CLOCK_WENT_BACKWARDS_MESSAGE
      end

      def rejection_edit_message(claim)
        return DELAYED_REJECTION_EDIT_MESSAGE if delayed_rejection?(claim)

        REJECTION_EDIT_MESSAGE
      end

      def listed_rejection?(claim)
        rejections.key?(claim.identifier.to_s)
      end

      # Literal true only. A quoted "false" or "yes" is an immediate rejection.
      def delayed_rejection?(claim)
        row = rejection_row(claim)
        row.is_a?(Hash) && row["delayed_rejection"] == true
      end

      # At least one edit, and every edit usable. A blank code or description
      # is not a payer edit we can route, so the row fails closed instead of
      # being dropped or half-applied.
      def usable_edits?(edits)
        !edits.empty? && edits.all? { |edit| usable_edit?(edit) }
      end

      def rejection_row(claim)
        rejections[claim.identifier.to_s] if listed_rejection?(claim)
      end

      def raw_edits(claim)
        row = rejection_row(claim)
        edits = row["edits"] if row.is_a?(Hash)
        return edits if edits.is_a?(Array)

        []
      end

      def assert_rejection_keys_are_strings!
        table = rejections
        return unless table.is_a?(Hash)
        return if table.keys.all?(String)

        raise ArgumentError, REJECTIONS_KEYS_MUST_BE_STRINGS_MESSAGE
      end

      def usable_edit?(edit)
        return false unless edit.is_a?(Hash)

        non_blank_string?(edit["code"]) && non_blank_string?(edit["description"])
      end

      def non_blank_string?(value)
        value.is_a?(String) && !value.strip.empty?
      end

      def immediate_acknowledgment(claim)
        edits = immediate_rejection_edits(claim)
        return acceptance_acknowledgment(claim) if edits.empty?

        rejection_acknowledgment(
          claim,
          transaction_set: transaction_set_for(claim),
          edits: edits
        )
      end

      # Canned rejections that are not delayed still win over the billing-NPI
      # check, as they did before later acknowledgments existed. A delayed
      # row is not an immediate rejection; only the front-door rules are.
      def immediate_rejection_edits(claim)
        unless delayed_rejection?(claim)
          canned = canned_edits(claim)
          return canned if canned.any?
        end

        missing_billing_npi_edits(claim)
      end

      def missing_billing_npi_edits(claim)
        return [] unless claim.billing_provider_npi.to_s.strip.empty?

        [ MISSING_BILLING_NPI_EDIT ]
      end

      def later_acknowledgment(claim, immediate)
        if immediate.rejected?
          later_rejection(
            claim,
            transaction_set: immediate.transaction_set,
            edits: immediate.edits
          )
        elsif delayed_rejection?(claim)
          later_delayed_rejection(claim)
        else
          acceptance_acknowledgment(claim, later: true)
        end
      end

      def later_delayed_rejection(claim)
        later_rejection(
          claim,
          transaction_set: transaction_set_for(claim),
          edits: canned_edits(claim)
        )
      end

      def later_rejection(claim, transaction_set:, edits:)
        rejection_acknowledgment(
          claim,
          transaction_set: transaction_set,
          edits: edits,
          later: true
        )
      end

      def acceptance_acknowledgment(claim, later: false)
        build_acknowledgment(
          claim,
          :accepted,
          transaction_set: default_transaction_set,
          later: later
        )
      end

      def rejection_acknowledgment(claim, transaction_set:, edits:, later: false)
        build_acknowledgment(
          claim,
          :rejected,
          transaction_set: transaction_set,
          edits: edits,
          later: later
        )
      end

      def canned_edits(claim)
        raw_edits(claim).map { |edit| acknowledgment_edit(edit) }
      end

      # Copies, then freezes. The table is already deep-frozen; these strings
      # are a separate frozen set so an acknowledgment does not expose the
      # table's own code, description, element, or level.
      def acknowledgment_edit(edit)
        AcknowledgmentEdit.new(
          code: frozen_edit_string(edit.fetch("code")),
          description: frozen_edit_string(edit.fetch("description")),
          element: frozen_edit_string(edit["element"]),
          level: frozen_edit_string(edit.fetch("level", "claim"))
        )
      end

      def frozen_edit_string(value)
        value.is_a?(String) ? value.dup.freeze : value
      end

      # `submit_claim` builds the immediate acknowledgment first and the later
      # one second, so the later `received_at` is the second reading. Fetch
      # does not build acknowledgments.
      def build_acknowledgment(claim, outcome, transaction_set:, edits: [], later: false)
        Acknowledgment.new(
          claim_identifier: claim.identifier,
          trace_number: acknowledgment_trace_number(claim, later: later),
          outcome: outcome,
          transaction_set: transaction_set,
          received_at: read_clock,
          edits: edits.dup
        )
      end

      # The later trace suffix is an internal submission counter, not the
      # length of the array `submitted` returns. The acknowledgment is built
      # before the claim is recorded, so the suffix is one past the
      # submissions already kept. Callers cannot reset the counter.
      def acknowledgment_trace_number(claim, later:)
        return "ACK-#{claim.identifier}" unless later

        "ACK-#{claim.identifier}-LATER-#{@later_trace_count + 1}"
      end

      # The clock reader for `submit_claim` (main's rule: any Time, including
      # a subclass). Each reading must be a Time; `submit_claim` takes both
      # readings before it records anything. `check_claim_status` reads the
      # clock through `read_status_clock` instead.
      def read_clock
        reading = @clock.call
        return reading if reading.is_a?(Time)

        raise ArgumentError, CLOCK_MUST_RETURN_TIME_MESSAGE
      end

      # The clock reader for `check_claim_status`: the reading must be exactly
      # a Time, asked of the class and not of the value, so neither a subclass
      # nor an object with a lying `instance_of?` gets through.
      def read_status_clock
        reading = @clock.call
        return reading if ClaimStatus.plain_instance?(reading, Time)

        raise ArgumentError, CLOCK_MUST_RETURN_TIME_MESSAGE
      end

      def ensure_since_is_time!(since)
        return if since.nil? || since.is_a?(Time)

        raise ArgumentError, "since must be a Time"
      end

      def selected_later_acknowledgments(since)
        return @later_acknowledgments if since.nil?

        @later_acknowledgments.select { |later| later.received_at >= since }
      end

      def reject_bad_identifier!(claim_identifier)
        return if ClaimStatus.non_blank_string?(claim_identifier)

        raise ArgumentError, ClaimStatus::INVALID_CLAIM_IDENTIFIER
      end

      def undetermined_status(claim_identifier)
        ClaimStatus.new(
          claim_identifier: claim_identifier,
          category: :undetermined,
          category_code: nil,
          status_code: nil,
          paid_amount: nil,
          paid_date: nil,
          as_of: read_status_clock,
          raw_reference: nil
        )
      end

      # Building each row runs ClaimStatus's checks, so a category that does
      # not agree with its pair of codes, or a not_found row that carries a
      # code or a payer control number, fails here, when the table is loaded.
      # A repeated claim identifier, or a field repeated within a row, is
      # refused before any row is built (YamlTable).
      def load_claim_statuses(path)
        table = YamlTable.load_file(path)
        raise ArgumentError, "claim status table must be a mapping" unless table.is_a?(Hash)

        table.to_h { |identifier, row| [ identifier, build_canned_status(identifier, row) ] }.freeze
      end

      def build_canned_status(identifier, row)
        raise ArgumentError, "canned claim status row must be a mapping" unless row.is_a?(Hash)

        unknown = row.keys - CANNED_STATUS_FIELDS
        raise ArgumentError, "canned claim status row has an unknown field" unless unknown.empty?

        category = category_symbol(row["category"])
        ClaimStatus.new(
          claim_identifier: identifier,
          payer_control_number: optional_control_number(row["payer_control_number"]),
          category: category,
          category_code: row_category_code(category, row["category_code"]),
          status_code: row_status_code(category, row["status_code"]),
          paid_amount: parse_paid_amount(row["paid_amount"]),
          paid_date: parse_paid_date(row["paid_date"]),
          raw_reference: nil
        )
      end

      def category_symbol(name)
        found = ClaimStatus::CATEGORIES.find { |category| category.to_s == name }
        raise ArgumentError, ClaimStatus::UNKNOWN_CATEGORY if found.nil?

        found
      end

      # Only a not_found row may leave its codes null: the payer sent no
      # STC01-1 for a claim it does not have. Every other row names both.
      # ClaimStatus then checks that the category agrees with the pair, and
      # that a not_found row carries no code and no payer control number.
      def row_category_code(category, value)
        return nil if value.nil? && category == :not_found
        raise ArgumentError, "category_code must be a String" unless value.is_a?(String)

        value
      end

      def row_status_code(category, value)
        return nil if value.nil? && category == :not_found
        return value if value.is_a?(String) && !value.strip.empty?

        raise ArgumentError, "status_code must be a non-blank String"
      end

      def optional_control_number(value)
        return nil if value.nil?
        raise ArgumentError, "payer_control_number must be a String" unless value.is_a?(String)
        raise ArgumentError, "payer_control_number must be a non-blank String" if value.strip.empty?

        value
      end

      def parse_paid_amount(value)
        return nil if value.nil?
        raise ArgumentError, "paid_amount must be a decimal string" unless value.is_a?(String) && DECIMAL_AMOUNT.match?(value)

        BigDecimal(value)
      end

      # Shape first, so a non-date keeps that refusal. A string that matches
      # the shape can still be no calendar day (February 30); that refusal
      # names no date.
      def parse_paid_date(value)
        return nil if value.nil?
        raise ArgumentError, "paid_date must be an ISO-8601 date" unless value.is_a?(String) && ISO_DATE.match?(value)

        year, month, day = value.split("-").map { |part| Integer(part, 10) }
        raise ArgumentError, "paid_date is not a valid calendar date" unless Date.valid_date?(year, month, day)

        Date.new(year, month, day)
      end
    end
  end
end
