# frozen_string_literal: true

require "test_helper"

# Issue #904: a care team can include a community health representative (CHR).
# A CHR is a non-clinician, community-based team member. Recognising the role
# must never confer a clinician status or a clinician-only permission, and a
# missing or unrecognised role fails closed as could-not-determine.
class Corvid::CareTeamMemberChrTest < ActiveSupport::TestCase
  TENANT = "tnt_chr_a"
  OTHER_TENANT = "tnt_chr_b"
  CHR = "community_health_representative"

  NEAR_MISSES = [
    "CHR",
    "chr",
    "Community Health Representative",
    " community_health_representative",
    nil,
    "PCP"
  ].freeze

  def build_team(name = "Team CHR")
    Corvid::CareTeam.create!(name: name, facility_identifier: "fac_chr_a")
  end

  def unsaved_member(role)
    Corvid::CareTeamMember.new(role: role, practitioner_identifier: "pr_chr_001")
  end

  # --- role constant and predicates -----------------------------------------

  test "COMMUNITY_HEALTH_REPRESENTATIVE is the frozen string community_health_representative" do
    assert_equal CHR, Corvid::CareTeamMember::COMMUNITY_HEALTH_REPRESENTATIVE
    assert Corvid::CareTeamMember::COMMUNITY_HEALTH_REPRESENTATIVE.frozen?
  end

  test "community_health_representative? is true for the exact CHR role" do
    assert unsaved_member(CHR).community_health_representative?
  end

  test "community_health_representative? is false for near-misses and other roles" do
    NEAR_MISSES.each do |role|
      refute unsaved_member(role).community_health_representative?,
        "expected role #{role.inspect} not to be recognised as a CHR"
    end
  end

  test "community_based? is true for a CHR member" do
    assert unsaved_member(CHR).community_based?
  end

  test "community_based? is false for every other role" do
    (NEAR_MISSES + [ "Care Manager", "" ]).each do |role|
      refute unsaved_member(role).community_based?,
        "expected role #{role.inspect} not to be community-based"
    end
  end

  # --- clinician determination ----------------------------------------------

  test "a CHR is determined not to be a clinician" do
    det = unsaved_member(CHR).clinician_determination

    assert_instance_of Corvid::CareTeamMember::ClinicianDetermination, det
    assert_kind_of Data, det
    assert_equal :not_clinician, det.outcome
    assert_equal :community_health_representative, det.reason
    assert det.determined_not_clinician?
    refute det.undetermined?
  end

  test "a missing role is could-not-determine with reason missing_role" do
    [ nil, "", "   ", "\t\n" ].each do |role|
      det = unsaved_member(role).clinician_determination

      assert_instance_of Corvid::CareTeamMember::ClinicianDetermination, det
      assert_equal :undetermined, det.outcome, "role #{role.inspect}"
      assert_equal :missing_role, det.reason, "role #{role.inspect}"
      assert det.undetermined?
      refute det.determined_not_clinician?
    end
  end

  test "an unclassified role is could-not-determine with reason role_not_classified" do
    [ "PCP", "Care Manager", "CHR", "chr", "Community Health Representative" ].each do |role|
      det = unsaved_member(role).clinician_determination

      assert_equal :undetermined, det.outcome, "role #{role.inspect}"
      assert_equal :role_not_classified, det.reason, "role #{role.inspect}"
      assert det.undetermined?
      refute det.determined_not_clinician?
    end
  end

  test "corvid never determines a member to be a clinician" do
    roles = [ CHR, nil, "", "   ", "PCP", "Care Manager", "CHR", "Physician", "clinician" ]
    roles.each do |role|
      det = unsaved_member(role).clinician_determination

      refute_equal :clinician, det.outcome, "role #{role.inspect} must not yield :clinician"
      refute det.respond_to?(:clinician?),
        "ClinicianDetermination must not offer a clinician? predicate"
    end
  end

  test "a whitespace-only role is rejected on save like a nil role" do
    with_tenant(TENANT) do
      team = build_team
      [ nil, "   " ].each do |role|
        err = assert_raises(ActiveRecord::RecordInvalid) do
          team.care_team_members.create!(practitioner_identifier: "pr_chr_002", role: role)
        end
        assert_match(/Role/, err.message)
      end
    end
  end

  # --- no clinician access path (regression guards) ---------------------------

  test "a CHR member exposes no host authorization interface" do
    with_tenant(TENANT) do
      member = build_team.add_community_health_representative!(practitioner_identifier: "pr_chr_003")

      refute member.respond_to?(:corvid_can?)
    end
  end

  test "a CHR member is never permitted any corvid capability" do
    with_tenant(TENANT) do
      member = build_team.add_community_health_representative!(practitioner_identifier: "pr_chr_004")

      Corvid::Permissions::CAPABILITIES.each do |cap|
        decision = Corvid::Permissions.decide(member, cap)
        refute decision.permitted?, "CHR member must not be permitted #{cap}"
        assert_equal :undetermined, decision.outcome, cap.to_s
        assert_equal :interface_not_implemented, decision.reason, cap.to_s
      end
    end
  end
