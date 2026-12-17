# frozen_string_literal: true

require "test_helper"

# corvid#336 (first slice): a recorded cross-tenant consent grant. Tenant-scoped
# to the grantor, append-only, revocable exactly once. Nothing here shares data;
# it is the record that Corvid::ConsentCheck reads.
class Corvid::ConsentGrantTest < ActiveSupport::TestCase
  GRANTOR = "tnt_336_a"
  GRANTEE = "tnt_336_b"
  THIRD = "tnt_336_c"
  PERSON = "per_336_x"
  STAFF = "stf_336_rec"
  REVOKER = "stf_336_rev"
  NOW = Time.utc(2026, 4, 20, 12, 0, 0)
  GRANTED = Time.utc(2026, 5, 1, 9, 0, 0)
  EXPIRES = Time.utc(2026, 11, 1, 9, 0, 0)

  def build_grant(**attrs)
    Corvid::ConsentGrant.new(
      {
        person_identifier: PERSON,
        grantee_tenant_identifier: GRANTEE,
        purpose: "medical_care",
        granted_at: GRANTED,
        expires_at: EXPIRES,
        recorded_by_identifier: STAFF
      }.merge(attrs)
    )
  end

  def record(**attrs)
    build_grant(**attrs).tap(&:save!)
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_row(overrides = {})
    {
      tenant_identifier: GRANTOR,
      person_identifier: "per_336_raw",
      grantee_tenant_identifier: GRANTEE,
      purpose: "coordinated_entry",
      granted_at: GRANTED,
      expires_at: EXPIRES,
      recorded_by_identifier: STAFF
    }.merge(overrides)
  end

  def stored_row(id)
    Corvid::ConsentGrant.unscoped.find(id).attributes
  end

  def assert_refused_and_unchanged(grant)
    before = stored_row(grant.id)
    yield grant
    assert_equal before, stored_row(grant.id)
  end

  setup { travel_to(NOW) }
  teardown { travel_back }

  # -- constants and schema -------------------------------------------------

  test "purposes are exactly the brief's list" do
    assert_equal %w[coordinated_entry medical_care benefits_assistance], Corvid::ConsentGrant::PURPOSES
    assert_predicate Corvid::ConsentGrant::PURPOSES, :frozen?
  end

  test "table is corvid_consent_grants with the pinned columns" do
    assert_equal "corvid_consent_grants", Corvid::ConsentGrant.table_name
    expected = %w[
      id tenant_identifier person_identifier grantee_tenant_identifier purpose
      granted_at expires_at recorded_by_identifier revoked_at revoked_by_identifier
      created_at updated_at
    ]
    assert_equal expected.sort, Corvid::ConsentGrant.column_names.sort
  end

  test "required columns are NOT NULL and revocation columns are nullable" do
    cols = Corvid::ConsentGrant.columns_hash
    %w[
      tenant_identifier person_identifier grantee_tenant_identifier purpose
      granted_at expires_at recorded_by_identifier
    ].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
    %w[revoked_at revoked_by_identifier].each do |c|
      assert_equal true, cols.fetch(c).null, "#{c} should be nullable"
    end
  end

  test "includes TenantScoped and queries without tenant context raise" do
    assert_includes Corvid::ConsentGrant.ancestors, Corvid::TenantScoped
    assert_raises(Corvid::MissingTenantContextError) { Corvid::ConsentGrant.first }
  end

  # -- recording ------------------------------------------------------------

  test "records a grant under the grantor tenant" do
    with_tenant(GRANTOR) do
      grant = record(purpose: "benefits_assistance").reload
      assert_equal GRANTOR, grant.tenant_identifier
      assert_equal PERSON, grant.person_identifier
      assert_equal GRANTEE, grant.grantee_tenant_identifier
      assert_equal "benefits_assistance", grant.purpose
      assert_equal GRANTED, grant.granted_at
      assert_equal EXPIRES, grant.expires_at
      assert_equal STAFF, grant.recorded_by_identifier
      assert_nil grant.revoked_at
      assert_nil grant.revoked_by_identifier
    end
  end

  test "every purpose is accepted" do
    with_tenant(GRANTOR) do
      Corvid::ConsentGrant::PURPOSES.each_with_index do |purpose, i|
        assert record(person_identifier: "per_336_p#{i}", purpose: purpose).persisted?
      end
      assert_equal 3, Corvid::ConsentGrant.count
    end
  end

  test "a purpose outside the list is invalid and not saved" do
    with_tenant(GRANTOR) do
      [ "marketing", "Medical_Care", " medical_care", "medical_care ", "", nil ].each do |bad|
        grant = build_grant(purpose: bad)
        refute grant.save, "purpose #{bad.inspect} should be refused"
        assert grant.errors[:purpose].any?
      end
      assert_equal 0, Corvid::ConsentGrant.count
    end
  end

  test "person_identifier must be a trimmed non-blank String" do
    with_tenant(GRANTOR) do
      [ nil, "", "   ", " per_336_x", "per_336_x ", "per_336_x\n", 5, :per_336_x, [ "per_336_x" ] ].each do |bad|
        grant = build_grant(person_identifier: bad)
        refute grant.save, "person #{bad.inspect} should be refused"
        assert grant.errors[:person_identifier].any?
      end
      assert_equal 0, Corvid::ConsentGrant.count
    end
  end

  test "grantee_tenant_identifier must be a trimmed non-blank String" do
    with_tenant(GRANTOR) do
      [ nil, "", "   ", " tnt_336_b", "tnt_336_b ", 7, :tnt_336_b ].each do |bad|
        grant = build_grant(grantee_tenant_identifier: bad)
        refute grant.save, "grantee #{bad.inspect} should be refused"
        assert grant.errors[:grantee_tenant_identifier].any?
      end
      assert_equal 0, Corvid::ConsentGrant.count
    end
  end

  test "a tenant cannot grant to itself" do
    with_tenant(GRANTOR) do
      grant = build_grant(grantee_tenant_identifier: GRANTOR)
      refute grant.save
      assert grant.errors[:grantee_tenant_identifier].any?
      assert_equal 0, Corvid::ConsentGrant.count
    end
  end

  test "recorded_by_identifier is required and non-blank" do
    with_tenant(GRANTOR) do
      [ nil, "", "   " ].each do |bad|
        grant = build_grant(recorded_by_identifier: bad)
        refute grant.save, "recorded_by #{bad.inspect} should be refused"
        assert grant.errors[:recorded_by_identifier].any?
      end
      assert_equal 0, Corvid::ConsentGrant.count
    end
  end

  test "granted_at and expires_at are required; no open-ended consent" do
    with_tenant(GRANTOR) do
      %i[granted_at expires_at].each do |attr|
        grant = build_grant(attr => nil)
        refute grant.save, "#{attr} nil should be refused"
        assert grant.errors[attr].any?
      end
      assert_equal 0, Corvid::ConsentGrant.count
    end
  end

  test "expires_at must be strictly after granted_at" do
    with_tenant(GRANTOR) do
      [ GRANTED, GRANTED - 1, GRANTED - 1.day ].each do |bad|
        grant = build_grant(expires_at: bad)
        refute grant.save, "expires_at #{bad.iso8601} should be refused"
        assert grant.errors[:expires_at].any?
      end
      assert_equal 0, Corvid::ConsentGrant.count
      assert record(expires_at: GRANTED + 1).persisted?
    end
  end

  test "a grant may start in the future" do
    with_tenant(GRANTOR) do
      grant = record(granted_at: NOW + 30.days, expires_at: NOW + 60.days)
      assert grant.persisted?
    end
  end

  test "granted_at and expires_at accept Time, TimeWithZone, DateTime and zoned ISO-8601 strings" do
    with_tenant(GRANTOR) do
      accepted = {
        "time" => [ Time.utc(2026, 5, 1, 9), Time.utc(2026, 5, 1, 9) ],
        "twz" => [ Time.utc(2026, 5, 1, 9).in_time_zone("America/Denver"), Time.utc(2026, 5, 1, 9) ],
        "datetime" => [ DateTime.new(2026, 5, 1, 9, 0, 0, "+00:00"), Time.utc(2026, 5, 1, 9) ],
        "iso_z" => [ "2026-05-01T09:00:00Z", Time.utc(2026, 5, 1, 9) ],
        "iso_offset" => [ "2026-05-01T09:00:00+02:00", Time.utc(2026, 5, 1, 7) ],
        "iso_neg_offset" => [ "2026-05-01T09:00:00-07:00", Time.utc(2026, 5, 1, 16) ]
      }
      accepted.each do |label, (value, expected)|
        granted = record(person_identifier: "per_336_g_#{label}", granted_at: value).reload
        assert_equal expected, granted.granted_at, "granted_at #{label}"

        expiring = record(
          person_identifier: "per_336_e_#{label}",
          granted_at: Time.utc(2026, 4, 1),
          expires_at: value
        ).reload
        assert_equal expected, expiring.expires_at, "expires_at #{label}"
      end
    end
  end

  test "granted_at and expires_at refuse a Date, zone-less or locale strings, and non-time values" do
    with_tenant(GRANTOR) do
      bad_values = [
        Date.new(2026, 5, 1),
        "2026-05-01",
        "2026-05-01T09:00:00",
        "2026-05-01 09:00:00",
        "05/01/2026 09:00",
        "01/05/2026 09:00 UTC",
        "1 May 2026 09:00",
        "not a time",
        "",
        20_260_501,
        1_777_626_000.0,
        :now,
        true,
        [ "2026-05-01T09:00:00Z" ]
      ]
      bad_values.each do |bad|
        granted = build_grant(granted_at: bad, expires_at: Time.utc(2027, 1, 1))
        saved = nil
        assert_nothing_raised { saved = granted.save }
        assert_equal false, saved, "granted_at #{bad.inspect} should be refused"
        assert granted.errors[:granted_at].any?, "granted_at #{bad.inspect} should have an error"

        expiring = build_grant(granted_at: Time.utc(2026, 1, 1), expires_at: bad)
        saved = nil
        assert_nothing_raised { saved = expiring.save }
        assert_equal false, saved, "expires_at #{bad.inspect} should be refused"
        assert expiring.errors[:expires_at].any?, "expires_at #{bad.inspect} should have an error"
      end
      assert_equal 0, Corvid::ConsentGrant.count
    end
  end

  test "a grant cannot be created already revoked" do
    with_tenant(GRANTOR) do
      revoked_at = build_grant(revoked_at: NOW)
      refute revoked_at.save
      assert revoked_at.errors[:revoked_at].any?

      revoked_by = build_grant(revoked_by_identifier: REVOKER)
      refute revoked_by.save
      assert revoked_by.errors[:revoked_by_identifier].any?

      both = build_grant(revoked_at: NOW, revoked_by_identifier: REVOKER)
      refute both.save
      assert_equal 0, Corvid::ConsentGrant.count
    end
  end

  # -- database constraints ---------------------------------------------------

  test "a valid raw insert is accepted, so the constraints below are not blanket refusals" do
    with_tenant(GRANTOR) do
      Corvid::ConsentGrant.insert_all([ raw_row ])
      assert_equal 1, Corvid::ConsentGrant.count
    end
  end

  test "database refuses a purpose outside the set" do
    with_tenant(GRANTOR) do
      assert_db_rejects { Corvid::ConsentGrant.insert_all([ raw_row(purpose: "marketing") ]) }
      assert_db_rejects { Corvid::ConsentGrant.insert_all([ raw_row(purpose: "") ]) }
    end
  end

  test "database refuses blank person, grantee and recorded_by" do
    with_tenant(GRANTOR) do
      [ "", "   " ].each do |blank|
        assert_db_rejects { Corvid::ConsentGrant.insert_all([ raw_row(person_identifier: blank) ]) }
        assert_db_rejects { Corvid::ConsentGrant.insert_all([ raw_row(grantee_tenant_identifier: blank) ]) }
        assert_db_rejects { Corvid::ConsentGrant.insert_all([ raw_row(recorded_by_identifier: blank) ]) }
      end
    end
  end

  test "database refuses a grantee equal to the grantor tenant" do
    with_tenant(GRANTOR) do
      assert_db_rejects { Corvid::ConsentGrant.insert_all([ raw_row(grantee_tenant_identifier: GRANTOR) ]) }
    end
  end

  test "database refuses expires_at at or before granted_at" do
    with_tenant(GRANTOR) do
      assert_db_rejects { Corvid::ConsentGrant.insert_all([ raw_row(expires_at: GRANTED) ]) }
      assert_db_rejects { Corvid::ConsentGrant.insert_all([ raw_row(expires_at: GRANTED - 1.day) ]) }
    end
  end

  test "database refuses NULL required columns" do
    with_tenant(GRANTOR) do
      %i[person_identifier grantee_tenant_identifier purpose granted_at expires_at recorded_by_identifier].each do |col|
        assert_db_rejects { Corvid::ConsentGrant.insert_all([ raw_row(col => nil) ]) }
      end
    end
  end

  # -- append-only --------------------------------------------------------------

  test "a saved grant cannot be edited" do
    with_tenant(GRANTOR) do
      grant = record
      {
        purpose: "benefits_assistance",
        grantee_tenant_identifier: THIRD,
        person_identifier: "per_336_y",
        granted_at: GRANTED - 1.day,
        expires_at: EXPIRES + 1.day,
        recorded_by_identifier: "stf_336_other"
      }.each do |attr, value|
        assert_refused_and_unchanged(grant) do |g|
          g.reload
          refute g.update(attr => value), "update of #{attr} should be refused"
        end
        assert_refused_and_unchanged(grant) do |g|
          g.reload
          g.public_send(:"#{attr}=", value)
          assert_raises(ActiveRecord::RecordNotSaved) { g.save! }
        end
      end
    end
  end

  test "revoked_at cannot be set through update; only revoke! revokes" do
    with_tenant(GRANTOR) do
      grant = record
      assert_refused_and_unchanged(grant) do |g|
        refute g.update(revoked_at: NOW, revoked_by_identifier: REVOKER)
      end
      assert_nil grant.reload.revoked_at
    end
  end

  test "a grant cannot be destroyed" do
    with_tenant(GRANTOR) do
      grant = record
      refute grant.destroy
      assert Corvid::ConsentGrant.unscoped.exists?(grant.id)
    end
  end

  # -- revocation ---------------------------------------------------------------

  test "revoke! sets revoked_at to now and revoked_by to the caller, and persists" do
    with_tenant(GRANTOR) do
      grant = record
      travel_to(NOW + 3.days) do
        grant.revoke!(by: REVOKER)
        grant.reload
        assert_equal Time.current, grant.revoked_at
        assert_equal NOW + 3.days, grant.revoked_at
        assert_equal REVOKER, grant.revoked_by_identifier
      end
    end
  end

  test "revoke! does not let the caller choose the time" do
    with_tenant(GRANTOR) do
      grant = record
      assert_raises(ArgumentError) { grant.revoke!(by: REVOKER, at: NOW - 10.days) }
      assert_nil grant.reload.revoked_at
    end
  end

  test "revoke! requires a non-blank String revoker" do
    with_tenant(GRANTOR) do
      grant = record
      [ nil, "", "   ", 5, :stf_336_rev ].each do |bad|
        assert_raises(ArgumentError, "by: #{bad.inspect} should raise") { grant.revoke!(by: bad) }
        grant.reload
        assert_nil grant.revoked_at
        assert_nil grant.revoked_by_identifier
      end
    end
  end

  test "revoke! works only once" do
    with_tenant(GRANTOR) do
      grant = record
      grant.revoke!(by: REVOKER)
      first_at = grant.reload.revoked_at

      travel_to(NOW + 1.day) do
        assert_raises(Corvid::ConsentGrant::AlreadyRevokedError) { grant.revoke!(by: "stf_336_second") }
        grant.reload
        assert_equal first_at, grant.revoked_at
        assert_equal REVOKER, grant.revoked_by_identifier
      end

      fresh = Corvid::ConsentGrant.find(grant.id)
      assert_raises(Corvid::ConsentGrant::AlreadyRevokedError) { fresh.revoke!(by: "stf_336_third") }
      assert_equal REVOKER, fresh.reload.revoked_by_identifier
    end
  end

  test "a revoked grant cannot be un-revoked or otherwise edited" do
    with_tenant(GRANTOR) do
      grant = record
      grant.revoke!(by: REVOKER)

      {
        revoked_at: nil,
        revoked_by_identifier: nil
      }.each do |attr, value|
        assert_refused_and_unchanged(grant) do |g|
          g.reload
          refute g.update(attr => value), "clearing #{attr} should be refused"
        end
      end

      assert_refused_and_unchanged(grant) do |g|
        g.reload
        refute g.update(revoked_at: NOW + 5.days)
      end

      assert_refused_and_unchanged(grant) do |g|
        g.reload
        g.revoked_at = nil
        assert_raises(ActiveRecord::RecordNotSaved) { g.save! }
      end

      assert_refused_and_unchanged(grant) do |g|
        g.reload
        refute g.update(purpose: "coordinated_entry")
      end

      refute grant.reload.destroy
      assert_equal NOW, grant.reload.revoked_at
      assert_equal REVOKER, grant.revoked_by_identifier
    end
  end

  # -- tenant isolation -----------------------------------------------------------

  test "a grant is visible only under its grantor tenant" do
    a_grant = with_tenant(GRANTOR) { record }
    b_grant = with_tenant(GRANTEE) do
      record(person_identifier: "per_336_b", grantee_tenant_identifier: GRANTOR)
    end

    with_tenant(GRANTEE) do
      assert_equal [ b_grant.id ], Corvid::ConsentGrant.pluck(:id)
      assert_nil Corvid::ConsentGrant.find_by(id: a_grant.id)
    end
    with_tenant(GRANTOR) do
      assert_equal [ a_grant.id ], Corvid::ConsentGrant.pluck(:id)
      assert_nil Corvid::ConsentGrant.find_by(id: b_grant.id)
    end
    with_tenant(THIRD) do
      assert_equal 0, Corvid::ConsentGrant.count
    end
  end

  # -- PHI ---------------------------------------------------------------------

  test "inspect omits person_identifier" do
    with_tenant(GRANTOR) do
      person = "per_336_inspect"
      grant = record(person_identifier: person)
      assert_includes Corvid::ConsentGrant.filter_attributes.map(&:to_s), "person_identifier"
      refute_includes grant.inspect, person
      refute_includes grant.reload.inspect, person
      refute_includes build_grant(person_identifier: person).inspect, person
    end
  end
end
