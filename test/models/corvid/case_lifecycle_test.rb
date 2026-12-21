# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

# Issue #507: lifecycle_status is an enforced machine, not just an
# inclusion-validated string.
#
#   intake          -> active_followup | closed
#   active_followup -> closure | closed
#   closure         -> closed
#   closed          -> (terminal)
class Corvid::CaseLifecycleTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  TENANT = "tnt_lc_test"
  FROZEN_NOW = Time.utc(2026, 5, 4, 15, 30, 0)
  EARLIER = Time.utc(2026, 1, 2, 9, 0, 0)
  REASON = "Synthetic closure reason"

  # -- Transition table -------------------------------------------------------

  test "LIFECYCLE_TRANSITIONS is the decided frozen table" do
    expected = {
      "intake" => %w[active_followup closed],
      "active_followup" => %w[closure closed],
      "closure" => %w[closed],
      "closed" => []
    }
    assert_equal expected, Corvid::Case::LIFECYCLE_TRANSITIONS
    assert Corvid::Case::LIFECYCLE_TRANSITIONS.frozen?
  end

  test "LIFECYCLE_TRANSITIONS covers exactly the four lifecycle statuses" do
    assert_equal Corvid::Case::LIFECYCLE_STATUSES.sort, Corvid::Case::LIFECYCLE_TRANSITIONS.keys.sort
  end

  # -- Create -----------------------------------------------------------------

  test "create without lifecycle_status starts in intake" do
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_lc_1", facility_identifier: "fac_test")
      assert_equal "intake", kase.reload.lifecycle_status
    end
  end

  %w[active_followup closure closed].each do |state|
    test "create directly in #{state} is invalid" do
      with_tenant(TENANT) do
        kase = Corvid::Case.create(
          patient_identifier: "pt_lc_1", facility_identifier: "fac_test", lifecycle_status: state
        )
        assert_not kase.persisted?, "a new case must start in intake, not #{state}"
        assert kase.errors[:lifecycle_status].any?
      end
    end
  end

  test "create sets intake_at to the current time when blank" do
    with_tenant(TENANT) do
      travel_to FROZEN_NOW do
        kase = Corvid::Case.create!(patient_identifier: "pt_lc_1", facility_identifier: "fac_test")
        assert_equal FROZEN_NOW, kase.reload.intake_at
      end
    end
  end

  test "create keeps an explicitly given intake_at" do
    with_tenant(TENANT) do
      travel_to FROZEN_NOW do
        kase = Corvid::Case.create!(
          patient_identifier: "pt_lc_1", facility_identifier: "fac_test", intake_at: EARLIER
        )
        assert_equal EARLIER, kase.reload.intake_at
      end
    end
  end

  # -- Update: disallowed transitions ------------------------------------------

  [
    %w[closed intake],
    %w[closed active_followup],
    %w[intake closure],
    %w[closure active_followup],
    %w[closure intake],
    %w[active_followup intake]
  ].each do |from, to|
    test "update #{from} -> #{to} is invalid and leaves the row unchanged" do
      with_tenant(TENANT) do
        kase = case_in(from)

        kase.lifecycle_status = to
        assert_not kase.valid?, "#{from} -> #{to} must be rejected"
        assert kase.errors[:lifecycle_status].any?

        assert_raises(ActiveRecord::RecordInvalid) { kase.update!(lifecycle_status: to) }
        assert_equal from, Corvid::Case.find(kase.id).lifecycle_status
      end
    end
  end

  test "update to a value outside the four statuses is still invalid" do
    with_tenant(TENANT) do
      kase = create_case
      kase.lifecycle_status = "archived"
      assert_not kase.valid?
      assert kase.errors[:lifecycle_status].any?
    end
  end

  # -- Update: allowed transitions --------------------------------------------

  [
    %w[intake active_followup],
    %w[active_followup closure]
  ].each do |from, to|
    test "update! #{from} -> #{to} succeeds" do
      with_tenant(TENANT) do
        kase = case_in(from)
        kase.update!(lifecycle_status: to)
        assert_equal to, kase.reload.lifecycle_status
      end
    end
  end

  %w[intake active_followup closure].each do |from|
    test "close! with a reason #{from} -> closed succeeds" do
      with_tenant(TENANT) do
        kase = case_in(from)
        kase.close!(reason: REASON)
        assert_equal "closed", kase.reload.lifecycle_status
      end
    end
  end

  # -- Legacy rows ------------------------------------------------------------

  %w[intake active_followup closure closed].each do |state|
    test "a row already in #{state} stays valid and saveable when lifecycle_status is unchanged" do
      with_tenant(TENANT) do
        kase = case_in(state)
        assert kase.valid?, kase.errors.full_messages.to_sentence
        kase.update!(notes_token: "tok_lc_notes")
        kase.reload
        assert_equal "tok_lc_notes", kase.notes_token
        assert_equal state, kase.lifecycle_status
      end
    end
  end

  # -- activate! --------------------------------------------------------------

  test "activate! moves intake to active_followup and returns true" do
    with_tenant(TENANT) do
      kase = create_case
      assert_equal true, kase.activate!
      assert_equal "active_followup", kase.lifecycle_status
      assert_equal "active_followup", Corvid::Case.find(kase.id).lifecycle_status
    end
  end

  %w[active_followup closure closed].each do |from|
    test "activate! from #{from} raises and leaves the row unchanged" do
      with_tenant(TENANT) do
        kase = case_in(from)
        assert_raises(ActiveRecord::RecordInvalid) { kase.activate! }
        assert_equal from, Corvid::Case.find(kase.id).lifecycle_status
      end
    end
  end

  # -- begin_closure! ---------------------------------------------------------

  test "begin_closure! moves active_followup to closure and returns true" do
    with_tenant(TENANT) do
      kase = case_in("active_followup")
      assert_equal true, kase.begin_closure!
      assert_equal "closure", kase.lifecycle_status
      assert_equal "closure", Corvid::Case.find(kase.id).lifecycle_status
    end
  end

  %w[intake closure closed].each do |from|
    test "begin_closure! from #{from} raises and leaves the row unchanged" do
      with_tenant(TENANT) do
        kase = case_in(from)
        assert_raises(ActiveRecord::RecordInvalid) { kase.begin_closure! }
        assert_equal from, Corvid::Case.find(kase.id).lifecycle_status
      end
    end
  end

  # -- close! -----------------------------------------------------------------

  %w[intake active_followup closure].each do |from|
    test "close! from #{from} closes the case, stamps closed_at and returns true" do
      with_tenant(TENANT) do
        kase = case_in(from)
        travel_to FROZEN_NOW do
          assert_equal true, kase.close!(reason: REASON)
        end
        persisted = Corvid::Case.find(kase.id)
        assert_equal "closed", kase.lifecycle_status
        assert_equal "closed", persisted.lifecycle_status
        assert_equal FROZEN_NOW, persisted.closed_at
      end
    end
  end

  test "close! on an already closed case raises and leaves closed_at unchanged" do
    with_tenant(TENANT) do
      kase = create_case
      travel_to(EARLIER) { kase.close!(reason: REASON) }

      travel_to FROZEN_NOW do
        assert_raises(ActiveRecord::RecordInvalid) { kase.close!(reason: REASON) }
      end
      persisted = Corvid::Case.find(kase.id)
      assert_equal "closed", persisted.lifecycle_status
      assert_equal EARLIER, persisted.closed_at
    end
  end

  # -- Transitions validate against the persisted state ------------------------

  test "close! on a stale instance raises when the persisted row is already closed" do
    with_tenant(TENANT) do
      kase = create_case
      stale = Corvid::Case.find(kase.id)
      travel_to(EARLIER) { kase.close!(reason: REASON) }

      assert_equal "intake", stale.lifecycle_status
      travel_to FROZEN_NOW do
        assert_raises(ActiveRecord::RecordInvalid) { stale.close!(reason: REASON) }
      end
      assert_equal EARLIER, Corvid::Case.find(kase.id).closed_at
    end
  end

  test "activate! on a stale instance raises when the persisted row has moved on" do
    with_tenant(TENANT) do
      kase = create_case
      stale = Corvid::Case.find(kase.id)
      kase.activate!
      kase.begin_closure!

      assert_raises(ActiveRecord::RecordInvalid) { stale.activate! }
      assert_equal "closure", Corvid::Case.find(kase.id).lifecycle_status
    end
  end

  test "transition methods take a row lock" do
    with_tenant(TENANT) do
      kase = create_case
      locks = 0
      counter = lambda do |*, payload|
        locks += 1 if payload[:sql].match?(/corvid_cases.*FOR UPDATE/m)
      end
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        kase.activate!
        kase.begin_closure!
        kase.close!(reason: REASON)
      end
      assert_equal 3, locks, "each transition should re-read the row FOR UPDATE"
    end
  end

  # -- Predicates -------------------------------------------------------------

  test "lifecycle predicates reflect the current state" do
    with_tenant(TENANT) do
      predicates = {
        "intake" => :lifecycle_intake?,
        "active_followup" => :lifecycle_active_followup?,
        "closure" => :lifecycle_closure?,
        "closed" => :lifecycle_closed?
      }
      predicates.each_key do |state|
        kase = case_in(state)
        predicates.each do |other, predicate|
          assert_equal state == other, kase.public_send(predicate),
                       "#{predicate} in state #{state}"
        end
      end
    end
  end

  # -- can_transition_lifecycle_to? -------------------------------------------

  test "can_transition_lifecycle_to? follows the transition table" do
    with_tenant(TENANT) do
      table = {
        "intake" => %w[active_followup closed],
        "active_followup" => %w[closure closed],
        "closure" => %w[closed],
        "closed" => []
      }
      table.each do |from, allowed|
        kase = case_in(from)
        table.each_key do |to|
          assert_equal allowed.include?(to), kase.can_transition_lifecycle_to?(to),
                       "#{from} -> #{to}"
        end
      end
    end
  end

  test "can_transition_lifecycle_to? is false for unknown and nil states" do
    with_tenant(TENANT) do
      kase = create_case
      assert_equal false, kase.can_transition_lifecycle_to?("archived")
      assert_equal false, kase.can_transition_lifecycle_to?(nil)
    end
  end

  # -- status enum is untouched -----------------------------------------------

  test "lifecycle transitions do not change status" do
    with_tenant(TENANT) do
      kase = create_case
      assert_equal "active", kase.status

      kase.activate!
      assert_equal "active", Corvid::Case.find(kase.id).status
      kase.begin_closure!
      assert_equal "active", Corvid::Case.find(kase.id).status
      kase.close!(reason: REASON)
      assert_equal "active", Corvid::Case.find(kase.id).status
      assert_equal "active", kase.status
    end
  end

  test "close! leaves an inactive status inactive" do
    with_tenant(TENANT) do
      kase = create_case
      kase.update!(status: "inactive")
      kase.close!(reason: REASON)
      assert_equal "inactive", Corvid::Case.find(kase.id).status
    end
  end

  # -- Round 2: plain update! validates against the persisted state (M1) -------

  test "update! on a stale instance cannot reopen a case another instance closed" do
    with_tenant(TENANT) do
      kase = create_case
      stale = Corvid::Case.find(kase.id)
      travel_to(EARLIER) { kase.close!(reason: REASON) }

      assert_equal "intake", stale.lifecycle_status
      travel_to FROZEN_NOW do
        assert_raises(ActiveRecord::RecordInvalid) { stale.update!(lifecycle_status: "active_followup") }
      end
      persisted = Corvid::Case.find(kase.id)
      assert_equal "closed", persisted.lifecycle_status
      assert_equal EARLIER, persisted.closed_at
    end
  end

  test "close! with a reason on a stale instance succeeds when the persisted row is in closure" do
    with_tenant(TENANT) do
      kase = create_case
      stale = Corvid::Case.find(kase.id)
      kase.activate!
      kase.begin_closure!

      assert_equal "intake", stale.lifecycle_status
      stale.close!(reason: REASON)
      assert_equal "closed", Corvid::Case.find(kase.id).lifecycle_status
    end
  end

  test "update! on a stale instance cannot move a persisted closure row back to active_followup" do
    with_tenant(TENANT) do
      kase = create_case
      stale = Corvid::Case.find(kase.id)
      kase.activate!
      kase.begin_closure!

      assert_equal "intake", stale.lifecycle_status
      assert_raises(ActiveRecord::RecordInvalid) { stale.update!(lifecycle_status: "active_followup") }
      assert_equal "closure", Corvid::Case.find(kase.id).lifecycle_status
    end
  end

  # -- Round 2: a rejected bang transition leaves the instance clean (M2) ------

  test "a rejected activate! on a closed case leaves the same instance in the persisted state" do
    with_tenant(TENANT) do
      kase = case_in("closed")
      assert_raises(ActiveRecord::RecordInvalid) { kase.activate! }

      assert_equal "closed", kase.lifecycle_status
      assert kase.lifecycle_closed?
      assert_not kase.changed?, "unsaved changes left behind: #{kase.changed.inspect}"
      assert_equal false, kase.can_transition_lifecycle_to?("closure")

      kase.update!(notes_token: "tok_lc_after")
      persisted = Corvid::Case.find(kase.id)
      assert_equal "tok_lc_after", persisted.notes_token
      assert_equal "closed", persisted.lifecycle_status
    end
  end

  test "a rejected close! on a closed case keeps the original closed_at in memory" do
    with_tenant(TENANT) do
      kase = create_case
      travel_to(EARLIER) { kase.close!(reason: REASON) }

      travel_to FROZEN_NOW do
        assert_raises(ActiveRecord::RecordInvalid) { kase.close!(reason: REASON) }
      end
      assert_equal EARLIER, kase.closed_at
    end
  end

  test "after a rejected activate! a closure case can still close! on the same instance" do
    with_tenant(TENANT) do
      kase = case_in("closure")
      assert_raises(ActiveRecord::RecordInvalid) { kase.activate! }

      assert_equal true, kase.close!(reason: REASON)
      assert_equal "closed", Corvid::Case.find(kase.id).lifecycle_status
    end
  end

  test "a rejected bang transition raises with lifecycle_status errors on the record" do
    with_tenant(TENANT) do
      kase = case_in("closed")
      err = assert_raises(ActiveRecord::RecordInvalid) { kase.activate! }
      assert err.record.errors[:lifecycle_status].any?
    end
  end

  # -- Round 2: closing stamps closed_at (L4) ----------------------------------

  test "close! with a reason stamps closed_at with the current time when blank" do
    with_tenant(TENANT) do
      kase = create_case
      travel_to FROZEN_NOW do
        kase.close!(reason: REASON)
      end
      assert_equal FROZEN_NOW, Corvid::Case.find(kase.id).closed_at
    end
  end

  test "update! to closed with an explicit closed_at but no reason is refused and stamps nothing" do
    with_tenant(TENANT) do
      kase = create_case
      travel_to FROZEN_NOW do
        err = assert_raises(ActiveRecord::RecordInvalid) do
          kase.update!(lifecycle_status: "closed", closed_at: EARLIER)
        end
        assert err.record.errors[:closure_reason].any?
      end
      persisted = Corvid::Case.find(kase.id)
      assert_equal "intake", persisted.lifecycle_status
      assert_nil persisted.closed_at
    end
  end

  # -- Round 2: can_transition_lifecycle_to? normalizes symbols (L7) -----------

  test "can_transition_lifecycle_to? accepts symbols" do
    with_tenant(TENANT) do
      kase = create_case
      assert_equal true, kase.can_transition_lifecycle_to?(:closed)
      assert_equal false, kase.can_transition_lifecycle_to?(:archived)
    end
  end

  # -- closure reason ---------------------------------------------------------
  #
  # Owner decision on #507: closing requires a reason. No column holds it yet,
  # so the fail-closed reading is that a close without a non-blank reason is
  # refused and the row is unchanged.

  BLANK_REASONS = { "nil" => nil, "empty" => "", "whitespace" => "   " }.freeze
  OPEN_STATES = %w[intake active_followup closure].freeze

  OPEN_STATES.each do |from|
    BLANK_REASONS.each do |label, blank|
      test "close! with a #{label} reason from #{from} is refused and leaves the row and instance unchanged" do
        with_tenant(TENANT) do
          kase = case_in(from)
          closed_at_before = kase.closed_at
          assert_nil closed_at_before

          err = travel_to FROZEN_NOW do
            assert_raises(ActiveRecord::RecordInvalid) { kase.close!(reason: blank) }
          end
          assert err.record.errors[:closure_reason].any?,
                 "expected a closure_reason error, got #{err.record.errors.full_messages.inspect}"

          persisted = Corvid::Case.find(kase.id)
          assert_equal from, persisted.lifecycle_status
          assert_nil persisted.closed_at
          assert_not kase.changed?, "unsaved changes left behind: #{kase.changed.inspect}"
          assert_equal from, kase.lifecycle_status
          assert_nil kase.closed_at
        end
      end
    end

    test "close! with no reason keyword from #{from} raises ArgumentError and changes nothing" do
      with_tenant(TENANT) do
        kase = case_in(from)

        assert_raises(ArgumentError) { kase.close! }

        persisted = Corvid::Case.find(kase.id)
        assert_equal from, persisted.lifecycle_status
        assert_nil persisted.closed_at
        assert_equal from, kase.lifecycle_status
        assert_not kase.changed?, "unsaved changes left behind: #{kase.changed.inspect}"
      end
    end

    test "update(lifecycle_status: closed) without a reason from #{from} returns false and leaves the row unchanged" do
      with_tenant(TENANT) do
        kase = case_in(from)

        assert_equal false, kase.update(lifecycle_status: "closed")
        assert kase.errors[:closure_reason].any?,
               "expected a closure_reason error, got #{kase.errors.full_messages.inspect}"

        persisted = Corvid::Case.find(kase.id)
        assert_equal from, persisted.lifecycle_status
        assert_nil persisted.closed_at
      end
    end

    test "update!(lifecycle_status: closed) without a reason from #{from} raises and leaves the row unchanged" do
      with_tenant(TENANT) do
        kase = case_in(from)

        err = assert_raises(ActiveRecord::RecordInvalid) { kase.update!(lifecycle_status: "closed") }
        assert err.record.errors[:closure_reason].any?,
               "expected a closure_reason error, got #{err.record.errors.full_messages.inspect}"

        persisted = Corvid::Case.find(kase.id)
        assert_equal from, persisted.lifecycle_status
        assert_nil persisted.closed_at
      end
    end
  end

  BLANK_REASONS.each do |label, blank|
    test "close! with a #{label} reason on an already closed case raises and leaves the row unchanged" do
      with_tenant(TENANT) do
        kase = create_case
        kase.update_columns(lifecycle_status: "closed", closed_at: EARLIER)
        kase.reload

        travel_to FROZEN_NOW do
          assert_raises(ActiveRecord::RecordInvalid) { kase.close!(reason: blank) }
        end
        persisted = Corvid::Case.find(kase.id)
        assert_equal "closed", persisted.lifecycle_status
        assert_equal EARLIER, persisted.closed_at
      end
    end
  end

  test "activate! needs no reason and adds no closure_reason error" do
    with_tenant(TENANT) do
      kase = create_case
      assert_equal true, kase.activate!
      assert_empty kase.errors[:closure_reason]
      assert_equal "active_followup", Corvid::Case.find(kase.id).lifecycle_status
    end
  end

  test "begin_closure! needs no reason and adds no closure_reason error" do
    with_tenant(TENANT) do
      kase = case_in("active_followup")
      assert_equal true, kase.begin_closure!
      assert_empty kase.errors[:closure_reason]
      assert_equal "closure", Corvid::Case.find(kase.id).lifecycle_status
    end
  end

  test "non-closing updates of lifecycle_status need no reason" do
    with_tenant(TENANT) do
      kase = create_case
      assert kase.update(lifecycle_status: "active_followup"), kase.errors.full_messages.to_sentence
      assert kase.update(lifecycle_status: "closure"), kase.errors.full_messages.to_sentence
      assert_equal "closure", Corvid::Case.find(kase.id).lifecycle_status
    end
  end

  # A reason must be a String with at least one visible character. Anything
  # else carries no content and is refused.
  CONTENTLESS_REASONS = {
    "zero-width space" => "\u200B",
    "byte order mark" => "\uFEFF",
    "no-break space and space" => "\u00A0 ",
    "integer 0" => 0,
    "true" => true,
    "symbol :closed" => :closed,
    "array of a string" => [ "Synthetic" ],
    "plain object" => Object.new
  }.freeze

  OPEN_STATES.each do |from|
    CONTENTLESS_REASONS.each do |label, reason|
      test "close! with a #{label} reason from #{from} is refused and leaves the row and instance unchanged" do
        with_tenant(TENANT) do
          kase = case_in(from)

          err = travel_to FROZEN_NOW do
            assert_raises(ActiveRecord::RecordInvalid) { kase.close!(reason: reason) }
          end
          assert err.record.errors[:closure_reason].any?,
                 "expected a closure_reason error, got #{err.record.errors.full_messages.inspect}"

          persisted = Corvid::Case.find(kase.id)
          assert_equal from, persisted.lifecycle_status
          assert_nil persisted.closed_at
          assert_not kase.changed?, "unsaved changes left behind: #{kase.changed.inspect}"
          assert_equal from, kase.lifecycle_status
          assert_nil kase.closed_at
        end
      end
    end
  end

  # -- custom validation contexts ----------------------------------------------
  #
  # A host may save with its own validation context. The lifecycle rules must
  # hold under any context, not only :create and :update.

  test "save(context: :host_review) cannot close an open case without a reason" do
    with_tenant(TENANT) do
      kase = create_case
      kase.lifecycle_status = "closed"

      assert_equal false, kase.save(context: :host_review)
      assert kase.errors[:closure_reason].any?,
             "expected a closure_reason error, got #{kase.errors.full_messages.inspect}"

      persisted = Corvid::Case.find(kase.id)
      assert_equal "intake", persisted.lifecycle_status
      assert_nil persisted.closed_at
    end
  end

  test "save(context: :host_review) cannot take an illegal edge out of closed" do
    with_tenant(TENANT) do
      kase = case_in("closed")
      kase.lifecycle_status = "intake"

      assert_equal false, kase.save(context: :host_review)
      assert kase.errors[:lifecycle_status].any?,
             "expected a lifecycle_status error, got #{kase.errors.full_messages.inspect}"
      assert_equal "closed", Corvid::Case.find(kase.id).lifecycle_status
    end
  end

  test "save(context: :host_review) cannot create a case directly in closed" do
    with_tenant(TENANT) do
      kase = Corvid::Case.new(
        patient_identifier: "pt_lc_ctx_new", facility_identifier: "fac_test", lifecycle_status: "closed"
      )

      assert_equal false, kase.save(context: :host_review)
      assert_not kase.persisted?
      assert kase.errors[:lifecycle_status].any?,
             "expected a lifecycle_status error, got #{kase.errors.full_messages.inspect}"
      assert_equal 0, Corvid::Case.where(patient_identifier: "pt_lc_ctx_new").count
    end
  end

  test "valid?(:host_review) is false for a case set to closed without a reason" do
    with_tenant(TENANT) do
      kase = create_case
      kase.lifecycle_status = "closed"

      assert_equal false, kase.valid?(:host_review)
      assert kase.errors[:closure_reason].any?,
             "expected a closure_reason error, got #{kase.errors.full_messages.inspect}"
    end
  end

  private

  def create_case
    create_case_record(patient_identifier: "pt_lc_#{SecureRandom.hex(4)}", facility_identifier: "fac_test")
  end

  # Places a row in +state+ the way a legacy row would be: bypassing
  # validations and callbacks, so setup does not depend on the machine.
  def case_in(state)
    kase = create_case
    kase.update_columns(lifecycle_status: state) unless state == "intake"
    kase.reload
  end
end
