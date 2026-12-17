# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

# corvid#336 fix round 1: hardening of the consent grant record beyond the
# spec. Instance-level writes that skip callbacks are refused, the grantor is
# the ambient tenant, identifiers follow one strict rule, the person token is
# filtered app-wide, and revoke! fails toward revoking.
class Corvid::ConsentGrantHardeningTest < ActiveSupport::TestCase
  GRANTOR = "tnt_336_a"
  GRANTEE = "tnt_336_b"
  THIRD = "tnt_336_c"
  PERSON = "per_336_hard"
  STAFF = "stf_336_rec"
  REVOKER = "stf_336_rev"
  NOW = Time.utc(2026, 6, 15, 12, 0, 0)

  # Each refused by the one identifier rule: a NUL byte, invalid UTF-8, and
  # leading or trailing Unicode whitespace.
  BAD_IDENTIFIERS = [ "per\0x", "p\xFF", "\u00A0per", "per\u2003" ].freeze

  setup { travel_to(NOW) }
  teardown { travel_back }

  def build_grant(**attrs)
    Corvid::ConsentGrant.new(
      {
        person_identifier: PERSON,
        grantee_tenant_identifier: GRANTEE,
        purpose: "medical_care",
        granted_at: NOW - 1.day,
        expires_at: NOW + 30.days,
        recorded_by_identifier: STAFF
      }.merge(attrs)
    )
  end

  def raw_row(overrides = {})
    {
      tenant_identifier: GRANTOR,
      person_identifier: PERSON,
      grantee_tenant_identifier: GRANTEE,
      purpose: "medical_care",
      granted_at: NOW - 1.day,
      expires_at: NOW + 30.days,
      recorded_by_identifier: STAFF
    }.merge(overrides)
  end

  def stored_row(id)
    Corvid::ConsentGrant.unscoped.find(id).attributes
  end

  def check
    Corvid::ConsentCheck.call(
      person_identifier: PERSON, grantor_tenant_identifier: GRANTOR,
      grantee_tenant_identifier: GRANTEE, purpose: "medical_care"
    )
  end

  # -- item 2: instance writes that skip the model -------------------------------

  test "instance writes that skip callbacks raise ReadOnlyRecord and write nothing" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      before = stored_row(grant.id)
      writes = {
        update_column: -> { grant.update_column(:purpose, "benefits_assistance") },
        update_columns: -> { grant.update_columns(revoked_at: nil, purpose: "benefits_assistance") },
        delete: -> { grant.delete },
        increment!: -> { grant.increment!(:id) },
        decrement!: -> { grant.decrement!(:id) },
        toggle!: -> { grant.toggle!(:purpose) },
        touch: -> { grant.touch },
        touch_column: -> { grant.touch(:revoked_at) }
      }
      writes.each do |name, write|
        assert_raises(ActiveRecord::ReadOnlyRecord, "#{name} should be refused") { write.call }
        assert_equal before, stored_row(grant.id), "#{name} should not change the row"
        grant.reload
      end
      refute grant.destroy
      assert Corvid::ConsentGrant.unscoped.exists?(grant.id)
    end
  end

  # -- item 3: the grantor is the ambient tenant ------------------------------------

  test "a grant cannot be recorded for a tenant other than the ambient one" do
    with_tenant(GRANTEE) do
      grant = build_grant(tenant_identifier: GRANTOR, grantee_tenant_identifier: THIRD)
      refute grant.save
      assert grant.errors[:tenant_identifier].any?
    end
    with_tenant(THIRD) do
      grant = build_grant(tenant_identifier: GRANTOR)
      refute grant.save
      assert grant.errors[:tenant_identifier].any?
    end
    assert_equal 0, Corvid::ConsentGrant.unscoped.count
  end

  test "a grant cannot be recorded with no tenant context" do
    # Building one needs a context (the default scope raises without it), so
    # build under the grantor and save after the context is gone.
    grant = with_tenant(GRANTOR) { build_grant(tenant_identifier: GRANTOR) }
    assert_nil Corvid::TenantContext.current_tenant_identifier
    saved = nil
    assert_nothing_raised { saved = grant.save }
    assert_equal false, saved
    assert grant.errors[:tenant_identifier].any?
    assert_equal 0, Corvid::ConsentGrant.unscoped.count
  end

  test "an explicit tenant equal to the ambient tenant is accepted" do
    with_tenant(GRANTOR) do
      assert build_grant(tenant_identifier: GRANTOR).save
    end
  end

  test "tenant_identifier is refused, not coerced, when a Symbol or padded" do
    with_tenant(GRANTOR) do
      [ :tnt_336_a, " #{GRANTOR}", "#{GRANTOR} ", "#{GRANTOR}\u00A0" ].each do |bad|
        grant = build_grant(tenant_identifier: bad)
        refute grant.save, "tenant #{bad.inspect} should be refused"
        assert grant.errors[:tenant_identifier].any?
      end
    end
    with_tenant(" #{GRANTOR}") do
      grant = build_grant
      refute grant.save
      assert grant.errors[:tenant_identifier].any?
    end
    assert_equal 0, Corvid::ConsentGrant.unscoped.count
  end

  # -- item 4: the person token is filtered app-wide -------------------------------

  test "ActiveRecord::Base.filter_attributes includes person_identifier" do
    assert_includes ActiveRecord::Base.filter_attributes.map(&:to_s), "person_identifier"
  end

  # -- item 5: revoke! fails toward revoking ----------------------------------------

  test "revoke! revokes a stored row that fails an unrelated validation" do
    with_tenant(GRANTOR) do
      Corvid::ConsentGrant.insert_all([ raw_row(recorded_by_identifier: " stf_336_pad ") ])
      grant = Corvid::ConsentGrant.find_by!(person_identifier: PERSON)
      refute grant.valid?
      assert check.permitted?

      grant.revoke!(by: REVOKER)

      grant.reload
      assert_equal NOW, grant.revoked_at
      assert_equal REVOKER, grant.revoked_by_identifier
      assert_equal " stf_336_pad ", grant.recorded_by_identifier
    end
    decision = check
    refute decision.permitted?
    assert_equal :revoked, decision.reason
  end

  test "revoke! leaves revoked? false when the save raises" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      failing = ->(*) { raise ActiveRecord::StatementInvalid, "x" }
      grant.stub(:save!, failing) do
        assert_raises(ActiveRecord::StatementInvalid) { grant.revoke!(by: REVOKER) }
      end
      refute grant.revoked?
      assert_nil grant.revoked_at
      assert_nil grant.revoked_by_identifier
      assert_nil grant.reload.revoked_at
    end
    assert check.permitted?
  end

  # -- item 6: one strict identifier rule --------------------------------------------

  test "identifier columns refuse NUL, invalid UTF-8 and Unicode padding without raising" do
    with_tenant(GRANTOR) do
      %i[person_identifier grantee_tenant_identifier recorded_by_identifier].each do |attr|
        BAD_IDENTIFIERS.each do |bad|
          grant = build_grant(attr => bad)
          saved = nil
          assert_nothing_raised { saved = grant.save }
          assert_equal false, saved, "#{attr} #{bad.inspect} should be refused"
          assert grant.errors[attr].any?, "#{attr} #{bad.inspect} should have an error"
        end
      end
      BAD_IDENTIFIERS.each do |bad|
        grant = build_grant(tenant_identifier: bad)
        saved = nil
        assert_nothing_raised { saved = grant.save }
        assert_equal false, saved, "tenant #{bad.inspect} should be refused"
        assert grant.errors[:tenant_identifier].any?
      end
    end
    assert_equal 0, Corvid::ConsentGrant.unscoped.count
  end

  test "an identifier may contain inner spaces but not control characters" do
    with_tenant(GRANTOR) do
      assert build_grant(person_identifier: "per 336 inner").save
      refute build_grant(person_identifier: "per\t336").save
    end
  end

  test "revoke! refuses NUL, invalid UTF-8 and Unicode padding in by: with ArgumentError" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      BAD_IDENTIFIERS.each do |bad|
        assert_raises(ArgumentError, "by: #{bad.inspect} should raise") { grant.revoke!(by: bad) }
        refute grant.revoked?
        assert_nil grant.reload.revoked_at
      end
    end
  end
  # -- fix round 2, item 1: timestamps are the server's --------------------------------

  test "a caller-supplied created_at or updated_at is refused on create, future or past" do
    with_tenant(GRANTOR) do
      %i[created_at updated_at].each do |attr|
        [ NOW + 1.hour, NOW - 1.hour, (NOW + 1.year).iso8601 ].each do |value|
          grant = build_grant(attr => value)
          refute grant.save, "#{attr} #{value.inspect} should be refused"
          assert grant.errors[attr].any?, "#{attr} #{value.inspect} should have an error"
          assert_raises(ActiveRecord::RecordInvalid) { build_grant(attr => value).save! }
        end
      end
    end
    assert_equal 0, Corvid::ConsentGrant.unscoped.count
  end

  test "ordinary create sets both timestamps from the server clock" do
    grant = with_tenant(GRANTOR) { Corvid::ConsentGrant.create!(build_grant.attributes.compact) }
    assert_equal NOW, grant.created_at
    assert_equal NOW, grant.updated_at
    stored = stored_row(grant.id)
    assert_equal NOW, stored["created_at"]
    assert_equal NOW, stored["updated_at"]
  end

  test "a create rolled back by an enclosing transaction can be saved again" do
    with_tenant(GRANTOR) do
      grant = build_grant
      Corvid::ConsentGrant.transaction do
        grant.save!
        raise ActiveRecord::Rollback
      end
      assert_equal 0, Corvid::ConsentGrant.unscoped.count
      travel_to(NOW + 1.minute) { assert grant.save, grant.errors.full_messages.inspect }
      assert_equal 1, Corvid::ConsentGrant.unscoped.count
    end
  end

  # -- fix round 2, item 2: create invariants hold with validate: false -----------------

  test "save(validate: false) cannot record a grant that breaks a create invariant" do
    cases = {
      foreign_grantor: [ THIRD, -> { build_grant(tenant_identifier: GRANTOR, grantee_tenant_identifier: GRANTEE) } ],
      padded_person: [ GRANTOR, -> { build_grant(person_identifier: " #{PERSON}") } ],
      invisible_person: [ GRANTOR, -> { build_grant(person_identifier: "#{PERSON}\u200B") } ],
      bad_purpose: [ GRANTOR, -> { build_grant(purpose: "marketing") } ],
      symbol_purpose: [ GRANTOR, -> { build_grant(purpose: :medical_care) } ],
      pre_revoked: [ GRANTOR, -> { build_grant(revoked_at: NOW, revoked_by_identifier: REVOKER) } ],
      expires_first: [ GRANTOR, -> { build_grant(expires_at: NOW - 2.days) } ],
      date_window: [ GRANTOR, -> { build_grant(granted_at: Date.new(2026, 6, 1)) } ],
      caller_created_at: [ GRANTOR, -> { build_grant(created_at: NOW + 1.hour) } ],
      caller_updated_at: [ GRANTOR, -> { build_grant(updated_at: NOW - 1.hour) } ]
    }
    cases.each do |name, (tenant, build)|
      with_tenant(tenant) do
        grant = build.call
        saved = nil
        assert_nothing_raised { saved = grant.save(validate: false) }
        assert_equal false, saved, "#{name} should not save"
        assert_raises(ActiveRecord::RecordNotSaved, "#{name} save! should raise") do
          build.call.save!(validate: false)
        end
      end
      assert_equal 0, Corvid::ConsentGrant.unscoped.count, "#{name} should insert nothing"
    end
    refute check.permitted?
  end

  test "save(validate: false) with no tenant context records nothing" do
    grant = with_tenant(GRANTOR) { build_grant(tenant_identifier: GRANTOR) }
    assert_equal false, grant.save(validate: false)
    assert_equal 0, Corvid::ConsentGrant.unscoped.count
  end

  test "save(validate: false) still records a grant that meets every invariant" do
    with_tenant(GRANTOR) { assert build_grant.save(validate: false) }
    assert check.permitted?
  end

  # -- fix round 2, item 3: revoke! needs a stored row ---------------------------------

  test "revoke! on an unsaved grant raises NotPersistedError and inserts nothing" do
    with_tenant(GRANTOR) do
      grant = build_grant
      assert_raises(Corvid::ConsentGrant::NotPersistedError) { grant.revoke!(by: REVOKER) }
      refute grant.revoked?
      assert_equal 0, Corvid::ConsentGrant.unscoped.count
      build_grant.save!
      assert_raises(Corvid::ConsentGrant::NotPersistedError) { build_grant.revoke!(by: REVOKER) }
      assert_equal 1, Corvid::ConsentGrant.unscoped.count
    end
    assert check.permitted?
  end

  # -- fix round 2, item 4: an enclosing rollback undoes the in-memory revocation -------

  test "revoke! rolled back by an enclosing transaction leaves the instance unrevoked and retryable" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      Corvid::ConsentGrant.transaction(requires_new: true) do
        grant.revoke!(by: REVOKER)
        raise ActiveRecord::Rollback
      end
      refute grant.revoked?
      assert_nil grant.revoked_at
      assert_nil grant.revoked_by_identifier
      refute grant.changed?
      assert_nil Corvid::ConsentGrant.unscoped.find(grant.id).revoked_at
      assert check.permitted?

      travel_to(NOW + 1.minute) { grant.revoke!(by: REVOKER) }
      assert grant.revoked?
      assert_equal NOW + 1.minute, grant.reload.revoked_at
    end
    decision = check
    refute decision.permitted?
    assert_equal :revoked, decision.reason
  end

  # The clock moves between create and the rolled-back revoke, so the rolled-back
  # save stamped a later updated_at than the stored row holds.
  def roll_back_revoke_with_advanced_clock(grant)
    travel_to(NOW + 1.second) do
      Corvid::ConsentGrant.transaction(requires_new: true) do
        grant.revoke!(by: REVOKER)
        raise ActiveRecord::Rollback
      end
    end
  end

  test "revoke! rolled back after the clock moved leaves the instance clean and retryable" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      roll_back_revoke_with_advanced_clock(grant)
      refute grant.revoked?
      assert_nil grant.revoked_at
      assert_nil grant.revoked_by_identifier
      refute grant.changed?, "dirty after rollback: #{grant.changed.inspect}"
      stored = stored_row(grant.id)
      assert_nil stored["revoked_at"]
      assert_nil stored["revoked_by_identifier"]
      assert check.permitted?

      travel_to(NOW + 1.minute) { grant.revoke!(by: REVOKER) }
      stored = stored_row(grant.id)
      assert_equal NOW + 1.minute, stored["revoked_at"]
      assert_equal REVOKER, stored["revoked_by_identifier"]
    end
    decision = check
    refute decision.permitted?
    assert_equal :revoked, decision.reason
  end

  test "revoke! rolled back after the clock moved can be retried in a committing transaction" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      roll_back_revoke_with_advanced_clock(grant)

      travel_to(NOW + 1.minute) do
        Corvid::ConsentGrant.transaction(requires_new: true) { grant.revoke!(by: REVOKER) }
      end
      assert grant.revoked?
      stored = stored_row(grant.id)
      assert_equal NOW + 1.minute, stored["revoked_at"]
      assert_equal REVOKER, stored["revoked_by_identifier"]
    end
    refute check.permitted?
  end

  test "after a rolled-back revoke! a retry with an unrelated change still raises and writes nothing" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      roll_back_revoke_with_advanced_clock(grant)

      grant.purpose = "benefits_assistance"
      travel_to(NOW + 1.minute) do
        assert_raises(StandardError) { grant.revoke!(by: REVOKER) }
      end
      stored = stored_row(grant.id)
      assert_nil stored["revoked_at"]
      assert_nil stored["revoked_by_identifier"]
      assert_equal "medical_care", stored["purpose"]
    end
    assert check.permitted?
  end

  test "after a rolled-back revoke! a retry on a row another instance revoked raises AlreadyRevokedError" do
    other_revoker = "stf_336_other"
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      roll_back_revoke_with_advanced_clock(grant)
      travel_to(NOW + 30.seconds) do
        Corvid::ConsentGrant.unscoped.find(grant.id).revoke!(by: other_revoker)
      end

      travel_to(NOW + 1.minute) do
        assert_raises(Corvid::ConsentGrant::AlreadyRevokedError) { grant.revoke!(by: REVOKER) }
      end
      stored = stored_row(grant.id)
      assert_equal NOW + 30.seconds, stored["revoked_at"]
      assert_equal other_revoker, stored["revoked_by_identifier"]
    end
    refute check.permitted?
  end

  test "a committed revoke! inside an enclosing transaction stays revoked" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      Corvid::ConsentGrant.transaction(requires_new: true) { grant.revoke!(by: REVOKER) }
      assert grant.revoked?
      assert grant.reload.revoked?
    end
    refute check.permitted?
  end

  # -- issue #336 round 2: only a rollback that undoes the revocation forgets it ---------

  # Inside a transaction that holds a revoke!, an inner savepoint rolls back
  # without touching the revocation: a save! refused by before_update.
  def roll_back_inner_save(grant)
    Corvid::ConsentGrant.transaction(requires_new: true) { grant.save! }
  rescue ActiveRecord::RecordNotSaved
    nil
  end

  # Same, with a refused destroy and an explicit savepoint rollback.
  def roll_back_inner_destroy(grant)
    Corvid::ConsentGrant.transaction(requires_new: true) do
      refute grant.destroy
      raise ActiveRecord::Rollback
    end
  end

  def assert_committed_revocation(grant)
    stored = stored_row(grant.id)
    assert_equal NOW + 1.second, stored["revoked_at"]
    assert_equal REVOKER, stored["revoked_by_identifier"]
    assert grant.revoked?, "instance forgot a committed revocation"
    assert_equal stored["revoked_at"], grant.revoked_at
    assert_equal REVOKER, grant.revoked_by_identifier
    decision = check
    refute decision.permitted?
    assert_equal :revoked, decision.reason
    travel_to(NOW + 1.minute) do
      assert_raises(Corvid::ConsentGrant::AlreadyRevokedError) { grant.revoke!(by: REVOKER) }
    end
    assert_equal NOW + 1.second, stored_row(grant.id)["revoked_at"]
  end

  test "an inner savepoint rollback of a refused save! does not forget a committed revoke!" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      travel_to(NOW + 1.second) do
        Corvid::ConsentGrant.transaction do
          grant.revoke!(by: REVOKER)
          roll_back_inner_save(grant)
        end
      end
      assert_committed_revocation(grant)
    end
  end

  test "an inner savepoint rollback of a refused destroy does not forget a committed revoke!" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      travel_to(NOW + 1.second) do
        Corvid::ConsentGrant.transaction do
          grant.revoke!(by: REVOKER)
          roll_back_inner_destroy(grant)
        end
      end
      assert_committed_revocation(grant)
    end
  end

  test "an inner savepoint rollback then an outer rollback leaves the instance unrevoked and retryable" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      travel_to(NOW + 1.second) do
        Corvid::ConsentGrant.transaction do
          grant.revoke!(by: REVOKER)
          roll_back_inner_save(grant)
          raise ActiveRecord::Rollback
        end
      end
      refute grant.revoked?
      assert_nil grant.revoked_at
      assert_nil grant.revoked_by_identifier
      refute grant.changed?, "dirty after rollback: #{grant.changed.inspect}"
      stored = stored_row(grant.id)
      assert_nil stored["revoked_at"]
      assert_nil stored["revoked_by_identifier"]
      assert check.permitted?

      travel_to(NOW + 1.minute) { grant.revoke!(by: REVOKER) }
      stored = stored_row(grant.id)
      assert_equal NOW + 1.minute, stored["revoked_at"]
      assert_equal REVOKER, stored["revoked_by_identifier"]
    end
    refute check.permitted?
  end

  # -- fix round 2, item 5: invisible and format characters anywhere --------------------

  INVISIBLE_CHARACTERS = {
    "U+200B" => "\u200B", "U+FEFF" => "\uFEFF", "U+202E" => "\u202E", "U+00AD" => "\u00AD",
    "U+2060" => "\u2060", "U+E0001" => "\u{E0001}", "U+E0041" => "\u{E0041}", "U+2028" => "\u2028",
    "U+2029" => "\u2029", "U+E000" => "\uE000", "U+F0000" => "\u{F0000}", "U+0378" => "\u0378",
    "U+0085" => "\u0085", "U+0007" => "\u0007", "U+007F" => "\u007F", "U+009F" => "\u009F"
  }.freeze

  test "identifier? refuses format, separator, private-use, unassigned and control characters anywhere" do
    INVISIBLE_CHARACTERS.each do |name, char|
      [ "#{char}per336", "per#{char}336", "per336#{char}" ].each do |value|
        refute Corvid::ConsentGrant.identifier?(value), "#{name} in #{value.inspect} should be refused"
      end
    end
    assert Corvid::ConsentGrant.identifier?("per 336 inner")
    assert Corvid::ConsentGrant.identifier?("per_336")
  end

  test "a grant with an invisible character in any identifier is not recorded" do
    with_tenant(GRANTOR) do
      %i[person_identifier grantee_tenant_identifier recorded_by_identifier].each do |attr|
        INVISIBLE_CHARACTERS.each do |name, char|
          grant = build_grant(attr => "x336#{char}y")
          refute grant.save, "#{attr} with #{name} should be refused"
          assert grant.errors[attr].any?
        end
      end
      grant = build_grant.tap(&:save!)
      assert_raises(ArgumentError) { grant.revoke!(by: "stf\u200B336") }
      refute grant.reload.revoked?
    end
    assert_equal 1, Corvid::ConsentGrant.unscoped.count
  end

  # -- fix round 3, item 3: the id is the server's ----------------------------------------

  test "a caller-supplied id is refused on create and inserts nothing" do
    with_tenant(GRANTOR) do
      grant = build_grant(id: 336_000)
      refute grant.save
      assert grant.errors[:id].any?
      assert_raises(ActiveRecord::RecordInvalid) { build_grant(id: 336_001).save! }
      unvalidated = build_grant(id: 336_002)
      refute unvalidated.save(validate: false)
      assert_raises(ActiveRecord::RecordNotSaved) { build_grant(id: 336_003).save!(validate: false) }
      assert_raises(ActiveRecord::RecordInvalid) { Corvid::ConsentGrant.create!(raw_row(id: 336_004).except(:tenant_identifier)) }
    end
    assert_equal 0, Corvid::ConsentGrant.unscoped.count
    with_tenant(GRANTOR) { build_grant.save! }
    assert_equal 1, Corvid::ConsentGrant.unscoped.count
  end

  # -- issue #336 continue round 3: a rollback re-reads the revocation from the database --

  # The instance agrees with the stored, unrevoked row, has no pending change,
  # and a later revoke! is stored. Called inside the grantor's tenant.
  def assert_unrevoked_and_retryable(grant)
    refute grant.revoked?, "instance still revoked after its revocation was undone"
    assert_nil grant.revoked_at
    assert_nil grant.revoked_by_identifier
    refute grant.changed?, "dirty after rollback: #{grant.changed.inspect}"
    stored = stored_row(grant.id)
    assert_nil stored["revoked_at"]
    assert_nil stored["revoked_by_identifier"]
    assert check.permitted?

    travel_to(NOW + 1.minute) { grant.revoke!(by: REVOKER) }
    stored = stored_row(grant.id)
    assert_equal NOW + 1.minute, stored["revoked_at"]
    assert_equal REVOKER, stored["revoked_by_identifier"]
  end

  def assert_refused_as_revoked
    decision = check
    refute decision.permitted?
    assert_equal :revoked, decision.reason
  end

  test "a savepoint that rolls back revoke! with a refused save! leaves the instance unrevoked when the outer transaction commits" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      travel_to(NOW + 1.second) do
        Corvid::ConsentGrant.transaction do
          begin
            Corvid::ConsentGrant.transaction(requires_new: true) do
              grant.revoke!(by: REVOKER)
              grant.save!
            end
          rescue ActiveRecord::RecordNotSaved
            nil
          end
        end
      end
      assert_unrevoked_and_retryable(grant)
    end
    assert_refused_as_revoked
  end

  test "a savepoint that rolls back revoke! with a refused destroy leaves the instance unrevoked when the outer transaction commits" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      travel_to(NOW + 1.second) do
        Corvid::ConsentGrant.transaction do
          Corvid::ConsentGrant.transaction(requires_new: true) do
            grant.revoke!(by: REVOKER)
            refute grant.destroy
            raise ActiveRecord::Rollback
          end
        end
      end
      assert_unrevoked_and_retryable(grant)
    end
    assert_refused_as_revoked
  end

  test "a revoke! released in a savepoint and undone by an enclosing savepoint rollback leaves the instance unrevoked" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      travel_to(NOW + 1.second) do
        Corvid::ConsentGrant.transaction do
          Corvid::ConsentGrant.transaction(requires_new: true) do
            Corvid::ConsentGrant.transaction(requires_new: true) { grant.revoke!(by: REVOKER) }
            raise ActiveRecord::Rollback
          end
        end
      end
      assert_unrevoked_and_retryable(grant)
    end
    assert_refused_as_revoked
  end

  # The rollback, and so any re-read of the row, runs with `ambient` as the
  # tenant context (nil: none, where the default scope raises).
  def roll_back_revoke_under(grant, ambient)
    roll_back = lambda do
      Corvid::ConsentGrant.transaction do
        with_tenant(GRANTOR) { grant.revoke!(by: REVOKER) }
        raise ActiveRecord::Rollback
      end
    end
    travel_to(NOW + 1.second) do
      if ambient.nil?
        roll_back.call
      else
        with_tenant(ambient) { roll_back.call }
      end
    end
  end

  def assert_rolled_back_clean(grant)
    refute grant.revoked?, "instance still revoked after a full rollback"
    assert_nil grant.revoked_at
    assert_nil grant.revoked_by_identifier
    refute grant.changed?, "dirty after rollback: #{grant.changed.inspect}"
    stored = stored_row(grant.id)
    assert_nil stored["revoked_at"]
    assert_nil stored["revoked_by_identifier"]
    assert check.permitted?
  end

  test "a full rollback outside any tenant context still leaves the instance unrevoked" do
    grant = with_tenant(GRANTOR) { build_grant.tap(&:save!) }
    assert_nil Corvid::TenantContext.current_tenant_identifier
    assert_nothing_raised { roll_back_revoke_under(grant, nil) }
    assert_rolled_back_clean(grant)
  end

  test "a rollback under another ambient tenant still re-reads the grantor's row" do
    grant = with_tenant(GRANTOR) { build_grant.tap(&:save!) }
    assert_nothing_raised { roll_back_revoke_under(grant, THIRD) }
    assert_rolled_back_clean(grant)
  end

  test "a savepoint rollback that does not undo the revocation keeps the instance matching the stored revocation" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      travel_to(NOW + 1.second) do
        Corvid::ConsentGrant.transaction do
          grant.revoke!(by: REVOKER)
          roll_back_inner_save(grant)
        end
      end
      stored = stored_row(grant.id)
      assert grant.revoked?
      assert_equal stored["revoked_at"], grant.revoked_at
      assert_equal stored["revoked_by_identifier"], grant.revoked_by_identifier
      assert_equal REVOKER, grant.revoked_by_identifier
      refute grant.changed?, "dirty after savepoint rollback: #{grant.changed.inspect}"
      travel_to(NOW + 1.minute) do
        assert_raises(Corvid::ConsentGrant::AlreadyRevokedError) { grant.revoke!(by: REVOKER) }
      end
      assert_equal NOW + 1.second, stored_row(grant.id)["revoked_at"]
    end
    assert_refused_as_revoked
  end
end
