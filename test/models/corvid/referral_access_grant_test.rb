# frozen_string_literal: true

require "test_helper"

# corvid#86: time-limited, referral-scoped access grants for external providers.
# Grants are immutable after creation except for a one-way revoke. Fail closed:
# bad inputs are refused; absence of a valid grant never implies access.
class Corvid::ReferralAccessGrantTest < ActiveSupport::TestCase
  TENANT = "tnt_86"
  OTHER_TENANT = "tnt_86_other"
  FACILITY = "fac_86"
  STAFF = "staff_86"
  GRANTEE = "ext_prov_86"
  T0 = Time.utc(2026, 6, 1, 12, 0, 0)

  def build_referral(suffix = "a")
    kase = Corvid::Case.create!(patient_identifier: "pt_86_#{suffix}", facility_identifier: FACILITY)
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_86_#{suffix}", facility_identifier: FACILITY)
  end

  def grant(referral, grantee: GRANTEE, expires_at: T0 + 30.days, **extra)
    Corvid::ReferralAccessGrant.create!(
      { prc_referral: referral, facility_identifier: FACILITY, grantee_identifier: grantee,
        granted_by_identifier: STAFF, expires_at: expires_at }.merge(extra)
    )
  end

  def refused?
    result = yield
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError
    true
  end

  def access_check(referral, grantee: GRANTEE, at: Time.current)
    travel_to(at) { Corvid::ReferralAccess.check(grantee_identifier: grantee, prc_referral: referral) }
  end

  def assert_access_denied(referral, reason, grantee: GRANTEE, at: Time.current)
    decision = access_check(referral, grantee: grantee, at: at)
    refute decision.permitted?, "expected denied (#{reason}), got permitted"
    assert_equal reason, decision.reason
    assert_nil decision.summary
  end

  def assert_revoke_refused(row, by:)
    before = row.reload.attributes.slice("revoked_at", "revoked_by_identifier")
    begin
      row.revoke!(by: by)
      flunk "revoke!(by: #{by.inspect}) should fail"
    rescue ArgumentError, ActiveRecord::RecordInvalid, ActiveRecord::RecordNotSaved
      # expected
    end
    assert_equal before, row.reload.attributes.slice("revoked_at", "revoked_by_identifier")
  end

  # -- schema ----------------------------------------------------------------

  test "table is corvid_referral_access_grants with the pinned columns" do
    assert_equal "corvid_referral_access_grants", Corvid::ReferralAccessGrant.table_name
    expected = %w[id tenant_identifier facility_identifier prc_referral_id grantee_identifier
                  granted_by_identifier expires_at revoked_at revoked_by_identifier created_at updated_at]
    assert_equal expected.sort, Corvid::ReferralAccessGrant.column_names.sort
  end

  test "required columns are NOT NULL and revoke fields are nullable" do
    cols = Corvid::ReferralAccessGrant.columns_hash
    %w[tenant_identifier prc_referral_id grantee_identifier granted_by_identifier expires_at].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
    %w[facility_identifier revoked_at revoked_by_identifier].each do |c|
      assert_equal true, cols.fetch(c).null, "#{c} should be nullable"
    end
  end

  # -- creation and validations ----------------------------------------------

  test "records a grant for a referral with grantee, issuer, and expiry" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(T0) do
        row = grant(referral, expires_at: T0 + 7.days)
        row.reload
        assert_equal TENANT, row.tenant_identifier
        assert_equal referral.id, row.prc_referral_id
        assert_equal GRANTEE, row.grantee_identifier
        assert_equal STAFF, row.granted_by_identifier
        assert_equal T0 + 7.days, row.expires_at
        assert_nil row.revoked_at
        assert_nil row.revoked_by_identifier
      end
    end
  end

  test "grantee_identifier granted_by_identifier and expires_at are required and reject blank whitespace" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(T0) do
        base = {
          prc_referral: referral, facility_identifier: FACILITY, grantee_identifier: GRANTEE,
          granted_by_identifier: STAFF, expires_at: T0 + 1.day
        }
        %i[grantee_identifier granted_by_identifier].each do |attr|
          [ nil, "", "   " ].each do |blank|
            row = Corvid::ReferralAccessGrant.new(base.merge(attr => blank))
            refute row.save, "#{attr} #{blank.inspect} should be refused"
            assert row.errors[attr].any?
          end
        end
        [ nil, "", "   " ].each do |blank|
          row = Corvid::ReferralAccessGrant.new(base.merge(expires_at: blank))
          refute row.save, "expires_at #{blank.inspect} should be refused"
          assert row.errors[:expires_at].any?
        end
        assert_equal 0, Corvid::ReferralAccessGrant.count
      end
    end
  end

  test "expires_at must be later than now at creation" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(T0) do
        past = Corvid::ReferralAccessGrant.new(
          prc_referral: referral, grantee_identifier: GRANTEE, granted_by_identifier: STAFF,
          expires_at: T0 - 1.second
        )
        refute past.save
        assert past.errors[:expires_at].any?

        now_edge = Corvid::ReferralAccessGrant.new(
          prc_referral: referral, grantee_identifier: GRANTEE, granted_by_identifier: STAFF, expires_at: T0
        )
        refute now_edge.save
        assert now_edge.errors[:expires_at].any?

        assert grant(referral, expires_at: T0 + 1.second).persisted?
      end
    end
  end

  test "a grant cannot be created in a tenant other than the current one" do
    home_referral = nil
    with_tenant(TENANT) { home_referral = build_referral("home") }

    with_tenant(OTHER_TENANT) do
      travel_to(T0) do
        before = Corvid::ReferralAccessGrant.unscoped.count
        row = Corvid::ReferralAccessGrant.new(
          tenant_identifier: TENANT,
          prc_referral: home_referral,
          facility_identifier: FACILITY,
          grantee_identifier: GRANTEE,
          granted_by_identifier: STAFF,
          expires_at: T0 + 1.day
        )
        refute row.save
        assert row.errors[:tenant_identifier].any?
        assert_equal before, Corvid::ReferralAccessGrant.unscoped.count
      end
    end
  end

  test "prc_referral must belong to the same tenant" do
    other_referral = nil
    with_tenant(OTHER_TENANT) { other_referral = build_referral("cross") }

    with_tenant(TENANT) do
      travel_to(T0) do
        row = Corvid::ReferralAccessGrant.new(
          prc_referral: other_referral, grantee_identifier: GRANTEE, granted_by_identifier: STAFF,
          expires_at: T0 + 1.day
        )
        refute row.save
        assert row.errors[:prc_referral].any?
      end
    end
  end

  # -- immutability ----------------------------------------------------------

  test "a saved grant cannot change prc_referral_id grantee_identifier expires_at or granted_by_identifier" do
    with_tenant(TENANT) do
      referral_a = build_referral("imm_a")
      referral_b = build_referral("imm_b")
      travel_to(T0) do
        row = grant(referral_a)
        other = grant(referral_b, grantee: "ext_prov_86_b", expires_at: T0 + 60.days)

        {
          prc_referral_id: referral_b.id,
          grantee_identifier: "ext_prov_86_mut",
          expires_at: T0 + 90.days,
          granted_by_identifier: "staff_86_mut"
        }.each do |attr, value|
          copy = Corvid::ReferralAccessGrant.find(row.id)
          copy.public_send("#{attr}=", value)
          assert refused? { copy.save }, "#{attr} change should be refused"
          fresh = Corvid::ReferralAccessGrant.find(row.id)
          assert_equal referral_a.id, fresh.prc_referral_id
          assert_equal GRANTEE, fresh.grantee_identifier
          assert_equal STAFF, fresh.granted_by_identifier
          assert_equal T0 + 30.days, fresh.expires_at
        end

        assert Corvid::ReferralAccessGrant.exists?(other.id)
      end
    end
  end

  test "touch on expires_at cannot bypass immutability on an expired grant" do
    with_tenant(TENANT) do
      referral = build_referral("bypass_exp")
      travel_to(T0) { grant(referral, expires_at: T0 + 30.days) }
      expired_at = T0 + 31.days

      row = nil
      snapshot = nil
      travel_to(expired_at) do
        row = Corvid::ReferralAccessGrant.find_by!(prc_referral_id: referral.id)
        snapshot = row.reload.attributes
      end

      assert_access_denied(referral, :expired, at: expired_at)

      travel_to(expired_at) do
        assert_raises(ActiveRecord::ActiveRecordError) do
          row.touch(:expires_at, time: T0 + 10.years)
        end
      end

      assert_equal snapshot, row.reload.attributes
      assert_access_denied(referral, :expired, at: expired_at)
    end
  end

  test "touch and touch on revoked_at cannot bypass grant immutability" do
    with_tenant(TENANT) do
      travel_to(T0) do
        referral = build_referral("bypass_touch")
        row = grant(referral)
        snapshot = row.reload.attributes

        assert_raises(ActiveRecord::ActiveRecordError) { row.touch }
        assert_equal snapshot, row.reload.attributes

        assert_raises(ActiveRecord::ActiveRecordError) { row.touch(:revoked_at, time: T0 + 1.hour) }
        assert_equal snapshot, row.reload.attributes
      end
    end
  end

  test "update_column on expires_at cannot bypass grant immutability" do
    with_tenant(TENANT) do
      travel_to(T0) do
        row = grant(build_referral("bypass_col"))
        snapshot = row.reload.attributes

        assert_raises(ActiveRecord::ActiveRecordError) do
          row.update_column(:expires_at, T0 + 10.years)
        end
        assert_equal snapshot, row.reload.attributes
      end
    end
  end

  test "increment! and decrement! on prc_referral_id are refused and do not widen access" do
    with_tenant(TENANT) do
      travel_to(T0) do
        referral_first = build_referral("inc_a")
        referral_second = build_referral("inc_b")
        adjacent_ids = referral_second.id == referral_first.id + 1
        row = grant(referral_first)
        snapshot = row.reload.attributes

        assert_raises(ActiveRecord::ActiveRecordError) { row.increment!(:prc_referral_id, 1) }
        assert_equal snapshot, row.reload.attributes
        if adjacent_ids
          decision = Corvid::ReferralAccess.check(grantee_identifier: GRANTEE, prc_referral: referral_second)
          refute decision.permitted?
          assert_equal :no_grant, decision.reason
        end

        assert_raises(ActiveRecord::ActiveRecordError) { row.decrement!(:prc_referral_id, 1) }
        assert_equal snapshot, row.reload.attributes
        if adjacent_ids
          decision = Corvid::ReferralAccess.check(grantee_identifier: GRANTEE, prc_referral: referral_second)
          refute decision.permitted?
          assert_equal :no_grant, decision.reason
        end
      end
    end
  end

  test "save with validations skipped on create cannot place a grant in another tenant" do
    home_referral = nil
    with_tenant(TENANT) { home_referral = build_referral("svf_home") }

    with_tenant(OTHER_TENANT) do
      travel_to(T0) do
        before = Corvid::ReferralAccessGrant.unscoped.count
        row = Corvid::ReferralAccessGrant.new(
          tenant_identifier: TENANT,
          prc_referral_id: home_referral.id,
          facility_identifier: FACILITY,
          grantee_identifier: GRANTEE,
          granted_by_identifier: STAFF,
          expires_at: T0 + 1.day
        )
        assert refused? { row.save(validate: false) }
        assert_equal before, Corvid::ReferralAccessGrant.unscoped.count
      end
    end

    other_referral = nil
    with_tenant(OTHER_TENANT) { other_referral = build_referral("svf_other") }

    with_tenant(TENANT) do
      travel_to(T0) do
        before = Corvid::ReferralAccessGrant.count
        row = Corvid::ReferralAccessGrant.new(
          prc_referral: other_referral,
          facility_identifier: FACILITY,
          grantee_identifier: GRANTEE,
          granted_by_identifier: STAFF,
          expires_at: T0 + 1.day
        )
        assert refused? { row.save(validate: false) }
        assert_equal before, Corvid::ReferralAccessGrant.count
      end
    end
  end

  test "a plain-update revoke cannot cross tenants" do
    with_tenant(TENANT) do
      travel_to(T0) do
        row = grant(build_referral("plain_revoke_x"))
        loaded = Corvid::ReferralAccessGrant.find(row.id)
        revoke_attrs = { revoked_at: Time.current, revoked_by_identifier: "staff_86_other" }

        with_tenant(OTHER_TENANT) do
          refute loaded.update(**revoke_attrs)
          copy = Corvid::ReferralAccessGrant.find(row.id)
          copy.assign_attributes(**revoke_attrs)
          assert refused? { copy.save(validate: false) }
        end

        fresh = Corvid::ReferralAccessGrant.find(row.id)
        assert_nil fresh.revoked_at
        assert_nil fresh.revoked_by_identifier
      end
    end
  end

  test "update_columns cannot clear revoke fields on a revoked grant" do
    with_tenant(TENANT) do
      referral = build_referral("bypass_unrevoke")
      row_id = nil
      snapshot = nil
      travel_to(T0) do
        row = grant(referral)
        row.revoke!(by: "staff_86_revoker")
        row_id = row.id
        snapshot = row.reload.attributes
      end

      assert_access_denied(referral, :revoked, at: T0 + 1.day)

      travel_to(T0) do
        row = Corvid::ReferralAccessGrant.find(row_id)
        assert_raises(ActiveRecord::ActiveRecordError) do
          row.update_columns(revoked_at: nil, revoked_by_identifier: nil)
        end
      end

      row = Corvid::ReferralAccessGrant.find(row_id)
      assert_equal snapshot, row.reload.attributes
      assert_access_denied(referral, :revoked, at: T0 + 1.day)
    end
  end

  test "a no-op save on an unchanged loaded grant succeeds" do
    with_tenant(TENANT) do
      travel_to(T0) do
        row = grant(build_referral("noop_save"))
        loaded = Corvid::ReferralAccessGrant.find(row.id)
        snapshot = loaded.reload.attributes

        assert loaded.save, "save should succeed with no changes"
        assert_nothing_raised { loaded.save! }
        assert_equal snapshot, loaded.reload.attributes
      end
    end
  end

  test "revoke! refuses when current tenant does not match the grant tenant_identifier" do
    with_tenant(TENANT) do
      travel_to(T0) do
        row = grant(build_referral("cross_tenant_revoke"))
        loaded = Corvid::ReferralAccessGrant.find(row.id)

        with_tenant(OTHER_TENANT) do
          assert_raises(ArgumentError) { loaded.revoke!(by: "staff_86_x") }
        end

        fresh = Corvid::ReferralAccessGrant.find(row.id)
        assert_nil fresh.revoked_at
        assert_nil fresh.revoked_by_identifier
      end
    end
  end

  test "expires_at cannot be changed via update_attribute" do
    with_tenant(TENANT) do
      travel_to(T0) do
        row = grant(build_referral)
        snapshot = row.reload.attributes

        assert refused? { row.update_attribute(:expires_at, T0 + 10.years) }
        assert_equal snapshot, row.reload.attributes
      end
    end
  end

  test "grantee_identifier cannot be changed via save with validations skipped" do
    with_tenant(TENANT) do
      travel_to(T0) do
        row = grant(build_referral)
        snapshot = row.reload.attributes
        copy = Corvid::ReferralAccessGrant.find(row.id)
        copy.grantee_identifier = "ext_prov_86_mut"
        assert refused? { copy.save(validate: false) }
        assert_equal snapshot, copy.reload.attributes
      end
    end
  end

  test "a revoked grant cannot be un-revoked via save with validations skipped" do
    with_tenant(TENANT) do
      travel_to(T0) do
        row = grant(build_referral)
        row.revoke!(by: "staff_86_revoker")
        snapshot = row.reload.attributes
        cleared = Corvid::ReferralAccessGrant.find(row.id)
        cleared.revoked_at = nil
        cleared.revoked_by_identifier = nil
        assert refused? { cleared.save(validate: false) }
        assert_equal snapshot, cleared.reload.attributes
      end
    end
  end

  test "tenant_identifier and facility_identifier cannot be changed after create" do
    with_tenant(TENANT) do
      travel_to(T0) do
        row = grant(build_referral)
        snapshot = row.reload.attributes

        %i[tenant_identifier facility_identifier].each do |attr|
          copy = Corvid::ReferralAccessGrant.find(row.id)
          copy.public_send("#{attr}=", "mut_86_#{attr}")
          assert refused? { copy.save }, "#{attr} change should be refused"
          assert_equal snapshot, copy.reload.attributes
        end
      end
    end
  end

  test "a stale in-memory copy cannot rewrite a revoke" do
    with_tenant(TENANT) do
      travel_to(T0) do
        row = grant(build_referral)
        a = Corvid::ReferralAccessGrant.find(row.id)
        b = Corvid::ReferralAccessGrant.find(row.id)
        a.revoke!(by: "staff_86_a")

        refute b.update(revoked_at: T0 - 1.day, revoked_by_identifier: "staff_86_b")
        b.revoked_at = T0 - 1.day
        b.revoked_by_identifier = "staff_86_b"
        assert refused? { b.save(validate: false) }

        fresh = Corvid::ReferralAccessGrant.find(row.id)
        assert_equal "staff_86_a", fresh.revoked_by_identifier
        assert_equal a.reload.revoked_at, fresh.revoked_at
      end
    end
  end

  test "a saved grant cannot be destroyed" do
    with_tenant(TENANT) do
      travel_to(T0) do
        row = grant(build_referral)
        assert refused? { row.destroy }
        assert refused? { row.destroy! }
        assert Corvid::ReferralAccessGrant.exists?(row.id)
      end
    end
  end

  # -- revoke ----------------------------------------------------------------

  test "revoke! sets revoked_at and revoked_by_identifier once" do
    with_tenant(TENANT) do
      travel_to(T0) do
        row = grant(build_referral)
        row.revoke!(by: "staff_86_revoker")
        row.reload
        assert row.revoked_at.present?
        assert_equal "staff_86_revoker", row.revoked_by_identifier
      end
    end
  end

  test "revoke! requires a non-blank by identifier" do
    with_tenant(TENANT) do
      travel_to(T0) do
        row = grant(build_referral)
        [ nil, "", "   " ].each do |blank|
          assert_revoke_refused(row, by: blank)
        end
      end
    end
  end

  test "a revoked grant cannot be revoked again or un-revoked" do
    with_tenant(TENANT) do
      travel_to(T0) do
        row = grant(build_referral)
        row.revoke!(by: "staff_86_revoker")
        stamped = row.reload.revoked_at
        by = row.revoked_by_identifier

        assert_revoke_refused(row, by: "staff_86_again")

        row.revoked_at = nil
        row.revoked_by_identifier = nil
        assert refused? { row.save }
        row.reload
        assert_equal stamped, row.revoked_at
        assert_equal by, row.revoked_by_identifier
      end
    end
  end

  # -- referral association --------------------------------------------------

  test "a referral with access grants cannot be destroyed out from under them" do
    with_tenant(TENANT) do
      travel_to(T0) do
        referral = build_referral
        grant(referral)
        assert refused? { referral.destroy }
        assert Corvid::PrcReferral.exists?(referral.id)
        assert_equal 1, referral.access_grants.count
      end
    end
  end
end
