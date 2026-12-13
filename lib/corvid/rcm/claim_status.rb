# frozen_string_literal: true

require "bigdecimal"
require "date"
require "yaml"

module Corvid
  module Rcm
    # One answer to a 276 claim-status request (the 277). This is not an
    # Acknowledgment and not a RemittanceClaim. A front-end rejection and an
    # adjudicated denial are different categories here, and only the mapping
    # table may say which codes mean which. A code that is not in the table is
    # :undetermined — never paid, never denied.
    #
    # `category_code` and `status_code` are the raw STC composite values
    # (STC01-1 and STC01-2), nil or a String, stored as the payer sent them.
    # The category must be what `category_for(category_code, status_code)`
    # says that pair means. A status code that the table lists as conflicting
    # with the category code (a paid code with a denied-charge status, a
    # denied code with a paid status) makes the pair :undetermined. Nothing
    # maps to :not_found: it is valid only with a nil category code, when the
    # payer answered that the claim is not on file and sent no STC01-1.
    #
    # `claim_identifier` is a String that is not blank once Unicode whitespace
    # and invisible format characters are removed (see `claim_identifier?`).
    #
    # Money and dates are exact. `paid_amount`, when present, is a finite,
    # non-negative BigDecimal with at most two decimal places, and only
    # `:finalized_paid` may carry one. `paid_date` is a Date, and only
    # `:finalized_paid` may carry one. `as_of` is nil or a Time. Each refusal
    # is an ArgumentError with a fixed message that echoes no claim data.
    # `Data#with` builds through `initialize`, so it runs the same checks.
    class ClaimStatus < Data.define(
      :claim_identifier,
      :payer_control_number,
      :category,
      :category_code,
      :status_code,
      :paid_amount,
      :paid_date,
      :as_of,
      :raw_reference
    )
      CATEGORIES = %i[
        acknowledged
        pending
        finalized_paid
        finalized_denied
        rejected
        not_found
        undetermined
      ].freeze

      # Categories a category code can never map to. :not_found comes only from
      # a payer answer with no STC01-1; :undetermined is the default.
      UNMAPPABLE_CATEGORIES = %i[not_found].freeze
      # Categories that conflicting status codes may be listed under.
      CONFLICT_CATEGORIES = (CATEGORIES - %i[not_found undetermined]).freeze

      CATEGORY_TABLE_PATH = File.expand_path("data/claim_status_categories.yml", __dir__).freeze
      CONFLICT_TABLE_PATH =
        File.expand_path("data/claim_status_conflicting_status_codes.yml", __dir__).freeze

      # Removed before deciding whether a claim identifier is blank: Unicode
      # whitespace, format characters (zero-width space, byte order mark, ...),
      # and the blank-looking letters U+2800, U+3164, U+115F, U+1160, U+FFA0.
      INVISIBLE_CHARACTERS = /[[:space:]\p{Cf}⠀ㅤᅟᅠﾠ]/

      INVALID_CLAIM_IDENTIFIER = "claim_identifier must be a non-blank String"
      INVALID_CATEGORY_CODE = "category_code must be nil or a String"
      INVALID_STATUS_CODE = "status_code must be nil or a String"
      UNKNOWN_CATEGORY = "unknown claim status category"
      INVALID_PAID_AMOUNT = "paid_amount must be nil or a BigDecimal"
      INVALID_PAID_AMOUNT_PRECISION =
        "paid_amount must be a finite non-negative BigDecimal with at most two decimal places"
      INVALID_PAID_DATE = "paid_date must be nil or a Date"
      INVALID_AS_OF = "as_of must be nil or a Time"
      CATEGORY_DISAGREES = "category does not agree with the category code"
      PAID_AMOUNT_NOT_ALLOWED = "paid_amount is only allowed for category finalized_paid"
      PAID_DATE_NOT_ALLOWED = "paid_date is only allowed for category finalized_paid"

      OPTIONAL_MEMBERS = {
        payer_control_number: nil,
        category_code: nil,
        status_code: nil,
        paid_amount: nil,
        paid_date: nil,
        as_of: nil,
        raw_reference: nil
      }.freeze

      class << self
        # Exact match on the STC01-1 code and on the STC01-2 status code. No
        # case folding and no stripping. Nil, a non-String, and any category
        # code absent from the table are :undetermined. A status code that is
        # neither nil nor a String cannot be checked for a conflict, so it is
        # :undetermined too. A status code listed as conflicting with the
        # mapped category makes the pair :undetermined. Never :not_found.
        def category_for(category_code, status_code = nil)
          return :undetermined unless category_code.instance_of?(String)
          return :undetermined unless status_code.nil? || status_code.instance_of?(String)

          category = category_table[category_code]
          return :undetermined if category.nil?
          return :undetermined if conflict_table.fetch(category, []).include?(status_code)

          category
        end

        # The one blank test for claim identifiers. True for a String with a
        # valid encoding that still has a character once Unicode whitespace
        # and invisible characters (INVISIBLE_CHARACTERS) are removed.
        def claim_identifier?(value)
          return false unless value.is_a?(String) && value.valid_encoding?

          !value.encode(Encoding::UTF_8).gsub(INVISIBLE_CHARACTERS, "").empty?
        rescue EncodingError
          false
        end

        private

        def category_table
          load_tables! unless @category_table
          @category_table
        end

        def conflict_table
          load_tables! unless @conflict_table
          @conflict_table
        end

        # Both tables load and validate together, so a bad conflict table
        # fails the first lookup instead of being silently ignored.
        def load_tables!
          categories = build_category_table(YAML.safe_load_file(CATEGORY_TABLE_PATH, freeze: true))
          conflicts = build_conflict_table(YAML.safe_load_file(CONFLICT_TABLE_PATH, freeze: true))
          @conflict_table = conflicts
          @category_table = categories
        end

        def build_category_table(table)
          raise ArgumentError, "claim status category table must be a mapping" unless table.is_a?(Hash)

          table.to_h { |code, name| [ table_code!(code), mapped_category!(name) ] }.freeze
        end

        def table_code!(code)
          return code if code.is_a?(String) && !code.empty?

          raise ArgumentError, "claim status category code must be a non-blank String"
        end

        def mapped_category!(name)
          category = category_named(name)
          raise ArgumentError, UNKNOWN_CATEGORY if category.nil? || UNMAPPABLE_CATEGORIES.include?(category)

          category
        end

        def build_conflict_table(table)
          raise ArgumentError, "claim status conflict table must be a mapping" unless table.is_a?(Hash)

          table.to_h { |name, codes| [ conflict_category!(name), conflict_codes!(codes) ] }.freeze
        end

        def conflict_category!(name)
          category = category_named(name)
          return category if CONFLICT_CATEGORIES.include?(category)

          raise ArgumentError, "conflicting status codes must be listed under a mapped category"
        end

        def conflict_codes!(codes)
          valid = codes.is_a?(Array) && !codes.empty? && codes.all? { |code| code.is_a?(String) && !code.empty? }
          raise ArgumentError, "conflicting status codes must be a list of non-blank Strings" unless valid
          raise ArgumentError, "conflicting status codes must not repeat" unless codes.uniq.size == codes.size

          codes.freeze
        end

        def category_named(name)
          return nil unless name.is_a?(String)

          CATEGORIES.find { |category| category.to_s == name }
        end
      end

      def initialize(**members)
        members = OPTIONAL_MEMBERS.merge(members)
        validate!(members)
        super(**freeze_strings(members))
        freeze
      end

      def paid?
        category == :finalized_paid
      end

      def denied?
        category == :finalized_denied
      end

      # Front-end refusal. Never an adjudicated denial.
      def rejected?
        category == :rejected
      end

      def pending?
        category == :pending
      end

      # The payer finished with a pay or deny decision. A rejection is not
      # final, and neither is an undetermined finalized code.
      def final?
        paid? || denied?
      end

      private

      def validate!(members)
        validate_category!(members[:category])
        validate_claim_identifier!(members[:claim_identifier])
        validate_paid_amount!(members[:paid_amount])
        validate_paid_date!(members[:paid_date])
        validate_as_of!(members[:as_of])
        validate_codes!(members[:category_code], members[:status_code])
        validate_agreement!(members[:category], members[:category_code], members[:status_code])
        validate_paid_amount_allowed!(members[:category], members[:paid_amount])
        validate_paid_date_allowed!(members[:category], members[:paid_date])
      end

      def validate_category!(category)
        return if CATEGORIES.include?(category)

        raise ArgumentError, UNKNOWN_CATEGORY
      end

      def validate_claim_identifier!(claim_identifier)
        return if self.class.claim_identifier?(claim_identifier)

        raise ArgumentError, INVALID_CLAIM_IDENTIFIER
      end

      def validate_codes!(category_code, status_code)
        raise ArgumentError, INVALID_CATEGORY_CODE unless category_code.nil? || category_code.instance_of?(String)
        raise ArgumentError, INVALID_STATUS_CODE unless status_code.nil? || status_code.instance_of?(String)
      end

      def validate_paid_amount!(paid_amount)
        return if paid_amount.nil?
        raise ArgumentError, INVALID_PAID_AMOUNT unless paid_amount.instance_of?(BigDecimal)
        return if acceptable_paid_amount?(paid_amount)

        raise ArgumentError, INVALID_PAID_AMOUNT_PRECISION
      end

      def acceptable_paid_amount?(paid_amount)
        paid_amount.finite? && paid_amount >= 0 && paid_amount.scale <= 2
      end

      def validate_paid_date!(paid_date)
        return if paid_date.nil? || paid_date.instance_of?(Date)

        raise ArgumentError, INVALID_PAID_DATE
      end

      def validate_as_of!(as_of)
        return if as_of.nil? || as_of.instance_of?(Time)

        raise ArgumentError, INVALID_AS_OF
      end

      # :not_found is valid only with a nil category code: the claim was not
      # on file, so there is no STC01-1 to agree with, and no code maps to it.
      # Every other category must be what category_for says the pair means.
      def validate_agreement!(category, category_code, status_code)
        return if category == :not_found && category_code.nil?
        return if category == self.class.category_for(category_code, status_code)

        raise ArgumentError, CATEGORY_DISAGREES
      end

      def validate_paid_amount_allowed!(category, paid_amount)
        return if paid_amount.nil?
        return if category == :finalized_paid

        raise ArgumentError, PAID_AMOUNT_NOT_ALLOWED
      end

      def validate_paid_date_allowed!(category, paid_date)
        return if paid_date.nil?
        return if category == :finalized_paid

        raise ArgumentError, PAID_DATE_NOT_ALLOWED
      end

      def freeze_strings(members)
        members.transform_values { |value| value.is_a?(String) ? -value : value }
      end
    end
  end
end
