# frozen_string_literal: true

require "test_helper"

module Corvid
  class DataGovernanceTest < ActiveSupport::TestCase
    TENANT = "tnt_dg"
    AUTHORITY = "Example Tribe Tribal Council"
    AGREEMENT_REF = "DGA-EXAMPLE-001"
    RESOLUTION_REF = "Resolution EX-2026-01"

    test "table is corvid_data_governances" do
      assert_equal "corvid_data_governances", DataGovernance.table_name
    end

    test "queries without tenant context raise" do
      assert_raises(Corvid::MissingTenantContextError) do
        DataGovernance.first
      end
    end

    test "building a record without tenant context raises" do
      assert_raises(Corvid::MissingTenantContextError) { DataGovernance.new }
    end

    test "sovereignty framework and deidentification vocabularies" do
      assert_equal %w[ocap tribal_irb ihs_standard], DataGovernance::SOVEREIGNTY_FRAMEWORKS
      assert_equal %w[expert_determination], DataGovernance::DEIDENTIFICATION_METHODS
    end

    test "new record has all five metadata attributes nil and never safe_harbor as deidentification" do
      with_tenant(TENANT) do
        row = DataGovernance.new
        assert_nil row.governing_authority
        assert_nil row.governance_agreement_reference
        assert_nil row.sovereignty_framework
        assert_nil row.deidentification_method
        assert_nil row.resolution_reference
        refute_equal "safe_harbor", row.deidentification_method
      end
    end

    test "setting one metadata field does not populate the others" do
      with_tenant(TENANT) do
        kase = create_case!
        row = kase.build_data_governance(sovereignty_framework: "ocap")
        row.save!
        row.reload
        assert_equal "ocap", row.sovereignty_framework
        assert_nil row.deidentification_method
        assert_nil row.governing_authority
        assert_nil row.governance_agreement_reference
        assert_nil row.resolution_reference

        row.update!(governing_authority: AUTHORITY)
        row.reload
        assert_equal AUTHORITY, row.governing_authority
        assert_equal "ocap", row.sovereignty_framework
        assert_nil row.deidentification_method
        assert_nil row.governance_agreement_reference
        assert_nil row.resolution_reference
      end
    end

    test "record with every metadata field nil is valid" do
      with_tenant(TENANT) do
        kase = create_case!
        row = kase.build_data_governance
        assert row.valid?, row.errors.full_messages.join(", ")
        assert row.save
      end
    end

    test "belongs to governable polymorphic case or referral" do
      with_tenant(TENANT) do
        kase = create_case!
        row = DataGovernance.create!(governable: kase)
        assert_equal kase, row.governable

        referral = create_referral!(kase)
        row2 = DataGovernance.create!(governable: referral)
        assert_equal referral, row2.governable
      end
    end

    test "governable_type must be Case or PrcReferral" do
      with_tenant(TENANT) do
        kase = create_case!
        task = Corvid::Task.create!(taskable: kase, description: "dg guard")
        row = DataGovernance.new(governable: task)
        refute row.valid?
        assert row.errors[:governable].present?
      end
    end

    test "case has_one data_governance" do
      with_tenant(TENANT) do
        kase = create_case!
        row = DataGovernance.create!(governable: kase, governing_authority: AUTHORITY)
        assert_equal row, kase.reload.data_governance
      end
    end

    test "prc_referral has_one data_governance" do
      with_tenant(TENANT) do
        kase = create_case!
        referral = create_referral!(kase)
        row = DataGovernance.create!(governable: referral, governing_authority: AUTHORITY)
        assert_equal row, referral.reload.data_governance
      end
    end

    test "at most one data governance row per governable via validation" do
      with_tenant(TENANT) do
        kase = create_case!
        DataGovernance.create!(governable: kase)
        duplicate = DataGovernance.new(governable: kase)
        refute duplicate.valid?
      end
    end

    test "duplicate governable raises RecordNotUnique when validations are bypassed" do
      with_tenant(TENANT) do
        kase = create_case!
        DataGovernance.create!(governable: kase)
        duplicate = DataGovernance.new(governable: kase, tenant_identifier: TENANT)
        assert_raises(ActiveRecord::RecordNotUnique) { duplicate.save!(validate: false) }
      end
    end

    DataGovernance::SOVEREIGNTY_FRAMEWORKS.each do |framework|
      test "sovereignty_framework accepts #{framework}" do
        with_tenant(TENANT) do
          row = DataGovernance.create!(governable: create_case!, sovereignty_framework: framework)
          assert_equal framework, row.reload.sovereignty_framework
        end
      end
    end

    test "sovereignty_framework accepts nil" do
      with_tenant(TENANT) do
        row = DataGovernance.create!(governable: create_case!, sovereignty_framework: nil)
        assert_nil row.reload.sovereignty_framework
      end
    end

    %w[safe_harbor OCAP tribal_irb_extra].each do |bad|
      test "sovereignty_framework rejects #{bad.inspect}" do
        with_tenant(TENANT) do
          row = DataGovernance.new(governable: create_case!, sovereignty_framework: bad)
          refute row.valid?
          assert_includes row.errors[:sovereignty_framework], "is not included in the list"
        end
      end
    end

    test "deidentification_method accepts expert_determination" do
      with_tenant(TENANT) do
        row = DataGovernance.create!(
          governable: create_case!,
          deidentification_method: "expert_determination"
        )
        assert_equal "expert_determination", row.reload.deidentification_method
      end
    end

    test "deidentification_method accepts nil" do
      with_tenant(TENANT) do
        row = DataGovernance.create!(governable: create_case!, deidentification_method: nil)
        assert_nil row.reload.deidentification_method
      end
    end

    %w[safe_harbor partial expert].each do |bad|
      test "deidentification_method rejects #{bad.inspect}" do
        with_tenant(TENANT) do
          row = DataGovernance.new(governable: create_case!, deidentification_method: bad)
          refute row.valid?
          assert_includes row.errors[:deidentification_method], "is not included in the list"
        end
      end
    end

    test "database rejects out-of-vocabulary sovereignty_framework via check constraint" do
      with_tenant(TENANT) do
        row = DataGovernance.create!(governable: create_case!)
        assert_db_rejects(row, sovereignty_framework: "safe_harbor")
      end
    end

    test "database rejects out-of-vocabulary deidentification_method via check constraint" do
      with_tenant(TENANT) do
        row = DataGovernance.create!(governable: create_case!)
        assert_db_rejects(row, deidentification_method: "safe_harbor")
      end
    end

    test "blank free-text metadata is stored as nil" do
      with_tenant(TENANT) do
        row = DataGovernance.create!(
          governable: create_case!,
          governing_authority: "   ",
          governance_agreement_reference: "",
          resolution_reference: "\t"
        )
        row.reload
        assert_nil row.governing_authority
        assert_nil row.governance_agreement_reference
        assert_nil row.resolution_reference
      end
    end

    test "free-text metadata strips surrounding whitespace" do
      with_tenant(TENANT) do
        row = DataGovernance.create!(
          governable: create_case!,
          governing_authority: "  #{AUTHORITY}  ",
          governance_agreement_reference: " #{AGREEMENT_REF}\n",
          resolution_reference: "  #{RESOLUTION_REF} "
        )
        row.reload
        assert_equal AUTHORITY, row.governing_authority
        assert_equal AGREEMENT_REF, row.governance_agreement_reference
        assert_equal RESOLUTION_REF, row.resolution_reference
      end
    end

    test "blank code metadata is stored as nil" do
      with_tenant(TENANT) do
        row = DataGovernance.create!(
          governable: create_case!,
          sovereignty_framework: "  ",
          deidentification_method: ""
        )
        row.reload
        assert_nil row.sovereignty_framework
        assert_nil row.deidentification_method
        assert row.valid?
      end
    end

    test "cannot attach governance to governable from another tenant" do
      kase = nil
      Corvid::TenantContext.with_tenant("tnt_dg_a") do
        kase = create_case!
      end

      Corvid::TenantContext.with_tenant("tnt_dg_b") do
        row = DataGovernance.new(governable: kase)
        refute row.valid?
        assert_match(/same tenant/, row.errors[:governable].first)
      end
    end

    test "referral does not inherit case data governance" do
      with_tenant(TENANT) do
        kase = create_case!
        DataGovernance.create!(governable: kase, governing_authority: AUTHORITY)
        referral = create_referral!(kase)
        assert_nil referral.data_governance
      end
    end

    test "case does not see referral data governance" do
      with_tenant(TENANT) do
        kase = create_case!
        referral = create_referral!(kase)
        DataGovernance.create!(governable: referral, governing_authority: AUTHORITY)
        assert_nil kase.reload.data_governance
      end
    end

    test "recording governance on referral does not change case governance row" do
      with_tenant(TENANT) do
        kase = create_case!
        case_row = DataGovernance.create!(governable: kase, governing_authority: AUTHORITY)
        referral = create_referral!(kase)
        DataGovernance.create!(governable: referral, governance_agreement_reference: AGREEMENT_REF)
        case_row.reload
        assert_equal AUTHORITY, case_row.governing_authority
        assert_nil case_row.governance_agreement_reference
      end
    end

    test "inspect omits governing authority agreement and resolution values" do
      with_tenant(TENANT) do
        row = DataGovernance.create!(
          governable: create_case!,
          governing_authority: AUTHORITY,
          governance_agreement_reference: AGREEMENT_REF,
          resolution_reference: RESOLUTION_REF,
          sovereignty_framework: "ocap"
        )
        inspected = row.inspect
        refute_includes inspected, AUTHORITY
        refute_includes inspected, AGREEMENT_REF
        refute_includes inspected, RESOLUTION_REF
      end
    end

    test "case as_json default omits governing authority string" do
      with_tenant(TENANT) do
        kase = create_case!
        DataGovernance.create!(governable: kase, governing_authority: AUTHORITY)
        payload = kase.as_json
        refute_includes payload.to_s, AUTHORITY
      end
    end

    test "destroying case destroys its data governance row" do
      with_tenant(TENANT) do
        kase = create_case!
        row = DataGovernance.create!(governable: kase)
        governance_id = row.id
        kase.destroy!
        assert_nil DataGovernance.unscoped.find_by(id: governance_id)
      end
    end

    private

    def create_case!
      Case.create!(patient_identifier: "pt_dg_#{SecureRandom.hex(3)}")
    end

    def create_referral!(kase)
      PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_dg_#{SecureRandom.hex(4)}"
      )
    end

    def assert_db_rejects(record, attrs)
      error = assert_raises(ActiveRecord::StatementInvalid) do
        record.class.transaction(requires_new: true) do
          record.update_columns(attrs)
        end
      end
      message = error.cause&.message || error.message
      assert(
        message.match?(/check constraint|violates/i),
        "expected CHECK violation, got: #{message}"
      )
    end
  end
end