end

class Corvid::CareTeamChrTest < ActiveSupport::TestCase
  TENANT = "tnt_chr_a"
  OTHER_TENANT = "tnt_chr_b"
  CHR = "community_health_representative"

  def build_team(name = "Team CHR")
    Corvid::CareTeam.create!(name: name, facility_identifier: "fac_chr_a")
  end

  test "add_community_health_representative! creates a non-lead CHR member and returns it" do
    with_tenant(TENANT) do
      team = build_team
      start = Date.current - 10
      finish = Date.current + 90

      member = team.add_community_health_representative!(
        practitioner_identifier: "pr_chr_010", start_date: start, end_date: finish
      )

      assert_instance_of Corvid::CareTeamMember, member
      assert member.persisted?
      assert_equal CHR, member.role
      assert_equal false, member.lead
      assert_equal "pr_chr_010", member.practitioner_identifier
      assert_equal start, member.start_date
      assert_equal finish, member.end_date
      assert_equal team.id, member.care_team_id
      assert member.community_health_representative?
    end
  end

  test "add_community_health_representative! defaults dates to nil" do
    with_tenant(TENANT) do
      member = build_team.add_community_health_representative!(practitioner_identifier: "pr_chr_011")

      assert_nil member.start_date
      assert_nil member.end_date
      assert_equal false, member.lead
    end
  end

  test "add_community_health_representative! does not demote an existing lead" do
    with_tenant(TENANT) do
      team = build_team
      team.add_member!(role: "Care Manager", practitioner_identifier: "pr_chr_012", lead: true)
      team.add_community_health_representative!(practitioner_identifier: "pr_chr_013")

      assert_equal "pr_chr_012", team.lead_member.practitioner_identifier
    end
  end

  test "community_health_representatives returns only this team's active CHRs" do
    other_tenant_member_id = with_tenant(OTHER_TENANT) do
      other = Corvid::CareTeam.create!(name: "Team CHR B", facility_identifier: "fac_chr_b")
      other.add_community_health_representative!(practitioner_identifier: "pr_chr_099").id
    end

    with_tenant(TENANT) do
      team = build_team
      active_chr = team.add_community_health_representative!(practitioner_identifier: "pr_chr_020")
      future_end_chr = team.add_community_health_representative!(
        practitioner_identifier: "pr_chr_021", end_date: Date.current + 5
      )
      team.add_community_health_representative!(
        practitioner_identifier: "pr_chr_022", end_date: Date.current - 1
      )
      team.add_member!(role: "PCP", practitioner_identifier: "pr_chr_023")
      team.add_member!(role: "CHR", practitioner_identifier: "pr_chr_024")

      sibling = build_team("Team CHR Sibling")
      sibling_chr = sibling.add_community_health_representative!(practitioner_identifier: "pr_chr_025")

      result = team.community_health_representatives

      assert_equal [ active_chr.id, future_end_chr.id ].sort, result.map(&:id).sort
      refute_includes result.map(&:id), sibling_chr.id
      refute_includes result.map(&:id), other_tenant_member_id
      assert result.all?(&:community_health_representative?)
      assert result.all?(&:active?)
    end
  end

  test "community_health_representatives is empty when the team has none" do
    with_tenant(TENANT) do
      team = build_team
      team.add_member!(role: "PCP", practitioner_identifier: "pr_chr_030")

      assert_empty team.community_health_representatives.to_a
    end
  end

  # --- fail-closed tenant binding (issue #904, round 2) -----------------------
  # CareTeamMember has no tenant column, so a team instance loaded under one
  # tenant must not hand its members to a caller in another tenant, or to a
  # caller with no tenant context at all.

  def team_with_chrs_in_tenant_a
    with_tenant(TENANT) do
      team = build_team("Team CHR Tenant Bound")
      chr_ids = [
        team.add_community_health_representative!(practitioner_identifier: "pr_chr_050").id,
        team.add_community_health_representative!(practitioner_identifier: "pr_chr_051").id
      ]
      [ team, chr_ids ]
    end
  end

  def member_count(team)
    with_tenant(TENANT) { Corvid::CareTeamMember.where(care_team_id: team.id).count }
  end

  test "community_health_representatives with no tenant context raises MissingTenantContextError" do
    team, _chr_ids = team_with_chrs_in_tenant_a
    assert_nil Corvid::TenantContext.current_tenant_identifier

    assert_raises(Corvid::MissingTenantContextError) do
      team.community_health_representatives.to_a
    end
  end

  test "community_health_representatives under another tenant raises CrossTenantAccessError" do
    team, _chr_ids = team_with_chrs_in_tenant_a

    with_tenant(OTHER_TENANT) do
      assert_raises(Corvid::CrossTenantAccessError) do
        team.community_health_representatives.to_a
      end
    end
  end

  test "add_community_health_representative! under another tenant raises CrossTenantAccessError and creates no member" do
    team, _chr_ids = team_with_chrs_in_tenant_a
    before = member_count(team)

    with_tenant(OTHER_TENANT) do
      assert_raises(Corvid::CrossTenantAccessError) do
        team.add_community_health_representative!(practitioner_identifier: "pr_chr_052")
      end
    end

    assert_equal before, member_count(team)
  end

  test "add_community_health_representative! with no tenant context raises MissingTenantContextError and creates no member" do
    team, _chr_ids = team_with_chrs_in_tenant_a
    before = member_count(team)
    assert_nil Corvid::TenantContext.current_tenant_identifier

    assert_raises(Corvid::MissingTenantContextError) do
      team.add_community_health_representative!(practitioner_identifier: "pr_chr_053")
    end

    assert_equal before, member_count(team)
  end

  test "an unsaved tenant_identifier change does not expose the persisted team's CHRs" do
    team, chr_ids = team_with_chrs_in_tenant_a
    team.tenant_identifier = OTHER_TENANT

    returned_ids = with_tenant(OTHER_TENANT) do
      team.community_health_representatives.to_a.map(&:id)
    rescue Corvid::CrossTenantAccessError
      []
    end

    chr_ids.each do |id|
      refute_includes returned_ids, id,
        "a tnt_chr_a CHR must not be returned through an in-memory tenant change"
    end
  end

  # --- start_date bound ------------------------------------------------------

  test "community_health_representatives excludes a CHR whose start_date is in the future" do
    with_tenant(TENANT) do
      team = build_team
      future_chr = team.add_community_health_representative!(
        practitioner_identifier: "pr_chr_060", start_date: Date.current + 30
      )
      today_chr = team.add_community_health_representative!(
        practitioner_identifier: "pr_chr_061", start_date: Date.current
      )
      past_chr = team.add_community_health_representative!(
        practitioner_identifier: "pr_chr_062", start_date: Date.current - 30
      )
      undated_chr = team.add_community_health_representative!(practitioner_identifier: "pr_chr_063")

      result_ids = team.community_health_representatives.map(&:id)

      refute_includes result_ids, future_chr.id, "a CHR who has not started yet must not be listed"
      assert_equal [ today_chr.id, past_chr.id, undated_chr.id ].sort, result_ids.sort
    end
  end

  test "to_fhir lists a CHR participant with the role text only" do
    with_tenant(TENANT) do
      team = build_team
      team.add_community_health_representative!(practitioner_identifier: "pr_chr_040")

      fhir = team.to_fhir
      participant = fhir[:participant].find do |p|
        p[:member][:reference] == "Practitioner/pr_chr_040"
      end

      refute_nil participant, "expected the CHR to be listed as a participant"
      assert_equal [ { text: CHR } ], participant[:role]
    end
  end

  # --- stale instance (review thread) ----------------------------------------
  # The guard must read the persisted row, not the instance's last-loaded
  # tenant. "Another instance" is simulated with writes that bypass the stale
  # instance, which stays loaded under TENANT throughout.

  def resave_team_under_other_tenant(team)
    Corvid::CareTeam.unscoped.where(id: team.id).update_all(tenant_identifier: OTHER_TENANT)
  end

  # corvid_care_team_members has a foreign key to corvid_care_teams, so the
  # team's members go first.
  def delete_team_row(team)
    Corvid::CareTeamMember.where(care_team_id: team.id).delete_all
    Corvid::CareTeam.unscoped.where(id: team.id).delete_all
  end

  def raw_member_count(team_id)
    Corvid::CareTeamMember.where(care_team_id: team_id).count
  end

  test "stale instance: add_community_health_representative! refuses a team re-saved under another tenant and creates no member" do
    team, _chr_ids = team_with_chrs_in_tenant_a
    resave_team_under_other_tenant(team)
    assert_equal TENANT, team.tenant_identifier_in_database, "precondition: the instance is stale"
    before = raw_member_count(team.id)

    with_tenant(TENANT) do
      assert_raises(Corvid::CrossTenantAccessError) do
        team.add_community_health_representative!(practitioner_identifier: "pr_chr_070")
      end
    end

    assert_equal before, raw_member_count(team.id)
  end

  test "stale instance: community_health_representatives refuses a team re-saved under another tenant" do
    team, _chr_ids = team_with_chrs_in_tenant_a
    resave_team_under_other_tenant(team)

    with_tenant(TENANT) do
      assert_raises(Corvid::CrossTenantAccessError) do
        team.community_health_representatives.to_a
      end
    end
  end

  test "stale instance: add_community_health_representative! refuses a deleted team with CrossTenantAccessError and creates no member" do
    team, _chr_ids = team_with_chrs_in_tenant_a
    delete_team_row(team)
    assert_equal 0, raw_member_count(team.id)

    with_tenant(TENANT) do
      assert_raises(Corvid::CrossTenantAccessError) do
        team.add_community_health_representative!(practitioner_identifier: "pr_chr_071")
      end
    end

    assert_equal 0, raw_member_count(team.id)
  end

  test "stale instance: community_health_representatives refuses a deleted team with CrossTenantAccessError" do
    team, _chr_ids = team_with_chrs_in_tenant_a
    delete_team_row(team)

    with_tenant(TENANT) do
      assert_raises(Corvid::CrossTenantAccessError) do
        team.community_health_representatives.to_a
      end
    end
  end

  # A write from another process never clears this connection's query cache.
  # It is simulated with a raw PG write on the same connection, which
  # ActiveRecord does not see and so does not clear the cache for.
  test "stale instance: the guard bypasses the query cache" do
    team, _chr_ids = team_with_chrs_in_tenant_a
    before = raw_member_count(team.id)

    with_tenant(TENANT) do
      ActiveRecord::Base.cache do
        assert_equal TENANT, Corvid::CareTeam.unscoped.where(id: team.id).pick(:tenant_identifier)

        Corvid::CareTeam.connection.raw_connection.exec_params(
          "UPDATE corvid_care_teams SET tenant_identifier = $1 WHERE id = $2",
          [ OTHER_TENANT, team.id ]
        )
        assert_equal TENANT, Corvid::CareTeam.unscoped.where(id: team.id).pick(:tenant_identifier),
          "precondition: the query cache still holds the old tenant"

        assert_raises(Corvid::CrossTenantAccessError) do
          team.add_community_health_representative!(practitioner_identifier: "pr_chr_072")
        end
        assert_raises(Corvid::CrossTenantAccessError) do
          team.community_health_representatives.to_a
        end
      end
    end

    assert_equal before, raw_member_count(team.id)
  end

  # Read path alone: no add-path call runs first, so no rolled-back savepoint
  # clears the query cache before community_health_representatives is asked.
  test "stale instance: community_health_representatives alone bypasses a warmed query cache" do
    team, _chr_ids = team_with_chrs_in_tenant_a

    with_tenant(TENANT) do
      ActiveRecord::Base.cache do
        assert_equal TENANT, Corvid::CareTeam.unscoped.where(id: team.id).pick(:tenant_identifier)

        Corvid::CareTeam.connection.raw_connection.exec_params(
          "UPDATE corvid_care_teams SET tenant_identifier = $1 WHERE id = $2",
          [ OTHER_TENANT, team.id ]
        )
        assert_equal TENANT, Corvid::CareTeam.unscoped.where(id: team.id).pick(:tenant_identifier),
          "precondition: the query cache still holds the old tenant"

        assert_raises(Corvid::CrossTenantAccessError) do
          team.community_health_representatives.to_a
        end
      end
    end
  end

  test "fresh instance: add_community_health_representative! and community_health_representatives still work" do
    team, chr_ids = team_with_chrs_in_tenant_a

    with_tenant(TENANT) do
      fresh = Corvid::CareTeam.find(team.id)
      added = fresh.add_community_health_representative!(practitioner_identifier: "pr_chr_073")

      assert added.persisted?
      assert_equal (chr_ids + [ added.id ]).sort, fresh.community_health_representatives.map(&:id).sort
    end
  end
end
