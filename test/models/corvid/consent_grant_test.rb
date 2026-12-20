# frozen_string_literal: true

require "test_helper"
require_relative "../../support/consent_grant_test_helpers"

# corvid#336: a recorded cross-tenant consent grant. Tenant-scoped to the
# grantor, append-only, recorded unrevoked. Nothing here shares data or
# revokes; those are later slices.
class Corvid::ConsentGrantTest < ActiveSupport::TestCase
  include ConsentGrantTestHelpers

  # Each refused by the one identifier rule: a NUL byte, invalid UTF-8, and
  # leading or trailing Unicode whitespace.
  BAD_IDENTIFIERS = [ "per\0x", "p\xFF", "\u00A0per", "per\u2003" ].freeze

  # Format, separator, private-use, unassigned and control characters.
  INVISIBLE_CHARACTERS = {
    "U+200B" => "\u200B", "U+FEFF" => "\uFEFF", "U+202E" => "\u202E", "U+00AD" => "\u00AD",
    "U+2060" => "\u2060", "U+E0001" => "\u{E0001}", "U+E0041" => "\u{E0041}", "U+2028" => "\u2028",
    "U+2029" => "\u2029", "U+E000" => "\uE000", "U+F0000" => "\u{F0000}", "U+0378" => "\u0378",
    "U+0085" => "\u0085", "U+0007" => "\u0007", "U+007F" => "\u007F", "U+009F" => "\u009F"
  }.freeze

  # Default-ignorable code points: they render as nothing, so a value holding
  # one looks identical to a value without it.
  DEFAULT_IGNORABLE_CHARACTERS = {
    "U+3164" => "\u3164", "U+115F" => "\u115F", "U+FE0F" => "\uFE0F",
    "U+034F" => "\u034F", "U+180B" => "\u180B"
  }.freeze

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

  # -- the grantor is the ambient tenant ---------------------------------------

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

  # -- one strict identifier rule -----------------------------------------------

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

  test "identifier? refuses format, separator, private-use, unassigned and control characters anywhere" do
    INVISIBLE_CHARACTERS.each do |name, char|
      [ "#{char}per336", "per#{char}336", "per336#{char}" ].each do |value|
        refute Corvid::ConsentGrant.identifier?(value), "#{name} in #{value.inspect} should be refused"
      end
    end
    assert Corvid::ConsentGrant.identifier?("per 336 inner")
    assert Corvid::ConsentGrant.identifier?("per_336")
  end

  test "identifier? refuses default-ignorable characters anywhere" do
    DEFAULT_IGNORABLE_CHARACTERS.each do |name, char|
      [ "#{char}per336", "per#{char}336", "per336#{char}" ].each do |value|
        refute Corvid::ConsentGrant.identifier?(value), "#{name} in #{value.inspect} should be refused"
      end
    end
  end

  test "a grant with a default-ignorable character in an identifier is not saved" do
    with_tenant(GRANTOR) do
      %i[person_identifier grantee_tenant_identifier recorded_by_identifier].each do |attr|
        DEFAULT_IGNORABLE_CHARACTERS.each do |name, char|
          [ "#{char}per336", "per#{char}336", "per336#{char}" ].each do |value|
            grant = build_grant(attr => value)
            saved = nil
            assert_nothing_raised { saved = grant.save }
            assert_equal false, saved, "#{attr} #{name} in #{value.inspect} should be refused"
            assert grant.errors[attr].any?, "#{attr} #{name} in #{value.inspect} should have an error"
          end
        end
      end
    end
    assert_equal 0, Corvid::ConsentGrant.unscoped.count
  end

  # -- the id and timestamps are the server's ------------------------------------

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

  test "save(validate: false) with no tenant context records nothing" do
    grant = with_tenant(GRANTOR) { build_grant(tenant_identifier: GRANTOR) }
    assert_equal false, grant.save(validate: false)
    assert_equal 0, Corvid::ConsentGrant.unscoped.count
  end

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

  # -- tenant isolation and PHI ----------------------------------------------------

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

  test "ActiveRecord::Base.filter_attributes includes person_identifier" do
    assert_includes ActiveRecord::Base.filter_attributes.map(&:to_s), "person_identifier"
  end
end
