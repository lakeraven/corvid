# frozen_string_literal: true

module Corvid
  # corvid#609: shared rules for the two PRC budget ledger tables, allowances
  # and obligations. Used only by those models; other tenant-scoped models
  # keep TenantScoped as it is.
  #
  # Append-only. A persisted row is read-only. The bulk writes in
  # BULK_WRITES raise ReadOnlyRecord when called on the model class, on a
  # relation it hands out (Model.where, Model.unscoped, Model.none), on an
  # association relation or collection proxy, and on the same paths of any
  # subclass, because each of those skips the instance check and would let a
  # balance change with no record of why. A correction is a new row.
  # Internal Active Record API (ActiveRecord::Relation.new(Model),
  # ActiveRecord::InsertAll.new, Model._insert_record, raw SQL) is not a
  # supported path and is not refused; _insert_record in particular is what
  # an ordinary create uses.
  #
  # Create guards. These are before_create callbacks, so they run under
  # save(validate: false) too, and they raise instead of writing:
  # - values are checked as given, before type cast: a new row names no id
  #   (the database assigns it), each model's WHOLE_NUMBER_ATTRIBUTES are
  #   nil or Integer instances (no "3609abc" -> 3609, no 2026.9 -> 2026),
  #   and identifiers are nil or Strings (no true -> "t");
  # - every string attribute is text Postgres can store: valid UTF-8 (or
  #   ASCII-only in an ASCII-compatible encoding) with no NUL byte;
  # - a create runs only when a tenant is set and the row belongs to it
  #   (MissingTenantContextError, CrossTenantAccessError);
  # - each REQUIRED_IDENTIFIERS value is present and each OPTIONAL_IDENTIFIERS
  #   value is nil or present, where blank? counts any Unicode whitespace as
  #   blank, and every identifier is at most IDENTIFIER_MAX_LENGTH (255)
  #   characters, which the database also enforces with CHECKs;
  # - amount_cents is an Integer from 1 to the bigint maximum, read before
  #   type cast so 100.0, "100" and BigDecimal("100") are refused rather than
  #   silently cast to whole cents, and currency_iso is three upper-case
  #   letters that Money knows (ActiveRecord::RecordInvalid, which save turns
  #   into false).
  # Last, created_at and updated_at are set to the time of the write,
  # replacing any value the caller gave, so a row cannot be backdated.
  # The same rules are also validations, so an ordinary save reports them as
  # errors first; an unstorable string stops validation before any other
  # validator can raise on it.
  #
  # Reads that decide whether money may be obligated go through
  # PrcBudgetLedgerEntry.uncached and remainder_of, never the query cache:
  # Rails turns that cache on for every request and job, and a cached sum
  # misses an obligation another connection committed. They are built from
  # allowances_in and obligations_in, an unscoped relation with an explicit
  # tenant, so a caller's ambient relation scope (scoping, unscoped { },
  # none.scoping) cannot change which rows they see, and the tenant comes
  # from the caller, never from whatever default scope is in force.
  #
  # Both models must share one connection pool: the allowance lock has to
  # be taken on the connection that writes the obligation, inside the same
  # transaction. A host app that splits them gets SplitConnectionError from
  # the ledger and from a direct obligation create, rather than a lock that
  # protects nothing.
  module PrcBudgetLedgerEntry
    extend ActiveSupport::Concern

    # Raised when PrcBudgetAllowance and PrcBudgetObligation are on
    # different connection pools. See the class comment.
    class SplitConnectionError < StandardError; end

    MAX_AMOUNT_CENTS = 9_223_372_036_854_775_807
    IDENTIFIER_MAX_LENGTH = 255
    # ISO 4217 codes are three upper-case letters. Money::Currency.find is
    # case-insensitive, so without this "usd" would pass and then fail to
    # match an allowance stored as "USD".
    CURRENCY_FORMAT = /\A[A-Z]{3}\z/

    AMOUNT_MESSAGE = "must be a positive Integer number of cents"
    CURRENCY_MESSAGE = "must be three upper-case letters (ISO 4217)"
    CURRENCY_UNKNOWN_MESSAGE = "is not an ISO 4217 currency known to money-rails"
    STORABLE_STRING_MESSAGE = "must be valid UTF-8 text with no NUL byte"
    IDENTIFIER_TYPE_MESSAGE = "must be a String"
    IDENTIFIER_BLANK_MESSAGE = "can't be blank"
    IDENTIFIER_LENGTH_MESSAGE = "is too long (maximum is #{IDENTIFIER_MAX_LENGTH} characters)"
    WHOLE_NUMBER_MESSAGE = "must be an Integer"
    ID_MESSAGE = "is assigned by the database and cannot be supplied"

    # The attribute type for WHOLE_NUMBER_ATTRIBUTES. It casts an Integer as
    # usual and anything else to nil, so "3609abc" never reads as 3609 and
    # "\xFF" never reaches the numeric cast, which raises ArgumentError on
    # invalid bytes. That cast also runs when a failed save rolls back and
    # Active Record restores the record's attributes, so refusing the value
    # in a callback alone would not stop save from raising. The value as
    # given stays readable before type cast, which is what the guards check.
    # Query values are serialized as a plain integer column would, so where
    # clauses behave as before.
    class WholeNumberType < ActiveModel::Type::Integer
      def cast(value)
        value.instance_of?(Integer) ? super : nil
      end

      def serialize(value)
        return super if value.nil? || value.instance_of?(Integer)

        ActiveModel::Type::Integer.new(limit: limit).serialize(value)
      end
    end

    BULK_WRITES = %i[
      update_all delete_all destroy_all touch_all
      insert insert! insert_all insert_all! upsert upsert_all
      update_counters
    ].freeze

    # Extended onto the model and included into its relation, association
    # relation and collection proxy classes, so Model.update_all,
    # Model.where(...).delete_all, Model.unscoped.update_all and
    # allowance.prc_budget_obligations.delete_all all refuse alike.
    module BulkWriteRefusal
      BULK_WRITES.each do |method_name|
        define_method(method_name) do |*_args, **_kwargs|
          raise ActiveRecord::ReadOnlyRecord, "#{method_name} is refused: PRC budget ledger rows are append-only"
        end
      end
    end

    # The row-level primitives under save, update_columns, destroy and
    # delete. Refused on the class as a backstop for any path that reaches
    # them without asking readonly? first.
    module RowWriteRefusal
      %i[_update_record _delete_record].each do |method_name|
        define_method(method_name) do |*_args, **_kwargs|
          raise ActiveRecord::ReadOnlyRecord, "#{method_name} is refused: PRC budget ledger rows are append-only"
        end
      end
    end

    # Every relation class a model hands out for bulk writes. A subclass gets
    # its own delegate classes, so the inherited hook below includes the
    # refusal into those as well.
    RELATION_CLASSES = [
      ActiveRecord::Relation,
      ActiveRecord::AssociationRelation,
      ActiveRecord::Associations::CollectionProxy,
      (ActiveRecord::DisableJoinsAssociationRelation if defined?(ActiveRecord::DisableJoinsAssociationRelation))
    ].compact.freeze

    def self.refuse_bulk_writes_on_relations!(model)
      RELATION_CLASSES.each { |relation_class| model.relation_delegate_class(relation_class).include(BulkWriteRefusal) }
    end

    # Runs the block with the query cache off on both ledger models'
    # connections. require_shared_connection! makes those one connection.
    def self.uncached(&block)
      PrcBudgetAllowance.uncached { PrcBudgetObligation.uncached(&block) }
    end

    def self.require_shared_connection!
      return if PrcBudgetAllowance.connection_pool.equal?(PrcBudgetObligation.connection_pool)

      raise SplitConnectionError,
            "PrcBudgetAllowance and PrcBudgetObligation must share one connection pool; " \
            "the allowance lock would not cover the obligation insert"
    end

    # The explicit bases for every deciding read. The relation form of
    # unscoped (no block) is a fresh relation: it drops the tenant default
    # scope and ignores any ambient scoping, so the tenant here is the only
    # tenant filter. A nil or blank tenant matches no row.
    def self.allowances_in(tenant)
      PrcBudgetAllowance.unscoped.where(tenant_identifier: tenant.presence)
    end

    def self.obligations_in(tenant)
      PrcBudgetObligation.unscoped.where(tenant_identifier: tenant.presence)
    end

    # Integer cents left on the allowance: its amount minus the sum of its
    # obligations in its tenant, summed uncached. The database sums bigint
    # into numeric, so a large total cannot overflow, and Ruby Integers are
    # unbounded. May be negative only if rows got past every guard; callers
    # treat that as undetermined, never as a figure.
    def self.remainder_of(allowance)
      obligated = uncached do
        obligations_in(allowance.tenant_identifier).where(prc_budget_allowance_id: allowance.id).sum(:amount_cents)
      end
      allowance.amount_cents - Integer(obligated)
    end

    # The allowance lock makes a later obligation wait, but only a fresh
    # per-statement snapshot lets it see the earlier one once it gets the
    # lock: READ COMMITTED gives that, REPEATABLE READ and SERIALIZABLE do
    # not. Asked uncached, on the models' own connection.
    def self.require_read_committed!(caller_name)
      level = uncached do
        PrcBudgetAllowance.with_connection do |connection|
          connection.select_value("SELECT current_setting('transaction_isolation')")
        end
      end
      return if level == "read committed"

      raise ActiveRecord::TransactionIsolationError, "#{caller_name} needs READ COMMITTED, got #{level.inspect}"
    end

    # A String no longer than the identifier columns allow. Length is in
    # characters, as Postgres char_length counts them for valid UTF-8.
    def self.identifier_length_ok?(value)
      value.is_a?(String) && value.length <= IDENTIFIER_MAX_LENGTH
    end

    def self.positive_whole_cents?(value)
      value.instance_of?(Integer) && value.between?(1, MAX_AMOUNT_CENTS)
    end

    # A String Postgres can store as given: valid in its encoding, either
    # UTF-8 or ASCII-only in an ASCII-compatible encoding (so its bytes are
    # already UTF-8), and free of NUL bytes. Checked in that order, so no
    # step raises on a string an earlier step would refuse.
    def self.storable_string?(value)
      return false unless value.is_a?(String) && value.valid_encoding?

      encoding = value.encoding
      utf8 = encoding == Encoding::UTF_8 || (encoding.ascii_compatible? && value.ascii_only?)
      utf8 && !value.include?("\u0000")
    end

    included do
      extend BulkWriteRefusal
      extend RowWriteRefusal
      PrcBudgetLedgerEntry.refuse_bulk_writes_on_relations!(self)

      before_validation :raw_input_is_well_typed
      before_validation :string_attributes_are_storable

      validate :amount_cents_is_positive_whole_cents
      validate :identifiers_within_max_length
      validates :currency_iso, format: { with: CURRENCY_FORMAT, message: CURRENCY_MESSAGE }, allow_blank: true
      validates :recorded_by_identifier, presence: true

      before_create :guard_raw_input_on_create!
      before_create :guard_storable_strings_on_create!
      before_create :guard_tenant_on_create!
      before_create :guard_identifiers_on_create!
      before_create :guard_amount_and_currency_on_create!
      before_create :stamp_create_time
    end

    class_methods do
      def inherited(subclass)
        super
        PrcBudgetLedgerEntry.refuse_bulk_writes_on_relations!(subclass)
      end
    end

    # Once a row exists it is never edited. save, update, update_columns,
    # touch and destroy check this before writing; delete is covered below.
    def readonly?
      persisted? || super
    end

    # Unlike destroy, Active Record's delete does not ask readonly? first.
    def delete
      _raise_readonly_record_error if readonly?

      super
    end

    private

    # Problems with the values as the caller gave them, read before type
    # cast so nothing is cast (or raises while casting) first:
    # - id is the database's to assign; a new row naming one is refused;
    # - each WHOLE_NUMBER_ATTRIBUTES value is nil or an Integer, so
    #   "3609abc", 3609.9 and "2026" are refused rather than cast, and
    #   "\xFF" never reaches the integer cast that raises on it;
    # - each identifier is nil or a String, so true is not stored as "t".
    # Returns [attribute, message] pairs.
    def raw_input_problems
      problems = []
      problems << [ :id, ID_MESSAGE ] if new_record? && !read_attribute_before_type_cast(self.class.primary_key).nil?
      self.class::WHOLE_NUMBER_ATTRIBUTES.each do |name|
        value = read_attribute_before_type_cast(name)
        problems << [ name.to_sym, WHOLE_NUMBER_MESSAGE ] unless value.nil? || value.instance_of?(Integer)
      end
      identifier_attributes.each do |name|
        value = read_attribute_before_type_cast(name)
        problems << [ name.to_sym, IDENTIFIER_TYPE_MESSAGE ] unless value.nil? || value.is_a?(String)
      end
      problems
    end

    def identifier_attributes
      self.class::REQUIRED_IDENTIFIERS + self.class::OPTIONAL_IDENTIFIERS
    end

    # Runs first among the validation callbacks and aborts on a problem,
    # because the presence and numericality validators would cast the value.
    def raw_input_is_well_typed
      problems = raw_input_problems
      return if problems.empty?

      problems.each { |name, message| errors.add(name, message) }
      throw :abort
    end

    def guard_raw_input_on_create!
      problems = raw_input_problems
      return if problems.empty?

      problems.each { |name, message| errors.add(name, message) }
      raise ActiveRecord::RecordInvalid, self
    end

    # Presence is the models' own validators; this adds only the length.
    def identifiers_within_max_length
      identifier_attributes.each do |name|
        value = _read_attribute(name)
        errors.add(name.to_sym, IDENTIFIER_LENGTH_MESSAGE) unless value.nil? || PrcBudgetLedgerEntry.identifier_length_ok?(value)
      end
    end

    # The identifier rules again, for save(validate: false): a required
    # identifier is present and an optional one is nil or present, where
    # blank? counts any Unicode whitespace as blank, and each fits the
    # column. Runs after guard_tenant_on_create! has filled the tenant.
    def guard_identifiers_on_create!
      identifier_attributes.each do |name|
        value = _read_attribute(name)
        next if value.nil? && self.class::OPTIONAL_IDENTIFIERS.include?(name)

        refuse_create!(name.to_sym, IDENTIFIER_BLANK_MESSAGE) if value.blank?
        refuse_create!(name.to_sym, IDENTIFIER_LENGTH_MESSAGE) unless PrcBudgetLedgerEntry.identifier_length_ok?(value)
      end
    end

    # A ledger row is dated when it is written. Active Record fills
    # created_at and updated_at only when they are nil, so a caller could
    # otherwise backdate an append-only row; any value given is replaced.
    def stamp_create_time
      now = current_time_from_proper_timezone
      all_timestamp_attributes_in_model.each { |name| _write_attribute(name, now) }
    end

    def unstorable_string_attributes
      self.class.columns.filter_map do |column|
        next unless %i[string text].include?(column.type)

        value = _read_attribute(column.name)
        column.name if !value.nil? && !PrcBudgetLedgerEntry.storable_string?(value)
      end
    end

    # Runs before every validator, and aborts validation when it adds an
    # error, because presence and format validators raise ArgumentError on
    # invalid UTF-8 instead of reporting it.
    def string_attributes_are_storable
      bad = unstorable_string_attributes
      return if bad.empty?

      bad.each { |name| errors.add(name, STORABLE_STRING_MESSAGE) }
      throw :abort
    end

    def guard_storable_strings_on_create!
      bad = unstorable_string_attributes
      return if bad.empty?

      bad.each { |name| errors.add(name, STORABLE_STRING_MESSAGE) }
      raise ActiveRecord::RecordInvalid, self
    end

    def amount_cents_is_positive_whole_cents
      return if PrcBudgetLedgerEntry.positive_whole_cents?(amount_cents_before_type_cast)

      errors.add(:amount_cents, AMOUNT_MESSAGE)
    end

    # Adds the error and raises, so nothing is written.
    def refuse_create!(attribute, message)
      errors.add(attribute, message)
      raise ActiveRecord::RecordInvalid, self
    end

    # Runs after validation, so a missing or foreign tenant raises instead of
    # reading as an ordinary validation failure. With validate: false the
    # TenantScoped default has not run, so it is applied here the same way.
    def guard_tenant_on_create!
      current = TenantContext.current_tenant_identifier
      raise MissingTenantContextError, "current_tenant_identifier not set for #{self.class.name}" if current.blank?

      self.tenant_identifier ||= current
      return if tenant_identifier == current

      raise CrossTenantAccessError, "#{self.class.name} tenant does not match the current tenant"
    end

    # The amount and currency rules again, for save(validate: false), which
    # would otherwise store 199.99 as 199, "usd" verbatim and "ZZZ" unknown.
    def guard_amount_and_currency_on_create!
      refuse_create!(:amount_cents, AMOUNT_MESSAGE) unless PrcBudgetLedgerEntry.positive_whole_cents?(amount_cents_before_type_cast)
      refuse_create!(:currency_iso, CURRENCY_MESSAGE) unless currency_iso.is_a?(String) && CURRENCY_FORMAT.match?(currency_iso)
      return if Money::Currency.find(currency_iso)

      refuse_create!(:currency_iso, CURRENCY_UNKNOWN_MESSAGE)
    end
  end
end
