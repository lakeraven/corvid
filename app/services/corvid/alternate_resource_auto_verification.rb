# frozen_string_literal: true

module Corvid
  # Asks the four adapter-backed alternate-resource payers for one referral.
  #
  # One check row per resource type. Creation uses create_or_find_by! so a
  # race on idx_corvid_arc_referral_type does not raise or duplicate.
  # Only rows that are still not_checked when the run starts are asked.
  # The adapter call runs with no open transaction and no row lock. The
  # answer is written in a short transaction that locks the row and writes
  # only when the status is still not_checked. A technician change discards
  # the automatic answer.
  #
  # A missing patient, an unreadable answer, or a payer failure leaves
  # status not_checked and checked_at nil, and records not_verified.
  # StandardError (including Timeout::Error) and NotImplementedError are
  # payer failures. NotImplementedError is a ScriptError, rescued beside
  # StandardError. One payer failure does not stop the others. A failed
  # answer write leaves the in-memory row dirty, so the not_verified
  # fallback loads a fresh row before it locks and still writes only
  # while status is not_checked.
  # Medicaid group recording runs after the row lock commits.
  # The failure log is fixed text plus the exception class (ADR 0003).
  class AlternateResourceAutoVerification
    # Fixed text. No exception message and no patient identifier.
    PAYER_FAILURE_MESSAGE = "AlternateResourceAutoVerification payer verification failed"

    def initialize(adapter: Corvid.adapter)
      @adapter = adapter
    end

    def run(referral)
      ensure_checks!(referral)
      verify_pending(referral)
      # Inserted rows stay on the association with the status they were
      # created at. Verification writes other instances, so reset and let
      # the next read load what was written.
      referral.alternate_resource_checks.reset
    end

    private

    def ensure_checks!(referral)
      AlternateResourceCheck::RESOURCE_TYPES.each do |resource_type|
        ensure_check!(referral, resource_type)
      end
    end

    # create_or_find_by! rescues a unique-index race. The uniqueness
    # validation raises RecordInvalid when the row is already there, so
    # that path finds the existing row instead of failing the run.
    def ensure_check!(referral, resource_type)
      referral.alternate_resource_checks.create_or_find_by!(resource_type: resource_type)
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
      found = referral.alternate_resource_checks.find_by(resource_type: resource_type)
      raise unless found

      found
    end

    # Same source as AlternateResourceCheck#verify!. Blank is absent:
    # no adapter call, and the row is recorded not_verified.
    def verify_pending(referral)
      patient_identifier = referral.case&.patient_identifier
      unchecked_auto_checks(referral).each do |check|
        verify_one(check, patient_identifier)
      end
    end

    def unchecked_auto_checks(referral)
      by_type = referral.alternate_resource_checks.where(
        resource_type: AlternateResourceCheck::AUTO_VERIFY_TYPES,
        status: "not_checked"
      ).index_by(&:resource_type)

      AlternateResourceCheck::AUTO_VERIFY_TYPES.filter_map { |type| by_type[type] }
    end

    def verify_one(check, patient_identifier)
      result = patient_identifier.blank? ? nil : ask_payer(check, patient_identifier)
      check.commit_auto_verification!(result)
    rescue StandardError, NotImplementedError => error
      log_payer_failure(error)
      stamp_unverified(check)
    end

    def ask_payer(check, patient_identifier)
      @adapter.verify_eligibility(patient_identifier, check.resource_type)
    end

    # save! can raise after assign_attributes. The rollback keeps those
    # assignments, and lock! refuses a dirty row, so the stamp reads a
    # clean instance. nil still records not_verified only while the row
    # is not_checked, without writing a status. A failure of that write
    # is logged by class and swallowed the same way.
    def stamp_unverified(check)
      fresh = AlternateResourceCheck.find_by(id: check.id)
      return unless fresh

      fresh.commit_auto_verification!(nil)
    rescue StandardError, NotImplementedError => error
      log_payer_failure(error)
    end

    def log_payer_failure(error)
      Rails.logger.warn("#{PAYER_FAILURE_MESSAGE} error_class=#{error.class.name}")
    end
  end
end
