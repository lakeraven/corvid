# frozen_string_literal: true

require "test_helper"
require_relative "../../support/db_constraint_helpers"
require_relative "../../support/case_referral_builders"

# corvid#1202: staff record a referral follow-up (channel, outcome, optional
# appointment and barrier codes) as an append-only, tenant-scoped row. Barrier
# notes are vault tokens only. Recording a follow-up never moves the referral's
# status or fulfilment. A raw outreach result without a confirmer is refused.
class Corvid::ReferralFollowUpTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  include DbConstraintHelpers

  TENANT = "tnt_1202"
  OTHER_TENANT = "tnt_1202_other"
  FACILITY = "fac_1202"
  STAFF = "staff-tok-1"
  NOTE_TOKEN = "nt_01SYNTHETIC"
  OTHER_FACILITY = "fac_1202_other"
  CONTACT_ON = Date.new(2001, 3, 17)
  APPOINTMENT_ON = Date.new(2001, 4, 2)
  # Not valid UTF-8; built at runtime so the source stays clean.
  INVALID_UTF8 = "2001-03-1\xFF".dup.force_encoding("UTF-8")

  teardown do
    Corvid::ReferralFollowUp.unscoped.delete_all if Corvid.const_defined?(:ReferralFollowUp)
  end

  def build_referral(suffix = "a", **attrs)
    kase = create_case_row(patient_identifier: "pt_1202_#{suffix}", facility_identifier: FACILITY)
    create_prc_referral_row(kase: kase, referral_identifier: "ref-001", facility_identifier: FACILITY, **attrs)
  end

  def build_referral_without_facility(suffix = "nf")
    kase = create_case_row(patient_identifier: "pt_1202_#{suffix}")
    create_prc_referral_row(kase: kase, referral_identifier: "ref-nf-#{suffix}")
  end

  def valid_attrs(referral, **overrides)
    { prc_referral: referral, contacted_on: CONTACT_ON, channel: "staff_call", outcome: "reached",
      confirmed_by_identifier: STAFF }.merge(overrides)
  end

  def build_follow_up(referral, **overrides)
    Corvid::ReferralFollowUp.new(valid_attrs(referral, **overrides))
  end

  def record(referral, **overrides)
    Corvid::ReferralFollowUp.create!(valid_attrs(referral, **overrides))
  end

  def raw_row(referral, overrides = {})
    { tenant_identifier: TENANT, prc_referral_id: referral.id, contacted_on: CONTACT_ON,
      channel: "staff_call", outcome: "reached", confirmed_by_identifier: STAFF,
      barrier_codes: [] }.merge(overrides)
  end

  def assert_refused_on(referral, attr, **overrides)
    follow_up = build_follow_up(referral, **overrides)
    count_before = Corvid::ReferralFollowUp.unscoped.count
    refute follow_up.save, "#{overrides.inspect} should be refused"
    assert follow_up.errors[attr].any?, "expected error on #{attr}, got #{follow_up.errors.to_hash}"
    assert_equal count_before, Corvid::ReferralFollowUp.unscoped.count
  end

  # Assigns a mutable String of free text, reads the attribute once, then
  # replaces the original object with a valid value; save must refuse the row.
  def assert_mutated_string_refused(referral, attr, free_text, valid_value)
    mutable = +free_text
    follow_up = build_follow_up(referral, attr => mutable)
    follow_up.public_send(attr)
    mutable.replace(valid_value)
    count_before = Corvid::ReferralFollowUp.unscoped.count
    refute follow_up.save, "in-place mutation of #{attr} should be refused"
    assert follow_up.errors[attr].any?, "expected error on #{attr}, got #{follow_up.errors.to_hash}"
    assert_equal count_before, Corvid::ReferralFollowUp.unscoped.count
  end

  # -- constants and schema -------------------------------------------------

  test "channel, outcome and barrier code lists are exactly the pinned lists" do
    assert_equal %w[staff_call outreach_app portal], Corvid::ReferralFollowUp::CHANNELS
    assert_equal %w[reached not_reached declined], Corvid::ReferralFollowUp::OUTCOMES
    assert_equal %w[transport cost unaware other], Corvid::ReferralFollowUp::BARRIER_CODES
  end

  test "confirmer and vault token patterns are pinned" do
    assert_equal(/\A[A-Za-z0-9._-]{1,64}\z/, Corvid::ReferralFollowUp::IDENTIFIER)
    assert_equal(/\A[a-z]{2,4}_[A-Za-z0-9-]{1,128}\z/, Corvid::ReferralFollowUp::VAULT_TOKEN)
  end

  test "table is corvid_referral_follow_ups with the pinned columns" do
    assert_equal "corvid_referral_follow_ups", Corvid::ReferralFollowUp.table_name
    expected = %w[id tenant_identifier facility_identifier prc_referral_id contacted_on channel outcome
                  appointment_on barrier_codes barrier_note_token confirmed_by_identifier created_at updated_at]
    assert_equal expected.sort, Corvid::ReferralFollowUp.column_names.sort
  end

  test "there is no plaintext barrier note column" do
    names = Corvid::ReferralFollowUp.column_names
    refute_includes names, "barrier_note"
    %w[notes note reason comment description detail text].each do |word|
      assert names.none? { |n| n != "barrier_note_token" && n.include?(word) },
             "column containing #{word.inspect} in #{names.inspect}"
    end
    with_tenant(TENANT) do
      refute Corvid::ReferralFollowUp.new.respond_to?(:barrier_note)
    end
  end

  test "required columns are NOT NULL and facility, appointment and note token are nullable" do
    cols = Corvid::ReferralFollowUp.columns_hash
    %w[tenant_identifier prc_referral_id contacted_on channel outcome confirmed_by_identifier].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
    %w[facility_identifier appointment_on barrier_note_token].each do |c|
      assert_equal true, cols.fetch(c).null, "#{c} should be nullable"
    end
    assert_equal false, cols.fetch("barrier_codes").null, "barrier_codes should be NOT NULL"
    with_tenant(TENANT) do
      assert_equal [], Corvid::ReferralFollowUp.new.barrier_codes
    end
  end

  # -- recording ------------------------------------------------------------

  test "records a follow-up with channel, outcome, appointment, barriers and vault note" do
    with_tenant(TENANT) do
      referral = build_referral
      follow_up = record(
        referral, channel: "portal", outcome: "reached", appointment_on: APPOINTMENT_ON,
        barrier_codes: %w[transport cost], barrier_note_token: NOTE_TOKEN, facility_identifier: FACILITY
      )
      follow_up.reload
      assert_equal TENANT, follow_up.tenant_identifier
      assert_equal FACILITY, follow_up.facility_identifier
      assert_equal referral.id, follow_up.prc_referral_id
      assert_equal CONTACT_ON, follow_up.contacted_on
      assert_equal "portal", follow_up.channel
      assert_equal "reached", follow_up.outcome
      assert_equal APPOINTMENT_ON, follow_up.appointment_on
      assert_equal %w[transport cost], follow_up.barrier_codes
      assert_equal NOTE_TOKEN, follow_up.barrier_note_token
      assert_equal STAFF, follow_up.confirmed_by_identifier
      assert_equal [ follow_up ], referral.referral_follow_ups.to_a
    end
  end

  test "every channel, outcome and barrier code is accepted" do
    with_tenant(TENANT) do
      referral = build_referral
      Corvid::ReferralFollowUp::CHANNELS.each { |c| assert record(referral, channel: c).persisted? }
      Corvid::ReferralFollowUp::OUTCOMES.each { |o| assert record(referral, outcome: o).persisted? }
      Corvid::ReferralFollowUp::BARRIER_CODES.each { |b| assert record(referral, barrier_codes: [ b ]).persisted? }
    end
  end

  test "an unknown channel or outcome is invalid and not saved" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_refused_on(referral, :channel, channel: "carrier_pigeon")
      assert_refused_on(referral, :outcome, outcome: "ghosted")
      assert_equal 0, referral.referral_follow_ups.count
    end
  end

  test "contacted_on channel outcome and confirmer are required" do
    with_tenant(TENANT) do
      referral = build_referral
      %i[contacted_on channel outcome confirmed_by_identifier].each do |attr|
        follow_up = build_follow_up(referral)
        follow_up[attr] = nil
        refute follow_up.save, "#{attr} nil should be refused"
        assert follow_up.errors[attr].any?
      end
      assert_equal 0, referral.referral_follow_ups.count
    end
  end

  test "a follow-up without a confirming person is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      [ nil, "", "   " ].each do |blank|
        assert_refused_on(referral, :confirmed_by_identifier, confirmed_by_identifier: blank)
      end
      assert_refused_on(referral, :confirmed_by_identifier, confirmed_by_identifier: 42)
    end
  end

  test "a follow-up needs a referral" do
    with_tenant(TENANT) do
      follow_up = Corvid::ReferralFollowUp.new(
        contacted_on: CONTACT_ON, channel: "staff_call", outcome: "reached", confirmed_by_identifier: STAFF
      )
      refute follow_up.save
      assert follow_up.errors[:prc_referral].any?
    end
  end

  # -- contacted_on and appointment_on ----------------------------------------

  test "contacted_on accepts Date or ISO YYYY-MM-DD and refuses ambiguous values" do
    with_tenant(TENANT) do
      referral = build_referral
      iso = build_follow_up(referral, contacted_on: "2001-03-17")
      assert iso.valid?, iso.errors.full_messages.inspect
      assert_equal CONTACT_ON, iso.contacted_on

      [ "03/17/2001", "1/2/3", "   ", "not a date" ].each do |bad|
        assert_refused_on(referral, :contacted_on, contacted_on: bad)
      end
      [ 0, true ].each do |bad|
        assert_refused_on(referral, :contacted_on, contacted_on: bad)
      end
    end
  end

  test "contacted_on refuses Time, DateTime and TimeWithZone, only Date or ISO string" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(Time.zone.local(2001, 3, 17, 12)) do
        [ Time.zone.local(2001, 3, 17, 9), DateTime.new(2001, 3, 17, 9), Time.current ].each do |bad|
          assert_refused_on(referral, :contacted_on, contacted_on: bad)
        end
      end
    end
  end

  test "appointment_on refuses Time, DateTime and TimeWithZone, only Date or ISO string" do
    with_tenant(TENANT) do
      referral = build_referral
      [ Time.zone.local(2099, 1, 1, 9), DateTime.new(2099, 1, 1, 9), Time.current ].each do |bad|
        assert_refused_on(referral, :appointment_on, appointment_on: bad)
      end
    end
  end

  test "invalid UTF-8 in contacted_on, appointment_on or tenant_identifier is refused without raising" do
    with_tenant(TENANT) do
      referral = build_referral
      refute INVALID_UTF8.valid_encoding?, "fixture: must be invalid UTF-8"
      assert_nothing_raised do
        assert_refused_on(referral, :contacted_on, contacted_on: INVALID_UTF8.dup)
        assert_refused_on(referral, :appointment_on, appointment_on: INVALID_UTF8.dup)
        assert_refused_on(referral, :tenant_identifier, tenant_identifier: INVALID_UTF8.dup)
      end
    end
  end

  test "UTF-16LE strings on confirmer vault token facility and date fields are refused without raising" do
    with_tenant(TENANT) do
      referral = build_referral
      utf16 = { confirmed_by_identifier: STAFF.encode("UTF-16LE"),
                barrier_note_token: NOTE_TOKEN.encode("UTF-16LE"),
                facility_identifier: FACILITY.encode("UTF-16LE"),
                contacted_on: "2001-03-17".encode("UTF-16LE"),
                appointment_on: "2001-04-02".encode("UTF-16LE") }
      assert_nothing_raised do
        utf16.each { |attr, value| assert_refused_on(referral, attr, attr => value) }
      end
    end
  end

  test "contacted_on after tomorrow is refused and tomorrow is accepted" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(Time.zone.local(2001, 3, 17, 12)) do
        assert record(referral, contacted_on: Date.new(2001, 3, 18)).persisted?
        assert_refused_on(referral, :contacted_on, contacted_on: Date.new(2001, 3, 19))
        assert_refused_on(referral, :contacted_on, contacted_on: "2001-03-19")
      end
    end
  end

  test "appointment_on accepts future dates and refuses garbage without coercing to nil" do
    with_tenant(TENANT) do
      referral = build_referral
      future = build_follow_up(referral, appointment_on: Date.new(2099, 1, 1))
      assert future.valid?, future.errors.full_messages.inspect

      bad = build_follow_up(referral, appointment_on: "03/04/2099")
      refute bad.save
      assert bad.errors[:appointment_on].any?
      assert_equal 0, referral.referral_follow_ups.count
    end
  end

  # -- barrier codes and vault note -------------------------------------------

  test "barrier_codes default empty and refuse nil non-array unknown or duplicate entries" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_equal [], record(referral).barrier_codes

      assert_refused_on(referral, :barrier_codes, barrier_codes: nil)
      assert_refused_on(referral, :barrier_codes, barrier_codes: "transport")
      assert_refused_on(referral, :barrier_codes, barrier_codes: %w[transport parking])
      assert_refused_on(referral, :barrier_codes, barrier_codes: %w[transport transport])
    end
  end

  test "barrier_note_token accepts a vault token and refuses raw text" do
    with_tenant(TENANT) do
      referral = build_referral
      assert record(referral, barrier_note_token: NOTE_TOKEN).persisted?
      assert_refused_on(referral, :barrier_note_token, barrier_note_token: "patient could not get a ride")
      assert_refused_on(referral, :barrier_note_token, barrier_note_token: "NT_01SYNTHETIC")
    end
  end

  test "in-place mutation of barrier_note_token, confirmer or facility after read is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_mutated_string_refused(referral, :barrier_note_token, "patient could not get a ride", NOTE_TOKEN)
      assert_mutated_string_refused(referral, :confirmed_by_identifier, "app result, nobody confirmed", STAFF)
      assert_mutated_string_refused(referral, :facility_identifier, "Main St clinic", FACILITY)
    end
  end

  # -- facility_identifier ----------------------------------------------------

  test "facility_identifier stays nil when omitted and matches the referral when given" do
    with_tenant(TENANT) do
      referral = build_referral
      omitted = record(referral)
      assert_nil omitted.facility_identifier

      explicit_nil = record(referral, contacted_on: Date.new(2001, 3, 18), facility_identifier: nil)
      assert_nil explicit_nil.facility_identifier

      matched = record(referral, contacted_on: Date.new(2001, 3, 19), facility_identifier: FACILITY)
      assert_equal FACILITY, matched.facility_identifier
    end
  end

  test "a malformed, mismatched or non-String facility is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_refused_on(referral, :facility_identifier, facility_identifier: "Main St clinic")
      assert_refused_on(referral, :facility_identifier, facility_identifier: OTHER_FACILITY)
      assert_refused_on(referral, :facility_identifier, facility_identifier: 42)
      assert_refused_on(referral, :facility_identifier, facility_identifier: "")
    end
  end

  test "unsaved in-memory referral facility or tenant changes do not let a matching follow-up save" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_equal FACILITY, Corvid::PrcReferral.find(referral.id).facility_identifier
      assert_equal TENANT, Corvid::PrcReferral.find(referral.id).tenant_identifier

      referral.reload
      referral.facility_identifier = "fac_else"
      assert_refused_on(referral, :facility_identifier, facility_identifier: "fac_else")
      assert_equal FACILITY, Corvid::PrcReferral.find(referral.id).facility_identifier

      referral.reload
      referral.tenant_identifier = OTHER_TENANT
      assert_refused_on(referral, :tenant_identifier, tenant_identifier: OTHER_TENANT)
      assert_equal TENANT, Corvid::PrcReferral.find(referral.id).tenant_identifier
      assert_equal 0, Corvid::ReferralFollowUp.unscoped.count
    end
  end

  test "a referral without a facility still accepts a follow-up with no facility_identifier" do
    with_tenant(TENANT) do
      referral = build_referral_without_facility
      assert_nil referral.facility_identifier
      follow_up = build_follow_up(referral)
      assert follow_up.save, follow_up.errors.full_messages.inspect
      assert_nil follow_up.facility_identifier

      explicit_nil = build_follow_up(referral, facility_identifier: nil)
      assert explicit_nil.save, explicit_nil.errors.full_messages.inspect
      assert_nil explicit_nil.facility_identifier
      assert_equal 2, Corvid::ReferralFollowUp.count
    end
  end

  test "any given facility_identifier is refused when the referral has no facility" do
    with_tenant(TENANT) do
      referral = build_referral_without_facility
      assert_nil referral.facility_identifier, "fixture: referral must have no facility"
      [ FACILITY, "Main St clinic", OTHER_FACILITY, "", 42 ].each do |value|
        assert_refused_on(referral, :facility_identifier, facility_identifier: value)
      end
    end
  end

  # -- database constraints ---------------------------------------------------

  test "the database rejects unknown channel outcome barrier code and blank confirmer" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects { Corvid::ReferralFollowUp.insert_all!([ raw_row(referral, channel: "sms") ]) }
      assert_db_rejects { Corvid::ReferralFollowUp.insert_all!([ raw_row(referral, outcome: "ghosted") ]) }
      assert_db_rejects { Corvid::ReferralFollowUp.insert_all!([ raw_row(referral, barrier_codes: %w[transport parking]) ]) }
      assert_db_rejects { Corvid::ReferralFollowUp.insert_all!([ raw_row(referral, confirmed_by_identifier: nil) ]) }
      assert_db_rejects { Corvid::ReferralFollowUp.insert_all!([ raw_row(referral, confirmed_by_identifier: "   ") ]) }
      assert_equal 0, Corvid::ReferralFollowUp.count
    end
  end

  test "the database accepts a valid raw row" do
    with_tenant(TENANT) do
      referral = build_referral
      Corvid::ReferralFollowUp.insert_all!([ raw_row(referral) ])
      assert_equal 1, Corvid::ReferralFollowUp.count
    end
  end

  test "the database rejects free-text vault token, confirmer and facility on insert_all" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects do
        Corvid::ReferralFollowUp.insert_all!([ raw_row(referral, barrier_note_token: "free text") ])
      end
      [ "app result, nobody confirmed", "\t" ].each do |value|
        assert_db_rejects do
          Corvid::ReferralFollowUp.insert_all!([ raw_row(referral, confirmed_by_identifier: value) ])
        end
      end
      assert_db_rejects do
        Corvid::ReferralFollowUp.insert_all!([ raw_row(referral, facility_identifier: "free text") ])
      end
      assert_equal 0, Corvid::ReferralFollowUp.count
    end
  end

  # -- append-only and referral destroy guard ---------------------------------

  test "a recorded follow-up cannot be updated or destroyed" do
    with_tenant(TENANT) do
      follow_up = record(build_referral, outcome: "not_reached")
      assert refused? { follow_up.update(outcome: "reached") }
      assert refused? { follow_up.destroy }
      assert_equal "not_reached", Corvid::ReferralFollowUp.find(follow_up.id).outcome
    end
  end

  test "a referral with follow-ups cannot be destroyed" do
    with_tenant(TENANT) do
      referral = build_referral
      record(referral)
      assert refused? { referral.destroy }
      assert Corvid::PrcReferral.exists?(referral.id)
    end
  end

  # -- referral status and fulfilment untouched --------------------------------

  test "recording follow-ups changes neither referral status fulfilment reports nor updated_at" do
    with_tenant(TENANT) do
      referral = build_referral
      status_before = referral.status
      fulfilment_before = Corvid::ReferralFulfilment.status(referral)
      updated_before = referral.reload.updated_at

      record(referral, outcome: "not_reached", channel: "outreach_app")
      record(referral, outcome: "reached", channel: "portal", appointment_on: APPOINTMENT_ON)

      referral.reload
      assert_equal status_before, referral.status
      assert_equal fulfilment_before, Corvid::ReferralFulfilment.status(referral)
      assert_equal updated_before, referral.updated_at
      assert_equal 0, Corvid::ReferralFulfilmentReport.where(prc_referral_id: referral.id).count
    end
  end

  test "a cancelled referral still records a follow-up and stays cancelled" do
    with_tenant(TENANT) do
      referral = build_referral
      referral.cancel!
      assert_equal "cancelled", referral.status

      record(referral, outcome: "reached", channel: "staff_call")
      referral.reload
      assert_equal "cancelled", referral.status
      assert_equal 1, referral.referral_follow_ups.count
    end
  end

  # -- tenant isolation -------------------------------------------------------

  test "another tenant's follow-ups are invisible" do
    with_tenant(TENANT) { record(build_referral) }

    with_tenant(OTHER_TENANT) do
      assert_equal 0, Corvid::ReferralFollowUp.count
      assert_empty Corvid::ReferralFollowUp.all.to_a
    end
    with_tenant(TENANT) { assert_equal 1, Corvid::ReferralFollowUp.count }
  end

  test "follow-ups take the current tenant when none is given on the row" do
    with_tenant(TENANT) do
      assert_equal TENANT, record(build_referral).tenant_identifier
    end
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) { Corvid::ReferralFollowUp.count }
  end

  test "a follow-up whose referral is in another tenant is invalid" do
    referral = nil
    with_tenant(TENANT) { referral = build_referral }

    with_tenant(OTHER_TENANT) do
      follow_up = build_follow_up(referral)
      refute follow_up.valid?
      assert_match(/same tenant/i, follow_up.errors[:prc_referral].first)
    end
  end

  test "tenant_identifier given as a Symbol is refused on tenant_identifier" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_refused_on(referral, :tenant_identifier, tenant_identifier: TENANT.to_sym)
    end
  end
end
