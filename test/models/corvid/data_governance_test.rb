# frozen_string_literal: true

require "test_helper"

module Corvid
  class DataGovernanceTest < ActiveSupport::TestCase
    TENANT = "tnt_dg"
    AUTHORITY = "auth_example_tribe_council"
    AGREEMENT_REF = "dga_example_001"
    RESOLUTION_REF = "res_example_2026_01"
    SECOND_AUTHORITY = "auth_example_second"
    NBSP = "\u00A0"
    ZWSP = "\u200B"

    IDENTIFIER_ATTRIBUTES = %i[
      governing_authority_identifier
      governance_agreement_identifier
      resolution_identifier
    ].freeze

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
        assert_nil row.governing_authority_identifier
        assert_nil row.governance_agreement_identifier
        assert_nil row.sovereignty_framework
        assert_nil row.deidentification_method
        assert_nil row.resolution_identifier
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
        assert_nil row.governing_authority_identifier
        assert_nil row.governance_agreement_identifier
        assert_nil row.resolution_identifier

        row.update!(governing_authority_identifier: AUTHORITY)
        row.reload
        assert_equal AUTHORITY, row.governing_authority_identifier
        assert_equal "ocap", row.sovereignty_framework
        assert_nil row.deidentification_method
        assert_nil row.governance_agreement_identifier
        assert_nil row.resolution_identifier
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

    %w[Kernel Nope::Nope].each do |unsupported_type|
      test "unsupported governable_type #{unsupported_type} is invalid on governable without raising" do
        with_tenant(TENANT) do
          row = DataGovernance.new(governable_type: unsupported_type, governable_id: 1)
          assert_nothing_raised { refute row.valid? }
          assert row.errors[:governable].present?
        end
      end
    end

    test "case has_one data_governance" do
      with_tenant(TENANT) do
        kase = create_case!
        row = DataGovernance.create!(governable: kase, governing_authority_identifier: AUTHORITY)
        assert_equal row, kase.reload.data_governance
      end
    end

    test "prc_referral has_one data_governance" do
      with_tenant(TENANT) do
        kase = create_case!
        referral = create_referral!(kase)
        row = DataGovernance.create!(governable: referral, governing_authority_identifier: AUTHORITY)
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

    test "blank identifier metadata is stored as nil" do
      with_tenant(TENANT) do
        row = DataGovernance.create!(
          governable: create_case!,
          governing_authority_identifier: "   ",
          governance_agreement_identifier: "",
          resolution_identifier: "\t"
        )
        row.reload
        assert_nil row.governing_authority_identifier
        assert_nil row.governance_agreement_identifier
        assert_nil row.resolution_identifier
      end
    end

    test "identifier metadata strips surrounding ASCII whitespace" do
      with_tenant(TENANT) do
        row = DataGovernance.create!(
          governable: create_case!,
          governing_authority_identifier: "  #{AUTHORITY}  ",
          governance_agreement_identifier: " #{AGREEMENT_REF}\n",
          resolution_identifier: "  #{RESOLUTION_REF} "
        )
        row.reload
        assert_equal AUTHORITY, row.governing_authority_identifier
        assert_equal AGREEMENT_REF, row.governance_agreement_identifier
        assert_equal RESOLUTION_REF, row.resolution_identifier
      end
    end

    test "identifier and code metadata strip Unicode surrounding whitespace" do
      with_tenant(TENANT) do
        row = DataGovernance.create!(
          governable: create_case!,
          governing_authority_identifier: "#{NBSP}auth_x#{NBSP}",
          governance_agreement_identifier: "#{ZWSP}auth_x#{ZWSP}",
          sovereignty_framework: "#{NBSP}ocap"
        )
        row.reload
        assert_equal "auth_x", row.governing_authority_identifier
        assert_equal "auth_x", row.governance_agreement_identifier
        assert_equal "ocap", row.sovereignty_framework

        blank_row = DataGovernance.create!(
          governable: create_case!,
          governing_authority_identifier: ZWSP,
          governance_agreement_identifier: NBSP
        )
        blank_row.reload
        assert_nil blank_row.governing_authority_identifier
        assert_nil blank_row.governance_agreement_identifier
      end
    end

    [
      [ "inner whitespace", "auth example" ],
      [ "NUL control character", "auth\u0000x" ],
      [ "newline control character", "auth\nx" ],
      [ "inner zero-width space", "auth\u200Bx" ],
      [ "soft hyphen", "auth\u00ADx" ],
      [ "right-to-left override", "auth\u202Ex" ],
      [ "Cyrillic look-alike", "\u0430uth" ],
      [ "accented letter", "auth\u00E9" ]
    ].each do |label, invalid_value|
      IDENTIFIER_ATTRIBUTES.each do |attribute|
        test "#{attribute} rejects #{label}" do
          with_tenant(TENANT) do
            row = DataGovernance.new(governable: create_case!, attribute => invalid_value)
            assert_nothing_raised { refute row.valid? }
            assert row.errors[attribute].present?
          end
        end
      end
    end

    IDENTIFIER_ATTRIBUTES.each do |attribute|
      test "#{attribute} rejects values longer than 255 characters" do
        with_tenant(TENANT) do
          row = DataGovernance.new(governable: create_case!, attribute => "a" * 256)
          assert_nothing_raised { refute row.valid? }
          assert row.errors[attribute].present?
        end
      end
    end

    test "database rejects non-printable-ASCII governing_authority_identifier via check constraint" do
      with_tenant(TENANT) do
        row = DataGovernance.create!(governable: create_case!)
        assert_db_rejects(row, governing_authority_identifier: "auth\u200Bx")
        assert_db_rejects(row, governing_authority_identifier: "auth x")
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
        DataGovernance.create!(governable: kase, governing_authority_identifier: AUTHORITY)
        referral = create_referral!(kase)
        assert_nil referral.data_governance
      end
    end

    test "case does not see referral data governance" do
      with_tenant(TENANT) do
        kase = create_case!
        referral = create_referral!(kase)
        DataGovernance.create!(governable: referral, governing_authority_identifier: AUTHORITY)
        assert_nil kase.reload.data_governance
      end
    end

    test "recording governance on referral does not change case governance row" do
      with_tenant(TENANT) do
        kase = create_case!
        case_row = DataGovernance.create!(governable: kase, governing_authority_identifier: AUTHORITY)
        referral = create_referral!(kase)
        DataGovernance.create!(governable: referral, governance_agreement_identifier: AGREEMENT_REF)
        case_row.reload
        assert_equal AUTHORITY, case_row.governing_authority_identifier
        assert_nil case_row.governance_agreement_identifier
      end
    end

    test "inspect omits all five recorded metadata values" do
      with_tenant(TENANT) do
        row = DataGovernance.create!(
          governable: create_case!,
          governing_authority_identifier: AUTHORITY,
          governance_agreement_identifier: AGREEMENT_REF,
          resolution_identifier: RESOLUTION_REF,
          sovereignty_framework: "ocap",
          deidentification_method: "expert_determination"
        )
        inspected = row.inspect
        sensitive_values = [
          AUTHORITY,
          AGREEMENT_REF,
          RESOLUTION_REF,
          "ocap",
          "expert_determination"
        ]
        sensitive_values.each do |value|
          refute_includes inspected, %("#{value}")
        end
        assert_includes inspected, "[FILTERED]"
      end
    end

    test "SQL logging does not contain identifier values" do
      with_tenant(TENANT) do
        io = StringIO.new
        original_logger = ActiveRecord::Base.logger
        ActiveRecord::Base.logger = Logger.new(io)
        ActiveRecord::Base.logger.level = Logger::DEBUG
        begin
          row = DataGovernance.create!(
            governable: create_case!,
            governing_authority_identifier: AUTHORITY,
            governance_agreement_identifier: AGREEMENT_REF,
            resolution_identifier: RESOLUTION_REF
          )
          row.update!(governing_authority_identifier: SECOND_AUTHORITY)
          log = io.string
          [ AUTHORITY, AGREEMENT_REF, RESOLUTION_REF, SECOND_AUTHORITY ].each do |value|
            refute_includes log, value
          end
        ensure
          ActiveRecord::Base.logger = original_logger
        end
      end
    end

    test "case as_json default omits governing authority identifier string" do
      with_tenant(TENANT) do
        kase = create_case!
        DataGovernance.create!(governable: kase, governing_authority_identifier: AUTHORITY)
        payload = kase.as_json
        refute_includes payload.to_s, AUTHORITY
      end
    end

    test "build_data_governance on case with existing row raises RecordNotSaved for bogus replacement" do
      with_tenant(TENANT) do
        kase = create_case!
        row = DataGovernance.create!(
          governable: kase,
          governing_authority_identifier: AUTHORITY,
          sovereignty_framework: "ocap"
        )
        row_id = row.id
        assert_raises(ActiveRecord::RecordNotSaved) do
          kase.build_data_governance(sovereignty_framework: "bogus")
        end
        unchanged = DataGovernance.find(row_id)
        assert_equal AUTHORITY, unchanged.governing_authority_identifier
        assert_equal "ocap", unchanged.sovereignty_framework
      end
    end

    test "build_data_governance on case with existing row raises RecordNotSaved for valid replacement" do
      with_tenant(TENANT) do
        kase = create_case!
        row = DataGovernance.create!(
          governable: kase,
          governing_authority_identifier: AUTHORITY,
          sovereignty_framework: "ocap"
        )
        row_id = row.id
        assert_raises(ActiveRecord::RecordNotSaved) do
          kase.build_data_governance(sovereignty_framework: "tribal_irb")
        end
        unchanged = DataGovernance.find(row_id)
        assert_equal AUTHORITY, unchanged.governing_authority_identifier
        assert_equal "ocap", unchanged.sovereignty_framework
      end
    end

    test "case data_governance updates in place via association" do
      with_tenant(TENANT) do
        kase = create_case!
        DataGovernance.create!(
          governable: kase,
          governing_authority_identifier: AUTHORITY,
          sovereignty_framework: "ocap"
        )
        kase.data_governance.update!(sovereignty_framework: "tribal_irb")
        assert_equal "tribal_irb", kase.data_governance.reload.sovereignty_framework
        assert_equal AUTHORITY, kase.data_governance.governing_authority_identifier
      end
    end

    test "build_data_governance on referral with existing row raises RecordNotSaved for bogus replacement" do
      with_tenant(TENANT) do
        kase = create_case!
        referral = create_referral!(kase)
        row = DataGovernance.create!(
          governable: referral,
          governing_authority_identifier: AUTHORITY,
          sovereignty_framework: "ocap"
        )
        row_id = row.id
        assert_raises(ActiveRecord::RecordNotSaved) do
          referral.build_data_governance(sovereignty_framework: "bogus")
        end
        unchanged = DataGovernance.find(row_id)
        assert_equal AUTHORITY, unchanged.governing_authority_identifier
        assert_equal "ocap", unchanged.sovereignty_framework
      end
    end

    test "build_data_governance on referral with existing row raises RecordNotSaved for valid replacement" do
      with_tenant(TENANT) do
        kase = create_case!
        referral = create_referral!(kase)
        row = DataGovernance.create!(
          governable: referral,
          governing_authority_identifier: AUTHORITY,
          sovereignty_framework: "ocap"
        )
        row_id = row.id
        assert_raises(ActiveRecord::RecordNotSaved) do
          referral.build_data_governance(sovereignty_framework: "tribal_irb")
        end
        unchanged = DataGovernance.find(row_id)
        assert_equal AUTHORITY, unchanged.governing_authority_identifier
        assert_equal "ocap", unchanged.sovereignty_framework
      end
    end

    test "referral data_governance updates in place via association" do
      with_tenant(TENANT) do
        kase = create_case!
        referral = create_referral!(kase)
        DataGovernance.create!(
          governable: referral,
          governing_authority_identifier: AUTHORITY,
          sovereignty_framework: "ocap"
        )
        referral.data_governance.update!(sovereignty_framework: "tribal_irb")
        assert_equal "tribal_irb", referral.data_governance.reload.sovereignty_framework
        assert_equal AUTHORITY, referral.data_governance.governing_authority_identifier
      end
    end

    test "cannot reassign data governance row to another case" do
      with_tenant(TENANT) do
        kase = create_case!
        other_kase = create_case!
        row = DataGovernance.create!(governable: kase, governing_authority_identifier: AUTHORITY)
        refute row.update(governable: other_kase)
        assert row.errors[:governable].present?
        row.reload
        assert_equal kase, row.governable
      end
    end

    test "cannot reassign data governance row to another referral" do
      with_tenant(TENANT) do
        kase = create_case!
        referral = create_referral!(kase)
        other_referral = create_referral!(kase)
        row = DataGovernance.create!(governable: referral, governing_authority_identifier: AUTHORITY)
        refute row.update(governable: other_referral)
        assert row.errors[:governable].present?
        row.reload
        assert_equal referral, row.governable
      end
    end

    test "data governance row copies facility from case governable when unset" do
      with_tenant(TENANT) do
        kase = create_case!(facility_identifier: "fac_dg_a")
        row = kase.build_data_governance
        row.save!
        assert_equal "fac_dg_a", row.reload.facility_identifier
      end
    end

    test "data governance row rejects facility_identifier mismatch with case governable" do
      with_tenant(TENANT) do
        kase = create_case!(facility_identifier: "fac_dg_a")
        row = kase.build_data_governance(facility_identifier: "fac_dg_b")
        refute row.valid?
        assert row.errors[:facility_identifier].present?
      end
    end

    test "data governance rejects explicit facility when case facility is nil" do
      with_tenant(TENANT) do
        kase = create_case!
        row = DataGovernance.new(governable: kase, facility_identifier: "fac_dg_z")
        refute row.valid?
        assert row.errors[:facility_identifier].present?
      end
    end

    test "data governance row remains updatable when case facility drifts" do
      with_tenant(TENANT) do
        kase = create_case!(facility_identifier: "fac_dg_a")
        DataGovernance.create!(governable: kase)
        kase.update!(facility_identifier: "fac_dg_b")
        assert_nothing_raised do
          kase.data_governance.reload.update!(sovereignty_framework: "ocap")
        end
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

    test "destroying referral destroys its data governance row" do
      with_tenant(TENANT) do
        kase = create_case!
        referral = create_referral!(kase)
        row = DataGovernance.create!(governable: referral)
        governance_id = row.id
        referral.destroy!
        assert_nil DataGovernance.unscoped.find_by(id: governance_id)
      end
    end

    test "destroying case destroys data governance created after nil association was cached" do
      with_tenant(TENANT) do
        kase = create_case!
        assert_nil kase.data_governance
        row = DataGovernance.create!(governable: kase)
        kase.destroy!
        assert_nil DataGovernance.unscoped.find_by(id: row.id)
      end
    end

    test "destroying referral destroys data governance created after nil association was cached" do
      with_tenant(TENANT) do
        kase = create_case!
        referral = create_referral!(kase)
        assert_nil referral.data_governance
        row = DataGovernance.create!(governable: referral)
        referral.destroy!
        assert_nil DataGovernance.unscoped.find_by(id: row.id)
      end
    end

    test "refused referral destroy keeps its governance row" do
      with_tenant(TENANT) do
        kase = create_case!
        referral = create_referral!(kase)
        Corvid::ReferralContactAttempt.create!(
          prc_referral: referral,
          attempted_at: Time.utc(2026, 3, 1, 12, 0, 0),
          channel: "phone",
          outcome: "not_reached",
          confirmed_by_identifier: "st_dg_1"
        )
        row = DataGovernance.create!(governable: referral, sovereignty_framework: "ocap")
        result = PrcReferral.transaction { referral.destroy }
        assert_equal false, result
        assert PrcReferral.exists?(referral.id)
        assert_equal "ocap", DataGovernance.find(row.id).sovereignty_framework
      end
    end

    test "refused referral destroy keeps its governance row without enclosing transaction" do
      with_tenant(TENANT) do
        kase = create_case!
        referral = create_referral!(kase)
        Corvid::ReferralContactAttempt.create!(
          prc_referral: referral,
          attempted_at: Time.utc(2026, 3, 1, 12, 0, 0),
          channel: "phone",
          outcome: "not_reached",
          confirmed_by_identifier: "st_dg_1"
        )
        row = DataGovernance.create!(governable: referral, sovereignty_framework: "ocap")
        result = referral.destroy
        assert_equal false, result
        assert PrcReferral.exists?(referral.id)
        assert_equal "ocap", DataGovernance.find(row.id).sovereignty_framework
      end
    end

    test "recorded metadata names match engine filter parameters and ActiveRecord filter_attributes" do
      assert_equal DataGovernance::RECORDED_ATTRIBUTES.sort,
        Corvid::Engine::DATA_GOVERNANCE_FILTER_PARAMETERS.sort
      filtered = ActiveRecord::Base.filter_attributes.map(&:to_s)
      DataGovernance::RECORDED_ATTRIBUTES.each do |name|
        assert_includes filtered, name.to_s
      end
    end

    private

    def create_case!(facility_identifier: nil)
      attrs = { patient_identifier: "pt_dg_#{SecureRandom.hex(3)}" }
      attrs[:facility_identifier] = facility_identifier if facility_identifier
      Case.create!(attrs)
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
