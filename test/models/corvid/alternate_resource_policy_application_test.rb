# frozen_string_literal: true

require "test_helper"

# Issue #328, first slice: append-only audit row recording which policy
# version was applied to a referral, which sources were checked, and what
# was found.
class Corvid::AlternateResourcePolicyApplicationTest < ActiveSupport::TestCase
  TENANT = "tnt_arp_alpha"
  OTHER_TENANT = "tnt_arp_beta"
  NOW = "2025-06-15 12:00:00 UTC"
  DOS = Date.new(2025, 6, 15)
  # Historical fixture: when the policies of these tests were recorded. The
  # database clock records a policy (owner decision 3), so travel_to cannot
  # place one in 2025; create_policy! backdates it here instead.
  POLICY_RECORDED_AT = Time.utc(2025, 6, 14, 12, 0, 0)
  TYPES = Corvid::AlternateResourceCheck::RESOURCE_TYPES
  # The reasons of a row on which no policy resolved.
  UNRESOLVED_REASONS = %w[no_policy_in_force ambiguous_policy as_of_not_placeable].freeze

  test "is tenant scoped" do
    assert_includes Corvid::AlternateResourcePolicyApplication.ancestors, Corvid::TenantScoped
    assert_raises(Corvid::MissingTenantContextError) { Corvid::AlternateResourcePolicyApplication.count }
  end

  # -- record! stores the result ---------------------------------------------

  test "record! stores the outcome, policy and sources of a determined result" do
    at_now do
      policy = create_policy!
      referral = create_referral
      create_twelve!(referral)
      as_of = Time.current

      result = Corvid::AlternateResourcePolicyEvaluator.evaluate(referral, date_of_service: DOS, as_of: as_of)
      application = Corvid::AlternateResourcePolicyEvaluator.record!(referral, date_of_service: DOS, as_of: as_of)
      application = Corvid::AlternateResourcePolicyApplication.find(application.id)

      assert_equal TENANT, application.tenant_identifier
      assert_equal "fac_arp_test", application.facility_identifier
      assert_equal referral, application.prc_referral
      assert_equal policy.id, application.alternate_resource_policy_id
      assert_equal "federal_baseline", application.policy_key
      assert_equal 1, application.policy_version
      assert_equal "payer_of_last_resort", application.rule_type
      assert_equal "no_alternate_resource", application.outcome
      assert_nil application.reason
      assert_equal DOS, application.date_of_service
      assert_equal as_of, application.evaluated_at
      assert_nil application.determination_id
      assert_equal result.sources, application.sources
    end
  end

  test "sources round-trip as the same array of string-keyed hashes" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral, "medicaid" => "pending_enrollment")
      referral.alternate_resource_checks.find_by!(resource_type: "charity_care").destroy!

      application = record!(referral)
      sources = Corvid::AlternateResourcePolicyApplication.find(application.id).sources

      assert_kind_of Array, sources
      assert_equal TYPES, sources.map { |s| s["resource_type"] }
      sources.each { |s| assert_equal %w[finding resource_type status], s.keys.sort }
      medicaid = sources.find { |s| s["resource_type"] == "medicaid" }
      assert_equal({ "resource_type" => "medicaid", "status" => "pending_enrollment", "finding" => "unknown" }, medicaid)
      charity = sources.find { |s| s["resource_type"] == "charity_care" }
      assert_equal({ "resource_type" => "charity_care", "status" => nil, "finding" => "unknown" }, charity)
    end
  end

  test "record! stores could_not_determine with no policy and its reason" do
    at_now do
      referral = create_referral
      create_twelve!(referral)

      application = Corvid::AlternateResourcePolicyApplication.find(record!(referral).id)
      assert_equal "could_not_determine", application.outcome
      assert_equal "no_policy_in_force", application.reason
      assert_nil application.alternate_resource_policy_id
      assert_nil application.policy_key
      assert_nil application.policy_version
      assert_nil application.rule_type
      assert_equal TYPES.size, application.sources.size
    end
  end

  test "record! stores ambiguous_policy" do
    at_now do
      create_policy!(policy_key: "federal_baseline")
      create_policy!(policy_key: "site_baseline")
      referral = create_referral
      create_twelve!(referral)

      application = record!(referral)
      assert_equal "could_not_determine", application.outcome
      assert_equal "ambiguous_policy", application.reason
      assert_nil application.alternate_resource_policy_id
    end
  end

  test "record! stores unverified_resources with the resolved policy" do
    at_now do
      policy = create_policy!
      referral = create_referral

      application = record!(referral)
      assert_equal "could_not_determine", application.outcome
      assert_equal "unverified_resources", application.reason
      assert_equal policy.id, application.alternate_resource_policy_id
      assert_equal 1, application.policy_version
    end
  end

  test "record! stores alternate_resource_available" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral, "auto_insurance" => "enrolled")

      application = record!(referral)
      assert_equal "alternate_resource_available", application.outcome
      assert_nil application.reason
    end
  end

  # Owner decision 4: an as_of the database clock has not reached is stored
  # as could not determine, naming no policy.
  test "record! with an as_of after the database clock stores could_not_determine as_of_not_placeable" do
    with_tenant(TENANT) do
      create_policy!
      referral = create_referral
      create_twelve!(referral)
      as_of = database_now + 1.hour

      application = Corvid::AlternateResourcePolicyEvaluator.record!(referral, date_of_service: DOS, as_of: as_of)
      application = Corvid::AlternateResourcePolicyApplication.find(application.id)

      assert_equal "could_not_determine", application.outcome
      assert_equal "as_of_not_placeable", application.reason
      assert_nil application.alternate_resource_policy_id
      assert_nil application.policy_key
      assert_nil application.policy_version
      assert_nil application.rule_type
      assert_equal as_of, application.evaluated_at
      assert_equal TYPES.size, application.sources.size
    end
  end

  test "record! links a determination on the same referral" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral)
      determination = referral.record_determination!(outcome: "approved")

      application = record!(referral, determination: determination)
      assert_equal determination.id, Corvid::AlternateResourcePolicyApplication.find(application.id).determination_id
    end
  end

  # -- Validations -----------------------------------------------------------

  test "record! rejects a determination on another referral of the same tenant" do
    at_now do
      create_policy!
      referral = create_referral
      other_referral = create_referral
      determination = other_referral.record_determination!(outcome: "approved")

      assert_no_difference -> { Corvid::AlternateResourcePolicyApplication.count } do
        assert_raises(ActiveRecord::RecordInvalid) { record!(referral, determination: determination) }
      end
    end
  end

  test "record! rejects a determination whose determinable is the referral's case" do
    at_now do
      create_policy!
      referral = create_referral
      determination = referral.case.record_determination!(outcome: "approved")

      assert_raises(ActiveRecord::RecordInvalid) { record!(referral, determination: determination) }
    end
  end

  test "record! rejects a determination from another tenant" do
    travel_to Time.zone.parse(NOW) do
      foreign_determination = with_tenant(OTHER_TENANT) do
        create_referral.record_determination!(outcome: "approved")
      end

      with_tenant(TENANT) do
        create_policy!
        referral = create_referral

        assert_no_difference -> { Corvid::AlternateResourcePolicyApplication.count } do
          assert_raises(ActiveRecord::RecordInvalid) { record!(referral, determination: foreign_determination) }
        end
      end
    end
  end

  test "an application in one tenant cannot reference another tenant's referral" do
    travel_to Time.zone.parse(NOW) do
      alpha_referral = with_tenant(TENANT) { create_referral }

      with_tenant(OTHER_TENANT) do
        application = Corvid::AlternateResourcePolicyApplication.new(
          tenant_identifier: OTHER_TENANT,
          facility_identifier: "fac_arp_test",
          prc_referral: alpha_referral,
          outcome: "could_not_determine",
          reason: "no_policy_in_force",
          date_of_service: DOS,
          evaluated_at: Time.current,
          sources: []
        )
        refute application.valid?
        assert application.errors[:prc_referral].any?
      end
    end
  end

  test "a determination must belong to the application's tenant and referral" do
    travel_to Time.zone.parse(NOW) do
      alpha_referral, alpha_determination = with_tenant(TENANT) do
        r = create_referral
        [ r, r.record_determination!(outcome: "approved") ]
      end
      with_tenant(TENANT) do
        application = build_application(alpha_referral, determination: alpha_determination)
        assert application.valid?, application.errors.full_messages.inspect

        other = create_referral
        mismatched = build_application(other, determination: alpha_determination)
        refute mismatched.valid?
        assert mismatched.errors[:determination].any?
      end
    end
  end

  # -- Sources must agree with their statuses and the recorded outcome -------
  #
  # Owner ruling (corvid#328): a source is consistent when its status is nil
  # or an AlternateResourceCheck status, finding "unavailable" has a status
  # in UNAVAILABLE_STATUSES, finding "available" has status "enrolled", and
  # finding "unknown" has any known status or nil. An application with an
  # inconsistent source is invalid, whatever its outcome. An application
  # that names a policy must record the outcome and reason the policy's rule
  # type gives for its sources; sources that are not well formed or not
  # consistent give could_not_determine unverified_resources. Errors are on
  # :sources, and create! writes nothing.

  test "a source whose finding contradicts its status is invalid on a row naming a policy, whatever the outcome" do
    at_now do
      policy = create_policy!
      referral = create_referral
      contradictions = {
        "charity_care unavailable with status nil" => with_source(twelve_unavailable, "charity_care", "status" => nil),
        "charity_care unavailable with status pending_enrollment" =>
          with_source(twelve_unavailable, "charity_care", "status" => "pending_enrollment"),
        "charity_care unavailable with status not_checked" =>
          with_source(twelve_unavailable, "charity_care", "status" => "not_checked"),
        "charity_care unavailable with status checking" =>
          with_source(twelve_unavailable, "charity_care", "status" => "checking"),
        "charity_care unavailable with status enrolled" =>
          with_source(twelve_unavailable, "charity_care", "status" => "enrolled"),
        "every source unavailable with status nil" => twelve_unavailable.map { |s| s.merge("status" => nil) },
        "medicaid available with status nil" =>
          with_source(twelve_unavailable, "medicaid", "status" => nil, "finding" => "available"),
        "medicaid available with status not_enrolled" =>
          with_source(twelve_unavailable, "medicaid", "finding" => "available"),
        "medicaid available with status pending_enrollment" =>
          with_source(twelve_unavailable, "medicaid", "status" => "pending_enrollment", "finding" => "available"),
        "medicaid unknown with status lottery" =>
          with_source(twelve_unavailable, "medicaid", "status" => "lottery", "finding" => "unknown"),
        "medicaid unavailable with status lottery" => with_source(twelve_unavailable, "medicaid", "status" => "lottery")
      }
      outcomes = [
        [ "no_alternate_resource", nil ],
        [ "alternate_resource_available", nil ],
        [ "could_not_determine", "unverified_resources" ]
      ]

      failures = []
      contradictions.each do |name, sources|
        outcomes.each do |outcome, reason|
          application = build_resolved_application(referral, policy, outcome: outcome, reason: reason, sources: sources)
          failures.concat(refused_failures(application, "#{name}, recorded as #{outcome} #{reason}".strip))
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "a source whose finding contradicts its status is invalid on a row naming no policy" do
    at_now do
      referral = create_referral
      contradictions = {
        "charity_care unavailable with status enrolled" =>
          with_source(twelve_unavailable, "charity_care", "status" => "enrolled"),
        "medicaid available with status not_enrolled" =>
          with_source(twelve_unavailable, "medicaid", "finding" => "available"),
        "medicaid unknown with status lottery" =>
          with_source(twelve_unavailable, "medicaid", "status" => "lottery", "finding" => "unknown"),
        "a lone unavailable source with status nil" =>
          [ { "resource_type" => "medicaid", "status" => nil, "finding" => "unavailable" } ]
      }

      failures = []
      contradictions.each do |name, sources|
        UNRESOLVED_REASONS.each do |reason|
          application = build_application(referral).tap do |a|
            a.reason = reason
            a.sources = sources
          end
          failures.concat(refused_failures(application, "#{name}, #{reason}"))
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "a row naming a policy must record the outcome its rule type gives for its sources" do
    at_now do
      policy = create_policy!
      referral = create_referral
      one_available = with_source(twelve_unavailable, "medicaid", "status" => "enrolled", "finding" => "available")
      one_unknown = with_source(twelve_unavailable, "medicaid", "status" => "pending_enrollment", "finding" => "unknown")
      eleven = twelve_unavailable.reject { |s| s["resource_type"] == "charity_care" }

      dishonest = [
        [ "twelve unavailable", twelve_unavailable, "alternate_resource_available", nil ],
        [ "twelve unavailable", twelve_unavailable, "could_not_determine", "unverified_resources" ],
        [ "one available and enrolled", one_available, "no_alternate_resource", nil ],
        [ "one available and enrolled", one_available, "could_not_determine", "unverified_resources" ],
        [ "one unknown", one_unknown, "no_alternate_resource", nil ],
        [ "one unknown", one_unknown, "alternate_resource_available", nil ],
        [ "eleven sources (charity_care missing)", eleven, "no_alternate_resource", nil ],
        [ "eleven sources (charity_care missing)", eleven, "alternate_resource_available", nil ],
        [ "a source duplicated in addition", twelve_unavailable + [ twelve_unavailable.first ], "no_alternate_resource", nil ],
        [ "an unknown resource type in place of one",
          with_source(twelve_unavailable, "charity_care", "resource_type" => "lottery_winnings"), "no_alternate_resource", nil ],
        [ "symbol-keyed sources", twelve_unavailable.map { |s| s.transform_keys(&:to_sym) }, "no_alternate_resource", nil ],
        [ "an empty array", [], "no_alternate_resource", nil ]
      ]

      failures = []
      dishonest.each do |name, sources, outcome, reason|
        application = build_resolved_application(referral, policy, outcome: outcome, reason: reason, sources: sources)
        failures.concat(refused_failures(application, "#{name}, recorded as #{outcome} #{reason}".strip))
      end
      assert_empty failures, failures.join("\n")
    end
  end

  # Guards for the ruling: an honest row naming a policy stays valid.
  test "a row naming a policy that records the outcome its sources give is valid" do
    at_now do
      policy = create_policy!
      referral = create_referral
      unavailable = Corvid::AlternateResourceCheck::UNAVAILABLE_STATUSES
      honest = [
        [ "twelve unavailable", twelve_unavailable, "no_alternate_resource", nil ],
        [ "twelve unavailable, every unavailable status",
          twelve_unavailable.each_with_index.map { |s, i| s.merge("status" => unavailable[i % unavailable.size]) },
          "no_alternate_resource", nil ],
        [ "one available and enrolled",
          with_source(twelve_unavailable, "medicaid", "status" => "enrolled", "finding" => "available"),
          "alternate_resource_available", nil ],
        [ "one unknown with status nil",
          with_source(twelve_unavailable, "medicaid", "status" => nil, "finding" => "unknown"),
          "could_not_determine", "unverified_resources" ],
        [ "eleven sources (charity_care missing)",
          twelve_unavailable.reject { |s| s["resource_type"] == "charity_care" },
          "could_not_determine", "unverified_resources" ]
      ] + Corvid::AlternateResourceCheck.statuses.keys.map do |status|
        [ "one unknown with status #{status}",
          with_source(twelve_unavailable, "medicaid", "status" => status, "finding" => "unknown"),
          "could_not_determine", "unverified_resources" ]
      end

      failures = []
      honest.each do |name, sources, outcome, reason|
        application = build_resolved_application(referral, policy, outcome: outcome, reason: reason, sources: sources)
        failures.concat(accepted_failures(application, "#{name}, recorded as #{outcome} #{reason}".strip))
      end
      assert_empty failures, failures.join("\n")
    end
  end

  # Guards for the ruling: every outcome record! can produce still records.
  test "record! records every outcome it can produce" do
    failures = []
    expectations = {
      "every check unavailable" => [ "no_alternate_resource", nil ],
      "one check enrolled" => [ "alternate_resource_available", nil ],
      "no checks" => [ "could_not_determine", "unverified_resources" ],
      "one check missing" => [ "could_not_determine", "unverified_resources" ],
      "every check status present, some pending" => [ "could_not_determine", "unverified_resources" ],
      "an unavailable check not current" => [ "could_not_determine", "unverified_resources" ],
      "an enrolled check not current" => [ "could_not_determine", "unverified_resources" ],
      "no policy in force" => [ "could_not_determine", "no_policy_in_force" ],
      "two policies in force" => [ "could_not_determine", "ambiguous_policy" ],
      "as_of after the database clock" => [ "could_not_determine", "as_of_not_placeable" ]
    }

    expectations.each do |name, (outcome, reason)|
      Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
        travel_to(Time.zone.parse(NOW)) do
          with_tenant(TENANT) do
            failures.concat(record_scenario_failures(name, outcome, reason))
          end
        end
        raise ActiveRecord::Rollback
      end
    end
    assert_empty failures, failures.join("\n")
  end

  test "rows naming no policy keep accepting the sources record! writes, and an empty sources array" do
    at_now do
      referral = create_referral
      create_twelve!(referral, "medicaid" => "pending_enrollment", "medicare_a" => "enrolled", "medicare_b" => "checking")
      written = Corvid::AlternateResourcePolicyEvaluator.evaluate(referral, date_of_service: DOS, as_of: Time.current).sources

      failures = []
      UNRESOLVED_REASONS.each do |reason|
        { "record! sources" => written, "an empty array" => [] }.each do |label, sources|
          application = build_application(referral).tap do |a|
            a.reason = reason
            a.sources = sources
          end
          failures.concat(accepted_failures(application, "#{reason} with #{label}"))
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  # -- Append-only -----------------------------------------------------------

  test "a persisted application cannot be updated" do
    at_now do
      application = record!(create_referral)
      application = Corvid::AlternateResourcePolicyApplication.find(application.id)

      assert_raises(ActiveRecord::ReadOnlyRecord) { application.update!(outcome: "no_alternate_resource", reason: nil) }
      assert_equal "could_not_determine", Corvid::AlternateResourcePolicyApplication.find(application.id).outcome
    end
  end

  test "a persisted application cannot be saved" do
    at_now do
      application = Corvid::AlternateResourcePolicyApplication.find(record!(create_referral).id)
      application.sources = []

      assert_raises(ActiveRecord::ReadOnlyRecord) { application.save }
      assert_equal TYPES.size, Corvid::AlternateResourcePolicyApplication.find(application.id).sources.size
    end
  end

  test "a persisted application cannot be destroyed" do
    at_now do
      application = Corvid::AlternateResourcePolicyApplication.find(record!(create_referral).id)

      assert_raises(ActiveRecord::ReadOnlyRecord) { application.destroy }
      assert Corvid::AlternateResourcePolicyApplication.exists?(application.id)
    end
  end

  test "the instance returned by record! is read-only too" do
    at_now do
      application = record!(create_referral)

      assert_raises(ActiveRecord::ReadOnlyRecord) { application.update!(date_of_service: DOS - 1) }
      assert_raises(ActiveRecord::ReadOnlyRecord) { application.destroy }
    end
  end

  # -- Scope -----------------------------------------------------------------

  test "for_referral returns only that referral's applications" do
    at_now do
      create_policy!
      referral = create_referral
      other = create_referral
      first = record!(referral)
      second = record!(referral)
      theirs = record!(other)

      found = Corvid::AlternateResourcePolicyApplication.for_referral(referral).to_a
      assert_equal [ first.id, second.id ].sort, found.map(&:id).sort
      refute_includes found.map(&:id), theirs.id
    end
  end

  # -- Foreign keys and database constraints ---------------------------------

  test "a policy referenced by an application cannot be deleted" do
    at_now do
      policy = create_policy!
      record!(create_referral)

      assert_raises(ActiveRecord::InvalidForeignKey) do
        Corvid::AlternateResourcePolicy.transaction(requires_new: true) do
          Corvid::AlternateResourcePolicy.unscoped.where(id: policy.id).delete_all
        end
      end
      assert Corvid::AlternateResourcePolicy.exists?(policy.id)
    end
  end

  test "database rejects an outcome outside the three outcomes" do
    at_now do
      application = record!(create_referral)
      assert_db_rejects(application, outcome: "approved", reason: nil)
      assert_db_rejects(application, outcome: nil, reason: nil)
    end
  end

  test "database requires a reason exactly when the outcome is could_not_determine" do
    at_now do
      # Recorded before any policy exists, so it names none.
      without_policy = record!(create_referral)
      assert_nil without_policy.alternate_resource_policy_id

      create_policy!
      referral = create_referral
      create_twelve!(referral)
      determined = record!(referral)
      undetermined = record!(create_referral)
      refute_nil undetermined.alternate_resource_policy_id

      assert_db_rejects(determined, reason: "unverified_resources")
      [ undetermined, without_policy ].each do |application|
        assert_db_rejects(application, reason: nil)
        assert_db_rejects(application, reason: "policy_missing")
      end
      %w[no_policy_in_force ambiguous_policy unverified_resources].each do |reason|
        assert_db_accepts(undetermined, reason: reason)
      end
      # as_of_not_placeable never names a policy (owner decision 4), so it is
      # checked only on the row without one; the test below covers rejection.
      %w[no_policy_in_force ambiguous_policy as_of_not_placeable].each do |reason|
        assert_db_accepts(without_policy, reason: reason)
      end
    end
  end

  # Owner decision 4: as_of_not_placeable means no policy resolved, so the
  # database accepts it only without a policy.
  test "database accepts as_of_not_placeable without a policy and rejects it with one" do
    at_now do
      undetermined = record!(create_referral)
      assert_nil undetermined.alternate_resource_policy_id
      assert_db_accepts(undetermined, reason: "as_of_not_placeable")

      create_policy!
      with_policy = record!(create_referral)
      assert_equal "unverified_resources", with_policy.reason
      refute_nil with_policy.alternate_resource_policy_id
      assert_db_accepts(with_policy, reason: "unverified_resources")
      assert_db_rejects(with_policy, reason: "as_of_not_placeable")
    end
  end

  test "database stores the policy id, key, version and rule_type all together or not at all" do
    at_now do
      create_policy!
      with_policy = record!(create_referral)

      assert_db_rejects(with_policy, alternate_resource_policy_id: nil)
      assert_db_rejects(with_policy, policy_key: nil)
      assert_db_rejects(with_policy, policy_version: nil)
      assert_db_rejects(with_policy, rule_type: nil)
    end
  end

  test "database rejects policy key, version or rule_type without a policy id" do
    at_now do
      without_policy = record!(create_referral)
      assert_nil without_policy.alternate_resource_policy_id

      assert_db_rejects(without_policy, policy_key: "federal_baseline")
      assert_db_rejects(without_policy, policy_version: 1)
      assert_db_rejects(without_policy, rule_type: "payer_of_last_resort")
    end
  end

  test "database rejects NULL in required columns" do
    at_now do
      application = record!(create_referral)
      %i[tenant_identifier prc_referral_id outcome date_of_service evaluated_at sources].each do |column|
        assert_db_rejects(application, column => nil)
      end
    end
  end

  private

  def at_now(&block)
    travel_to(Time.zone.parse(NOW)) { with_tenant(TENANT, &block) }
  end

  def record!(referral, determination: nil)
    Corvid::AlternateResourcePolicyEvaluator.record!(
      referral, date_of_service: DOS, as_of: Time.current, determination: determination
    )
  end

  def build_application(referral, determination: nil)
    Corvid::AlternateResourcePolicyApplication.new(
      tenant_identifier: referral.tenant_identifier,
      facility_identifier: referral.facility_identifier,
      prc_referral: referral,
      determination: determination,
      outcome: "could_not_determine",
      reason: "no_policy_in_force",
      date_of_service: DOS,
      evaluated_at: Time.current,
      sources: []
    )
  end

  # Creates a policy recorded at POLICY_RECORDED_AT (a historical fixture;
  # see backdate_policy_recording!).
  def create_policy!(policy_key: "federal_baseline", version: 1, effective_on: Date.new(2025, 1, 1))
    policy = Corvid::AlternateResourcePolicy.create!(
      policy_key: policy_key,
      version: version,
      rule_type: "payer_of_last_resort",
      effective_on: effective_on
    )
    backdate_policy_recording!(policy, to: POLICY_RECORDED_AT)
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

  # Twelve consistent sources, one per resource type, each not_enrolled and
  # unavailable.
  def twelve_unavailable
    TYPES.map { |type| { "resource_type" => type, "status" => "not_enrolled", "finding" => "unavailable" } }
  end

  # sources with the one source of resource_type merged with changes.
  def with_source(sources, resource_type, changes)
    sources.map { |s| s["resource_type"] == resource_type ? s.merge(changes) : s }
  end

  # An unsaved application that names policy, with the given outcome,
  # reason and sources.
  def build_resolved_application(referral, policy, outcome:, reason:, sources:)
    build_application(referral).tap do |application|
      application.alternate_resource_policy = policy
      application.policy_key = policy.policy_key
      application.policy_version = policy.version
      application.rule_type = policy.rule_type
      application.outcome = outcome
      application.reason = reason
      application.sources = sources
    end
  end

  # The ways create! of application fell short of being refused with an
  # error on :sources and nothing written. Runs in a savepoint rolled back
  # afterwards, so an application wrongly written does not leak.
  def refused_failures(application, name)
    failures = []
    Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
      before = Corvid::AlternateResourcePolicyApplication.unscoped.count
      begin
        application.save!
        failures << "#{name}: was recorded"
      rescue ActiveRecord::RecordInvalid => e
        failures << "#{name}: invalid, but with no error on :sources (#{e.message})" if e.record.errors[:sources].empty?
      rescue StandardError => e
        failures << "#{name}: raised #{e.class}, not ActiveRecord::RecordInvalid"
      end
      failures << "#{name}: the application count changed" unless Corvid::AlternateResourcePolicyApplication.unscoped.count == before
      raise ActiveRecord::Rollback
    end
    failures
  end

  # The ways create! of application fell short of recording one row.
  # Rolled back afterwards.
  def accepted_failures(application, name)
    failures = []
    Corvid::AlternateResourcePolicyApplication.transaction(requires_new: true) do
      before = Corvid::AlternateResourcePolicyApplication.unscoped.count
      begin
        application.save!
      rescue StandardError => e
        failures << "#{name}: raised #{e.class} (#{e.message})"
      end
      unless failures.any? || Corvid::AlternateResourcePolicyApplication.unscoped.count == before + 1
        failures << "#{name}: no row was recorded"
      end
      raise ActiveRecord::Rollback
    end
    failures
  end

  # Sets up one record! scenario by name, records it, and returns the ways
  # the row fell short of being stored with outcome and reason.
  def record_scenario_failures(name, outcome, reason)
    referral = create_referral
    as_of = Time.current
    case name
    when "every check unavailable"
      create_policy!
      create_twelve!(referral)
    when "one check enrolled"
      create_policy!
      create_twelve!(referral, "auto_insurance" => "enrolled")
    when "no checks"
      create_policy!
    when "one check missing"
      create_policy!
      create_twelve!(referral)
      referral.alternate_resource_checks.find_by!(resource_type: "charity_care").destroy!
    when "every check status present, some pending"
      create_policy!
      statuses = Corvid::AlternateResourceCheck.statuses.keys - %w[enrolled]
      create_twelve!(referral, TYPES.each_with_index.to_h { |type, i| [ type, statuses[i % statuses.size] ] })
    when "an unavailable check not current", "an enrolled check not current"
      create_policy!
      TYPES.each { |type| create_check!(referral, type, "not_enrolled") unless type == "medicaid" }
      status = name.start_with?("an enrolled") ? "enrolled" : "denied"
      Corvid::AlternateResourceCheck.create!(prc_referral: referral, resource_type: "medicaid", status: status)
    when "no policy in force"
      create_twelve!(referral)
    when "two policies in force"
      create_policy!(policy_key: "federal_baseline")
      create_policy!(policy_key: "site_baseline")
      create_twelve!(referral)
    when "as_of after the database clock"
      create_policy!
      create_twelve!(referral)
      as_of = database_now + 1.hour
    else
      raise ArgumentError, "unknown scenario #{name}"
    end

    application = Corvid::AlternateResourcePolicyEvaluator.record!(referral, date_of_service: DOS, as_of: as_of)
    stored = Corvid::AlternateResourcePolicyApplication.find(application.id)
    return [] if stored.outcome == outcome && stored.reason == reason

    [ "#{name}: recorded #{stored.outcome.inspect} #{stored.reason.inspect}, expected #{outcome.inspect} #{reason.inspect}" ]
  rescue StandardError => e
    raise if e.is_a?(NameError)

    [ "#{name}: record! raised #{e.class} (#{e.message})" ]
  end

  # Bypasses the read-only model with a relation-level update_all.
  def assert_db_rejects(record, attrs)
    assert_raises(ActiveRecord::StatementInvalid, "expected the database to reject #{attrs.inspect}") do
      record.class.transaction(requires_new: true) do
        record.class.unscoped.where(id: record.id).update_all(attrs)
      end
    end
  end

  def assert_db_accepts(record, attrs)
    record.class.transaction(requires_new: true) do
      assert_equal 1, record.class.unscoped.where(id: record.id).update_all(attrs)
      raise ActiveRecord::Rollback
    end
  end
end
