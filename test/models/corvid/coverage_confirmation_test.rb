# frozen_string_literal: true

require "test_helper"

# corvid#963: audit row for every PRC coverage confirmation answered to an
# outside facility. Minimum necessary: no patient name, date of birth, patient
# identifier or authorization number is stored. Append-only.
class Corvid::CoverageConfirmationTest < ActiveSupport::TestCase
  TENANT = "tnt_963"
  FACILITY = "fac_963"

  ANSWERS = %w[covered pending not_covered could_not_determine].freeze
  LOOKUP_METHODS = %w[authorization_number patient_and_date_of_birth unspecified].freeze
  FORBIDDEN_COLUMNS = %w[patient_name date_of_birth dob patient_identifier authorization_number].freeze

  def attrs(**overrides)
    {
      facility_identifier: FACILITY,
      requested_by_identifier: "usr_963_clerk",
      requesting_organization_identifier: "org_963_facility",
      lookup_method: "authorization_number",
      service_code: "SVC963",
      service_date: Date.new(2026, 7, 15),
      answer: "covered",
      reason: "authorized"
    }.merge(overrides)
  end

  def row_attributes(**overrides)
    now = Time.current
    attrs(tenant_identifier: TENANT, created_at: now, updated_at: now).merge(overrides)
  end

  def confirmation(**overrides)
    with_tenant(TENANT) { Corvid::CoverageConfirmation.create!(attrs(**overrides)) }
  end

  test "uses the corvid_coverage_confirmations table and is tenant scoped" do
    assert_equal "corvid_coverage_confirmations", Corvid::CoverageConfirmation.table_name
    assert_includes Corvid::CoverageConfirmation.ancestors, Corvid::TenantScoped
  end

  test "has the audit columns" do
    columns = Corvid::CoverageConfirmation.column_names
    %w[
      tenant_identifier facility_identifier requested_by_identifier
      requesting_organization_identifier lookup_method service_code service_date
      answer reason prc_referral_id created_at updated_at
    ].each do |column|
      assert_includes columns, column
    end
  end

  test "has no column for patient name, date of birth, patient identifier or authorization number" do
    columns = Corvid::CoverageConfirmation.column_names
    FORBIDDEN_COLUMNS.each do |forbidden|
      refute_includes columns, forbidden
    end
  end

  test "valid with every answer and lookup method" do
    with_tenant(TENANT) do
      ANSWERS.each do |answer|
        LOOKUP_METHODS.each do |method|
          record = Corvid::CoverageConfirmation.new(attrs(answer: answer, lookup_method: method))
          assert record.valid?, "#{answer}/#{method}: #{record.errors.full_messages.inspect}"
        end
      end
    end
  end

  test "service_code, service_date and prc_referral_id may be nil" do
    record = confirmation(service_code: nil, service_date: nil, prc_referral_id: nil,
      answer: "could_not_determine", reason: "incomplete_request", lookup_method: "unspecified")
    assert record.persisted?
  end

  test "requires requested_by, requesting organization, lookup_method, answer and reason" do
    with_tenant(TENANT) do
      %i[requested_by_identifier requesting_organization_identifier lookup_method answer reason].each do |field|
        refute Corvid::CoverageConfirmation.new(attrs(field => nil)).valid?, "expected #{field} required"
      end
    end
  end

  test "model refuses an unknown answer" do
    with_tenant(TENANT) do
      [ "maybe", "COVERED", "", "eligible" ].each do |bad|
        refute Corvid::CoverageConfirmation.new(attrs(answer: bad)).valid?, "expected answer #{bad.inspect} invalid"
      end
    end
  end

  test "model refuses an unknown lookup_method" do
    with_tenant(TENANT) do
      [ "ssn", "name_only", "" ].each do |bad|
        refute Corvid::CoverageConfirmation.new(attrs(lookup_method: bad)).valid?,
          "expected lookup_method #{bad.inspect} invalid"
      end
    end
  end

  test "database refuses an unknown answer" do
    assert_raises(ActiveRecord::StatementInvalid) do
      Corvid::CoverageConfirmation.insert_all([ row_attributes(answer: "maybe") ])
    end
  end

  test "database refuses an unknown lookup_method" do
    assert_raises(ActiveRecord::StatementInvalid) do
      Corvid::CoverageConfirmation.insert_all([ row_attributes(lookup_method: "ssn") ])
    end
  end

  test "database refuses a null answer" do
    assert_raises(ActiveRecord::NotNullViolation) do
      Corvid::CoverageConfirmation.insert_all([ row_attributes(answer: nil) ])
    end
  end

  test "database refuses a null reason" do
    assert_raises(ActiveRecord::NotNullViolation) do
      Corvid::CoverageConfirmation.insert_all([ row_attributes(reason: nil) ])
    end
  end

  test "database refuses a null requested_by_identifier" do
    assert_raises(ActiveRecord::NotNullViolation) do
      Corvid::CoverageConfirmation.insert_all([ row_attributes(requested_by_identifier: nil) ])
    end
  end

  test "updating a persisted confirmation raises ReadOnlyRecord" do
    record = confirmation
    with_tenant(TENANT) do
      assert_raises(ActiveRecord::ReadOnlyRecord) { record.update!(answer: "pending", reason: "in_review") }
      assert_equal "covered", Corvid::CoverageConfirmation.find(record.id).answer
    end
  end

  test "saving a changed persisted confirmation raises ReadOnlyRecord" do
    record = confirmation
    with_tenant(TENANT) do
      record.reason = "denied"
      assert_raises(ActiveRecord::ReadOnlyRecord) { record.save }
    end
  end

  test "destroying a persisted confirmation raises ReadOnlyRecord" do
    record = confirmation
    with_tenant(TENANT) do
      assert_raises(ActiveRecord::ReadOnlyRecord) { record.destroy }
      assert Corvid::CoverageConfirmation.exists?(record.id)
    end
  end
end
