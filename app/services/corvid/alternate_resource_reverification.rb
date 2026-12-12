# frozen_string_literal: true

module Corvid
  # Re-confirms answered alternate-resource checks that are not current
  # for a date of service, and records which answers an authorization or
  # claim relied on. not_checked and checking are left unchanged, so an
  # automatic not_enrolled suggestion stays a suggestion until a
  # technician confirms it. A skipped unanswered row is not a
  # confirmation. An automatic enrolled answer is not overturned by an
  # adapter no: that row is left unchanged and is not a confirmation.
  # An adapter yes still refreshes it. An unreadable lookup is not a
  # determination (42 CFR 136.61). Identifiers only — no patient, payer,
  # or policy data (ADR 0003).
  class AlternateResourceReverification
    class << self
      # adapter defaults to Corvid.adapter for model callers. A service
      # that holds an injected adapter passes it (ADR 0005).
      # Answered rows that are not current are re-verified. An unanswered
      # row is not passed to verify!. It is not a confirmation, so the
      # result is false while any not-current row remains unanswered.
      # An automatic enrolled row is re-verified with eligible_only. An
      # adapter no is not applied, the row stays not current, and the
      # result is false. An adapter yes refreshes that row.
      def reverify_stale!(prc_referral, date_of_service:, as_of: Time.current, adapter: Corvid.adapter)
        checks = prc_referral.alternate_resource_checks.reload.to_a
        confirmed = stale_checks(checks, date_of_service, as_of).map { |check|
          confirm_check(check, date_of_service, as_of, adapter: adapter)
        }
        confirmed.all? && !any_unanswered_not_current?(checks, date_of_service, as_of)
      end

      # entities is the decision-time snapshot. tenant is the TenantContext
      # captured with that decision; delivery runs inside it (ADR 0002).
      def record!(target, activity:, entities:, tenant:)
        hook = Corvid.configuration.on_provenance
        return unless hook

        deliver_provenance_hook(target, hook, provenance_payload(target, activity, entities), tenant)
      rescue StandardError => e
        Rails.logger.error("Provenance hook failed: #{Corvid.sanitize_phi(e.message)}")
      end

      # Plain hashes copied at decision time. Delivery must not reload the
      # checks: a later write in the same host transaction is not this decision.
      def snapshot_entities(checks)
        Array(checks).map { |check| provenance_entity(check) }
      end

      private

      # A hook that runs SQL shares the caller's transaction. Keep it in
      # its own savepoint so a database error cannot abort that transaction
      # or undo a decision that already committed.
      def deliver_provenance_hook(target, hook, payload, tenant)
        Corvid::TenantContext.with_tenant(tenant) do
          target.class.transaction(requires_new: true) do
            hook.call(**payload)
          end
        end
      end

      def stale_checks(checks, date_of_service, as_of)
        checks.select do |check|
          needs_reverification?(check, date_of_service, as_of)
        end
      end

      # Only an answered row is re-verified. current_for? is the freshness
      # test: the configured per-type max age and the coverage period.
      # There is no shared 30-day window. not_checked and checking are
      # unanswered, including when an automatic not_enrolled suggestion
      # is stored on the row. A seeded row with any other status is
      # answered even when checked_at is nil.
      def needs_reverification?(check, date_of_service, as_of)
        check.answered? && !check.current_for?(date_of_service, as_of: as_of)
      end

      # A skipped unanswered row is not a confirmation. The result is
      # false while any not-current row remains unanswered, so a referral
      # is not reported current just because those rows were left alone.
      def any_unanswered_not_current?(checks, date_of_service, as_of)
        checks.any? do |check|
          check.unanswered? && !check.current_for?(date_of_service, as_of: as_of)
        end
      end

      # One savepoint per check. A host adapter that raises a database
      # error must not leave the caller's transaction aborted; this check
      # stays unconfirmed and the transition is refused. An unanswered
      # row is never passed to verify!. An automatic enrolled row takes
      # only an eligible answer, so an adapter no leaves it unchanged.
      def confirm_check(check, date_of_service, as_of, adapter:)
        return false unless check.answered?

        verified = check.class.transaction(requires_new: true) do
          check.verify!(adapter: adapter, eligible_only: check.automatic_answer?)
        end
        return false unless verified

        check.reload
        check.current_for?(date_of_service, as_of: as_of_after_verify(check, as_of))
      rescue StandardError, NotImplementedError
        false
      end

      # verify! stamps checked_at with Time.current, which can be a few
      # milliseconds after the as_of captured when re-verification started.
      # That answer is this decision, not a future one.
      def as_of_after_verify(check, as_of)
        stamped = check.checked_at
        return as_of if stamped.nil? || stamped <= as_of
        return stamped if stamped <= Time.current

        as_of
      end

      def provenance_payload(target, activity, entities)
        {
          target_type: target.class.name,
          target_id: target.id.to_s,
          activity: activity,
          recorded: Time.current,
          entities: entities
        }
      end

      def provenance_entity(check)
        {
          id: check.id,
          resource_type: detach(check.resource_type),
          status: detach(check.status),
          checked_at: detach(check.checked_at),
          coverage_start: detach(check.coverage_start),
          coverage_end: detach(check.coverage_end),
          renewal_date: detach(check.renewal_date)
        }
      end

      def detach(value)
        value.duplicable? ? value.dup : value
      end
    end
  end
end
