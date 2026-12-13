# frozen_string_literal: true

require "bigdecimal"
require "date"
require "yaml"

require_relative "yaml_table"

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
    # says that pair means. A status code that is not canonical (ASCII
    # digits, no leading zero, at most four digits, in a UTF-8 or US-ASCII
    # String) makes the pair :undetermined, for every category code: a
    # garbled STC is never trusted. So does a status code the conflict table
    # lists against the mapped category (a paid code with a denied-charge
    # status, a denied code with a paid status). A paid or denied code (F1,
    # F2) with no status code is :undetermined too: absence of a status code
    # never confirms paid or denied. A category code is trusted only as a
    # valid UTF-8 or US-ASCII String. Nothing maps to :not_found:
    # it is valid only with a nil category code, a nil status code and a nil
    # payer control number, when the payer answered that the claim is not on
    # file.
    #
    # `claim_identifier` is a String that is not blank by `non_blank_string?`:
    # something is left once Unicode whitespace, control, format, private-use,
    # unassigned, nonspacing and enclosing mark, default-ignorable and
    # blank-looking characters are removed. `payer_control_number` and
    # `raw_reference` are nil or a String that passes the same test. Every
    # String member must be a plain String, never a subclass, `as_of` a plain
    # Time, `paid_date` a plain Date (not a DateTime) and `paid_amount` a
    # plain BigDecimal. Every type and nil check asks the class, not the
    # value (`Kernel#instance_of?` bound to the value, `nil.equal?`), so a
    # value's own `instance_of?`, `is_a?` or `nil?` cannot vouch for it. Each
    # is copied first without calling its own methods (`String.new`,
    # `Time.at`, `Date.new` from bound `Date#year`/`month`/`day`), the copy is
    # what is validated, and the frozen copy is what is stored, so no two
    # statuses share a Date or Time with each other or with the caller.
    #
    # Money and dates are exact. `paid_amount`, when present, is a finite,
    # non-negative (not negative zero) BigDecimal with at most two decimal
    # places, and only `:finalized_paid` may carry one. `paid_date` is a Date,
    # and only `:finalized_paid` may carry one. `as_of` is nil or a Time.
    # The paid amount is checked with BigDecimal's own methods, bound. Each refusal is an ArgumentError with a fixed
    # message that echoes no claim data.
    #
    # Members are passed as Symbol keywords. A String key or an unknown key is
    # refused before anything else, so neither `new` nor `with` can slip a
    # value past these checks. `Data#with` builds through `initialize`, so it
    # runs the same checks.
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

      # Removed before deciding whether a String is blank: Unicode whitespace,
      # control characters, format characters (zero-width space, byte order
      # mark, tags, ...), nonspacing and enclosing marks (variation selectors
      # among them), every other default-ignorable code point (combining
      # grapheme joiner, Khmer inherent vowels, ...), and the blank-looking
      # characters U+2800, U+3164, U+115F, U+1160, U+FFA0, U+FFFC and U+1D159.
      # Private-use and unassigned code points (noncharacters among them) are
      # removed too: nothing says what they show.
      INVISIBLE_CHARACTERS =
        /[[:space:]\p{Cc}\p{Cf}\p{Co}\p{Cn}\p{Mn}\p{Me}\p{Default_Ignorable_Code_Point}\u2800\u3164\u115F\u1160\uFFA0\uFFFC\u{1D159}]/

      # STC01-2 as a payer sends it: ASCII digits, no padding, no leading zero.
      CANONICAL_STATUS_CODE = /\A(?:0|[1-9][0-9]{0,3})\z/
      # The only encodings a category or status code is trusted in.
      CODE_ENCODINGS = [ Encoding::UTF_8, Encoding::US_ASCII ].freeze
      # Categories that need a status code present before a code reads as them.
      FINAL_CATEGORIES = %i[finalized_paid finalized_denied].freeze
      STRING_MEMBERS = %i[claim_identifier payer_control_number category_code status_code raw_reference].freeze

      INVALID_MEMBER_KEY = "claim status members must be known Symbol keywords"
      INVALID_CLAIM_IDENTIFIER = "claim_identifier must be a non-blank String"
      INVALID_PAYER_CONTROL_NUMBER = "payer_control_number must be nil or a non-blank String"
      INVALID_RAW_REFERENCE = "raw_reference must be nil or a non-blank String"
      NOT_FOUND_CARRIES_DETAILS = "not_found carries no status code and no payer control number"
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

      # Bound once, so a type check asks the class and never the value: a
      # value's own `instance_of?`, `is_a?` or `nil?` cannot answer for it.
      KERNEL_INSTANCE_OF = Kernel.instance_method(:instance_of?)
      STRING_VALID_ENCODING = String.instance_method(:valid_encoding?)
      STRING_ENCODING = String.instance_method(:encoding)
      DATE_YEAR = Date.instance_method(:year)
      DATE_MONTH = Date.instance_method(:month)
      DATE_DAY = Date.instance_method(:day)
      BIGDECIMAL_FINITE = BigDecimal.instance_method(:finite?)
      BIGDECIMAL_SIGN = BigDecimal.instance_method(:sign)
      BIGDECIMAL_SCALE = BigDecimal.instance_method(:scale)

      class << self
        # True only when `value` is exactly an instance of `klass` (not a
        # subclass), decided by Kernel#instance_of? bound to the value, so a
        # singleton override on the value cannot change the answer.
        def plain_instance?(value, klass)
          KERNEL_INSTANCE_OF.bind_call(value, klass)
        end

        # Exact match on the STC01-1 code and on the STC01-2 status code. No
        # case folding and no stripping. Nil, anything but a valid UTF-8 or
        # US-ASCII plain String, and any category code absent from the table
        # are :undetermined. A status code that is neither nil nor canonical
        # (`canonical_status_code?`) is :undetermined whatever the category
        # code. A final category (paid or denied) needs a status code present:
        # without one it is :undetermined. A status code listed as
        # conflicting with the mapped category makes the pair :undetermined.
        # Never :not_found.
        #
        # Both codes are copied into plain Strings before the lookup, so a
        # singleton `hash`, `eql?` or `==` on the caller's object cannot steer
        # it.
        def category_for(category_code, status_code = nil)
          return :undetermined unless trusted_code_string?(category_code)
          return :undetermined unless nil.equal?(status_code) || canonical_status_code?(status_code)

          code = String.new(category_code)
          status = nil.equal?(status_code) ? nil : String.new(status_code)
          category = category_table[code]
          return :undetermined if category.nil?
          return :undetermined if status.nil? && FINAL_CATEGORIES.include?(category)
          return :undetermined if conflict_table.fetch(category, []).include?(status)

          category
        end

        # A plain String with a valid UTF-8 or US-ASCII encoding that matches
        # CANONICAL_STATUS_CODE exactly.
        def canonical_status_code?(value)
          trusted_code_string?(value) && CANONICAL_STATUS_CODE.match?(String.new(value))
        end

        # The one blank test, for claim identifiers and for the payer control
        # number and raw reference. True for a String with a valid encoding
        # that still has a character once INVISIBLE_CHARACTERS are removed.
        def non_blank_string?(value)
          return false unless plain_instance?(value, String)

          copy = String.new(value)
          return false unless copy.valid_encoding?

          !copy.encode(Encoding::UTF_8).gsub(INVISIBLE_CHARACTERS, "").empty?
        rescue EncodingError
          false
        end

        private

        def trusted_code_string?(value)
          plain_instance?(value, String) && STRING_VALID_ENCODING.bind_call(value) &&
            CODE_ENCODINGS.include?(STRING_ENCODING.bind_call(value))
        end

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
          categories = build_category_table(YamlTable.load_file(CATEGORY_TABLE_PATH))
          conflicts = build_conflict_table(YamlTable.load_file(CONFLICT_TABLE_PATH))
          @conflict_table = conflicts
          @category_table = categories
        end

        def build_category_table(table)
          raise ArgumentError, "claim status category table must be a mapping" unless table.is_a?(Hash)

          table.to_h { |code, name| [ table_code!(code), mapped_category!(name) ] }.freeze
        end

        # A code key must be a trusted, non-blank String written exactly: no
        # surrounding whitespace and no invisible character anywhere in it.
        def table_code!(code)
          if trusted_code_string?(code) && non_blank_string?(code) &&
             code == code.strip && !INVISIBLE_CHARACTERS.match?(code)
            return code
          end

          raise ArgumentError, "claim status category code must be a non-blank String written exactly"
        end

        def mapped_category!(name)
          category = category_named(name)
          raise ArgumentError, UNKNOWN_CATEGORY if category.nil? || UNMAPPABLE_CATEGORIES.include?(category)

          category
        end

        def build_conflict_table(table)
          raise ArgumentError, "claim status conflict table must be a mapping" unless table.is_a?(Hash)
          raise ArgumentError, "claim status conflict table must list at least one category" if table.empty?

          table.to_h { |name, codes| [ conflict_category!(name), conflict_codes!(codes) ] }.freeze
        end

        def conflict_category!(name)
          category = category_named(name)
          return category if CONFLICT_CATEGORIES.include?(category)

          raise ArgumentError, "conflicting status codes must be listed under a mapped category"
        end

        def conflict_codes!(codes)
          valid = codes.is_a?(Array) && !codes.empty? && codes.all? { |code| canonical_status_code?(code) }
          raise ArgumentError, "conflicting status codes must be a list of canonical status codes" unless valid
          raise ArgumentError, "conflicting status codes must not repeat" unless codes.uniq.size == codes.size

          codes.freeze
        end

        def category_named(name)
          return nil unless plain_instance?(name, String)

          CATEGORIES.find { |category| category.to_s == name }
        end
      end

      def initialize(**members)
        refuse_unknown_keys!(members)
        members = copies(OPTIONAL_MEMBERS.merge(members))
        validate!(members)
        super(**members)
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

      # Data would accept "category" as well as :category, so a String key
      # could replace a value after it was checked. Only the members, as
      # Symbols, get through.
      def refuse_unknown_keys!(members)
        allowed = self.class.members
        return if members.each_key.all? { |key| self.class.plain_instance?(key, Symbol) && allowed.include?(key) }

        raise ArgumentError, INVALID_MEMBER_KEY
      end

      def validate!(members)
        validate_category!(members[:category])
        validate_claim_identifier!(members[:claim_identifier])
        validate_reference!(members[:payer_control_number], INVALID_PAYER_CONTROL_NUMBER)
        validate_reference!(members[:raw_reference], INVALID_RAW_REFERENCE)
        validate_paid_amount!(members[:paid_amount])
        validate_paid_date!(members[:paid_date])
        validate_as_of!(members[:as_of])
        validate_codes!(members[:category_code], members[:status_code])
        validate_agreement!(members[:category], members[:category_code], members[:status_code])
        validate_not_found_details!(members)
        validate_paid_amount_allowed!(members[:category], members[:paid_amount])
        validate_paid_date_allowed!(members[:category], members[:paid_date])
      end

      def validate_category!(category)
        return if CATEGORIES.include?(category)

        raise ArgumentError, UNKNOWN_CATEGORY
      end

      def validate_claim_identifier!(claim_identifier)
        return if self.class.non_blank_string?(claim_identifier)

        raise ArgumentError, INVALID_CLAIM_IDENTIFIER
      end

      def validate_reference!(value, message)
        return if nil.equal?(value) || self.class.non_blank_string?(value)

        raise ArgumentError, message
      end

      def validate_codes!(category_code, status_code)
        raise ArgumentError, INVALID_CATEGORY_CODE unless optional_plain?(category_code, String)
        raise ArgumentError, INVALID_STATUS_CODE unless optional_plain?(status_code, String)
      end

      def optional_plain?(value, klass)
        nil.equal?(value) || self.class.plain_instance?(value, klass)
      end

      def validate_paid_amount!(paid_amount)
        return if nil.equal?(paid_amount)
        raise ArgumentError, INVALID_PAID_AMOUNT unless self.class.plain_instance?(paid_amount, BigDecimal)
        return if acceptable_paid_amount?(paid_amount)

        raise ArgumentError, INVALID_PAID_AMOUNT_PRECISION
      end

      # BigDecimal's own methods, bound, so nothing on the value answers.
      # Finite and not negative: the sign is positive finite or positive zero.
      def acceptable_paid_amount?(paid_amount)
        return false unless BIGDECIMAL_FINITE.bind_call(paid_amount)

        sign = BIGDECIMAL_SIGN.bind_call(paid_amount)
        [ BigDecimal::SIGN_POSITIVE_ZERO, BigDecimal::SIGN_POSITIVE_FINITE ].include?(sign) &&
          BIGDECIMAL_SCALE.bind_call(paid_amount) <= 2
      end

      def validate_paid_date!(paid_date)
        return if optional_plain?(paid_date, Date)

        raise ArgumentError, INVALID_PAID_DATE
      end

      def validate_as_of!(as_of)
        return if optional_plain?(as_of, Time)

        raise ArgumentError, INVALID_AS_OF
      end

      # :not_found needs a nil category code: the claim was not on file, so
      # there is no STC01-1 to agree with, and no code maps to it. Every other
      # category must be what category_for says the pair means.
      def validate_agreement!(category, category_code, status_code)
        return if category == :not_found && nil.equal?(category_code)
        return if category == self.class.category_for(category_code, status_code)

        raise ArgumentError, CATEGORY_DISAGREES
      end

      # Runs after the agreement check, so a :not_found with a category code
      # is refused as a disagreement first.
      def validate_not_found_details!(members)
        return unless members[:category] == :not_found
        return if nil.equal?(members[:status_code]) && nil.equal?(members[:payer_control_number])

        raise ArgumentError, NOT_FOUND_CARRIES_DETAILS
      end

      def validate_paid_amount_allowed!(category, paid_amount)
        return if nil.equal?(paid_amount)
        return if category == :finalized_paid

        raise ArgumentError, PAID_AMOUNT_NOT_ALLOWED
      end

      def validate_paid_date_allowed!(category, paid_date)
        return if nil.equal?(paid_date)
        return if category == :finalized_paid

        raise ArgumentError, PAID_DATE_NOT_ALLOWED
      end

      # Plain Strings, the plain as_of Time and the plain paid_date Date are
      # copied before anything is validated, without calling the caller's
      # object's own methods (a singleton `dup` or `year` cannot swap the
      # value), and the frozen copy is what is validated and stored. Anything
      # else, a subclass or a lookalike included, is left as given, so
      # validation refuses it.
      def copies(members)
        members.to_h { |name, value| [ name, copy_of(name, value) ] }
      end

      def copy_of(name, value)
        if STRING_MEMBERS.include?(name) && self.class.plain_instance?(value, String)
          String.new(value).freeze
        elsif name == :as_of && self.class.plain_instance?(value, Time)
          Time.at(value).freeze
        elsif name == :paid_date && self.class.plain_instance?(value, Date)
          Date.new(DATE_YEAR.bind_call(value), DATE_MONTH.bind_call(value), DATE_DAY.bind_call(value)).freeze
        else
          value
        end
      end
    end
  end
end
