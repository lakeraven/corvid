# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

# Issue #507: failure paths of the lifecycle machine beyond the spec file.
class Corvid::CaseLifecycleGuardsTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  TENANT = "tnt_lc_guard"

  test "a transition fails closed when the persisted row cannot be read" do
    with_tenant(TENANT) do
      kase = create_case
      Corvid::Case.unscoped.where(id: kase.id).delete_all

      kase.lifecycle_status = "closed"
      assert_not kase.valid?
      assert_match(/could not be determined/, kase.errors[:lifecycle_status].to_sentence)
    end
  end

  test "a bang transition on a vanished row raises RecordInvalid and keeps the loaded values" do
    with_tenant(TENANT) do
      kase = create_case
      Corvid::Case.unscoped.where(id: kase.id).delete_all

      err = assert_raises(ActiveRecord::RecordInvalid) { kase.close!(reason: "Synthetic closure reason") }
      assert_match(/could not be determined/, err.record.errors[:lifecycle_status].to_sentence)
      assert_equal "intake", kase.lifecycle_status
      assert_nil kase.closed_at
      assert_not kase.changed?
    end
  end

  test "a bang transition refuses a record with unrelated unsaved changes" do
    with_tenant(TENANT) do
      kase = create_case
      kase.notes_token = "tok_lc_unsaved"

      err = assert_raises(ActiveRecord::ActiveRecordError) { kase.activate! }
      assert_match(/unsaved changes.*notes_token/, err.message)
      assert_equal "tok_lc_unsaved", kase.notes_token
      persisted = Corvid::Case.find(kase.id)
      assert_equal "intake", persisted.lifecycle_status
      assert_nil persisted.notes_token
    end
  end

  test "a bang transition refuses a new record" do
    with_tenant(TENANT) do
      kase = Corvid::Case.new(patient_identifier: "pt_lc_new", facility_identifier: "fac_test")
      kase.changes_applied
      assert_raises(ActiveRecord::ActiveRecordError) { kase.activate! }
      assert_equal 0, Corvid::Case.where(patient_identifier: "pt_lc_new").count
    end
  end

  test "a rejected update does not stamp closed_at" do
    with_tenant(TENANT) do
      kase = create_case
      stale = Corvid::Case.find(kase.id)
      kase.update_columns(lifecycle_status: "closed", closed_at: nil)

      err = assert_raises(ActiveRecord::RecordInvalid) { stale.update!(lifecycle_status: "closed") }
      assert err.record.errors[:lifecycle_status].any?
      assert_nil stale.closed_at
      assert_nil Corvid::Case.find(kase.id).closed_at
    end
  end

  test "can_transition_lifecycle_to? accepts symbols for every allowed edge" do
    with_tenant(TENANT) do
      kase = create_case
      assert kase.can_transition_lifecycle_to?(:active_followup)
      assert_not kase.can_transition_lifecycle_to?(:closure)
    end
  end

  private

  def create_case
    create_case_record(patient_identifier: "pt_lc_#{SecureRandom.hex(4)}", facility_identifier: "fac_test")
  end
end
