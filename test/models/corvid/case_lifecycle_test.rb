# frozen_string_literal: true

require "test_helper"

# Issue #507: lifecycle_status is an enforced machine, not just an
# inclusion-validated string.
#
#   intake          -> active_followup | closed
#   active_followup -> closure | closed
#   closure         -> closed
#   closed          -> (terminal)
class Corvid::CaseLifecycleTest < ActiveSupport::TestCase
  TENANT = "tnt_lc_test"
  FROZEN_NOW = Time.utc(2026, 5, 4, 15, 30, 0)
  EARLIER = Time.utc(2026, 1, 2, 9, 0, 0)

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
    %w[intake closed],
    %w[active_followup closure],
    %w[active_followup closed],
    %w[closure closed]
  ].each do |from, to|
    test "update! #{from} -> #{to} succeeds" do
      with_tenant(TENANT) do
        kase = case_in(from)
        kase.update!(lifecycle_status: to)
        assert_equal to, kase.reload.lifecycle_status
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
          assert_equal true, kase.close!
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
      travel_to(EARLIER) { kase.close! }

      travel_to FROZEN_NOW do
        assert_raises(ActiveRecord::RecordInvalid) { kase.close! }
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
      travel_to(EARLIER) { kase.close! }

      assert_equal "intake", stale.lifecycle_status
      travel_to FROZEN_NOW do
        assert_raises(ActiveRecord::RecordInvalid) { stale.close! }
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
        kase.close!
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
      kase.close!
      assert_equal "active", Corvid::Case.find(kase.id).status
      assert_equal "active", kase.status
    end
  end

  test "close! leaves an inactive status inactive" do
    with_tenant(TENANT) do
      kase = create_case
      kase.update!(status: "inactive")
      kase.close!
      assert_equal "inactive", Corvid::Case.find(kase.id).status
    end
  end

  private

  def create_case
    Corvid::Case.create!(
      patient_identifier: "pt_lc_#{SecureRandom.hex(4)}",
      facility_identifier: "fac_test"
    )
  end

  # Places a row in +state+ the way a legacy row would be: bypassing
  # validations and callbacks, so setup does not depend on the machine.
  def case_in(state)
    kase = create_case
    kase.update_columns(lifecycle_status: state) unless state == "intake"
    kase.reload
  end
end
