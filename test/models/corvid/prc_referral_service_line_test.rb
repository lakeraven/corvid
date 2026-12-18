# frozen_string_literal: true

require "test_helper"

# corvid#963: the service and date span a PRC referral asks for / authorizes.
# Coverage confirmation matches on these rows, so a malformed span must be
# refused by the model and by the database (no silent widening of coverage).
class Corvid::PrcReferralServiceLineTest < ActiveSupport::TestCase
  TENANT = "tnt_963"
  OTHER_TENANT = "tnt_963_other"
  FACILITY = "fac_963"
  FROM = Date.new(2026, 7, 1)
  THROUGH = Date.new(2026, 7, 31)

  def referral(tenant: TENANT)
    Corvid::TenantContext.with_tenant(tenant) do
      kase = Corvid::Case.create!(patient_identifier: "pat_963_a", facility_identifier: FACILITY)
      Corvid::PrcReferral.create!(
        case: kase,
        referral_identifier: "ref_963_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        status: "authorized",
        authorization_number: "AUTH-963-0001"
      )
    end
  end

  def line(ref, **overrides)
    Corvid::PrcReferralServiceLine.new(
      {
        prc_referral: ref,
        facility_identifier: FACILITY,
        service_code: "SVC963",
        service_from: FROM,
        service_through: THROUGH
      }.merge(overrides)
    )
  end

  def row_attributes(ref, **overrides)
    now = Time.current
    {
      tenant_identifier: TENANT,
      facility_identifier: FACILITY,
      prc_referral_id: ref.id,
      service_code: "SVC963",
      service_from: FROM,
      service_through: THROUGH,
      created_at: now,
      updated_at: now
    }.merge(overrides)
  end

  test "uses the corvid_prc_referral_service_lines table and is tenant scoped" do
    assert_equal "corvid_prc_referral_service_lines", Corvid::PrcReferralServiceLine.table_name
    assert_includes Corvid::PrcReferralServiceLine.ancestors, Corvid::TenantScoped
  end

  test "belongs to a prc referral" do
    reflection = Corvid::PrcReferralServiceLine.reflect_on_association(:prc_referral)
    assert reflection, "expected belongs_to :prc_referral"
    assert_equal :belongs_to, reflection.macro
  end

  test "valid with all fields" do
    ref = referral
    with_tenant(TENANT) do
      service_line = line(ref)
      assert service_line.valid?, service_line.errors.full_messages.inspect
      service_line.save!
      assert_equal TENANT, service_line.reload.tenant_identifier
      assert_equal ref.id, service_line.prc_referral_id
    end
  end

  test "invalid without service_code" do
    ref = referral
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        refute line(ref, service_code: blank).valid?, "expected #{blank.inspect} service_code to be invalid"
      end
    end
  end

  test "invalid without service_from" do
    ref = referral
    with_tenant(TENANT) do
      refute line(ref, service_from: nil).valid?
    end
  end

  test "invalid without service_through" do
    ref = referral
    with_tenant(TENANT) do
      refute line(ref, service_through: nil).valid?
    end
  end

  test "invalid without a referral" do
    with_tenant(TENANT) do
      refute line(nil).valid?
    end
  end

  test "invalid when service_through is before service_from; same day is valid" do
    ref = referral
    with_tenant(TENANT) do
      refute line(ref, service_from: THROUGH, service_through: THROUGH - 1).valid?
      same_day = line(ref, service_from: FROM, service_through: FROM)
      assert same_day.valid?, same_day.errors.full_messages.inspect
    end
  end

  test "invalid when its tenant differs from its referral's tenant" do
    ref = referral(tenant: TENANT)
    with_tenant(TENANT) do
      mismatched = line(ref, tenant_identifier: OTHER_TENANT)
      refute mismatched.valid?
    end
  end

  test "database refuses a blank service_code via insert_all" do
    ref = referral
    assert_raises(ActiveRecord::StatementInvalid) do
      Corvid::PrcReferralServiceLine.insert_all([ row_attributes(ref, service_code: "") ])
    end
  end

  test "database refuses a whitespace-only service_code via update_columns" do
    ref = referral
    with_tenant(TENANT) do
      service_line = line(ref)
      service_line.save!
      assert_raises(ActiveRecord::StatementInvalid) { service_line.update_columns(service_code: "   ") }
    end
  end

  test "database refuses service_through before service_from via insert_all" do
    ref = referral
    assert_raises(ActiveRecord::StatementInvalid) do
      Corvid::PrcReferralServiceLine.insert_all(
        [ row_attributes(ref, service_from: THROUGH, service_through: THROUGH - 1) ]
      )
    end
  end

  test "database refuses service_through before service_from via update_columns" do
    ref = referral
    with_tenant(TENANT) do
      service_line = line(ref)
      service_line.save!
      assert_raises(ActiveRecord::StatementInvalid) do
        service_line.update_columns(service_through: FROM - 1)
      end
    end
  end

  test "database refuses a null prc_referral_id" do
    ref = referral
    assert_raises(ActiveRecord::NotNullViolation) do
      Corvid::PrcReferralServiceLine.insert_all([ row_attributes(ref, prc_referral_id: nil) ])
    end
  end

  test "database refuses a null service_from" do
    ref = referral
    assert_raises(ActiveRecord::NotNullViolation) do
      Corvid::PrcReferralServiceLine.insert_all([ row_attributes(ref, service_from: nil) ])
    end
  end

  test "database refuses a null service_through" do
    ref = referral
    assert_raises(ActiveRecord::NotNullViolation) do
      Corvid::PrcReferralServiceLine.insert_all([ row_attributes(ref, service_through: nil) ])
    end
  end
end
