# frozen_string_literal: true

require "test_helper"

# corvid#976: a referral records each contact attempt (channel + outcome) as an
# append-only, codes-only row. Recording an attempt never moves the referral's
# status or fulfilment (that stays with #815). Absence of attempts is absence
# of data: no count beyond 0 and no latest outcome, never a default.
class Corvid::ReferralContactAttemptTest < ActiveSupport::TestCase
  TENANT = "tnt_976"
  OTHER_TENANT = "tnt_976_other"
  FACILITY = "fac_976"
  STAFF = "staff_976_1"
  T0 = Time.utc(2026, 3, 2, 15, 0, 0)

  def build_referral(suffix = "a")
    kase = Corvid::Case.create!(patient_identifier: "pt_976_#{suffix}", facility_identifier: FACILITY)
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_976_#{suffix}", facility_identifier: FACILITY)
  end

  def record(referral, outcome: "not_reached", channel: "phone", at: T0, **extra)
    Corvid::ReferralContactAttempt.create!(
      { prc_referral: referral, facility_identifier: FACILITY, attempted_at: at, channel: channel,
        outcome: outcome, confirmed_by_identifier: STAFF }.merge(extra)
    )
  end

  # Runs a statement expected to fail at the database inside a savepoint so the
  # surrounding test transaction stays usable.
  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_row(referral, overrides = {})
    { tenant_identifier: TENANT, facility_identifier: FACILITY, prc_referral_id: referral.id,
      attempted_at: T0, channel: "phone", outcome: "not_reached",
      confirmed_by_identifier: STAFF }.merge(overrides)
  end

  # -- constants and schema -------------------------------------------------

  test "channel and outcome codes are exactly the issue's code lists" do
    assert_equal %w[phone text mail in_person outreach_app portal], Corvid::ReferralContactAttempt::CHANNELS
    assert_equal %w[reached reached_declined not_reached wrong_number], Corvid::ReferralContactAttempt::OUTCOMES
  end

  test "table is corvid_referral_contact_attempts with the pinned columns" do
    assert_equal "corvid_referral_contact_attempts", Corvid::ReferralContactAttempt.table_name
    expected = %w[id tenant_identifier facility_identifier prc_referral_id attempted_at channel outcome
                  appointment_on confirmed_by_identifier corrects_attempt_id created_at updated_at]
    assert_equal expected.sort, Corvid::ReferralContactAttempt.column_names.sort
  end

  test "there is no free-text column, so no new PHI surface" do
    names = Corvid::ReferralContactAttempt.column_names
    forbidden = %w[notes note reason rationale name comment description detail text]
    forbidden.each do |word|
      assert names.none? { |n| n.include?(word) }, "column containing #{word.inspect} found in #{names.inspect}"
    end
    string_columns = Corvid::ReferralContactAttempt.columns.select { |c| %i[string text].include?(c.type) }.map(&:name)
    allowed = %w[tenant_identifier facility_identifier channel outcome confirmed_by_identifier]
    assert_equal [], string_columns - allowed
  end

  test "required columns are NOT NULL and facility_identifier and appointment_on are nullable" do
    cols = Corvid::ReferralContactAttempt.columns_hash
    %w[tenant_identifier prc_referral_id attempted_at channel outcome confirmed_by_identifier].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
    %w[facility_identifier appointment_on corrects_attempt_id].each do |c|
      assert_equal true, cols.fetch(c).null, "#{c} should be nullable"
    end
  end

  # -- recording ------------------------------------------------------------

  test "records an attempt with channel, outcome, appointment date and confirming staff" do
    with_tenant(TENANT) do
      referral = build_referral
      attempt = record(referral, outcome: "reached", channel: "portal", appointment_on: Date.new(2026, 4, 1))

      attempt.reload
      assert_equal TENANT, attempt.tenant_identifier
      assert_equal referral.id, attempt.prc_referral_id
      assert_equal "portal", attempt.channel
      assert_equal "reached", attempt.outcome
      assert_equal Date.new(2026, 4, 1), attempt.appointment_on
      assert_equal STAFF, attempt.confirmed_by_identifier
      assert_nil attempt.corrects_attempt_id
    end
  end

  test "every channel and outcome code is accepted" do
    with_tenant(TENANT) do
      referral = build_referral
      Corvid::ReferralContactAttempt::CHANNELS.each { |c| assert record(referral, channel: c).persisted? }
      Corvid::ReferralContactAttempt::OUTCOMES.each { |o| assert record(referral, outcome: o).persisted? }
    end
  end

  test "an unknown channel or outcome is invalid and not saved" do
    with_tenant(TENANT) do
      referral = build_referral
      bad_channel = Corvid::ReferralContactAttempt.new(
        prc_referral: referral, attempted_at: T0, channel: "carrier_pigeon", outcome: "reached",
        confirmed_by_identifier: STAFF
      )
      bad_outcome = Corvid::ReferralContactAttempt.new(
        prc_referral: referral, attempted_at: T0, channel: "phone", outcome: "ghosted",
        confirmed_by_identifier: STAFF
      )
      refute bad_channel.save
      refute bad_outcome.save
      assert bad_channel.errors[:channel].any?
      assert bad_outcome.errors[:outcome].any?
      assert_equal 0, referral.contact_attempts.count
    end
  end

  test "channel, outcome and attempted_at are required" do
    with_tenant(TENANT) do
      referral = build_referral
      %i[channel outcome attempted_at].each do |attr|
        attempt = Corvid::ReferralContactAttempt.new(
          prc_referral: referral, attempted_at: T0, channel: "phone", outcome: "reached",
          confirmed_by_identifier: STAFF
        )
        attempt[attr] = nil
        refute attempt.save, "#{attr} nil should be refused"
        assert attempt.errors[attr].any?
      end
      assert_equal 0, referral.contact_attempts.count
    end
  end

  test "an attempt without a confirming staff identifier is refused and nothing is saved" do
    with_tenant(TENANT) do
      referral = build_referral
      [ nil, "", "   " ].each do |blank|
        attempt = Corvid::ReferralContactAttempt.new(
          prc_referral: referral, attempted_at: T0, channel: "phone", outcome: "not_reached",
          confirmed_by_identifier: blank
        )
        refute attempt.save, "blank #{blank.inspect} should be refused"
        assert attempt.errors[:confirmed_by_identifier].any?
      end
      assert_equal 0, Corvid::ReferralContactAttempt.count
    end
  end

  test "an attempt needs a referral" do
    with_tenant(TENANT) do
      attempt = Corvid::ReferralContactAttempt.new(
        attempted_at: T0, channel: "phone", outcome: "reached", confirmed_by_identifier: STAFF
      )
      refute attempt.save
      assert attempt.errors[:prc_referral].any?
    end
  end

  # -- database constraints (bypass model validation) -----------------------

  test "the database rejects an unknown channel" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects { Corvid::ReferralContactAttempt.insert_all([ raw_row(referral, channel: "carrier_pigeon") ]) }
      assert_equal 0, Corvid::ReferralContactAttempt.count
    end
  end

  test "the database rejects an unknown outcome" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects { Corvid::ReferralContactAttempt.insert_all([ raw_row(referral, outcome: "ghosted") ]) }
      assert_equal 0, Corvid::ReferralContactAttempt.count
    end
  end

  test "the database rejects a missing confirming staff identifier" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects { Corvid::ReferralContactAttempt.insert_all([ raw_row(referral, confirmed_by_identifier: nil) ]) }
      assert_equal 0, Corvid::ReferralContactAttempt.count
    end
  end

  test "the database rejects a whitespace-only confirming staff identifier" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects { Corvid::ReferralContactAttempt.insert_all([ raw_row(referral, confirmed_by_identifier: "   ") ]) }
      assert_equal 0, Corvid::ReferralContactAttempt.count
    end
  end

  test "the database rejects a missing tenant identifier" do
    with_tenant(TENANT) do
      referral = build_referral
      # unscoped: insert_all merges the TenantScoped default scope's create attributes into every
      # row, which would silently replace the explicit nil with the current tenant and bypass the
      # NOT NULL constraint this test exists to exercise.
      assert_db_rejects do
        Corvid::ReferralContactAttempt.unscoped.insert_all([ raw_row(referral, tenant_identifier: nil) ])
      end
      assert_equal 0, Corvid::ReferralContactAttempt.unscoped.count
    end
  end

  test "the database accepts a valid raw row (the constraint tests are not vacuous)" do
    with_tenant(TENANT) do
      referral = build_referral
      Corvid::ReferralContactAttempt.insert_all([ raw_row(referral) ])
      assert_equal 1, Corvid::ReferralContactAttempt.count
    end
  end

  # -- ordering -------------------------------------------------------------

  test "three failed phone attempts are kept in order and counted" do
    with_tenant(TENANT) do
      referral = build_referral
      first = record(referral, at: T0)
      second = record(referral, at: T0 + 1.day)
      third = record(referral, at: T0 + 2.days)

      assert_equal 3, referral.contact_attempt_count
      assert_equal "not_reached", referral.latest_contact_outcome
      assert_equal [ first.id, second.id, third.id ], referral.contact_attempts.chronological.pluck(:id)
    end
  end

  test "chronological orders by attempted_at, not insertion order" do
    with_tenant(TENANT) do
      referral = build_referral
      late = record(referral, at: T0 + 3.days)
      early = record(referral, at: T0)
      mid = record(referral, at: T0 + 1.day)

      assert_equal [ early.id, mid.id, late.id ], referral.contact_attempts.chronological.pluck(:id)
      assert_equal [ late.id, mid.id, early.id ], referral.contact_attempts.reverse_chronological.pluck(:id)
    end
  end

  test "ties on attempted_at break by insertion order and the two scopes are exact reverses" do
    with_tenant(TENANT) do
      referral = build_referral
      first = record(referral, outcome: "not_reached", at: T0)
      second = record(referral, outcome: "reached", at: T0)

      assert_equal [ first.id, second.id ], referral.contact_attempts.chronological.pluck(:id)
      assert_equal [ second.id, first.id ], referral.contact_attempts.reverse_chronological.pluck(:id)
      assert_equal "reached", referral.latest_contact_outcome
    end
  end

  # -- count and latest outcome ----------------------------------------------

  test "a referral with no attempts has a count of 0 and no latest outcome" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_equal 0, referral.contact_attempt_count
      assert_nil referral.latest_contact_outcome
    end
  end

  test "count and latest outcome reflect attempts recorded after the referral was loaded" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_equal 0, referral.contact_attempt_count
      assert_nil referral.latest_contact_outcome

      record(referral, outcome: "wrong_number", at: T0)
      assert_equal 1, referral.contact_attempt_count
      assert_equal "wrong_number", referral.latest_contact_outcome
    end
  end

  test "count and latest outcome are per referral" do
    with_tenant(TENANT) do
      one = build_referral("one")
      two = build_referral("two")
      record(one, outcome: "reached", at: T0)
      record(two, outcome: "not_reached", at: T0 + 1.day)
      record(two, outcome: "not_reached", at: T0 + 2.days)

      assert_equal 1, one.contact_attempt_count
      assert_equal "reached", one.latest_contact_outcome
      assert_equal 2, two.contact_attempt_count
      assert_equal "not_reached", two.latest_contact_outcome
    end
  end

  # -- corrections ------------------------------------------------------------

  test "a correction is a new attempt that names the one it corrects and leaves it unchanged" do
    with_tenant(TENANT) do
      referral = build_referral
      original = record(referral, outcome: "not_reached", at: T0)
      snapshot = original.reload.attributes

      correction = record(referral, outcome: "reached", at: T0 + 1.hour, corrects_attempt: original)

      assert_equal original.id, correction.reload.corrects_attempt_id
      assert_equal original, correction.corrects_attempt
      assert_equal 2, referral.contact_attempt_count
      assert_equal "reached", referral.latest_contact_outcome
      assert_equal snapshot, original.reload.attributes
    end
  end

  test "a correction cannot name an attempt on a different referral" do
    with_tenant(TENANT) do
      one = build_referral("one")
      two = build_referral("two")
      elsewhere = record(two, at: T0)

      correction = Corvid::ReferralContactAttempt.new(
        prc_referral: one, attempted_at: T0 + 1.hour, channel: "phone", outcome: "reached",
        confirmed_by_identifier: STAFF, corrects_attempt: elsewhere
      )
      refute correction.save
      assert correction.errors[:corrects_attempt].any?
      assert_equal 0, one.contact_attempt_count
    end
  end

  test "a correction cannot name an attempt in a different tenant" do
    other = nil
    with_tenant(OTHER_TENANT) { other = record(build_referral("other"), at: T0) }

    with_tenant(TENANT) do
      referral = build_referral
      correction = Corvid::ReferralContactAttempt.new(
        prc_referral: referral, attempted_at: T0 + 1.hour, channel: "phone", outcome: "reached",
        confirmed_by_identifier: STAFF
      )
      correction.corrects_attempt_id = other.id
      refute correction.save
      assert_equal 0, referral.contact_attempt_count
    end
  end

  test "corrects_attempt is optional" do
    with_tenant(TENANT) do
      assert_nil record(build_referral).corrects_attempt
    end
  end

  test "a correction naming a different tenant's attempt is refused on corrects_attempt" do
    other = nil
    with_tenant(OTHER_TENANT) { other = record(build_referral("other_ce"), at: T0) }

    with_tenant(TENANT) do
      correction = Corvid::ReferralContactAttempt.new(
        prc_referral: build_referral("ce"), attempted_at: T0 + 1.hour, channel: "phone", outcome: "reached",
        confirmed_by_identifier: STAFF
      )
      correction.corrects_attempt_id = other.id
      refute correction.save
      assert correction.errors[:corrects_attempt].any?
    end
  end

  test "a corrected attempt is superseded even when its correction is back-dated" do
    with_tenant(TENANT) do
      referral = build_referral
      original = record(referral, outcome: "not_reached", at: T0 + 2.hours)
      record(referral, outcome: "reached", at: T0 + 1.hour, corrects_attempt: original)

      assert_equal 2, referral.contact_attempt_count
      assert_equal "reached", referral.latest_contact_outcome
    end
  end

  test "corrections do not break normal ordering against an unrelated later attempt" do
    with_tenant(TENANT) do
      referral = build_referral
      original = record(referral, outcome: "reached", at: T0)
      record(referral, outcome: "not_reached", at: T0 + 1.hour, corrects_attempt: original)
      record(referral, outcome: "wrong_number", at: T0 + 2.hours)

      assert_equal 3, referral.contact_attempt_count
      assert_equal "wrong_number", referral.latest_contact_outcome
    end
  end

  test "a correction of a correction supersedes the chain even when dated earliest" do
    with_tenant(TENANT) do
      referral = build_referral
      a = record(referral, outcome: "reached", at: T0 + 3.hours)
      c1 = record(referral, outcome: "not_reached", at: T0 + 2.hours, corrects_attempt: a)
      record(referral, outcome: "wrong_number", at: T0 + 1.hour, corrects_attempt: c1)

      assert_equal 3, referral.contact_attempt_count
      assert_equal "wrong_number", referral.latest_contact_outcome
    end
  end

  # -- future-dated attempts --------------------------------------------------

  test "an attempt dated more than five minutes in the future is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      attempt = Corvid::ReferralContactAttempt.new(
        prc_referral: referral, attempted_at: Time.current + 10.minutes, channel: "phone", outcome: "reached",
        confirmed_by_identifier: STAFF
      )
      refute attempt.save
      assert attempt.errors[:attempted_at].any?
      assert_equal 0, referral.contact_attempt_count
    end
  end

  test "an attempt a minute ahead of the clock is accepted as clock skew" do
    with_tenant(TENANT) do
      referral = build_referral
      attempt = Corvid::ReferralContactAttempt.new(
        prc_referral: referral, attempted_at: Time.current + 1.minute, channel: "phone", outcome: "reached",
        confirmed_by_identifier: STAFF
      )
      assert attempt.valid?, attempt.errors.full_messages.inspect
    end
  end

  test "the future tolerance follows the clock" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(T0) do
        too_far = Corvid::ReferralContactAttempt.new(
          prc_referral: referral, attempted_at: T0 + 6.minutes, channel: "phone", outcome: "reached",
          confirmed_by_identifier: STAFF
        )
        refute too_far.valid?
        assert too_far.errors[:attempted_at].any?
        assert record(referral, at: T0 + 4.minutes).persisted?
      end
    end
  end

  # -- appointment date -------------------------------------------------------

  test "an unparseable appointment date is refused and nothing is saved" do
    with_tenant(TENANT) do
      referral = build_referral
      attempt = Corvid::ReferralContactAttempt.new(
        prc_referral: referral, attempted_at: T0, channel: "phone", outcome: "reached",
        confirmed_by_identifier: STAFF, appointment_on: "not a date"
      )
      refute attempt.save
      assert attempt.errors[:appointment_on].any?
      assert_equal 0, referral.contact_attempt_count
    end
  end

  test "a nil appointment date stays valid" do
    with_tenant(TENANT) do
      attempt = record(build_referral, outcome: "reached", appointment_on: nil)
      assert attempt.persisted?
      assert_nil attempt.reload.appointment_on
    end
  end

  # -- a correction is corrected at most once -----------------------------------

  test "a correction may not be corrected twice" do
    with_tenant(TENANT) do
      referral = build_referral
      original = record(referral, outcome: "not_reached", at: T0)
      record(referral, outcome: "reached", at: T0 + 1.hour, corrects_attempt: original)

      second = Corvid::ReferralContactAttempt.new(
        prc_referral: referral, attempted_at: T0 + 2.hours, channel: "phone", outcome: "wrong_number",
        confirmed_by_identifier: STAFF, corrects_attempt: original
      )
      refute second.save
      assert second.errors[:corrects_attempt].any?
      assert_equal 2, referral.contact_attempt_count
    end
  end

  test "the database rejects a second row correcting the same attempt" do
    with_tenant(TENANT) do
      referral = build_referral
      original = record(referral, at: T0)
      Corvid::ReferralContactAttempt.insert_all([ raw_row(referral, corrects_attempt_id: original.id) ])

      assert_db_rejects do
        # insert_all! raises on a unique conflict; plain insert_all adds ON CONFLICT DO NOTHING and skips silently.
        Corvid::ReferralContactAttempt.insert_all!(
          [ raw_row(referral, corrects_attempt_id: original.id, attempted_at: T0 + 1.hour) ]
        )
      end
      assert_equal 2, Corvid::ReferralContactAttempt.count
    end
  end

  # -- append-only ------------------------------------------------------------

  # update/save returns false or raises; either way the row must be unchanged.
  def refused?
    result = yield
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError
    true
  end

  test "a recorded attempt cannot be updated" do
    with_tenant(TENANT) do
      attempt = record(build_referral, outcome: "not_reached")

      assert refused? { attempt.update(outcome: "reached") }, "update should be refused"
      assert refused? { attempt.update!(channel: "mail") }, "update! should be refused"
      attempt.outcome = "wrong_number"
      assert refused? { attempt.save }, "save should be refused"

      fresh = Corvid::ReferralContactAttempt.find(attempt.id)
      assert_equal "not_reached", fresh.outcome
      assert_equal "phone", fresh.channel
    end
  end

  test "a recorded attempt cannot be destroyed" do
    with_tenant(TENANT) do
      attempt = record(build_referral)

      assert refused? { attempt.destroy }, "destroy should be refused"
      assert refused? { attempt.destroy! }, "destroy! should be refused"
      assert Corvid::ReferralContactAttempt.exists?(attempt.id)
    end
  end

  test "a referral with attempts cannot be destroyed out from under them" do
    with_tenant(TENANT) do
      referral = build_referral
      attempt = record(referral)

      assert refused? { referral.destroy }, "referral destroy should be refused while attempts exist"
      assert Corvid::ReferralContactAttempt.exists?(attempt.id)
      assert Corvid::PrcReferral.exists?(referral.id)
    end
  end

  # -- status and fulfilment untouched ----------------------------------------

  test "recording attempts changes neither the referral status nor its fulfilment" do
    with_tenant(TENANT) do
      referral = build_referral
      status_before = referral.status
      fulfilment_before = Corvid::ReferralFulfilment.status(referral)
      updated_before = referral.reload.updated_at

      3.times { |i| record(referral, outcome: "not_reached", at: T0 + i.days) }
      record(referral, outcome: "reached", at: T0 + 4.days, appointment_on: Date.new(2026, 4, 1))

      referral.reload
      assert_equal status_before, referral.status
      assert_equal fulfilment_before, Corvid::ReferralFulfilment.status(referral)
      assert_equal updated_before, referral.updated_at
      assert_equal 0, Corvid::ReferralFulfilmentReport.where(prc_referral_id: referral.id).count
    end
  end

  # -- no cross-tenant oracle, malformed inputs, ambiguous dates (#976 review) --

  def build_attempt(referral, **attrs)
    Corvid::ReferralContactAttempt.new(
      { prc_referral: referral, attempted_at: T0, channel: "phone", outcome: "reached",
        confirmed_by_identifier: STAFF }.merge(attrs)
    )
  end

  test "a correction naming another tenant's attempt gives the same errors whether it was corrected, not corrected, or missing" do
    corrected = uncorrected = nil
    with_tenant(OTHER_TENANT) do
      referral = build_referral("oracle_a")
      corrected = record(referral, at: T0)
      record(referral, outcome: "reached", at: T0 + 1.hour, corrects_attempt: corrected)
      uncorrected = record(build_referral("oracle_b"), at: T0)
    end
    missing_id = [ corrected.id, uncorrected.id ].max + 100_000

    with_tenant(TENANT) do
      referral = build_referral("oracle")
      results = [ corrected.id, uncorrected.id, missing_id ].map do |id|
        attempt = build_attempt(referral, attempted_at: T0 + 2.hours)
        attempt.corrects_attempt_id = id
        refute attempt.valid?
        assert attempt.errors[:corrects_attempt].any?
        attempt.errors.to_hash
      end

      assert_equal results[1], results[0], "corrected foreign id must look like an uncorrected one"
      assert_equal results[1], results[2], "missing id must look like an existing foreign one"
    end
  end

  test "a same-tenant correction of an already corrected attempt is still refused on corrects_attempt" do
    with_tenant(TENANT) do
      referral = build_referral("once")
      original = record(referral, at: T0)
      record(referral, at: T0 + 1.hour, corrects_attempt: original)

      again = build_attempt(referral, attempted_at: T0 + 2.hours, corrects_attempt: original)
      refute again.valid?
      assert again.errors[:corrects_attempt].any?
    end
  end

  test "malformed appointment_on and attempted_at values are validation errors, not exceptions" do
    with_tenant(TENANT) do
      referral = build_referral("malformed")
      { appointment_on: [ 0, true ], attempted_at: [ 0 ] }.each do |attr, values|
        values.each do |value|
          attempt = build_attempt(referral, attr => value)
          refute attempt.valid?, "#{attr}: #{value.inspect} should be invalid"
          assert attempt.errors[attr].any?, "#{attr}: #{value.inspect} should error on #{attr}"
          saved = nil
          assert_nothing_raised { saved = attempt.save }
          assert_equal false, saved
        end
      end
      assert_equal 0, referral.contact_attempt_count
    end
  end

  test "a string appointment date must be ISO-8601 and ambiguous forms are refused" do
    with_tenant(TENANT) do
      referral = build_referral("iso")
      [ "03/04/2026", "1/2/3", "   " ].each do |value|
        attempt = build_attempt(referral, appointment_on: value)
        refute attempt.valid?, "#{value.inspect} should be refused"
        assert attempt.errors[:appointment_on].any?
      end

      iso = build_attempt(referral, appointment_on: "2026-04-03")
      assert iso.valid?, iso.errors.full_messages.inspect
      assert_equal Date.new(2026, 4, 3), iso.appointment_on
      assert build_attempt(referral, appointment_on: Date.new(2026, 4, 3)).valid?
      assert build_attempt(referral, appointment_on: nil).valid?
    end
  end

  test "an implausibly early attempted_at is refused as a mistyped date" do
    with_tenant(TENANT) do
      referral = build_referral("early")
      [ "1/2/3", Time.zone.parse("1999-12-31") ].each do |value|
        attempt = build_attempt(referral, attempted_at: value)
        refute attempt.valid?, "#{value.inspect} should be refused"
        assert attempt.errors[:attempted_at].any?
      end
      assert build_attempt(referral, attempted_at: Time.zone.parse("2000-01-01")).valid?
    end
  end

  # -- tenant isolation -------------------------------------------------------

  test "another tenant's attempts are invisible" do
    with_tenant("tnt_a") { record(build_referral("iso"), at: T0) }

    with_tenant("tnt_b") do
      assert_equal 0, Corvid::ReferralContactAttempt.count
      assert_empty Corvid::ReferralContactAttempt.all.to_a
    end
    with_tenant("tnt_a") { assert_equal 1, Corvid::ReferralContactAttempt.count }
  end

  test "attempts take the current tenant when none is given" do
    with_tenant(TENANT) do
      assert_equal TENANT, record(build_referral).tenant_identifier
    end
  end

  test "an attempt whose tenant differs from its referral's tenant is invalid" do
    referral = nil
    with_tenant("tnt_a") { referral = build_referral("xt") }

    with_tenant("tnt_b") do
      attempt = Corvid::ReferralContactAttempt.new(
        prc_referral: referral, attempted_at: T0, channel: "phone", outcome: "reached",
        confirmed_by_identifier: STAFF
      )
      refute attempt.valid?
      assert_match(/same tenant/, attempt.errors[:prc_referral].first)
    end
  end
end
