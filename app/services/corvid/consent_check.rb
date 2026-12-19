# frozen_string_literal: true

module Corvid
  # The yes/no gate for cross-tenant consent: may the grantee tenant receive
  # this person's information from the grantor tenant for this purpose, now?
  #
  # Default deny. The answer is permitted only when a recorded grant from
  # exactly this grantor, to exactly this grantee, for exactly this person
  # and purpose is unrevoked, in force (granted_at <= now < expires_at), and
  # not covered by a revocation. Every other path denies, and the decision
  # says which kind of no it is:
  #
  # - determined_no: the lookup ran and found no grant in force (no_grant,
  #   revoked, expired, not_yet_effective).
  # - could_not_determine: the request was malformed (invalid_request) or the
  #   lookup failed or raised (lookup_failed). Absence of an answer is never
  #   a yes, and the check never raises.
  #
  # Revoking one row revokes the consent. A revocation covers every grant
  # on the same grantor, grantee, person and purpose that was recorded at
  # or before it: a row covered by any revocation on that scope denies as
  # revoked, so a double entry cannot keep permitting after one copy is
  # revoked. Only a grant recorded after the revocation (a fresh consent)
  # can permit. Order is by created_at against revoked_at. When they are
  # equal, the grant is covered if its id is at or below the revoked row's
  # (it was recorded no later than the revoked row, so before the
  # revocation); an equal time with a higher id cannot be ordered from the
  # stored columns and is read as recorded after. A row with no created_at
  # cannot be ordered at all and never permits; a revoked row with no
  # revoked_at covers every row on the scope.
  #
  # The query names grantor and grantee explicitly and goes through
  # ConsentGrant.unscoped, so the answer never depends on whichever tenant
  # context the caller happens to have set, and the context is not changed.
  #
  # This is the only access gate. It reads the stored rows on every call.
  # ConsentGrant#revoked? on an instance is informational only and can lag
  # the database; no caller may decide access from an in-memory grant.
  #
  # Nothing calls this yet; no cross-tenant sharing is enabled.
  class ConsentCheck
    # The decision. Frozen, and carries no person identifier, so it can be
    # logged or inspected without exposing who it is about. Callers must
    # obtain it from ConsentCheck.call and never accept one from outside.
    Decision = ::Data.define(:status, :reason, :grant_id) do
      def permitted?
        status == :permitted
      end
    end

    # One looked-up grant row, in the order the lookup plucks it.
    Row = ::Struct.new(:id, :created_at, :granted_at, :expires_at, :revoked_at, :revoked_by)
    private_constant :Row

    def self.call(person_identifier:, grantor_tenant_identifier:, grantee_tenant_identifier:, purpose:)
      new(
        person: person_identifier,
        grantor: grantor_tenant_identifier,
        grantee: grantee_tenant_identifier,
        purpose: purpose
      ).call
    end

    # Built only through ConsentCheck.call.
    private_class_method :new

    def initialize(person:, grantor:, grantee:, purpose:)
      @person = person
      @grantor = grantor
      @grantee = grantee
      @purpose = purpose
    end

    # The arguments, the person token among them, stay out of inspect and
    # to_s, so an instance in a log or error report says nothing about whom
    # it was for.
    def inspect
      "#<#{self.class.name}>"
    end
    alias to_s inspect

    def call
      return could_not_determine(:invalid_request) unless valid_request?

      rows = lookup
      return could_not_determine(:lookup_failed) if rows.nil?

      decide(rows, Time.current)
    rescue StandardError
      could_not_determine(:lookup_failed)
    end

    private

    # Validated before any query, by the model's own identifier rule: a
    # padded, blank, non-String or control-character value could otherwise
    # match nothing and read as "no grant", which would claim a
    # determination the system did not make.
    def valid_request?
      [ @person, @grantor, @grantee, @purpose ].all? { |value| ConsentGrant.identifier?(value) } &&
        ConsentGrant::PURPOSES.include?(@purpose) &&
        @grantor != @grantee
    end

    # nil when the lookup failed, so the caller answers could_not_determine
    # rather than treating a failure as an empty result.
    #
    # Run uncached: inside a request or job the query cache would return a
    # result read before a revocation committed on another connection.
    def lookup
      ConsentGrant.uncached do
        ConsentGrant.unscoped
          .where(
            tenant_identifier: @grantor,
            grantee_tenant_identifier: @grantee,
            person_identifier: @person,
            purpose: @purpose
          )
          .order(:id)
          .pluck(:id, :created_at, :granted_at, :expires_at, :revoked_at, :revoked_by_identifier)
          .map { |values| Row.new(*values) }
      end
    rescue StandardError
      nil
    end

    # Every row is judged against the same `now`. A revoked row never
    # permits, whatever its revoked_at value, and neither does a row covered
    # by any revocation on the scope. When nothing permits, the reason names
    # the nearest-to-usable state found, so staff see "not yet effective"
    # before "expired" before "revoked"; each is still a no.
    def decide(rows, now)
      return determined_no(:no_grant) if rows.empty?

      revocations = rows.select { |row| revoked_row?(row) }
      states = rows.map { |row| [ row.id, state_of(row, revocations, now) ] }

      active = states.find { |_id, state| state == :active }
      return permitted(active.first) if active

      found = states.map(&:last)
      %i[not_yet_effective expired revoked].each do |reason|
        return determined_no(reason) if found.include?(reason)
      end
      # Only unreadable rows were found.
      could_not_determine(:lookup_failed)
    end

    def state_of(row, revocations, now)
      return :revoked if revoked_row?(row)
      # The columns are NOT NULL; a row without its window or its recording
      # time cannot be judged, so it neither permits nor counts as a
      # determined no.
      return :unreadable if row.created_at.nil? || row.granted_at.nil? || row.expires_at.nil?
      return :revoked if revocations.any? { |revocation| covers?(revocation, row) }
      return :not_yet_effective if now < row.granted_at
      return :expired if now >= row.expires_at

      :active
    end

    def revoked_row?(row)
      !row.revoked_at.nil? || !row.revoked_by.nil?
    end

    # Whether the revocation was made at or after the grant was recorded.
    # See the class comment for the equal-time rule.
    def covers?(revocation, row)
      return true if revocation.revoked_at.nil?
      return true if revocation.revoked_at > row.created_at

      revocation.revoked_at == row.created_at && row.id <= revocation.id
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
