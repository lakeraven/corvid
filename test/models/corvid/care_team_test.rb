# frozen_string_literal: true

require "test_helper"

class Corvid::CareTeamTest < ActiveSupport::TestCase
  TENANT = "tnt_ct_test"

  test "add_member! demotes any prior lead when adding a new lead" do
    with_tenant(TENANT) do
      team = Corvid::CareTeam.create!(name: "Team A", facility_identifier: "fac_a")
      team.add_member!(role: "Lead 1", practitioner_identifier: "pr_001", lead: true)
      team.add_member!(role: "Lead 2", practitioner_identifier: "pr_002", lead: true)

      leads = team.care_team_members.where(lead: true).pluck(:practitioner_identifier)
      assert_equal [ "pr_002" ], leads,
        "expected previous lead to be demoted when a new lead is added"
      assert_equal 2, team.care_team_members.count,
        "previous lead should remain a member, just not the lead"
    end
  end

  test "add_member! with lead: false preserves existing lead" do
    with_tenant(TENANT) do
      team = Corvid::CareTeam.create!(name: "Team B", facility_identifier: "fac_a")
      team.add_member!(role: "Lead", practitioner_identifier: "pr_001", lead: true)
      team.add_member!(role: "Member", practitioner_identifier: "pr_002", lead: false)

      assert_equal "pr_001", team.lead_member.practitioner_identifier
    end
  end

  test "remove_member! removes the row for that practitioner" do
    with_tenant(TENANT) do
      team = Corvid::CareTeam.create!(name: "Team C", facility_identifier: "fac_a")
      team.add_member!(role: "PCP", practitioner_identifier: "pr_001")
      team.add_member!(role: "Care Manager", practitioner_identifier: "pr_002")

      team.remove_member!("pr_001")
      remaining = team.care_team_members.pluck(:practitioner_identifier)
      assert_equal [ "pr_002" ], remaining
    end
  end

  test "active_members excludes members with past end_date" do
    with_tenant(TENANT) do
      team = Corvid::CareTeam.create!(name: "Team D", facility_identifier: "fac_a")
      team.add_member!(role: "Active", practitioner_identifier: "pr_a")
      team.add_member!(role: "Past", practitioner_identifier: "pr_b",
        end_date: Date.current - 30)

      actives = team.active_members.pluck(:practitioner_identifier)
      assert_equal [ "pr_a" ], actives
    end
  end

  test "active_teams scope only includes status=active" do
    with_tenant(TENANT) do
      Corvid::CareTeam.create!(name: "Active", facility_identifier: "fac_a", status: "active")
      Corvid::CareTeam.create!(name: "Inactive", facility_identifier: "fac_a", status: "inactive")

      names = Corvid::CareTeam.active_teams.pluck(:name)
      assert_includes names, "Active"
      refute_includes names, "Inactive"
    end
  end

  test "to_fhir emits a CareTeam resource with participant entries" do
    with_tenant(TENANT) do
      team = Corvid::CareTeam.create!(name: "FHIR Team", facility_identifier: "fac_a")
      team.add_member!(role: "PCP", practitioner_identifier: "pr_001")
      team.add_member!(role: "Care Manager", practitioner_identifier: "pr_002")

      fhir = team.to_fhir
      assert_equal "CareTeam", fhir[:resourceType]
      assert_equal "FHIR Team", fhir[:name]
      assert_equal "active", fhir[:status]
      assert_equal 2, fhir[:participant].size
      assert_equal "Organization/fac_a", fhir[:managingOrganization][0][:reference]
    end
  end

  test "to_fhir omits inactive members from participant list" do
    with_tenant(TENANT) do
      team = Corvid::CareTeam.create!(name: "Team E", facility_identifier: "fac_a")
      team.add_member!(role: "Active", practitioner_identifier: "pr_a")
      team.add_member!(role: "Former", practitioner_identifier: "pr_b",
        end_date: Date.current - 1)

      participants = team.to_fhir[:participant].map { |p| p[:member][:reference] }
      assert_equal [ "Practitioner/pr_a" ], participants
    end
  end

  test "for_patient returns nil when adapter care team is unknown" do
    adapter = Minitest::Mock.new
    adapter.expect(:get_care_team, nil, [ "pt_test_001" ])

    with_tenant(TENANT) do
      Corvid.configure { |c| c.adapter = adapter }

      assert_nil Corvid::CareTeam.for_patient("pt_test_001"),
                 "nil from get_care_team means unknown; must not coerce to []"
    end

    adapter.verify
  end

  # -- for_patient(adapter:) injection (#264) --------------------------------

  class RecordingCareTeamAdapter
    attr_reader :calls

    def initialize(return_value)
      @return_value = return_value
      @calls = []
    end

    def get_care_team(patient_identifier)
      @calls << patient_identifier
      @return_value
    end
  end

  test "for_patient(adapter:) routes get_care_team through the injected adapter" do
    member = Corvid::CareTeamMemberReference.new(
      practitioner_identifier: "pr_ct_inj", role: "PCP", name: "SYN,MEMBER", status: "active"
    )
    injected = RecordingCareTeamAdapter.new([ member ])
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TENANT) do
        result = Corvid::CareTeam.for_patient("pt_ct_inj_001", adapter: injected)
        assert_equal [ member ], result
        assert_equal [ "pt_ct_inj_001" ], injected.calls
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  test "for_patient without adapter kwarg uses Corvid.adapter global" do
    member = Corvid::CareTeamMemberReference.new(
      practitioner_identifier: "pr_ct_global", role: "Lead", name: "SYN,LEAD", status: "active"
    )
    global = Minitest::Mock.new
    global.expect(:get_care_team, [ member ], [ "pt_ct_global_001" ])
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = global }

      with_tenant(TENANT) do
        result = Corvid::CareTeam.for_patient("pt_ct_global_001")
        assert_equal [ member ], result
      end

      global.verify
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  test "for_patient(adapter:) returns nil when injected adapter returns nil" do
    injected = RecordingCareTeamAdapter.new(nil)
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TENANT) do
        assert_nil Corvid::CareTeam.for_patient("pt_ct_nil", adapter: injected),
                   "nil from get_care_team means unknown; must not coerce to []"
        assert_equal [ "pt_ct_nil" ], injected.calls
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  test "for_patient(adapter:) returns empty array when injected adapter returns []" do
    injected = RecordingCareTeamAdapter.new([])
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TENANT) do
        result = Corvid::CareTeam.for_patient("pt_ct_empty", adapter: injected)
        assert_equal [], result
        assert_equal [ "pt_ct_empty" ], injected.calls
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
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
