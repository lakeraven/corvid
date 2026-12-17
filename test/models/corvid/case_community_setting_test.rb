# frozen_string_literal: true

require "test_helper"

# Issue #902 (slice 2 of #105): a Case may sit in a community setting rather
# than a facility. Community Health Representative work happens in homes and
# communities, so a Case need not be facility-scoped. The engine stores only
# opaque host-owned identifiers (ADR 0002): care_setting says which kind of
# setting the Case declares, community_identifier names the community.
#
# Missing or unknown setting data fails closed: it is never inferred, never
# widened to tenant-wide, and the determination says "could not determine"
# rather than guessing.
class Corvid::CaseCommunitySettingTest < ActiveSupport::TestCase
  TENANT = "tnt_cs"
  OTHER_TENANT = "tnt_cs_other"

  def community_case(patient: "pt_cs_001", community: "cmty_alpha", **attrs)
    Corvid::Case.create!(patient_identifier: patient, care_setting: "community",
                         community_identifier: community, **attrs)
  end

  def facility_case(patient: "pt_cs_101", facility: "fac_north", **attrs)
    Corvid::Case.create!(patient_identifier: patient, care_setting: "facility",
                         facility_identifier: facility, **attrs)
  end

  # -- vocabulary ------------------------------------------------------------

  test "CARE_SETTINGS is exactly facility and community" do
    assert_equal %w[facility community], Corvid::Case::CARE_SETTINGS
  end

  # -- write rules: valid shapes ----------------------------------------------

  test "a community-setting Case with a community identifier and no facility is valid" do
    with_tenant(TENANT) do
      kase = community_case
      assert kase.persisted?
      assert_equal "community", kase.reload.care_setting
      assert_equal "cmty_alpha", kase.community_identifier
      assert_nil kase.facility_identifier
      assert_equal TENANT, kase.tenant_identifier
    end
  end

  test "a facility-setting Case with a facility identifier is valid" do
    with_tenant(TENANT) do
      kase = facility_case
      assert kase.persisted?
      assert_equal "facility", kase.reload.care_setting
      assert_nil kase.community_identifier
    end
  end

  test "a legacy Case with only a patient identifier is still valid" do
    with_tenant(TENANT) do
      kase = Corvid::Case.new(patient_identifier: "pt_cs_201")
      assert kase.valid?, kase.errors.full_messages.inspect
      assert_nil kase.care_setting
      assert_nil kase.community_identifier
    end
  end

  test "a legacy Case with a facility and no care setting is still valid" do
    with_tenant(TENANT) do
      kase = Corvid::Case.new(patient_identifier: "pt_cs_202", facility_identifier: "fac_north")
      assert kase.valid?, kase.errors.full_messages.inspect
      assert_nil kase.care_setting
    end
  end

  # -- write rules: community setting -----------------------------------------

  test "community setting without a community identifier is invalid" do
    with_tenant(TENANT) do
      kase = Corvid::Case.new(patient_identifier: "pt_cs_002", care_setting: "community")
      refute kase.valid?
      assert kase.errors[:community_identifier].any?, kase.errors.full_messages.inspect
    end
  end

  test "community setting with a blank or whitespace community identifier is invalid" do
    with_tenant(TENANT) do
      [ "", "   ", "\t" ].each do |blank|
        kase = Corvid::Case.new(patient_identifier: "pt_cs_003", care_setting: "community",
                                community_identifier: blank)
        refute kase.valid?, "expected #{blank.inspect} to be rejected"
        assert kase.errors[:community_identifier].any?, "no error for #{blank.inspect}"
      end
    end
  end

  test "community setting with leading or trailing whitespace in the identifier is invalid" do
    with_tenant(TENANT) do
      [ " cmty_alpha", "cmty_alpha ", "cmty_alpha\n" ].each do |padded|
        kase = Corvid::Case.new(patient_identifier: "pt_cs_004", care_setting: "community",
                                community_identifier: padded)
        refute kase.valid?, "expected #{padded.inspect} to be rejected"
        assert kase.errors[:community_identifier].any?, "no error for #{padded.inspect}"
      end
    end
  end

  test "community setting with a facility identifier is invalid" do
    with_tenant(TENANT) do
      kase = Corvid::Case.new(patient_identifier: "pt_cs_005", care_setting: "community",
                              community_identifier: "cmty_alpha", facility_identifier: "fac_north")
      refute kase.valid?
      assert kase.errors[:facility_identifier].any?, kase.errors.full_messages.inspect
    end
  end

  # -- write rules: facility setting ------------------------------------------

  test "facility setting without a facility identifier is invalid" do
    with_tenant(TENANT) do
      [ nil, "" ].each do |missing|
        kase = Corvid::Case.new(patient_identifier: "pt_cs_102", care_setting: "facility",
                                facility_identifier: missing)
        refute kase.valid?, "expected facility #{missing.inspect} to be rejected"
        assert kase.errors[:facility_identifier].any?, kase.errors.full_messages.inspect
      end
    end
  end

  test "facility setting with a community identifier is invalid" do
    with_tenant(TENANT) do
      kase = Corvid::Case.new(patient_identifier: "pt_cs_103", care_setting: "facility",
                              facility_identifier: "fac_north", community_identifier: "cmty_alpha")
      refute kase.valid?
      assert kase.errors[:community_identifier].any?, kase.errors.full_messages.inspect
    end
  end

  # -- write rules: never inferred, unknown values rejected -------------------

  test "a community identifier without a care setting is invalid and not inferred" do
    with_tenant(TENANT) do
      kase = Corvid::Case.new(patient_identifier: "pt_cs_006", community_identifier: "cmty_alpha")
      refute kase.valid?
      assert kase.errors[:community_identifier].any?, kase.errors.full_messages.inspect
      assert_nil kase.care_setting, "care_setting must not be inferred from community_identifier"
    end
  end

  test "unknown care setting values are invalid" do
    with_tenant(TENANT) do
      %w[household tenant Community].each do |unknown|
        kase = Corvid::Case.new(patient_identifier: "pt_cs_007", care_setting: unknown,
                                community_identifier: "cmty_alpha")
        refute kase.valid?, "expected #{unknown.inspect} to be rejected"
        assert kase.errors[:care_setting].any?, "no care_setting error for #{unknown.inspect}"
      end
    end
  end

  test "an empty-string care setting is invalid, not treated as nil" do
    with_tenant(TENANT) do
      kase = Corvid::Case.new(patient_identifier: "pt_cs_008", care_setting: "",
                              facility_identifier: "fac_north")
      refute kase.valid?
      assert kase.errors[:care_setting].any?, kase.errors.full_messages.inspect
    end
  end

  # -- DB check constraint -----------------------------------------------------

  test "the database rejects a community row with no community identifier" do
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_cs_301")
      assert_raises(ActiveRecord::StatementInvalid) do
        kase.update_columns(care_setting: "community", community_identifier: nil)
      end
    end
  end

  test "the database rejects an unknown care setting" do
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_cs_302", facility_identifier: "fac_north")
      assert_raises(ActiveRecord::StatementInvalid) do
        kase.update_column(:care_setting, "bogus")
      end
    end
  end

  # -- determination -----------------------------------------------------------

  test "determination for a community-setting Case is community" do
    with_tenant(TENANT) do
      result = community_case.care_setting_determination
      assert_equal :community, result.status
      refute result.could_not_determine?
    end
  end

  test "determination for a facility-setting Case is facility" do
    with_tenant(TENANT) do
      result = facility_case.care_setting_determination
      assert_equal :facility, result.status
      refute result.could_not_determine?
    end
  end

  test "determination for a legacy Case with a facility is facility" do
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_cs_203", facility_identifier: "fac_north")
      result = kase.care_setting_determination
      assert_equal :facility, result.status
      refute result.could_not_determine?
    end
  end

  test "determination for a legacy Case with neither facility nor community could not be determined" do
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_cs_204")
      result = kase.care_setting_determination
      assert_equal :could_not_determine, result.status
      assert result.could_not_determine?
      refute_equal :tenant, result.status
      assert_kind_of String, result.reason
      refute result.reason.strip.empty?, "a could-not-determine result must say why"
      assert_match(/facility/i, result.reason)
      assert_match(/community/i, result.reason)
    end
  end

  test "determination for an unsaved Case with no setting could not be determined" do
    with_tenant(TENANT) do
      result = Corvid::Case.new(patient_identifier: "pt_cs_205").care_setting_determination
      assert_equal :could_not_determine, result.status
      assert result.could_not_determine?
      refute result.reason.to_s.strip.empty?
    end
  end

  test "determination never answers community for an unsaved community Case missing its identifier" do
    with_tenant(TENANT) do
      kase = Corvid::Case.new(patient_identifier: "pt_cs_206", care_setting: "community")
      result = kase.care_setting_determination
      refute_equal :community, result.status
      refute_equal :tenant, result.status
      assert result.could_not_determine?
      refute result.reason.to_s.strip.empty?
    end
  end

  # -- reads: for_community -----------------------------------------------------

  test "for_community returns only that community's Cases in the current tenant" do
    with_tenant(OTHER_TENANT) { community_case(patient: "pt_cs_other_alpha") }
    with_tenant(TENANT) do
      community_case(patient: "pt_cs_alpha")
      community_case(patient: "pt_cs_beta", community: "cmty_beta")
      facility_case(patient: "pt_cs_fac")
      Corvid::Case.create!(patient_identifier: "pt_cs_legacy")

      assert_equal [ "pt_cs_alpha" ], Corvid::Case.for_community("cmty_alpha").pluck(:patient_identifier)
    end
  end

  test "for_community with a missing or blank identifier returns nothing" do
    with_tenant(TENANT) do
      community_case(patient: "pt_cs_alpha")
      Corvid::Case.create!(patient_identifier: "pt_cs_legacy")

      [ nil, "", "  " ].each do |missing|
        assert_empty Corvid::Case.for_community(missing).to_a,
                     "for_community(#{missing.inspect}) must fail closed"
      end
    end
  end

  test "for_community without tenant context raises" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::Case.for_community("cmty_alpha").to_a
    end
  end

  # -- reads: for_facility ------------------------------------------------------

  test "for_facility keeps returning that facility's Cases and never a community Case" do
    with_tenant(TENANT) do
      facility_case(patient: "pt_cs_fac_set")
      Corvid::Case.create!(patient_identifier: "pt_cs_fac_legacy", facility_identifier: "fac_north")
      facility_case(patient: "pt_cs_south", facility: "fac_south")
      community_case(patient: "pt_cs_alpha")

      assert_equal %w[pt_cs_fac_legacy pt_cs_fac_set],
                   Corvid::Case.for_facility("fac_north").pluck(:patient_identifier).sort
    end
  end

  test "for_facility with a missing facility returns nothing, not community Cases" do
    with_tenant(TENANT) do
      community_case(patient: "pt_cs_alpha")
      Corvid::Case.create!(patient_identifier: "pt_cs_legacy")

      [ nil, "" ].each do |missing|
        assert_empty Corvid::Case.for_facility(missing).to_a,
                     "for_facility(#{missing.inspect}) must fail closed"
      end
    end
  end

  test "for_facility without tenant context raises" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::Case.for_facility("fac_north").to_a
    end
  end

  # -- reads: with_determinable_setting -----------------------------------------

  test "with_determinable_setting returns facility and community Cases and excludes unscoped legacy rows" do
    with_tenant(OTHER_TENANT) { community_case(patient: "pt_cs_other_alpha") }
    with_tenant(TENANT) do
      community_case(patient: "pt_cs_alpha")
      facility_case(patient: "pt_cs_fac_set")
      Corvid::Case.create!(patient_identifier: "pt_cs_fac_legacy", facility_identifier: "fac_north")
      Corvid::Case.create!(patient_identifier: "pt_cs_legacy")

      assert_equal %w[pt_cs_alpha pt_cs_fac_legacy pt_cs_fac_set],
                   Corvid::Case.with_determinable_setting.pluck(:patient_identifier).sort
    end
  end

  test "with_determinable_setting without tenant context raises" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::Case.with_determinable_setting.to_a
    end
  end

  # == Review round 2 (#902) ===================================================

  # Attempt a raw write that the database is expected to reject. Runs in a
  # savepoint so a rejection does not abort the test's transaction. Returns
  # true when the database rejected the write.
  def db_rejects?(kase, **columns)
    Corvid::Case.transaction(requires_new: true) { kase.update_columns(**columns) }
    false
  rescue ActiveRecord::StatementInvalid
    true
  end

  # -- reads: outside_community -----------------------------------------------

  test "outside_community returns legacy and facility Cases in the current tenant, never community Cases" do
    with_tenant(OTHER_TENANT) { Corvid::Case.create!(patient_identifier: "pt_cs_other_legacy") }
    with_tenant(TENANT) do
      community_case(patient: "pt_cs_alpha")
      facility_case(patient: "pt_cs_fac_set")
      Corvid::Case.create!(patient_identifier: "pt_cs_fac_legacy", facility_identifier: "fac_north")
      Corvid::Case.create!(patient_identifier: "pt_cs_legacy")

      assert_equal %w[pt_cs_fac_legacy pt_cs_fac_set pt_cs_legacy],
                   Corvid::Case.outside_community.pluck(:patient_identifier).sort
    end
  end

  test "outside_community without tenant context raises" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::Case.outside_community.to_a
    end
  end

  test "outside_community find_or_create_by! with no facility creates a new Case instead of the community Case" do
    with_tenant(TENANT) do
      community = community_case(patient: "pt_cs_501")

      kase = Corvid::Case.outside_community.find_or_create_by!(patient_identifier: "pt_cs_501",
                                                               facility_identifier: nil)

      refute_equal community.id, kase.id, "a facility-keyed lookup attached to the community Case"
      assert kase.persisted?
      assert_nil kase.care_setting
      assert_nil kase.community_identifier
      assert_nil kase.facility_identifier
      assert_equal TENANT, kase.tenant_identifier
      assert_equal 2, Corvid::Case.unscoped.where(patient_identifier: "pt_cs_501").count
    end
  end

  # -- reads: for_facility accepts only a non-blank String ----------------------

  test "for_facility with a non-String or blank identifier returns nothing" do
    with_tenant(TENANT) do
      facility_case(patient: "pt_cs_fac_set")
      Corvid::Case.create!(patient_identifier: "pt_cs_fac_legacy", facility_identifier: "fac_north")
      Corvid::Case.create!(patient_identifier: "pt_cs_fac_padded", facility_identifier: " fac_north")
      Corvid::Case.create!(patient_identifier: "pt_cs_legacy")
      community_case(patient: "pt_cs_alpha")

      [ [ nil ], [ nil, "fac_north" ], [ "fac_north" ], "\t" ].each do |bad|
        assert_empty Corvid::Case.for_facility(bad).to_a,
                     "for_facility(#{bad.inspect}) must fail closed"
      end
    end
  end

  test "for_facility never returns a legacy Case with neither facility nor community" do
    with_tenant(TENANT) do
      legacy = Corvid::Case.create!(patient_identifier: "pt_cs_legacy")

      [ nil, "", [ nil ], [ nil, "fac_north" ], [ "fac_north" ], "\t" ].each do |bad|
        refute_includes Corvid::Case.for_facility(bad).pluck(:id), legacy.id,
                        "for_facility(#{bad.inspect}) returned a legacy Case with no setting"
      end
    end
  end

  test "for_facility with non-String, blank or padded identifiers still raises without tenant context" do
    [ [ nil ], [ nil, "fac_north" ], [ "fac_north" ], :fac_north, " fac_north", "\t" ].each do |bad|
      assert_raises(Corvid::MissingTenantContextError, "for_facility(#{bad.inspect}) must raise") do
        Corvid::Case.for_facility(bad).to_a
      end
    end
  end

  # Round 3: padding is not a rejection reason for facility reads. Legacy rows
  # with padded facility identifiers exist and stay reachable by exact match,
  # and a padded facility-setting Case is valid on write and determines
  # :facility, so the read must find it too.
  test "for_facility matches padded facility identifiers exactly and never returns a community Case" do
    with_tenant(TENANT) do
      facility_case(patient: "pt_cs_fac_set")
      Corvid::Case.create!(patient_identifier: "pt_cs_fac_legacy", facility_identifier: "fac_north")
      Corvid::Case.create!(patient_identifier: "pt_cs_fac_padded", facility_identifier: " fac_north")
      facility_case(patient: "pt_cs_fac_pad_set", facility: " fac_pad ")
      community = community_case(patient: "pt_cs_alpha")

      assert_equal [ "pt_cs_fac_padded" ],
                   Corvid::Case.for_facility(" fac_north").pluck(:patient_identifier)
      assert_equal [ "pt_cs_fac_pad_set" ],
                   Corvid::Case.for_facility(" fac_pad ").pluck(:patient_identifier)
      assert_equal %w[pt_cs_fac_legacy pt_cs_fac_set],
                   Corvid::Case.for_facility("fac_north").pluck(:patient_identifier).sort

      [ " fac_north", " fac_pad ", "fac_north" ].each do |id|
        refute_includes Corvid::Case.for_facility(id).pluck(:id), community.id,
                        "for_facility(#{id.inspect}) returned a community Case"
      end
    end
  end

  # -- DB check: POSIX whitespace, not only spaces ---------------------------------

  test "the database rejects a community identifier with surrounding or only POSIX whitespace" do
    with_tenant(TENANT) do
      [ "cmty_alpha\n", "\tcmty_alpha", "\t" ].each do |padded|
        kase = Corvid::Case.create!(patient_identifier: "pt_cs_303")
        assert db_rejects?(kase, care_setting: "community", community_identifier: padded),
               "database accepted community_identifier #{padded.inspect}"
      end
    end
  end

  test "the database rejects a facility setting whose facility identifier is only POSIX whitespace" do
    with_tenant(TENANT) do
      [ "\t", "\n" ].each do |blank|
        kase = Corvid::Case.create!(patient_identifier: "pt_cs_304")
        assert db_rejects?(kase, care_setting: "facility", facility_identifier: blank),
               "database accepted facility_identifier #{blank.inspect} for a facility setting"
      end
    end
  end

  test "the database rejects a community row that also names a facility" do
    with_tenant(TENANT) do
      kase = community_case(patient: "pt_cs_305")
      assert db_rejects?(kase, facility_identifier: "fac_north")
    end
  end

  test "the database rejects a facility row that also names a community" do
    with_tenant(TENANT) do
      kase = facility_case(patient: "pt_cs_306")
      assert db_rejects?(kase, community_identifier: "cmty_alpha")
    end
  end

  test "the database rejects a community identifier without a declared care setting" do
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_cs_307")
      assert db_rejects?(kase, community_identifier: "cmty_alpha")
    end
  end

  # -- class read and instance determination agree on POSIX whitespace ----------

  test "with_determinable_setting excludes a legacy row whose facility is only a tab, matching its determination" do
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_cs_208")
      kase.update_columns(facility_identifier: "\t")
      kase.reload

      assert_nil kase.care_setting
      assert_equal "\t", kase.facility_identifier
      assert_equal :could_not_determine, kase.care_setting_determination.status
      refute_includes Corvid::Case.with_determinable_setting.pluck(:id), kase.id,
                      "class read counted a row the instance could not determine"
    end
  end

  test "with_determinable_setting and care_setting_determination agree for whitespace-only legacy facilities" do
    with_tenant(TENANT) do
      cases = [ "\t", "\n", "\r", " \t\n" ].each_with_index.map do |blank, i|
        kase = Corvid::Case.create!(patient_identifier: "pt_cs_ws_#{i}")
        kase.update_columns(facility_identifier: blank)
        kase.reload
      end
      determinable = Corvid::Case.with_determinable_setting.pluck(:id)

      cases.each do |kase|
        instance_says = !kase.care_setting_determination.could_not_determine?
        assert_equal instance_says, determinable.include?(kase.id),
                     "class read and determination disagree for facility #{kase.facility_identifier.inspect}"
      end
    end
  end

  # -- for_community with padded identifiers --------------------------------------

  test "for_community with surrounding POSIX whitespace returns nothing" do
    with_tenant(TENANT) do
      [ "cmty_alpha\n", "\tcmty_alpha" ].each_with_index do |padded, i|
        kase = community_case(patient: "pt_cs_pad_#{i}")
        db_rejects?(kase, community_identifier: padded)

        assert_empty Corvid::Case.for_community(padded).to_a,
                     "for_community(#{padded.inspect}) must fail closed"
      end
    end
  end

  # == Review round 4 (#902) ===================================================

  # An Integer or Symbol facility identifier is cast with to_s, as
  # ActiveRecord casts a scalar for the string column, and then follows the
  # String rule: exact match, never a community Case. Before this branch
  # for_facility(42) found the Case stored at "42"; returning none instead
  # reads downstream as "determined none" for a facility that has Cases.
  test "for_facility casts an Integer or Symbol identifier to a String and never returns a community Case" do
    with_tenant(TENANT) do
      Corvid::Case.create!(patient_identifier: "pt_cs_num_legacy", facility_identifier: "42")
      Corvid::Case.create!(patient_identifier: "pt_cs_fac_legacy", facility_identifier: "fac_north")
      facility_case(patient: "pt_cs_fac_set")
      facility_case(patient: "pt_cs_south", facility: "fac_south")
      community = community_case(patient: "pt_cs_alpha")

      assert_equal [ "pt_cs_num_legacy" ], Corvid::Case.for_facility(42).pluck(:patient_identifier)
      assert_equal %w[pt_cs_fac_legacy pt_cs_fac_set],
                   Corvid::Case.for_facility(:fac_north).pluck(:patient_identifier).sort

      [ 42, :fac_north ].each do |id|
        refute_includes Corvid::Case.for_facility(id).pluck(:id), community.id,
                        "for_facility(#{id.inspect}) returned a community Case"
      end
    end
  end

  test "for_facility with a Hash, Float or other object still returns nothing" do
    with_tenant(TENANT) do
      Corvid::Case.create!(patient_identifier: "pt_cs_num_legacy", facility_identifier: "42.0")
      Corvid::Case.create!(patient_identifier: "pt_cs_fac_legacy", facility_identifier: "fac_north")
      Corvid::Case.create!(patient_identifier: "pt_cs_legacy")
      community_case(patient: "pt_cs_alpha")

      [ { id: "fac_north" }, 42.0, Object.new, :"", :" " ].each do |bad|
        assert_empty Corvid::Case.for_facility(bad).to_a,
                     "for_facility(#{bad.inspect}) must fail closed"
      end
    end
  end

  # -- invalid encoding fails closed, never raises -----------------------------

  INVALID_UTF8 = "\xFF".dup.force_encoding("UTF-8").freeze

  test "for_facility with an invalid-encoding String returns an empty relation without raising" do
    with_tenant(TENANT) do
      Corvid::Case.create!(patient_identifier: "pt_cs_fac_legacy", facility_identifier: "fac_north")
      bad = "a\xFF".dup.force_encoding("UTF-8")
      refute bad.valid_encoding?

      result = Corvid::Case.for_facility(bad)
      assert_kind_of ActiveRecord::Relation, result
      assert_empty result.to_a
    end
  end

  test "for_community with an invalid-encoding String returns an empty relation without raising" do
    with_tenant(TENANT) do
      community_case(patient: "pt_cs_alpha")
      refute INVALID_UTF8.valid_encoding?

      result = Corvid::Case.for_community(INVALID_UTF8.dup)
      assert_kind_of ActiveRecord::Relation, result
      assert_empty result.to_a
    end
  end

  test "a community setting with an invalid-encoding community identifier is invalid without raising" do
    with_tenant(TENANT) do
      kase = Corvid::Case.new(patient_identifier: "pt_cs_901", care_setting: "community",
                              community_identifier: INVALID_UTF8.dup)
      refute kase.valid?
      assert kase.errors[:community_identifier].any?, kase.errors.full_messages.inspect
    end
  end

  test "a facility setting with an invalid-encoding facility identifier is invalid without raising" do
    with_tenant(TENANT) do
      kase = Corvid::Case.new(patient_identifier: "pt_cs_902", care_setting: "facility",
                              facility_identifier: INVALID_UTF8.dup)
      refute kase.valid?
      assert kase.errors[:facility_identifier].any?, kase.errors.full_messages.inspect
    end
  end
end
