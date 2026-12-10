# frozen_string_literal: true

module Corvid
  # One claimed idempotency key for an external write.
  #
  # The row records that this tenant and operation already used the key,
  # and the HMAC digest of the request that claimed it. It stores no
  # patient identifier. A pending row is an UNKNOWN outcome, never a
  # success: the external call may have succeeded, failed, or not run.
  class SyncOperation < ::ActiveRecord::Base
    self.table_name = "corvid_sync_operations"

    include TenantScoped

    STATES = %w[pending completed].freeze

    # Printable ASCII, no spaces, 1..255. The service strips ASCII
    # whitespace (space, tab, newline, vertical tab, form feed, carriage
    # return) from both ends and then applies this rule. The database
    # check matches.
    IDEMPOTENCY_KEY_FORMAT = /\A[!-~]{1,255}\z/
    IDEMPOTENCY_KEY_MESSAGE = "must be 1 to 255 printable ASCII characters"

    # A claim inside an open transaction is only a savepoint. A rollback
    # would drop the pending row and a retry could repeat the external
    # write. The message names the rule only.
    class OpenTransaction < StandardError
    end

    OPEN_TRANSACTION_MESSAGE = "idempotency claim cannot be recorded inside an open transaction"

    # Nullified when the referral is deleted, so the claim and its key stay.
    belongs_to :prc_referral, class_name: "Corvid::PrcReferral", optional: true

    validates :operation, :request_digest, presence: true
    validates :state, inclusion: { in: STATES }
    validates :result_identifier, :completed_at, presence: true, if: :completed?
    validate :idempotency_key_printable_ascii
    validate :prc_referral_in_same_tenant

    class << self
      def acceptable_idempotency_key?(key)
        return false unless key.is_a?(String) && key.valid_encoding?

        IDEMPOTENCY_KEY_FORMAT.match?(key.dup.force_encoding(Encoding::ASCII_8BIT))
      end

      # Insert the pending claim in its own committed transaction. Refuse
      # when one is already open: requires_new would only be a savepoint,
      # so the row would not be durable before the external write. A
      # concurrent insert loses with RecordNotUnique and loads the winner.
      # Never select-then-insert.
      # Returns [row, true] when this call inserted it, [row, false] otherwise.
      def claim!(operation:, idempotency_key:, request_digest:)
        refuse_open_transaction!

        record = transaction(requires_new: true) do
          create!(
            operation: operation,
            idempotency_key: idempotency_key,
            request_digest: request_digest,
            state: "pending"
          )
        end
        [ record, true ]
      rescue ActiveRecord::RecordNotUnique
        [ find_by!(operation: operation, idempotency_key: idempotency_key), false ]
      end

      private

      def refuse_open_transaction!
        return unless connection.transaction_open?

        raise OpenTransaction, OPEN_TRANSACTION_MESSAGE
      end
    end

    def pending?
      state == "pending"
    end

    def completed?
      state == "completed"
    end

    # Commit the external identifier before any later local transaction.
    # The row stays pending until the local record commits. Does not mark
    # completed.
    def record_result_identifier!(identifier)
      raise ArgumentError, "result identifier must be present" if identifier.blank?

      self.class.transaction(requires_new: true) do
        update!(result_identifier: identifier)
      end
    end

    # Mark the claim completed with its local referral. Call inside the same
    # transaction that creates that referral, so the row is never completed
    # without it. result_identifier must already be stored.
    def complete!(prc_referral:)
      update!(
        state: "completed",
        prc_referral: prc_referral,
        completed_at: Time.current
      )
    end

    private

    def prc_referral_in_same_tenant
      return if prc_referral.nil? || tenant_identifier.blank?
      return if prc_referral.tenant_identifier == tenant_identifier

      errors.add(:prc_referral, "must belong to the same tenant")
    end

    def idempotency_key_printable_ascii
      return if self.class.acceptable_idempotency_key?(idempotency_key)

      errors.add(:idempotency_key, IDEMPOTENCY_KEY_MESSAGE)
    end
  end
end
