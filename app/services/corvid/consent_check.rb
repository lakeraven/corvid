# frozen_string_literal: true

module Corvid
  # The yes/no gate for cross-tenant consent: may the grantee tenant receive
  # this person's information from the grantor tenant for this purpose, now?
  #
  # Default deny. The answer is permitted only when a recorded grant from
  # exactly this grantor, to exactly this grantee, for exactly this person
  # and purpose is unrevoked and in force (granted_at <= now < expires_at).
  # Every other path denies, and the decision says which kind of no it is:
  #
  # - determined_no: the lookup ran and found no grant in force (no_grant,
  #   revoked, expired, not_yet_effective).
  # - could_not_determine: the request was malformed (invalid_request) or the
  #   lookup failed (lookup_failed). Absence of an answer is never a yes.
  #
  # The query names grantor and grantee explicitly and goes through
  # ConsentGrant.unscoped, so the answer never depends on whichever tenant
  # context the caller happens to have set, and the context is not changed.
  #
  # Nothing calls this yet; no cross-tenant sharing is enabled.
  class ConsentCheck
    # The decision. Frozen, and carries no person identifier, so it can be
    # logged or inspected without exposing who it is about.
    Decision = ::Data.define(:status, :reason, :grant_id) do
      def permitted?
        status == :permitted
      end
    end

    def self.call(person_identifier:, grantor_tenant_identifier:, grantee_tenant_identifier:, purpose:)
      new(
        person: person_identifier,
        grantor: grantor_tenant_identifier,
        grantee: grantee_tenant_identifier,
        purpose: purpose
      ).call
    end

    def initialize(person:, grantor:, grantee:, purpose:)
      @person = person
      @grantor = grantor
      @grantee = grantee
      @purpose = purpose
    end

    def call
      return could_not_determine(:invalid_request) unless valid_request?

      rows = lookup
      return could_not_determine(:lookup_failed) if rows.nil?

      decide(rows, Time.current)
    end

    private

    # Validated before any query: a padded, blank or non-String value could
    # otherwise match nothing and read as "no grant", which would claim a
    # determination the system did not make.
    def valid_request?
      [ @person, @grantor, @grantee, @purpose ].all? { |value| trimmed_string?(value) } &&
        ConsentGrant::PURPOSES.include?(@purpose) &&
        @grantor != @grantee
    end

    def trimmed_string?(value)
      value.instance_of?(::String) && !value.strip.empty? && value == value.strip
    end

    # nil when the lookup failed, so the caller answers could_not_determine
    # rather than treating a failure as an empty result.
    def lookup
      ConsentGrant.unscoped
        .where(
          tenant_identifier: @grantor,
          grantee_tenant_identifier: @grantee,
          person_identifier: @person,
          purpose: @purpose
        )
        .order(:id)
        .pluck(:id, :granted_at, :expires_at, :revoked_at, :revoked_by_identifier)
    rescue ::ActiveRecord::ActiveRecordError
      nil
    end

    # Every row is judged against the same `now`. A revoked row never
    # permits, whatever its revoked_at value. When nothing permits, the
    # reason names the nearest-to-usable state found, so staff see "not yet
    # effective" before "expired" before "revoked"; each is still a no.
    def decide(rows, now)
      return determined_no(:no_grant) if rows.empty?

      states = rows.map do |id, granted_at, expires_at, revoked_at, revoked_by|
        [ id, state_of(granted_at, expires_at, revoked_at, revoked_by, now) ]
      end

      active = states.find { |_id, state| state == :active }
      return permitted(active.first) if active

      found = states.map(&:last)
      %i[not_yet_effective expired revoked].each do |reason|
        return determined_no(reason) if found.include?(reason)
      end
      # Only unreadable rows were found.
      could_not_determine(:lookup_failed)
    end

    def state_of(granted_at, expires_at, revoked_at, revoked_by, now)
      return :revoked unless revoked_at.nil? && revoked_by.nil?
      # The columns are NOT NULL; a row without its window cannot be judged,
      # so it neither permits nor counts as a determined no.
      return :unreadable if granted_at.nil? || expires_at.nil?
      return :not_yet_effective if now < granted_at
      return :expired if now >= expires_at

      :active
    end

    def permitted(grant_id)
      Decision.new(status: :permitted, reason: :active_grant, grant_id: grant_id)
    end

    def determined_no(reason)
      Decision.new(status: :determined_no, reason: reason, grant_id: nil)
    end

    def could_not_determine(reason)
      Decision.new(status: :could_not_determine, reason: reason, grant_id: nil)
    end
  end
end
