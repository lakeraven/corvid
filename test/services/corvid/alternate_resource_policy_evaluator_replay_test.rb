# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

# Issue #328, owner decision on PR #1082: a decision's audit row records
# the policy key and version it applied, and replaying a recorded decision
# uses those recorded versions, not a fresh as_of query. If a named version
# cannot be found, the replay answers could not determine
# (recorded_policy_not_found), never a different policy. A fresh evaluation
# is a new decision, not a replay, so it may see a row that committed later.
class Corvid::AlternateResourcePolicyEvaluatorReplayTest < ActiveSupport::TestCase
  TENANT = "tnt_arp_alpha"
  OTHER_TENANT = "tnt_arp_beta"
  NOW = "2025-06-15 12:00:00 UTC"
  DOS = Date.new(2025, 6, 15)
  POLICY_RECORDED_AT = Time.utc(2025, 6, 14, 12, 0, 0)
  TYPES = Corvid::AlternateResourceCheck::RESOURCE_TYPES
  NOT_FOUND = "recorded_policy_not_found"

  # A replay must never fall back to a fresh as_of query.
  RESOLVE_REFUSED = ->(**_) { raise "replay must not resolve the policy afresh" }

  # -- The reason constants --------------------------------------------------

  test "RECORDED_POLICY_NOT_FOUND is recorded_policy_not_found" do
    assert_equal "recorded_policy_not_found", Corvid::AlternateResourcePolicyEvaluator::RECORDED_POLICY_NOT_FOUND
  end

  test "RECORDED_APPLICATION_NOT_FOUND is recorded_application_not_found" do
    assert_equal "recorded_application_not_found",
      Corvid::AlternateResourcePolicyEvaluator::RECORDED_APPLICATION_NOT_FOUND
  end

  # -- Replay of a recorded determined decision ------------------------------

  test "replay of a recorded no_alternate_resource returns the recorded outcome, policy and sources" do
    at_now do
      policy = create_policy!
      referral = create_referral
      create_twelve!(referral)
      application = record!(referral)
      assert_equal "no_alternate_resource", application.outcome, "precondition"

      result = replay(application)
      assert_kind_of Corvid::AlternateResourcePolicyEvaluator::Result, result
      assert_equal "no_alternate_resource", result.outcome
      assert_nil result.reason
      assert_equal policy, result.policy
      assert_equal application.alternate_resource_policy, result.policy
      assert_equal "federal_baseline", result.policy_key
      assert_equal 1, result.policy_version
      assert_equal "payer_of_last_resort", result.rule_type
      assert_equal application.sources, result.sources
    end
  end

  test "replay of a recorded alternate_resource_available returns the recorded outcome and policy" do
    at_now do
      policy = create_policy!
      referral = create_referral
      create_twelve!(referral, "private_insurance" => "enrolled")
      application = record!(referral)
      assert_equal "alternate_resource_available", application.outcome, "precondition"

      result = replay(application)
      assert_equal "alternate_resource_available", result.outcome
      assert_nil result.reason
      assert_equal policy, result.policy
      assert_equal application.policy_key, result.policy_key
      assert_equal application.policy_version, result.policy_version
      assert_equal application.rule_type, result.rule_type
      assert_equal application.sources, result.sources
    end
  end

  test "replay of a recorded unverified_resources decision keeps its reason and policy" do
    at_now do
      policy = create_policy!
      referral = create_referral
      create_twelve!(referral)
      referral.alternate_resource_checks.find_by!(resource_type: "charity_care").destroy!
      application = record!(referral)
      assert_equal "unverified_resources", application.reason, "precondition"

      result = replay(application)
      assert_equal "could_not_determine", result.outcome
      assert_equal "unverified_resources", result.reason
      assert_equal policy, result.policy
      assert_equal 1, result.policy_version
    end
  end

  test "replay of a reloaded application returns the recorded outcome" do
    at_now do
      policy = create_policy!
      referral = create_referral
      create_twelve!(referral)
      id = record!(referral).id

      result = replay(Corvid::AlternateResourcePolicyApplication.find(id))
      assert_equal "no_alternate_resource", result.outcome
      assert_equal policy, result.policy
    end
  end

  test "replay writes nothing" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral)
      application = record!(referral)

      assert_no_difference [
        -> { Corvid::AlternateResourcePolicyApplication.unscoped.count },
        -> { Corvid::AlternateResourcePolicy.unscoped.count }
      ] do
        replay(application)
      end
    end
  end

  # -- Owner ruling: replay reloads from the database ------------------------
  #
  # Replay must answer only from the row stored for this tenant, not from
  # in-memory edits or attribute_in_database on a dirty instance.

  test "replay of an in-memory edited instance matches replay of a fresh find" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral)
      id = record!(referral).id
      stored = Corvid::AlternateResourcePolicyApplication.find(id)
      expected = replay(stored)

      edited = Corvid::AlternateResourcePolicyApplication.find(id)
      edited.policy_version = 2
      edited.alternate_resource_policy_id = nil

      assert_replay_results_equal(expected, replay(edited))
    end
  end

  test "replay ignores in-memory edits to outcome reason policy fields and sources" do
    at_now do
      policy = create_policy!
      referral = create_referral
      create_twelve!(referral)
      id = record!(referral).id
      expected = replay(Corvid::AlternateResourcePolicyApplication.find(id))

      edit_sets = [
        ->(app) {
          app.outcome = "alternate_resource_available"
          app.reason = nil
          app.policy_key = "site_baseline"
          app.rule_type = "lottery_rules"
          app.sources = with_source(unavailable_sources, "medicaid", "status" => "enrolled", "finding" => "available")
        },
        ->(app) {
          app.outcome = "could_not_determine"
          app.reason = "unverified_resources"
          app.policy_version = 9
          app.sources = []
          app.send(:changes_applied)
        }
      ]

      failures = []
      edit_sets.each_with_index do |edit, index|
        app = Corvid::AlternateResourcePolicyApplication.find(id)
        edit.call(app)
        unless replay_results_equal?(expected, replay(app))
          failures << "edit set #{index}: #{describe(replay(app))}"
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "replay of an unsaved application answers recorded_application_not_found" do
    at_now do
      policy = create_policy!
      referral = create_referral
      result = replay(build_application(referral, policy: policy))
      assert_application_not_found(result)
    end
  end

  test "replay of a deleted stored row answers recorded_application_not_found without raising" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral)
      application = Corvid::AlternateResourcePolicyApplication.find(record!(referral).id)

      Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
        Corvid::AlternateResourcePolicyApplication.unscoped.where(id: application.id).delete_all
        result = replay(application)
        assert_application_not_found(result)
        raise ActiveRecord::Rollback
      end
    end
  end

  test "replay with another tenant's stored id answers recorded_application_not_found" do
    travel_to Time.zone.parse(NOW) do
      foreign_id = with_tenant(OTHER_TENANT) do
        create_policy!
        referral = create_referral
        create_twelve!(referral)
        record!(referral).id
      end

      with_tenant(TENANT) do
        create_policy!
        referral = create_referral
        local = Corvid::AlternateResourcePolicyApplication.find(record!(referral).id)
        local.id = foreign_id

        result = replay(local)
        assert_application_not_found(result)
      end
    end
  end

  test "replay of a partial select answers the stored decision without raising" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral)
      id = record!(referral).id
      expected = replay(Corvid::AlternateResourcePolicyApplication.find(id))

      partial = Corvid::AlternateResourcePolicyApplication.select(:id, :tenant_identifier).find(id)
      assert_replay_results_equal(expected, replay(partial))
    end
  end

  # -- Replay never runs a fresh as_of query ---------------------------------

  test "replay answers with AlternateResourcePolicy.resolve refusing to run" do
    at_now do
      policy = create_policy!
      referral = create_referral
      create_twelve!(referral)
      application = record!(referral)

      result = Corvid::AlternateResourcePolicy.stub(:resolve, RESOLVE_REFUSED) { replay(application) }
      assert_equal "no_alternate_resource", result.outcome
      assert_nil result.reason
      assert_equal policy, result.policy
    end
  end

  # The commit window: a policy committed after the decision but carrying an
  # earlier created_at changes what a fresh as_of query sees. The fresh
  # evaluation may see it; the replay of the recorded decision must not.
  test "a policy committed later with an earlier created_at changes evaluate but not replay" do
    with_tenant(TENANT) do
      as_of = Time.zone.parse(NOW)
      recorded_policy = create_policy!(policy_key: "federal_baseline")
      referral = nil
      application = nil
      travel_to(as_of) do
        referral = create_referral
        create_twelve!(referral)
        application = record!(referral)
      end
      assert_equal "no_alternate_resource", application.outcome, "precondition"
      assert_equal recorded_policy, application.alternate_resource_policy

      # Commits now; its created_at is moved (raw SQL) to before evaluated_at.
      create_policy!(policy_key: "site_baseline", recorded_at: application.evaluated_at - 1.hour)

      fresh = Corvid::AlternateResourcePolicyEvaluator.evaluate(referral, date_of_service: DOS, as_of: as_of)
      assert_equal "could_not_determine", fresh.outcome, "precondition: a fresh evaluate sees the later commit"
      assert_equal "ambiguous_policy", fresh.reason

      result = replay(application)
      assert_equal "no_alternate_resource", result.outcome
      assert_nil result.reason
      assert_equal recorded_policy, result.policy
      assert_equal "federal_baseline", result.policy_key
      assert_equal 1, result.policy_version
    end
  end

  # -- Replay uses the recorded sources --------------------------------------

  test "replay recomputes from the recorded sources, not the referral's current checks" do
    at_now do
      policy = create_policy!
      referral = create_referral
      create_twelve!(referral)
      application = record!(referral)
      assert_equal "no_alternate_resource", application.outcome, "precondition"

      check = referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
      check.update!(status: "enrolled")
      stamp_alternate_resource_check_current!(check, date_of_service: DOS, as_of: 1.day.ago)
      referral.alternate_resource_checks.find_by!(resource_type: "charity_care").destroy!
      assert_equal "alternate_resource_available", evaluate(referral).outcome, "precondition: the checks changed"

      result = replay(application)
      assert_equal "no_alternate_resource", result.outcome
      assert_nil result.reason
      assert_equal policy, result.policy
      assert_equal application.sources, result.sources
    end
  end

  # -- Named version not found -----------------------------------------------

  test "a named version that does not exist in the tenant is recorded_policy_not_found, never another version" do
    at_now do
      policy = create_policy!(version: 1, effective_on: Date.new(2025, 1, 1), expires_on: Date.new(2025, 3, 31))
      create_policy!(version: 2, effective_on: Date.new(2025, 4, 1))
      referral = create_referral
      create_twelve!(referral)

      Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
        application = Corvid::AlternateResourcePolicyApplication.find(record!(referral).id)
        Corvid::AlternateResourcePolicyApplication.unscoped.where(id: application.id).update_all(policy_version: 3)
        application = Corvid::AlternateResourcePolicyApplication.find(application.id)
        result = Corvid::AlternateResourcePolicy.stub(:resolve, RESOLVE_REFUSED) { replay(application) }
        assert_not_found(result)
        refute_equal policy.version, application.policy_version, "precondition"
        raise ActiveRecord::Rollback
      end
    end
  end

  test "a named version whose id points at another version of the key is recorded_policy_not_found" do
    at_now do
      v1 = create_policy!(version: 1, effective_on: Date.new(2025, 1, 1), expires_on: Date.new(2025, 3, 31))
      create_policy!(version: 2, effective_on: Date.new(2025, 4, 1))
      referral = create_referral
      create_twelve!(referral)

      Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
        application = Corvid::AlternateResourcePolicyApplication.find(record!(referral).id)
        Corvid::AlternateResourcePolicyApplication.unscoped.where(id: application.id)
          .update_all(policy_version: 3, alternate_resource_policy_id: v1.id)
        application = Corvid::AlternateResourcePolicyApplication.find(application.id)
        assert_not_found(replay(application))
        raise ActiveRecord::Rollback
      end
    end
  end

  test "a key and version that exist only in another tenant are recorded_policy_not_found" do
    travel_to Time.zone.parse(NOW) do
      other = with_tenant(OTHER_TENANT) { create_policy!(policy_key: "federal_baseline", version: 1) }

      with_tenant(TENANT) do
        local = create_policy!(policy_key: "federal_baseline", version: 2)
        referral = create_referral
        create_twelve!(referral)

        Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
          application = Corvid::AlternateResourcePolicyApplication.find(record!(referral).id)
          Corvid::AlternateResourcePolicyApplication.unscoped.where(id: application.id)
            .update_all(policy_version: 1, alternate_resource_policy_id: local.id)
          by_name = Corvid::AlternateResourcePolicyApplication.find(application.id)
          assert_not_found(replay(by_name), "named by key and version")

          Corvid::AlternateResourcePolicyApplication.unscoped.where(id: application.id)
            .update_all(alternate_resource_policy_id: other.id)
          by_id = Corvid::AlternateResourcePolicyApplication.find(application.id)
          assert_not_found(replay(by_id), "named by the other tenant's id")
          raise ActiveRecord::Rollback
        end
      end
    end
  end

  test "a recorded policy id whose row no longer matches the recorded key or version is recorded_policy_not_found" do
    rewrites = {
      "version" => { version: 9 },
      "policy_key" => { policy_key: "federal_baseline_renamed" },
      "tenant_identifier" => { tenant_identifier: OTHER_TENANT }
    }

    failures = []
    rewrites.each do |name, attrs|
      Corvid::AlternateResourcePolicy.transaction(requires_new: true) do
        at_now do
          policy = create_policy!
          referral = create_referral
          create_twelve!(referral)
          application = record!(referral)

          # An operator mistake: raw SQL rewrites the recorded policy row.
          Corvid::AlternateResourcePolicy.unscoped.where(id: policy.id).update_all(attrs)

          result = Corvid::AlternateResourcePolicyApplication.find(application.id).then { |a| replay(a) }
          failures << "#{name}: #{describe(result)}" unless not_found?(result)
        end
        raise ActiveRecord::Rollback
      end
    end
    assert_empty failures, failures.join("\n")
  end

  test "partial policy identity cannot be stored; in-memory partial fields replay the stored decision" do
    at_now do
      policy = create_policy!
      referral = create_referral

      partial = {
        "key without version" => { policy_key: "federal_baseline", policy_version: nil },
        "version without key" => { policy_key: nil, policy_version: 1 },
        "key and version without rule_type" => { policy_key: "federal_baseline", policy_version: 1, rule_type: nil }
      }

      storage_failures = []
      partial.each do |name, fields|
        [ nil, policy.id ].each do |policy_id|
          Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
            application = persist_for_replay!(referral, policy: policy, outcome: "no_alternate_resource", reason: nil)
            attrs = fields.dup
            attrs[:alternate_resource_policy_id] = policy_id
            begin
              assert_raises(ActiveRecord::CheckViolation) do
                Corvid::AlternateResourcePolicyApplication.unscoped.where(id: application.id).update_all(attrs)
              end
            rescue Minitest::Assertion => e
              storage_failures << "#{name} (id #{policy_id.inspect}): #{e.message}"
            end
            raise ActiveRecord::Rollback
          end
        end
      end
      assert_empty storage_failures, storage_failures.join("\n")

      application = persist_for_replay!(referral, policy: policy, outcome: "no_alternate_resource", reason: nil)
      expected = replay(application)

      replay_failures = []
      partial.each do |name, fields|
        [ nil, policy.id ].each do |policy_id|
          edited = Corvid::AlternateResourcePolicyApplication.find(application.id)
          fields.each { |attr, value| edited.public_send("#{attr}=", value) }
          edited.alternate_resource_policy_id = policy_id
          replay_failures << "#{name} (id #{policy_id.inspect}): #{describe(replay(edited))}" unless replay_results_equal?(expected, replay(edited))
        end
      end
      assert_empty replay_failures, replay_failures.join("\n")
    end
  end

  # -- Replay of a recorded unresolved decision ------------------------------

  test "replay of a recorded no_policy_in_force keeps that reason without resolving" do
    at_now do
      referral = create_referral
      create_twelve!(referral)
      application = record!(referral)
      assert_equal "no_policy_in_force", application.reason, "precondition"

      # A policy in force now would resolve under a fresh query.
      create_policy!
      result = Corvid::AlternateResourcePolicy.stub(:resolve, RESOLVE_REFUSED) { replay(application) }
      assert_could_not_determine(result, "no_policy_in_force")
      assert_no_policy_fields(result)
    end
  end

  test "replay of a recorded ambiguous_policy keeps that reason without resolving" do
    at_now do
      create_policy!(policy_key: "federal_baseline")
      create_policy!(policy_key: "site_baseline")
      referral = create_referral
      create_twelve!(referral)
      application = record!(referral)
      assert_equal "ambiguous_policy", application.reason, "precondition"

      result = Corvid::AlternateResourcePolicy.stub(:resolve, RESOLVE_REFUSED) { replay(application) }
      assert_could_not_determine(result, "ambiguous_policy")
      assert_no_policy_fields(result)
    end
  end

  test "replay of a recorded as_of_not_placeable keeps that reason without resolving" do
    with_tenant(TENANT) do
      create_policy!(recorded_at: nil)
      referral = create_referral
      create_twelve!(referral)
      application = Corvid::AlternateResourcePolicyEvaluator.record!(
        referral, date_of_service: DOS, as_of: database_now + 1.hour
      )
      assert_equal "as_of_not_placeable", application.reason, "precondition"

      result = Corvid::AlternateResourcePolicy.stub(:resolve, RESOLVE_REFUSED) { replay(application) }
      assert_could_not_determine(result, "as_of_not_placeable")
      assert_no_policy_fields(result)
    end
  end

  # -- Recorded sources that do not cover every resource type ----------------
  #
  # Fail-closed rule chosen here: recorded sources that do not name every
  # RESOURCE_TYPES entry exactly once, each with a finding, never replay to
  # no_alternate_resource; with every named finding unavailable the answer
  # is could_not_determine unverified_resources.

  test "recorded sources that do not cover every resource type never replay to no_alternate_resource" do
    at_now do
      policy = create_policy!
      referral = create_referral
      full = unavailable_sources

      malformed = {
        "one source missing" => full.reject { |s| s["resource_type"] == "charity_care" },
        "one source duplicated in place of another" =>
          full.map { |s| s["resource_type"] == "charity_care" ? full.first : s },
        "one source duplicated in addition" => full + [ full.first ],
        "an unknown resource type in place of one" =>
          full.map { |s| s["resource_type"] == "charity_care" ? s.merge("resource_type" => "lottery_winnings") : s },
        "one source without a finding" =>
          full.map { |s| s["resource_type"] == "charity_care" ? s.except("finding") : s },
        "one source with a nil finding" =>
          full.map { |s| s["resource_type"] == "charity_care" ? s.merge("finding" => nil) : s },
        "one source without a resource_type" =>
          full.map { |s| s["resource_type"] == "charity_care" ? s.except("resource_type") : s },
        "empty array" => [],
        "a Hash, not an Array" => full.index_by { |s| s["resource_type"] },
        "nil" => nil,
        "a String" => "unavailable"
      }

      failures = []
      malformed.each do |name, sources|
        Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
          application = persist_for_replay!(referral, policy: policy, sources: sources)
          result = begin
            replay(application)
          rescue StandardError => e
            raise if e.is_a?(NameError)

            failures << "#{name}: raised #{e.class}"
            raise ActiveRecord::Rollback
          end
          unless result.outcome == "could_not_determine" && result.reason == "unverified_resources"
            failures << "#{name}: #{describe(result)}"
          end
          raise ActiveRecord::Rollback
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "recorded sources missing a resource type with an available finding never replay to no_alternate_resource" do
    at_now do
      policy = create_policy!
      referral = create_referral
      sources = unavailable_sources
        .reject { |s| s["resource_type"] == "charity_care" }
        .map { |s| s["resource_type"] == "medicaid" ? s.merge("status" => "enrolled", "finding" => "available") : s }

      Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
        application = persist_for_replay!(referral, policy: policy, sources: sources)
        result = replay(application)
        refute_equal "no_alternate_resource", result.outcome
        assert_includes %w[could_not_determine alternate_resource_available], result.outcome
        raise ActiveRecord::Rollback
      end
    end
  end

  # -- Recorded sources whose finding contradicts their status ---------------
  #
  # Owner ruling (corvid#328): a source is consistent when its status is nil
  # or an AlternateResourceCheck status, finding "unavailable" has a status
  # in UNAVAILABLE_STATUSES, finding "available" has status "enrolled", and
  # finding "unknown" has any known status or nil. A replay whose sources
  # include an inconsistent one answers could_not_determine
  # (unverified_resources), never a determined outcome.

  test "unavailable findings whose status is not an unavailable status never replay to no_alternate_resource" do
    at_now do
      policy = create_policy!
      referral = create_referral

      failures = []
      [ nil, "pending_enrollment", "not_checked", "checking", "enrolled" ].each do |status|
        all_twelve = unavailable_sources.map { |s| s.merge("status" => status) }
        one_of_twelve = with_source(unavailable_sources, "charity_care", "status" => status)
        { "all twelve" => all_twelve, "only charity_care" => one_of_twelve }.each do |scope, sources|
          failures.concat(unverified_failures(referral, policy, "#{scope} unavailable with status #{status.inspect}", sources))
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "an available finding whose status is not enrolled never replays to alternate_resource_available" do
    at_now do
      policy = create_policy!
      referral = create_referral
      statuses = [ nil ] + (Corvid::AlternateResourceCheck.statuses.keys - %w[enrolled])
      assert_includes statuses, "not_enrolled", "precondition"
      assert_includes statuses, "pending_enrollment", "precondition"

      failures = []
      statuses.each do |status|
        sources = with_source(unavailable_sources, "medicaid", "status" => status, "finding" => "available")
        failures.concat(unverified_failures(referral, policy, "medicaid available with status #{status.inspect}", sources))
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "a source with a status that is not an AlternateResourceCheck status replays to unverified_resources" do
    at_now do
      policy = create_policy!
      referral = create_referral

      failures = []
      [ "lottery", "", "ENROLLED", "Not_Enrolled" ].each do |status|
        %w[unavailable available unknown].each do |finding|
          sources = with_source(unavailable_sources, "medicaid", "status" => status, "finding" => finding)
          failures.concat(unverified_failures(referral, policy, "medicaid #{finding} with status #{status.inspect}", sources))
        end
        all_twelve = unavailable_sources.map { |s| s.merge("status" => status) }
        failures.concat(unverified_failures(referral, policy, "all twelve unavailable with status #{status.inspect}", all_twelve))
      end
      assert_empty failures, failures.join("\n")
    end
  end

  # A stored row read back from the database (sources as JSON text), whose
  # sources were rewritten by raw SQL past the model, replays the same way.
  test "a reloaded application whose stored sources contradict their status replays to unverified_resources" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral)
      application = record!(referral)
      assert_equal "no_alternate_resource", application.outcome, "precondition"

      failures = []
      {
        "charity_care unavailable with status enrolled" =>
          with_source(unavailable_sources, "charity_care", "status" => "enrolled"),
        "every source unavailable with status nil" => unavailable_sources.map { |s| s.merge("status" => nil) },
        "medicaid available with status not_enrolled" =>
          with_source(unavailable_sources, "medicaid", "finding" => "available"),
        "medicaid unavailable with status lottery" =>
          with_source(unavailable_sources, "medicaid", "status" => "lottery")
      }.each do |name, sources|
        Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
          Corvid::AlternateResourcePolicyApplication.unscoped.where(id: application.id).update_all(sources: sources)
          result = replay(Corvid::AlternateResourcePolicyApplication.find(application.id))
          unless result.outcome == "could_not_determine" && result.reason == "unverified_resources"
            failures << "#{name}: #{describe(result)}"
          end
          raise ActiveRecord::Rollback
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  # Guards for the ruling: consistent sources keep replaying as before.
  test "consistent sources still replay to their determined outcome" do
    at_now do
      policy = create_policy!
      referral = create_referral
      unavailable = Corvid::AlternateResourceCheck::UNAVAILABLE_STATUSES
      mixed = unavailable_sources.each_with_index.map { |s, i| s.merge("status" => unavailable[i % unavailable.size]) }
      available = with_source(unavailable_sources, "medicaid", "status" => "enrolled", "finding" => "available")
      unknowns = Corvid::AlternateResourceCheck.statuses.keys.map do |status|
        [ "medicaid unknown with status #{status}", with_source(unavailable_sources, "medicaid", "status" => status, "finding" => "unknown") ]
      end

      cases = [
        [ "every unavailable status", mixed, "no_alternate_resource", nil ],
        [ "medicaid available and enrolled", available, "alternate_resource_available", nil ],
        [ "medicaid unknown with status nil",
          with_source(unavailable_sources, "medicaid", "status" => nil, "finding" => "unknown"),
          "could_not_determine", "unverified_resources" ]
      ] + unknowns.map { |name, sources| [ name, sources, "could_not_determine", "unverified_resources" ] }

      failures = []
      cases.each do |name, sources, outcome, reason|
        Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
          application = persist_for_replay!(referral, policy: policy, sources: sources, outcome: outcome, reason: reason)
          result = replay(application)
          failures << "#{name}: #{describe(result)}" unless result.outcome == outcome && result.reason == reason
          raise ActiveRecord::Rollback
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  # -- Owner ruling A: symbol keys normalise to their string-keyed equivalent -
  #
  # Symbol keys are normalised to strings when assigned, so symbol-keyed
  # sources are no longer malformed: they replay as their string-keyed
  # equivalent, recorded honestly.

  test "symbol-keyed recorded sources replay as their string-keyed equivalent" do
    at_now do
      policy = create_policy!
      referral = create_referral
      available = with_source(unavailable_sources, "medicaid", "status" => "enrolled", "finding" => "available")
      unknown = with_source(unavailable_sources, "medicaid", "status" => "pending_enrollment", "finding" => "unknown")
      cases = [
        [ "twelve unavailable", unavailable_sources, "no_alternate_resource", nil ],
        [ "medicaid enrolled and available", available, "alternate_resource_available", nil ],
        [ "medicaid pending_enrollment unknown", unknown, "could_not_determine", "unverified_resources" ]
      ]
      shapes = {
        "symbol keys" => ->(sources) { sources.map { |s| s.transform_keys(&:to_sym) } },
        "alternate sources symbol-keyed" =>
          ->(sources) { sources.each_with_index.map { |s, i| i.even? ? s.transform_keys(&:to_sym) : s } }
      }

      failures = []
      cases.each do |name, sources, outcome, reason|
        shapes.each do |shape_name, shape|
          Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
            application = persist_for_replay!(referral, policy: policy, sources: shape.call(sources), outcome: outcome,
              reason: reason)
            result = begin
              replay(application)
            rescue StandardError => e
              raise if e.is_a?(NameError)

              failures << "#{name}, #{shape_name}: raised #{e.class}"
              raise ActiveRecord::Rollback
            end
            unless result.outcome == outcome && result.reason == reason && result.policy == policy
              failures << "#{name}, #{shape_name}, recorded as #{outcome} #{reason}: #{describe(result)}"
            end
            raise ActiveRecord::Rollback
          end
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  # -- Owner ruling A: replay of a stored row reads the row as stored --------

  test "replay of a stored row ignores sources mutated in memory without saving" do
    at_now do
      policy = create_policy!
      referral = create_referral
      create_twelve!(referral)
      id = record!(referral).id
      stored_sources = Corvid::AlternateResourcePolicyApplication.find(id).sources
      assert_equal "no_alternate_resource", Corvid::AlternateResourcePolicyApplication.find(id).outcome, "precondition"

      mutations = {
        "medicaid's hash merged in place" => lambda { |app|
          app.sources.find { |s| s["resource_type"] == "medicaid" }.merge!("status" => "enrolled", "finding" => "available")
        },
        "medicaid's hash replaced in the array" => lambda { |app|
          i = app.sources.index { |s| s["resource_type"] == "medicaid" }
          app.sources[i] = { "resource_type" => "medicaid", "status" => "enrolled", "finding" => "available" }
        }
      }

      failures = []
      mutations.each do |name, mutate|
        app = Corvid::AlternateResourcePolicyApplication.find(id)
        mutate.call(app)
        refute_equal stored_sources, app.sources, "precondition: #{name} changed the in-memory sources"

        result = replay(app)
        unless result.outcome == "no_alternate_resource" && result.reason.nil? && result.policy == policy
          failures << "#{name}: #{describe(result)}"
        end
        failures << "#{name}: result.sources are not the stored sources" unless result.sources == stored_sources
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "a stored row whose sources cannot be read replays to unverified_resources without raising" do
    at_now do
      policy = create_policy!
      referral = create_referral
      create_twelve!(referral)
      application = record!(referral)
      full = unavailable_sources

      # Stored jsonb text, written past the model. The sources-array CHECK
      # constraint is dropped inside the rolled-back savepoint for the
      # values that are not arrays, as a row written before it would read.
      stored = {
        "a JSON string" => "\"unavailable\"",
        "a JSON number" => "42",
        "an object instead of an array" => full.index_by { |s| s["resource_type"] }.to_json,
        "an array of strings" => Array.new(TYPES.size, "unavailable").to_json,
        "an array of nested arrays" => full.map { |s| [ s ] }.to_json,
        "the twelve sources plus a nested array" => (full + [ [ full.first ] ]).to_json,
        "medicaid's finding an object" =>
          with_source(full, "medicaid", "finding" => { "value" => "unavailable" }).to_json,
        "medicaid's finding an array" => with_source(full, "medicaid", "finding" => [ "unavailable" ]).to_json,
        "an empty array" => "[]"
      }

      failures = []
      stored.each do |name, json|
        Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
          connection = Corvid::AlternateResourcePolicyApplication.connection
          connection.execute(
            "ALTER TABLE corvid_alternate_resource_policy_applications " \
            "DROP CONSTRAINT corvid_ar_policy_apps_sources_array_check"
          )
          Corvid::AlternateResourcePolicyApplication.unscoped.where(id: application.id)
            .update_all([ "sources = CAST(? AS jsonb)", json ])
          begin
            result = replay(Corvid::AlternateResourcePolicyApplication.find(application.id))
            unless result.outcome == "could_not_determine" && result.reason == "unverified_resources" && result.policy == policy
              failures << "#{name}: #{describe(result)}"
            end
          rescue StandardError => e
            raise if e.is_a?(NameError)

            failures << "#{name}: raised #{e.class} (#{e.message})"
          end
          raise ActiveRecord::Rollback
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  # -- Owner ruling B: replay answers unverified_resources on any disagreement
  #
  # Replay re-derives the outcome from the recorded sources and answers
  # could_not_determine unverified_resources whenever that disagrees with
  # the recorded outcome and reason, keeping the recorded policy, key,
  # version and rule type.

  test "a stored row rewritten to alternate_resource_available over unavailable sources replays to unverified_resources" do
    at_now do
      policy = create_policy!
      referral = create_referral
      create_twelve!(referral)
      application = record!(referral)
      assert_equal "no_alternate_resource", application.outcome, "precondition"

      Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
        Corvid::AlternateResourcePolicyApplication.unscoped.where(id: application.id)
          .update_all(outcome: "alternate_resource_available", reason: nil)
        result = replay(Corvid::AlternateResourcePolicyApplication.find(application.id))
        assert_unverified_with_policy(result, policy)
        raise ActiveRecord::Rollback
      end
    end
  end

  test "a stored no_alternate_resource row whose sources were rewritten to medicaid available replays to unverified_resources" do
    at_now do
      policy = create_policy!
      referral = create_referral
      create_twelve!(referral)
      application = record!(referral)
      assert_equal "no_alternate_resource", application.outcome, "precondition"
      available = with_source(unavailable_sources, "medicaid", "status" => "enrolled", "finding" => "available")

      Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
        Corvid::AlternateResourcePolicyApplication.unscoped.where(id: application.id).update_all(sources: available)
        result = replay(Corvid::AlternateResourcePolicyApplication.find(application.id))
        assert_unverified_with_policy(result, policy)
        raise ActiveRecord::Rollback
      end
    end
  end

  test "an application whose recorded outcome its consistent sources do not give replays to unverified_resources" do
    at_now do
      policy = create_policy!
      referral = create_referral
      available = with_source(unavailable_sources, "medicaid", "status" => "enrolled", "finding" => "available")
      unknown = with_source(unavailable_sources, "medicaid", "status" => "pending_enrollment", "finding" => "unknown")
      disagreeing = [
        [ "twelve unavailable", unavailable_sources, "could_not_determine", "unverified_resources" ],
        [ "twelve unavailable", unavailable_sources, "alternate_resource_available", nil ],
        [ "medicaid enrolled and available", available, "could_not_determine", "unverified_resources" ],
        [ "medicaid enrolled and available", available, "no_alternate_resource", nil ],
        [ "medicaid pending_enrollment unknown", unknown, "no_alternate_resource", nil ],
        [ "medicaid pending_enrollment unknown", unknown, "alternate_resource_available", nil ]
      ]

      failures = []
      disagreeing.each do |name, sources, outcome, reason|
        Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
          application = persist_for_replay!(referral, policy: policy, sources: sources, outcome: outcome, reason: reason)
          result = replay(application)
          unless unverified_with_policy?(result, policy)
            failures << "#{name}, recorded as #{outcome} #{reason}: #{describe(result)}".squeeze(" ")
          end
          raise ActiveRecord::Rollback
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "a recorded determined outcome with a reason is refused by the database" do
    at_now do
      policy = create_policy!
      referral = create_referral
      available = with_source(unavailable_sources, "medicaid", "status" => "enrolled", "finding" => "available")

      failures = []
      Corvid::AlternateResourcePolicyApplication::REASONS.each do |reason|
        [
          [ "twelve unavailable", unavailable_sources, "no_alternate_resource" ],
          [ "medicaid enrolled and available", available, "alternate_resource_available" ]
        ].each do |name, sources, outcome|
          Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
            application = build_application(referral, policy: policy, sources: sources, outcome: outcome, reason: reason)
            begin
              assert_raises(ActiveRecord::CheckViolation) { store_past_model!(application) }
            rescue Minitest::Assertion => e
              failures << "#{name}, recorded as #{outcome} #{reason}: #{e.message}"
            end
            raise ActiveRecord::Rollback
          end
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  # -- Tenant isolation ------------------------------------------------------

  test "replay of another tenant's application raises CrossTenantAccessError" do
    travel_to Time.zone.parse(NOW) do
      application = with_tenant(OTHER_TENANT) do
        create_policy!
        referral = create_referral
        create_twelve!(referral)
        record!(referral)
      end

      with_tenant(TENANT) do
        create_policy!
        assert_raises(Corvid::CrossTenantAccessError) { replay(application) }
      end
    end
  end

  private

  def at_now(&block)
    travel_to(Time.zone.parse(NOW)) { with_tenant(TENANT, &block) }
  end

  def evaluate(referral)
    Corvid::AlternateResourcePolicyEvaluator.evaluate(referral, date_of_service: DOS, as_of: Time.current)
  end

  def record!(referral)
    Corvid::AlternateResourcePolicyEvaluator.record!(referral, date_of_service: DOS, as_of: Time.current)
  end

  def replay(application)
    Corvid::AlternateResourcePolicyEvaluator.replay(application)
  end

  # An unsaved application as a recorded row would read. policy: nil keeps
  # the id empty; policy_key, policy_version and rule_type default to the
  # policy's (or to federal_baseline v1 payer_of_last_resort without one).
  def build_application(referral, policy:, outcome: "no_alternate_resource", reason: nil,
    sources: unavailable_sources, **fields)
    Corvid::AlternateResourcePolicyApplication.new({
      tenant_identifier: referral.tenant_identifier,
      facility_identifier: referral.facility_identifier,
      prc_referral: referral,
      alternate_resource_policy: policy,
      policy_key: policy&.policy_key || "federal_baseline",
      policy_version: policy&.version || 1,
      rule_type: policy&.rule_type || "payer_of_last_resort",
      outcome: outcome,
      reason: reason,
      date_of_service: DOS,
      evaluated_at: Time.current,
      sources: sources
    }.merge(fields))
  end

  # sources with the one source of resource_type merged with changes.
  def with_source(sources, resource_type, changes)
    sources.map { |s| s["resource_type"] == resource_type ? s.merge(changes) : s }
  end

  # Replays a stored application of policy with sources and returns the ways
  # it fell short of could_not_determine unverified_resources.
  def unverified_failures(referral, policy, name, sources)
    failures = []
    Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
      application = persist_for_replay!(referral, policy: policy, sources: sources)
      result = replay(application)
      unless result.outcome == "could_not_determine" && result.reason == "unverified_resources"
        failures << "#{name}: #{describe(result)}"
      end
      raise ActiveRecord::Rollback
    end
    failures
  rescue StandardError => e
    raise if e.is_a?(NameError)

    [ "#{name}: raised #{e.class}" ]
  end

  # Persists a row for replay: save when valid, otherwise a TEST FIXTURE
  # written past the model.
  def persist_for_replay!(referral, **kwargs)
    application = build_application(referral, **kwargs)
    id = if application.valid?
      application.save!
      application.id
    else
      store_past_model!(application)
    end
    Corvid::AlternateResourcePolicyApplication.find(id)
  end

  # TEST FIXTURE: writes an audit row past the model when validation refuses
  # a deliberate contradiction the replay suite still needs stored.
  def store_past_model!(application)
    model = Corvid::AlternateResourcePolicyApplication
    connection = model.connection
    seed_sources = application.sources.is_a?(::Array) ? application.sources : unavailable_sources
    inserted = model.unscoped.insert_all!([
      {
        tenant_identifier: application.tenant_identifier,
        facility_identifier: application.facility_identifier,
        prc_referral_id: application.prc_referral_id,
        alternate_resource_policy_id: application.alternate_resource_policy_id,
        determination_id: application.determination_id,
        policy_key: application.policy_key,
        policy_version: application.policy_version,
        rule_type: application.rule_type,
        outcome: application.outcome,
        reason: application.reason,
        date_of_service: application.date_of_service,
        evaluated_at: application.evaluated_at,
        sources: seed_sources,
        created_at: Time.current,
        updated_at: Time.current
      }
    ], returning: %w[id]).first
    id = inserted["id"]
    assigned_sources = application.read_attribute_before_type_cast("sources")
    return id if assigned_sources.is_a?(::Array)

    connection.execute(
      "ALTER TABLE corvid_alternate_resource_policy_applications " \
      "DROP CONSTRAINT IF EXISTS corvid_ar_policy_apps_sources_array_check"
    )
    json =
      if assigned_sources.nil?
        "null"
      elsif assigned_sources.is_a?(::String)
        assigned_sources.to_json
      else
        assigned_sources.to_json
      end
    model.unscoped.where(id: id).update_all([ "sources = CAST(? AS jsonb)", json ])
    id
  end

  def application_not_found?(result)
    result.outcome == "could_not_determine" &&
      result.reason == Corvid::AlternateResourcePolicyEvaluator::RECORDED_APPLICATION_NOT_FOUND &&
      result.policy.nil? && result.policy_key.nil? && result.policy_version.nil? &&
      result.rule_type.nil? && result.sources == []
  end

  def assert_application_not_found(result)
    assert application_not_found?(result), describe(result)
  end

  def replay_results_equal?(expected, actual)
    expected.outcome == actual.outcome && expected.reason == actual.reason &&
      expected.policy == actual.policy && expected.policy_key == actual.policy_key &&
      expected.policy_version == actual.policy_version && expected.rule_type == actual.rule_type &&
      expected.sources == actual.sources
  end

  def assert_replay_results_equal(expected, actual)
    assert replay_results_equal?(expected, actual), "expected #{describe(expected)}, got #{describe(actual)}"
  end

  def unavailable_sources
    TYPES.map { |type| { "resource_type" => type, "status" => "not_enrolled", "finding" => "unavailable" } }
  end

  def not_found?(result)
    result.outcome == "could_not_determine" && result.reason == NOT_FOUND &&
      result.policy.nil? && result.policy_key.nil? && result.policy_version.nil? && result.rule_type.nil?
  end

  def assert_not_found(result, message = nil)
    assert not_found?(result), [ message, describe(result) ].compact.join(": ")
  end

  def describe(result)
    "outcome #{result.outcome.inspect}, reason #{result.reason.inspect}, policy id #{result.policy&.id.inspect}, " \
      "key #{result.policy_key.inspect}, version #{result.policy_version.inspect}, rule_type #{result.rule_type.inspect}"
  end

  # could_not_determine unverified_resources, keeping the recorded policy.
  def unverified_with_policy?(result, policy)
    result.outcome == "could_not_determine" && result.reason == "unverified_resources" &&
      result.policy == policy && result.policy_key == policy.policy_key &&
      result.policy_version == policy.version && result.rule_type == policy.rule_type
  end

  def assert_unverified_with_policy(result, policy)
    assert unverified_with_policy?(result, policy), describe(result)
  end

  def assert_could_not_determine(result, reason)
    assert_equal "could_not_determine", result.outcome
    assert_equal reason, result.reason
  end

  def assert_no_policy_fields(result)
    assert_nil result.policy
    assert_nil result.policy_key
    assert_nil result.policy_version
    assert_nil result.rule_type
  end

  def create_policy!(policy_key: "federal_baseline", version: 1, effective_on: Date.new(2025, 1, 1), expires_on: nil,
    recorded_at: POLICY_RECORDED_AT)
    policy = Corvid::AlternateResourcePolicy.create!(
      policy_key: policy_key,
      version: version,
      rule_type: "payer_of_last_resort",
      effective_on: effective_on,
      expires_on: expires_on
    )
    recorded_at.nil? ? policy : backdate_policy_recording!(policy, to: recorded_at)
  end

  def create_case
    Corvid::Case.create!(
      patient_identifier: "pt_arp_#{SecureRandom.hex(4)}",
      lifecycle_status: "intake",
      facility_identifier: "fac_arp_test"
    )
  end

  def create_referral
    Corvid::PrcReferral.create!(
      case: create_case,
      referral_identifier: "ref_#{SecureRandom.hex(4)}",
      facility_identifier: "fac_arp_test"
    )
  end

  def create_check!(referral, type, status)
    check = Corvid::AlternateResourceCheck.create!(prc_referral: referral, resource_type: type, status: status)
    stamp_alternate_resource_check_current!(check, date_of_service: DOS, as_of: 1.day.ago)
    check
  end

  def create_twelve!(referral, overrides = {})
    TYPES.each { |type| create_check!(referral, type, overrides.fetch(type, "not_enrolled")) }
  end
end
