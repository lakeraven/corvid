# frozen_string_literal: true

module Corvid
  # corvid#609: shared rules for the two PRC budget ledger tables, allowances
  # and obligations. Used only by those models; other tenant-scoped models
  # keep TenantScoped as it is.
  #
  # Append-only. A persisted row is read-only, and every class, relation and
  # association path that writes rows in bulk raises ReadOnlyRecord, because
  # each of those skips the instance check and would let a balance change
  # with no record of why. A correction is a new row. The refusals reach
  # subclasses too, so a subclass is not a way around them.
  #
  # Create guards. These are before_create callbacks, so they run under
  # save(validate: false) too, and they raise instead of writing:
  # - a create runs only when a tenant is set and the row belongs to it
  #   (MissingTenantContextError, CrossTenantAccessError);
  # - amount_cents is an Integer from 1 to the bigint maximum, read before
  #   type cast so 100.0, "100" and BigDecimal("100") are refused rather than
  #   silently cast to whole cents, and currency_iso is three upper-case
  #   letters (ActiveRecord::RecordInvalid, which save turns into false).
  # The same amount and currency rules are also validations, so an ordinary
  # save reports them as errors first.
  #
  # Reads that decide whether money may be obligated go through
  # PrcBudgetLedgerEntry.uncached and remainder_of, never the query cache:
  # Rails turns that cache on for every request and job, and a cached sum
  # misses an obligation another connection committed.
  module PrcBudgetLedgerEntry
    extend ActiveSupport::Concern

    MAX_AMOUNT_CENTS = 9_223_372_036_854_775_807
    # ISO 4217 codes are three upper-case letters. Money::Currency.find is
    # case-insensitive, so without this "usd" would pass and then fail to
    # match an allowance stored as "USD".
    CURRENCY_FORMAT = /\A[A-Z]{3}\z/

    AMOUNT_MESSAGE = "must be a positive Integer number of cents"
    CURRENCY_MESSAGE = "must be three upper-case letters (ISO 4217)"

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
    # connections (one pool unless a host app splits them).
    def self.uncached(&block)
      PrcBudgetAllowance.uncached { PrcBudgetObligation.uncached(&block) }
    end

    # Integer cents left on the allowance: its amount minus the sum of its
    # obligations, summed uncached. The database sums bigint into numeric, so
    # a large total cannot overflow, and Ruby Integers are unbounded. May be
    # negative only if rows got past every guard; callers treat that as
    # undetermined, never as a figure.
    def self.remainder_of(allowance)
      obligated = uncached do
        PrcBudgetObligation.where(prc_budget_allowance_id: allowance.id).sum(:amount_cents)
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

    def self.positive_whole_cents?(value)
      value.instance_of?(Integer) && value.between?(1, MAX_AMOUNT_CENTS)
    end

    included do
      extend BulkWriteRefusal
      extend RowWriteRefusal
      PrcBudgetLedgerEntry.refuse_bulk_writes_on_relations!(self)

      validate :amount_cents_is_positive_whole_cents
      validates :currency_iso, format: { with: CURRENCY_FORMAT, message: CURRENCY_MESSAGE }, allow_blank: true
      validates :recorded_by_identifier, presence: true

      before_create :guard_tenant_on_create!
      before_create :guard_amount_and_currency_on_create!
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
    # would otherwise store 199.99 as 199 and "usd" verbatim.
    def guard_amount_and_currency_on_create!
      refuse_create!(:amount_cents, AMOUNT_MESSAGE) unless PrcBudgetLedgerEntry.positive_whole_cents?(amount_cents_before_type_cast)
      return if currency_iso.is_a?(String) && CURRENCY_FORMAT.match?(currency_iso)

      refuse_create!(:currency_iso, CURRENCY_MESSAGE)
    end
  end
end
