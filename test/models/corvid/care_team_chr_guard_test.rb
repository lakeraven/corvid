# frozen_string_literal: true

require "test_helper"

# Issue #904: the CHR guard on Corvid::CareTeam reads the persisted row fresh
# and fails closed. These cover the cases beyond the stale-instance spec.
class Corvid::CareTeamChrGuardTest < ActiveSupport::TestCase
  TENANT = "tnt_chrg_a"
  OTHER_TENANT = "tnt_chrg_b"

  def build_team
    with_tenant(TENANT) { Corvid::CareTeam.create!(name: "Team CHR Guard", facility_identifier: "fac_chrg_a") }
  end

  def raw_member_count(team_id)
    Corvid::CareTeamMember.where(care_team_id: team_id).count
  end

  test "an unsaved tenant change on the instance is refused by both methods" do
    team = build_team
    team.tenant_identifier = OTHER_TENANT

    with_tenant(TENANT) do
      assert_raises(Corvid::CrossTenantAccessError) do
        team.add_community_health_representative!(practitioner_identifier: "pr_chrg_001")
      end
      assert_raises(Corvid::CrossTenantAccessError) { team.community_health_representatives.to_a }
    end
    assert_equal 0, raw_member_count(team.id)
  end

  test "an unsaved team is refused with CrossTenantAccessError" do
    with_tenant(TENANT) do
      team = Corvid::CareTeam.new(name: "Unsaved", tenant_identifier: TENANT)
      assert_raises(Corvid::CrossTenantAccessError) do
        team.add_community_health_representative!(practitioner_identifier: "pr_chrg_002")
      end
      assert_raises(Corvid::CrossTenantAccessError) { team.community_health_representatives.to_a }
    end
  end

  test "no tenant context raises MissingTenantContextError" do
    team = build_team
    assert_raises(Corvid::MissingTenantContextError) do
      team.add_community_health_representative!(practitioner_identifier: "pr_chrg_003")
    end
    assert_raises(Corvid::MissingTenantContextError) { team.community_health_representatives }
  end

  test "add takes a row lock on the team for the guard read; the list does not" do
    team = build_team
    sqls = []
    callback = ->(*, payload) { sqls << payload[:sql] }

    with_tenant(TENANT) do
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        team.add_community_health_representative!(practitioner_identifier: "pr_chrg_004")
      end
      assert sqls.any? { |sql| sql.include?("corvid_care_teams") && sql.match?(/\bFOR\s+NO\s+KEY\s+UPDATE\b/i) },
        "expected a FOR NO KEY UPDATE read of the team row"
      refute sqls.any? { |sql| sql.match?(/\bFOR\s+UPDATE\b/i) },
        "the add path must not take plain FOR UPDATE (it deadlocks with the FK's FOR KEY SHARE)"

      sqls.clear
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        team.community_health_representatives.to_a
      end
      refute sqls.any? { |sql| sql.match?(/\bFOR\s+(NO\s+KEY\s+UPDATE|UPDATE|SHARE|KEY\s+SHARE)\b/i) },
        "the read path must not take any row lock"
    end
    assert_equal 1, raw_member_count(team.id)
  end
end
