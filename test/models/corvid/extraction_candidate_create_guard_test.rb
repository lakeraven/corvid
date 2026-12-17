# frozen_string_literal: true

require "test_helper"

# corvid#398 review-thread: creating a candidate must stay pending even when
# validations are skipped; review metadata on create must not reach the database.
class Corvid::ExtractionCandidateCreateGuardTest < ActiveSupport::TestCase
  TENANT = "tnt_398_rt"
  FACILITY = "fac_398_rt"
  STAFF = "staff_398_rt"
  DOC = "doc_398_rt"
  VALUE_TOKEN = "tok_val_398_rt"
  CORRECTED_TOKEN = "tok_corr_398_rt"
  EXTRACTOR_VERSION = "ext_398_rt_v1"
  T_REVIEW = Time.utc(2026, 6, 1, 12, 0, 0)

  setup { Corvid::TenantContext.reset! }
  teardown { Corvid::TenantContext.reset! }

  def build_referral(suffix = "a", facility: FACILITY)
    kase = Corvid::Case.create!(patient_identifier: "pt_398_rt_#{suffix}", facility_identifier: facility)
    Corvid::PrcReferral.create!(
      case: kase, referral_identifier: "rf_398_rt_#{suffix}", facility_identifier: facility
    )
  end

  def build_candidate(referral, **attrs)
    Corvid::ExtractionCandidate.new(
      { prc_referral: referral, facility_identifier: FACILITY, document_kind: "prc_authorization",
        document_token: DOC, field: "authorization_number", value_token: VALUE_TOKEN,
        extractor_version: EXTRACTOR_VERSION, status: "pending" }.merge(attrs)
    )
  end

  def reviewed_attrs(status)
    {
      status: status,
      reviewed_by_identifier: STAFF,
      reviewed_at: T_REVIEW,
      corrected_value_token: (status == "corrected" ? CORRECTED_TOKEN : nil),
      rejection_reason: (status == "rejected" ? "wrong_value" : nil)
    }
  end

  def assert_no_row_created
    before = Corvid::ExtractionCandidate.unscoped.count
    yield
    assert_equal before, Corvid::ExtractionCandidate.unscoped.count
  end

  test "save bang with validate false on an accepted create raises RecordNotSaved and leaves no row" do
    with_tenant(TENANT) do
      candidate = build_candidate(build_referral, **reviewed_attrs("accepted"))
      assert_no_row_created do
        assert_raises(ActiveRecord::RecordNotSaved) { candidate.save!(validate: false) }
      end
    end
  end

  test "save bang with validate false on a corrected create raises RecordNotSaved and leaves no row" do
    with_tenant(TENANT) do
      candidate = build_candidate(build_referral, **reviewed_attrs("corrected"))
      assert_no_row_created do
        assert_raises(ActiveRecord::RecordNotSaved) { candidate.save!(validate: false) }
      end
    end
  end

  test "save bang with validate false on a rejected create raises RecordNotSaved and leaves no row" do
    with_tenant(TENANT) do
      candidate = build_candidate(build_referral, **reviewed_attrs("rejected"))
      assert_no_row_created do
        assert_raises(ActiveRecord::RecordNotSaved) { candidate.save!(validate: false) }
      end
    end
  end

  test "save with validate false on reviewed creates returns false and leaves no row" do
    with_tenant(TENANT) do
      referral = build_referral
      %w[accepted corrected rejected].each do |status|
        candidate = build_candidate(referral, **reviewed_attrs(status))
        before = Corvid::ExtractionCandidate.unscoped.count
        refute candidate.save(validate: false), "status #{status} should not insert"
        assert_equal before, Corvid::ExtractionCandidate.unscoped.count
      end
    end
  end

  test "save bang with validate false on pending carrying review metadata raises RecordNotSaved and leaves no row" do
    with_tenant(TENANT) do
      referral = build_referral
      [
        { reviewed_by_identifier: STAFF },
        { reviewed_at: T_REVIEW },
        { corrected_value_token: CORRECTED_TOKEN },
        { rejection_reason: "wrong_value" }
      ].each do |extra|
        candidate = build_candidate(referral, **extra)
        assert_no_row_created do
          assert_raises(ActiveRecord::RecordNotSaved) { candidate.save!(validate: false) }
        end
      end
    end
  end

  test "save with validate false on pending carrying review metadata returns false and leaves no row" do
    with_tenant(TENANT) do
      candidate = build_candidate(build_referral, reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW)
      before = Corvid::ExtractionCandidate.unscoped.count
      refute candidate.save(validate: false)
      assert_equal before, Corvid::ExtractionCandidate.unscoped.count
    end
  end

  test "save with validate false on a plain pending candidate inserts the row" do
    with_tenant(TENANT) do
      candidate = build_candidate(build_referral)
      assert candidate.save(validate: false), candidate.errors.full_messages.inspect
      assert Corvid::ExtractionCandidate.unscoped.exists?(candidate.id)
      assert_equal "pending", candidate.reload.status
    end
  end
end
