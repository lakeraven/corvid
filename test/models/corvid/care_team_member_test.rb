# frozen_string_literal: true

require "test_helper"

class Corvid::CareTeamMemberTest < ActiveSupport::TestCase
  TENANT = "tnt_ctm_test"

  def build_team
    Corvid::CareTeam.create!(name: "Team", facility_identifier: "fac_a")
  end

  test "active? is true when end_date is nil" do
    with_tenant(TENANT) do
      member = build_team.add_member!(role: "PCP", practitioner_identifier: "pr_a")
      assert member.active?
      refute member.inactive?
    end
  end

  test "active? is true when end_date is today or in the future" do
    with_tenant(TENANT) do
      team = build_team
      today = team.add_member!(role: "PCP", practitioner_identifier: "pr_a",
        end_date: Date.current)
      future = team.add_member!(role: "Consultant", practitioner_identifier: "pr_b",
        end_date: Date.current + 30)
      assert today.active?
      assert future.active?
    end
  end

  test "active? is false when end_date is in the past" do
    with_tenant(TENANT) do
      member = build_team.add_member!(role: "Former", practitioner_identifier: "pr_x",
        end_date: Date.current - 1)
      refute member.active?
      assert member.inactive?
    end
  end

  test "role is required" do
    with_tenant(TENANT) do
      team = build_team
      err = assert_raises(ActiveRecord::RecordInvalid) do
        team.care_team_members.create!(practitioner_identifier: "pr_x", role: nil)
      end
      assert_match(/Role/, err.message)
    end
  end

  # -- practitioner(adapter:) injection (#264) -------------------------------

  class RecordingPractitionerAdapter
    attr_reader :calls

    def initialize(return_value)
      @return_value = return_value
      @calls = []
    end

    def find_practitioner(identifier)
      @calls << identifier
      @return_value
    end
  end

  test "practitioner(adapter:) routes find_practitioner through the injected adapter" do
    pr_ref = Corvid::PractitionerReference.new(
      identifier: "pr_ctm_inj", display_name: "SYN,PRACTITIONER", npi: nil, specialty: nil
    )
    injected = RecordingPractitionerAdapter.new(pr_ref)
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TENANT) do
        member = build_team.add_member!(role: "PCP", practitioner_identifier: "pr_ctm_inj")

        assert_equal pr_ref, member.practitioner(adapter: injected)
        assert_equal [ "pr_ctm_inj" ], injected.calls
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  test "practitioner without adapter kwarg uses Corvid.adapter global" do
    Corvid.adapter.add_practitioner(
      "pr_ctm_global", display_name: "SYN,GLOBAL PR", npi: nil, specialty: nil
    )
    with_tenant(TENANT) do
      member = build_team.add_member!(role: "PCP", practitioner_identifier: "pr_ctm_global")

      result = member.practitioner
      assert_instance_of Corvid::PractitionerReference, result
      assert_equal "pr_ctm_global", result.identifier
    end
  end

  def poison_global_adapter
    Object.new.tap do |o|
      def o.method_missing(name, *_a, **_kw)
        raise Minitest::Assertion, "Corvid.adapter (the global) was used unexpectedly: ##{name}"
      end

      def o.respond_to_missing?(_n, _p = false)
        true
      end
    end
  end
end
