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
  # The outcome and reason pairs a row naming a policy can record.
  OUTCOME_PAIRS = [
    [ "no_alternate_resource", nil ],
    [ "alternate_resource_available", nil ],
    [ "could_not_determine", "unverified_resources" ]
  ].freeze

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
        # Owner ruling A (corvid#328): symbol keys normalise to their
        # string-keyed equivalent, so a symbol-keyed row is dishonest only
        # when its string-keyed equivalent would be.
        [ "symbol-keyed twelve unavailable", symbol_keyed(twelve_unavailable), "alternate_resource_available", nil ],
        [ "symbol-keyed twelve unavailable", symbol_keyed(twelve_unavailable), "could_not_determine", "unverified_resources" ],
        [ "symbol-keyed one available and enrolled", symbol_keyed(one_available), "no_alternate_resource", nil ],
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

  # -- Owner ruling A: symbol-keyed and symbol-valued sources ----------------
  #
  # Replay never returns a determined outcome that its own recorded sources
  # do not give. Source keys are normalised to strings when assigned, so
  # validation, the before_save guard, storage and read-back all judge the
  # same value. A symbol value never makes validation and the stored row
  # disagree: it is normalised as jsonb would store it, or the row is
  # refused. Whenever create! succeeds, find(id) is valid and replays to
  # exactly the recorded outcome and reason.

  test "symbol-keyed twelve unavailable recorded as could_not_determine unverified_resources is refused" do
    at_now do
      policy = create_policy!
      referral = create_referral
      attrs = resolved_attrs(referral, policy, outcome: "could_not_determine", reason: "unverified_resources",
        sources: symbol_keyed(twelve_unavailable))

      failures = stored_row_failures("symbol-keyed twelve unavailable, recorded as cnd unverified_resources", attrs,
        expect_accepted: false)
      assert_empty failures, failures.join("\n")
    end
  end

  test "symbol-keyed twelve unavailable recorded as no_alternate_resource is stored valid and replays to it" do
    at_now do
      policy = create_policy!
      referral = create_referral
      attrs = resolved_attrs(referral, policy, outcome: "no_alternate_resource", reason: nil,
        sources: symbol_keyed(twelve_unavailable))

      failures = stored_row_failures("symbol-keyed twelve unavailable, recorded as no_alternate_resource", attrs,
        expect_accepted: true)
      assert_empty failures, failures.join("\n")
    end
  end

  test "symbol-keyed medicaid enrolled and available recorded as could_not_determine unverified_resources is refused" do
    at_now do
      policy = create_policy!
      referral = create_referral
      sources = symbol_keyed(with_source(twelve_unavailable, "medicaid", "status" => "enrolled", "finding" => "available"))
      attrs = resolved_attrs(referral, policy, outcome: "could_not_determine", reason: "unverified_resources", sources: sources)

      failures = stored_row_failures("symbol-keyed medicaid available, recorded as cnd unverified_resources", attrs,
        expect_accepted: false)
      assert_empty failures, failures.join("\n")
    end
  end

  test "symbol-valued findings and statuses never leave a stored row that is invalid or replays otherwise" do
    at_now do
      policy = create_policy!
      referral = create_referral
      symbol_valued = {
        "every finding a symbol" => twelve_unavailable.map { |s| s.merge("finding" => s["finding"].to_sym) },
        "every status a symbol" => twelve_unavailable.map { |s| s.merge("status" => s["status"].to_sym) },
        "medicaid finding :unavailable" => with_source(twelve_unavailable, "medicaid", "finding" => :unavailable),
        "medicaid enrolled :available" =>
          with_source(twelve_unavailable, "medicaid", "status" => :enrolled, "finding" => :available),
        "symbol keys and symbol values" =>
          symbol_keyed(twelve_unavailable.map { |s| s.transform_values { |v| v.is_a?(String) ? v.to_sym : v } })
      }

      failures = []
      symbol_valued.each do |name, sources|
        OUTCOME_PAIRS.each do |outcome, reason|
          attrs = resolved_attrs(referral, policy, outcome: outcome, reason: reason, sources: sources)
          failures.concat(stored_row_failures("#{name}, recorded as #{outcome} #{reason}".strip, attrs))
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "whenever create! stores a row, the stored row is valid and replays to exactly its recorded outcome and reason" do
    at_now do
      policy = create_policy!
      referral = create_referral
      bases = {
        "twelve unavailable" => [ twelve_unavailable, [ "no_alternate_resource", nil ] ],
        "medicaid enrolled and available" => [
          with_source(twelve_unavailable, "medicaid", "status" => "enrolled", "finding" => "available"),
          [ "alternate_resource_available", nil ]
        ],
        "medicaid pending_enrollment unknown" => [
          with_source(twelve_unavailable, "medicaid", "status" => "pending_enrollment", "finding" => "unknown"),
          [ "could_not_determine", "unverified_resources" ]
        ],
        "medicaid enrolled but unavailable (inconsistent)" => [
          with_source(twelve_unavailable, "medicaid", "status" => "enrolled"), nil
        ]
      }
      # Shapes whose keys alone differ from the string-keyed base: accepted
      # exactly when the string-keyed base is. The other shapes may be
      # accepted or refused, but never stored inconsistent.
      key_shapes = {
        "string keys" => ->(sources) { sources },
        "symbol keys" => ->(sources) { symbol_keyed(sources) },
        "alternate sources symbol-keyed" =>
          ->(sources) { sources.each_with_index.map { |s, i| i.even? ? s.transform_keys(&:to_sym) : s } },
        "resource_type a symbol key, the rest strings" =>
          ->(sources) { sources.map { |s| s.transform_keys { |k| k == "resource_type" ? :resource_type : k } } }
      }
      other_shapes = {
        "every finding a symbol value" =>
          ->(sources) { sources.map { |s| s.merge("finding" => s["finding"].to_sym) } },
        "every status a symbol value" =>
          ->(sources) { sources.map { |s| s.merge("status" => s["status"]&.to_sym) } },
        "every resource_type a symbol value" =>
          ->(sources) { sources.map { |s| s.merge("resource_type" => s["resource_type"].to_sym) } }
      }

      failures = []
      bases.each do |base_name, (base_sources, gives)|
        key_shapes.merge(other_shapes).each do |shape_name, shape|
          OUTCOME_PAIRS.each do |outcome, reason|
            expect_accepted = key_shapes.key?(shape_name) ? gives == [ outcome, reason ] : nil
            attrs = resolved_attrs(referral, policy, outcome: outcome, reason: reason, sources: shape.call(base_sources))
            name = "#{base_name}, #{shape_name}, recorded as #{outcome} #{reason}".strip
            failures.concat(stored_row_failures(name, attrs, expect_accepted: expect_accepted))
          end
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  # -- Owner ruling B: save(validate: false) never writes a contradictory row -

  test "save(validate: false) refuses a contradictory row and save!(validate: false) raises, writing nothing" do
    at_now do
      policy = create_policy!
      referral = create_referral
      enrolled_unavailable = with_source(twelve_unavailable, "medicaid", "status" => "enrolled")
      one_available = with_source(twelve_unavailable, "medicaid", "status" => "enrolled", "finding" => "available")

      contradictory = {
        "medicaid enrolled but unavailable, recorded as no_alternate_resource" => -> {
          build_resolved_application(referral, policy, outcome: "no_alternate_resource", reason: nil, sources: enrolled_unavailable)
        },
        "symbol-keyed medicaid enrolled but unavailable, recorded as no_alternate_resource" => -> {
          build_resolved_application(referral, policy, outcome: "no_alternate_resource", reason: nil,
            sources: symbol_keyed(enrolled_unavailable))
        },
        "medicaid enrolled but unavailable on a row naming no policy" => -> {
          build_application(referral).tap { |a| a.sources = enrolled_unavailable }
        },
        "symbol-keyed medicaid enrolled but unavailable on a row naming no policy" => -> {
          build_application(referral).tap { |a| a.sources = symbol_keyed(enrolled_unavailable) }
        },
        "twelve unavailable, recorded as alternate_resource_available" => -> {
          build_resolved_application(referral, policy, outcome: "alternate_resource_available", reason: nil,
            sources: twelve_unavailable)
        },
        "twelve unavailable, recorded as could_not_determine unverified_resources" => -> {
          build_resolved_application(referral, policy, outcome: "could_not_determine", reason: "unverified_resources",
            sources: twelve_unavailable)
        },
        "symbol-keyed twelve unavailable, recorded as could_not_determine unverified_resources" => -> {
          build_resolved_application(referral, policy, outcome: "could_not_determine", reason: "unverified_resources",
            sources: symbol_keyed(twelve_unavailable))
        },
        "medicaid enrolled and available, recorded as no_alternate_resource" => -> {
          build_resolved_application(referral, policy, outcome: "no_alternate_resource", reason: nil, sources: one_available)
        },
        "symbol-keyed medicaid enrolled and available, recorded as no_alternate_resource" => -> {
          build_resolved_application(referral, policy, outcome: "no_alternate_resource", reason: nil,
            sources: symbol_keyed(one_available))
        },
        "an unknown rule type" => -> {
          build_resolved_application(referral, policy, outcome: "no_alternate_resource", reason: nil,
            sources: twelve_unavailable).tap { |a| a.rule_type = "lottery_rules" }
        }
      }

      failures = []
      contradictory.each do |name, build|
        failures.concat(bypass_failures("#{name}: save(validate: false)", accepted: false) { build.call.save(validate: false) })
        failures.concat(bypass_failures("#{name}: save!(validate: false)", accepted: false, bang: true) { build.call.save!(validate: false) })
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "save(validate: false) still writes a consistent row" do
    at_now do
      policy = create_policy!
      referral = create_referral
      consistent = {
        "twelve unavailable, recorded as no_alternate_resource" => -> {
          build_resolved_application(referral, policy, outcome: "no_alternate_resource", reason: nil, sources: twelve_unavailable)
        },
        "symbol-keyed twelve unavailable, recorded as no_alternate_resource" => -> {
          build_resolved_application(referral, policy, outcome: "no_alternate_resource", reason: nil,
            sources: symbol_keyed(twelve_unavailable))
        },
        "no policy in force with an empty sources array" => -> { build_application(referral) }
      }

      failures = []
      consistent.each do |name, build|
        failures.concat(bypass_failures("#{name}: save(validate: false)", accepted: true) { build.call.save(validate: false) })
      end
      assert_empty failures, failures.join("\n")
    end
  end

  # -- Owner ruling: save guard fails closed when the policy cannot be loaded -
  #
  # sources_contradictions must refuse the write when it cannot load the policy
  # needed to check the recorded outcome, never skip the outcome check.

  test "save guard refuses a cross-tenant policy pointer even when sources match the recorded outcome" do
    at_now do
      foreign = with_tenant(OTHER_TENANT) { create_policy! }
      referral = create_referral
      eleven_and_unknown = with_source(twelve_unavailable, "medicaid", "status" => "pending_enrollment", "finding" => "unknown")

      refused = {
        "eleven unavailable and medicaid unknown, recorded no_alternate_resource" => -> {
          build_cross_tenant_policy_row(referral, foreign, outcome: "no_alternate_resource", reason: nil, sources: eleven_and_unknown)
        },
        "twelve unavailable, recorded no_alternate_resource" => -> {
          build_cross_tenant_policy_row(referral, foreign, outcome: "no_alternate_resource", reason: nil, sources: twelve_unavailable)
        }
      }

      failures = []
      refused.each do |name, build|
        application = build.call
        failures << "#{name}: valid? was true" if application.valid?
        failures.concat(policy_guard_bypass_failures(name, build))
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "save guard refuses policy key version and rule_type without a loadable policy id" do
    at_now do
      create_policy!
      referral = create_referral

      application = build_application(referral).tap do |a|
        a.policy_key = "federal_baseline"
        a.policy_version = 1
        a.rule_type = "payer_of_last_resort"
        a.outcome = "no_alternate_resource"
        a.reason = nil
        a.sources = twelve_unavailable
      end

      failures = policy_guard_bypass_failures("policy fields without id", -> { application })
      failures << "policy fields without id: valid? was true" if application.valid?
      assert_empty failures, failures.join("\n")
    end
  end

  test "save guard refuses a determined outcome or unverified_resources with no policy fields" do
    at_now do
      referral = create_referral
      medicaid_available = with_source(twelve_unavailable, "medicaid", "status" => "enrolled", "finding" => "available")
      needs_policy = {
        "no_alternate_resource" => [ "no_alternate_resource", nil, twelve_unavailable ],
        "alternate_resource_available over medicaid enrolled" => [ "alternate_resource_available", nil, medicaid_available ],
        "could_not_determine unverified_resources" => [ "could_not_determine", "unverified_resources", twelve_unavailable ]
      }

      failures = []
      needs_policy.each do |name, (outcome, reason, sources)|
        application = build_application(referral).tap do |a|
          a.outcome = outcome
          a.reason = reason
          a.sources = sources
        end
        failures << "#{name}: valid? was true" if application.valid?
        failures.concat(policy_guard_bypass_failures(name, -> { application }))
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "save guard refuses when policy id names this tenant's policy but key version or rule_type do not match" do
    at_now do
      policy = create_policy!
      referral = create_referral
      mismatches = {
        "policy_version" => ->(a) { a.policy_version = 2 },
        "policy_key" => ->(a) { a.policy_key = "site_baseline" },
        "rule_type" => ->(a) { a.rule_type = nil }
      }

      failures = []
      mismatches.each do |field, mutate|
        application = build_resolved_application(referral, policy, outcome: "no_alternate_resource", reason: nil,
          sources: twelve_unavailable)
        mutate.call(application)
        failures << "#{field}: valid? was true" if application.valid?
        failures.concat(policy_guard_bypass_failures(field, -> { application }))
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "save guard checks the stored policy not an in-memory association tampered with rule_type" do
    at_now do
      policy = create_policy!
      referral = create_referral
      application = build_resolved_application(referral, policy, outcome: "no_alternate_resource", reason: nil,
        sources: twelve_unavailable)
      application.alternate_resource_policy.rule_type = "lottery_rules"

      failures = bypass_failures("tampered association rule_type: save(validate: false)", accepted: true) {
        application.save(validate: false)
      }
      assert_empty failures, failures.join("\n")
    end
  end

  test "save guard refuses when the row copies a tampered policy version the stored policy does not have" do
    at_now do
      create_policy!(version: 1)
      policy_v2 = create_policy!(version: 2)
      referral = create_referral
      application = build_resolved_application(referral, policy_v2, outcome: "no_alternate_resource", reason: nil,
        sources: twelve_unavailable)
      application.alternate_resource_policy_id = Corvid::AlternateResourcePolicy.find_by!(version: 1).id
      application.policy_version = 2

      failures = policy_guard_bypass_failures("row version 2 on stored policy version 1", -> { application })
      failures << "row version 2 on stored policy version 1: valid? was true" if application.valid?
      assert_empty failures, failures.join("\n")
    end
  end

  test "save guard still accepts a consistent row naming this tenant's policy and unresolved rows without policy fields" do
    at_now do
      policy = create_policy!
      referral = create_referral

      accepted = {
        "twelve unavailable, recorded no_alternate_resource" => -> {
          build_resolved_application(referral, policy, outcome: "no_alternate_resource", reason: nil, sources: twelve_unavailable)
        }
      }
      UNRESOLVED_REASONS.each do |reason|
        accepted["#{reason} with no policy fields"] = -> {
          build_application(referral).tap { |a| a.reason = reason }
        }
      end

      failures = []
      accepted.each do |name, build|
        failures.concat(bypass_failures("#{name}: save(validate: false)", accepted: true) { build.call.save(validate: false) })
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

  def replay(application)
    Corvid::AlternateResourcePolicyEvaluator.replay(application)
  end

  # sources with every key a Symbol.
  def symbol_keyed(sources)
    sources.map { |s| s.transform_keys(&:to_sym) }
  end

  # create! attributes of a row that names policy.
  def resolved_attrs(referral, policy, outcome:, reason:, sources:)
    {
      tenant_identifier: referral.tenant_identifier,
      facility_identifier: referral.facility_identifier,
      prc_referral: referral,
      alternate_resource_policy: policy,
      policy_key: policy.policy_key,
      policy_version: policy.version,
      rule_type: policy.rule_type,
      outcome: outcome,
      reason: reason,
      date_of_service: DOS,
      evaluated_at: Time.current,
      sources: sources
    }
  end

  # The ways create!(attrs) broke the stored-row invariant: refused with
  # ActiveRecord::RecordInvalid and nothing written, or stored as a row
  # whose find(id) is valid and replays to exactly the recorded outcome and
  # reason. expect_accepted true or false also requires that answer; nil
  # accepts either. Rolled back afterwards.
  def stored_row_failures(name, attrs, expect_accepted: nil)
    model = Corvid::AlternateResourcePolicyApplication
    failures = []
    model.transaction(requires_new: true) do
      before = model.unscoped.count
      created =
        begin
          model.create!(attrs)
        rescue ActiveRecord::RecordInvalid
          nil
        end

      if created.nil?
        failures << "#{name}: refused, expected it to be stored" if expect_accepted == true
        failures << "#{name}: refused, but the application count changed" unless model.unscoped.count == before
      else
        failures << "#{name}: stored, expected it to be refused" if expect_accepted == false
        stored = model.find(created.id)
        unless stored.valid?
          failures << "#{name}: stored row is invalid on find (#{stored.errors.full_messages.join('; ')})"
        end
        unless [ stored.outcome, stored.reason ] == [ attrs[:outcome], attrs[:reason] ]
          failures << "#{name}: stored #{stored.outcome.inspect} #{stored.reason.inspect}"
        end
        result = replay(stored)
        unless [ result.outcome, result.reason ] == [ attrs[:outcome], attrs[:reason] ]
          failures << "#{name}: stored row replays to #{result.outcome.inspect} #{result.reason.inspect}, " \
            "recorded #{attrs[:outcome].inspect} #{attrs[:reason].inspect}"
        end
      end
      raise ActiveRecord::Rollback
    end
    failures
  rescue StandardError => e
    raise if e.is_a?(NameError)

    [ "#{name}: raised #{e.class} (#{e.message})" ]
  end

  # Runs the block, a save or save! that skips validation, in a savepoint
  # and returns the ways it fell short. accepted: true needs a true return
  # and one row written; accepted: false needs a false return (save) or
  # ActiveRecord::RecordNotSaved or RecordInvalid (save!, bang: true), raised by the
  # model before the database is asked, and no row written. Rolled back
  # afterwards.
  def build_cross_tenant_policy_row(referral, foreign_policy, outcome:, reason:, sources:)
    build_application(referral).tap do |application|
      application.alternate_resource_policy_id = foreign_policy.id
      application.policy_key = foreign_policy.policy_key
      application.policy_version = foreign_policy.version
      application.rule_type = foreign_policy.rule_type
      application.outcome = outcome
      application.reason = reason
      application.sources = sources
    end
  end

  def policy_guard_bypass_failures(name, build)
    bypass_failures("#{name}: save(validate: false)", accepted: false) { build.call.save(validate: false) } +
      bypass_failures("#{name}: save!(validate: false)", accepted: false, bang: true) { build.call.save!(validate: false) }
  end

  def bypass_failures(name, accepted:, bang: false)
    model = Corvid::AlternateResourcePolicyApplication
    failures = []
    model.transaction(requires_new: true) do
      before = model.unscoped.count
      begin
        returned = model.transaction(requires_new: true) { yield }
        if accepted && returned != true
          failures << "#{name}: returned #{returned.inspect}, expected true"
        elsif !accepted && returned != false
          failures << "#{name}: returned #{returned.inspect}, expected false or a refusal"
        end
      rescue ActiveRecord::RecordNotSaved, ActiveRecord::RecordInvalid => e
        if accepted
          failures << "#{name}: raised #{e.class}, expected it to be written"
        elsif !bang
          failures << "#{name}: raised #{e.class}, expected save to return false"
        end
      rescue StandardError => e
        raise if e.is_a?(NameError)

        failures << "#{name}: raised #{e.class} (#{e.message.lines.first&.strip})"
      end
      expected_count = accepted ? before + 1 : before
      actual = model.unscoped.count
      failures << "#{name}: the application count went from #{before} to #{actual}" unless actual == expected_count
      raise ActiveRecord::Rollback
    end
    failures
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
