# frozen_string_literal: true

module Corvid
  # corvid#609: shared rules for the two PRC budget ledger tables, allowances
  # and obligations. Used only by those models; other tenant-scoped models
  # keep TenantScoped as it is.
  #
  # Append-only. A persisted row is read-only, and every class, relation and
  # association path that writes rows in bulk raises ReadOnlyRecord, because
  # each of those skips the instance check and would let a balance change
  # with no record of why. A correction is a new row.
  #
  # Tenant write guard. A create runs only when a tenant is set and the row
  # belongs to it. It is a before_create callback, so save(validate: false)
  # is guarded too.
  #
  # amount_cents accepts only an Integer from 1 to the bigint maximum, read
  # before type cast so 100.0, "100" and BigDecimal("100") are refused rather
  # than silently cast to whole cents.
  module PrcBudgetLedgerEntry
    extend ActiveSupport::Concern

    MAX_AMOUNT_CENTS = 9_223_372_036_854_775_807
    # ISO 4217 codes are three upper-case letters. Money::Currency.find is
    # case-insensitive, so without this "usd" would pass and then fail to
    # match an allowance stored as "USD".
    CURRENCY_FORMAT = /\A[A-Z]{3}\z/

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

    included do
      extend BulkWriteRefusal
      extend RowWriteRefusal
      [
        ActiveRecord::Relation,
        ActiveRecord::AssociationRelation,
        ActiveRecord::Associations::CollectionProxy
      ].each { |relation_class| relation_delegate_class(relation_class).include(BulkWriteRefusal) }

      validate :amount_cents_is_positive_whole_cents
      validates :currency_iso, format: { with: CURRENCY_FORMAT }, allow_blank: true
      validates :recorded_by_identifier, presence: true

      before_create :guard_tenant_on_create!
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
      raw = amount_cents_before_type_cast
      return if raw.instance_of?(Integer) && raw.between?(1, MAX_AMOUNT_CENTS)

      errors.add(:amount_cents, "must be a positive Integer number of cents")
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
  end
end
