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
end
