# frozen_string_literal: true

require "test_helper"
require_relative "../../support/db_constraint_helpers"
require_relative "../../support/case_referral_builders"

# corvid#487: reconsideration and appeals on denied referrals — levels, deadlines,
# written decisions, vault-stored grounds, append-only rows, audit provenance.
class Corvid::AppealTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  include DbConstraintHelpers
  TENANT = "tnt_487"
  OTHER_TENANT = "tnt_487_other"
  FACILITY = "fac_487"
  STAFF = "staff_487_1"
  DECIDER = "staff_487_dir"
  GROUNDS_TEXT = "SYNTHETIC_APPEAL_GROUNDS_ALPHA"
  VAULT_TOKEN = "vt_appeal_grounds_001"

  class RecordingVaultTextGateway
    attr_reader :calls

    def initialize(store_token: VAULT_TOKEN)
      @calls = []
      @store_token = store_token
    end

    def store(case_token:, kind:, text:)
      @calls << [ :store, case_token, kind, text ]
      @store_token
    end

    def fetch(_token)
      nil
    end

    def dereference(_token)
      nil
    end
  end

  setup do
    travel_to Time.utc(2027, 6, 1)
    @recording = RecordingVaultTextGateway.new
    @original_vault = Corvid.configuration.vault_text_gateway
    Corvid.configure { |c| c.vault_text_gateway = @recording }
  end

  teardown do
    Corvid.configure { |c| c.vault_text_gateway = @original_vault }
    Corvid.reset_configuration!
  end

  def build_denied_referral(suffix = "a")
    kase = create_case_row(patient_identifier: "pt_487_#{suffix}", facility_identifier: FACILITY)
    create_prc_referral_row(
      kase: kase, referral_identifier: "rf_487_#{suffix}", facility_identifier: FACILITY, status: "denied"
    )
  end

  def request!(referral, **kwargs)
    defaults = {
      received_on: Date.new(2027, 2, 20),
      prior_notice_received_on: Date.new(2027, 2, 1),
      recorded_by_identifier: STAFF
    }
    Corvid::Appeal.request!(referral, **defaults.merge(kwargs))
  end

  def affirm!(appeal, decided_on: appeal.received_on + 5)
    appeal.decide!(outcome: "affirmed", decided_on: decided_on, decided_by_identifier: DECIDER)
  end

  def appeal_row(referral, overrides = {})
    {
      tenant_identifier: TENANT,
      facility_identifier: FACILITY,
      prc_referral_id: referral.id,
      level: "reconsideration",
      received_on: Date.new(2027, 2, 20),
      prior_notice_received_on: Date.new(2027, 2, 1),
      new_information: true,
      recorded_by_identifier: STAFF,
      created_at: Time.current
    }.merge(overrides)
  end

  # -- schema and associations ------------------------------------------------

  test "tables and levels match the pinned interface" do
    assert_equal "corvid_appeals", Corvid::Appeal.table_name
    assert_equal "corvid_appeal_decisions", Corvid::AppealDecision.table_name
    assert_equal %w[reconsideration area_appeal director_appeal].sort, Corvid::Appeal::LEVELS.sort
    assert_equal %w[affirmed reversed].sort, Corvid::AppealDecision::OUTCOMES.sort
  end

  test "appeal columns are pinned and decision has a unique appeal_id" do
    appeal_cols = %w[
      id tenant_identifier facility_identifier prc_referral_id level received_on
      prior_notice_received_on new_information grounds_token recorded_by_identifier created_at
    ]
    assert_equal appeal_cols.sort, Corvid::Appeal.column_names.sort
    decision_cols = %w[
      id tenant_identifier appeal_id outcome decided_on decided_by_identifier notice_text created_at
    ]
    assert_equal decision_cols.sort, Corvid::AppealDecision.column_names.sort
    indexes = ActiveRecord::Base.connection.indexes("corvid_appeal_decisions")
    assert indexes.any? { |i| i.unique && i.columns == [ "appeal_id" ] }
  end

  test "referral has_many appeals with restrict_with_error and appeal has_one decision" do
    ref = Corvid::PrcReferral.reflect_on_association(:appeals)
    assert_equal :has_many, ref.macro
    assert_equal :restrict_with_error, ref.options[:dependent]
    assert_equal "Corvid::Appeal", ref.class_name
    assert_equal :has_one, Corvid::Appeal.reflect_on_association(:decision).macro
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) { Corvid::Appeal.count }
  end

  # -- request! level routing -------------------------------------------------

  test "first request with new information opens reconsideration and copies facility" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      appeal = request!(referral, new_information: true)

      assert_equal "reconsideration", appeal.level
      assert_equal true, appeal.new_information
      assert_equal FACILITY, appeal.facility_identifier
      assert_equal TENANT, appeal.tenant_identifier
      assert_nil appeal.decision
    end
  end

  test "first request without new information opens an area appeal" do
    with_tenant(TENANT) do
      appeal = request!(build_denied_referral, new_information: false)
      assert_equal "area_appeal", appeal.level
      refute appeal.new_information
    end
  end

  test "non-boolean new_information is RecordInvalid" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      %w[false yes 1].each do |bad|
        assert_raises(ActiveRecord::RecordInvalid) do
          Corvid::Appeal.request!(referral, received_on: Date.new(2027, 2, 20), recorded_by_identifier: STAFF,
            prior_notice_received_on: Date.new(2027, 2, 1), new_information: bad)
        end
      end
      assert_equal 0, referral.appeals.count
    end
  end

  test "after affirmed reconsideration the next request is area_appeal even with new information" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      first = request!(referral, new_information: true)
      affirm!(first, decided_on: Date.new(2027, 2, 25))
      second = request!(
        referral,
        received_on: Date.new(2027, 3, 10),
        prior_notice_received_on: Date.new(2027, 3, 1),
        new_information: true
      )
      assert_equal "area_appeal", second.level
    end
  end

  test "after affirmed area_appeal the next request is director_appeal" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      area = request!(referral, new_information: false)
      affirm!(area, decided_on: Date.new(2027, 3, 5))
      director = request!(
        referral,
        received_on: Date.new(2027, 4, 10),
        prior_notice_received_on: Date.new(2027, 4, 1),
        new_information: false
      )
      assert_equal "director_appeal", director.level
    end
  end

  # -- NotAvailableError ------------------------------------------------------

  test "request! is not available unless the referral is denied" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      referral.update_column(:status, "authorized")
      assert_raises(Corvid::Appeal::NotAvailableError) { request!(referral) }
    end
  end

  test "request! is not available while the latest appeal has no decision" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      request!(referral, new_information: true)
      assert_raises(Corvid::Appeal::NotAvailableError) { request!(referral, new_information: false) }
    end
  end

  test "request! is not available after a reversal or after director appeal is decided" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      area = request!(referral, new_information: false)
      area.decide!(outcome: "reversed", decided_on: Date.new(2027, 3, 1), decided_by_identifier: DECIDER)
      assert_raises(Corvid::Appeal::NotAvailableError) { request!(referral) }

      referral_b = build_denied_referral("b")
      dir = request!(referral_b, new_information: false)
      affirm!(dir, decided_on: Date.new(2027, 3, 1))
      dir2 = request!(referral_b, received_on: Date.new(2027, 4, 5), prior_notice_received_on: Date.new(2027, 4, 1))
      affirm!(dir2, decided_on: Date.new(2027, 4, 15))
      assert_raises(Corvid::Appeal::NotAvailableError) { request!(referral_b) }
    end
  end

  # -- grounds vault, dates, validations --------------------------------------

  test "grounds text is stored via vault_text_gateway and blank grounds omit the token" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      with_grounds = request!(referral, new_information: true, grounds: GROUNDS_TEXT)
      assert_equal VAULT_TOKEN, with_grounds.grounds_token
      assert_equal 1, @recording.calls.size
      assert_equal GROUNDS_TEXT, @recording.calls.first[3]

      referral_b = build_denied_referral("vault_b")
      without = request!(referral_b, new_information: false, grounds: "   ")
      assert_nil without.grounds_token
    end
  end

  test "dates accept Date or strict ISO strings and reject ambiguous values" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      appeal = request!(
        referral,
        received_on: "2027-02-20",
        prior_notice_received_on: "2027-02-01",
        new_information: true
      )
      assert_equal Date.new(2027, 2, 20), appeal.received_on

      %w[02/01/2027 garbage].each do |bad|
        assert_raises(ActiveRecord::RecordInvalid) do
          request!(build_denied_referral("d_#{bad.hash}"), received_on: bad, new_information: true)
        end
      end
      assert_raises(ActiveRecord::RecordInvalid) do
        request!(build_denied_referral("dt"), received_on: Time.utc(2027, 2, 20), new_information: true)
      end
    end
  end

  test "received_on is required and prior_notice_received_on may not be after received_on" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      assert_raises(ActiveRecord::RecordInvalid) do
        Corvid::Appeal.request!(referral, received_on: nil, recorded_by_identifier: STAFF, new_information: true)
      end
      assert_raises(ActiveRecord::RecordInvalid) do
        request!(referral, received_on: Date.new(2027, 2, 1), prior_notice_received_on: Date.new(2027, 2, 20),
          new_information: true)
      end
    end
  end

  test "dates on a follow-up appeal may not precede the prior decision" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      first = request!(referral, new_information: true)
      affirm!(first, decided_on: Date.new(2027, 3, 1))
      assert_raises(ActiveRecord::RecordInvalid) do
        request!(
          referral,
          received_on: Date.new(2027, 2, 28),
          prior_notice_received_on: Date.new(2027, 2, 25),
          new_information: false
        )
      end
    end
  end

  test "direct create! refuses invalid level sequence tenant mismatch or non-denied referral" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      bad = Corvid::Appeal.new(
        prc_referral: referral, level: "director_appeal", received_on: Date.new(2027, 2, 20),
        prior_notice_received_on: Date.new(2027, 2, 1), new_information: false, recorded_by_identifier: STAFF
      )
      refute bad.valid?

      recon_without_info = Corvid::Appeal.new(
        prc_referral: referral, level: "reconsideration", received_on: Date.new(2027, 2, 20),
        prior_notice_received_on: Date.new(2027, 2, 1), new_information: false, recorded_by_identifier: STAFF
      )
      refute recon_without_info.valid?

      draft = create_prc_referral_row(
        kase: create_case_row(patient_identifier: "pt_487_draft", facility_identifier: FACILITY),
        referral_identifier: "rf_487_draft",
        facility_identifier: FACILITY,
        status: "draft"
      )
      refute Corvid::Appeal.new(
        prc_referral: draft, level: "area_appeal", received_on: Date.new(2027, 2, 20),
        new_information: false, recorded_by_identifier: STAFF
      ).valid?
    end
    referral = nil
    with_tenant(TENANT) { referral = build_denied_referral("cross") }
    with_tenant(OTHER_TENANT) do
      cross = Corvid::Appeal.new(
        prc_referral: referral, level: "area_appeal", received_on: Date.new(2027, 2, 20),
        new_information: false, recorded_by_identifier: STAFF
      )
      refute cross.valid?
    end
  end

  # -- deadlines and lateness --------------------------------------------------

  test "deadline is prior notice plus thirty days or could_not_determine when receipt is unknown" do
    with_tenant(TENANT) do
      on_time = request!(referral = build_denied_referral, new_information: true)
      assert_equal Date.new(2027, 3, 3), on_time.deadline_on
      assert_equal "determined", on_time.deadline_status
      refute on_time.late?

      late = request!(
        build_denied_referral("late"),
        received_on: Date.new(2027, 3, 5),
        prior_notice_received_on: Date.new(2027, 2, 1),
        new_information: false
      )
      assert late.late?

      unknown = request!(
        build_denied_referral("unk"),
        prior_notice_received_on: nil,
        new_information: false
      )
      assert_nil unknown.deadline_on
      assert_equal "could_not_determine", unknown.deadline_status
      assert_nil unknown.late?
    end
  end

  # -- decide! and decision notice --------------------------------------------

  test "decide! records outcome and refuses duplicate blank or invalid input" do
    with_tenant(TENANT) do
      appeal = request!(build_denied_referral, new_information: true)
      decision = appeal.decide!(outcome: "affirmed", decided_on: Date.new(2027, 2, 25), decided_by_identifier: DECIDER)
      assert_equal "affirmed", decision.outcome
      assert_equal DECIDER, decision.decided_by_identifier
      assert decision.notice_text.present?

      assert_raises(ActiveRecord::RecordInvalid) { appeal.decide!(outcome: "reversed", decided_on: Date.new(2027, 3, 1), decided_by_identifier: DECIDER) }
      assert_raises(ActiveRecord::RecordInvalid) do
        request!(build_denied_referral("bogus"), new_information: false).decide!(
          outcome: "bogus", decided_on: Date.new(2027, 3, 1), decided_by_identifier: DECIDER
        )
      end
      assert_raises(ActiveRecord::RecordInvalid) do
        blank_decider_appeal = request!(build_denied_referral("d2"), new_information: false)
        blank_decider_appeal.decide!(
          outcome: "affirmed", decided_on: Date.new(2027, 2, 25), decided_by_identifier: "   "
        )
      end
      assert_raises(ActiveRecord::RecordInvalid) do
        request!(build_denied_referral("early"), new_information: false).decide!(
          outcome: "affirmed", decided_on: Date.new(2027, 2, 1), decided_by_identifier: DECIDER
        )
      end
    end
  end

  test "next_level follows affirmed chain and nil on reversal or final director" do
    with_tenant(TENANT) do
      recon = request!(build_denied_referral, new_information: true)
      recon_dec = affirm!(recon, decided_on: Date.new(2027, 2, 25))
      assert_equal "area_appeal", recon_dec.next_level
      assert_equal Date.new(2027, 5, 1), recon_dec.next_level_deadline(Date.new(2027, 4, 1))

      area = request!(recon.prc_referral, received_on: Date.new(2027, 3, 10), prior_notice_received_on: Date.new(2027, 3, 1),
        new_information: false)
      area_dec = affirm!(area, decided_on: Date.new(2027, 3, 20))
      assert_equal "director_appeal", area_dec.next_level

      director = request!(area.prc_referral, received_on: Date.new(2027, 4, 10), prior_notice_received_on: Date.new(2027, 4, 1),
        new_information: false)
      dir_dec = affirm!(director, decided_on: Date.new(2027, 4, 20))
      assert_nil dir_dec.next_level
      assert_nil dir_dec.next_level_deadline(Date.new(2027, 5, 1))

      reversed = request!(build_denied_referral("rev"), new_information: false)
      rev_dec = reversed.decide!(outcome: "reversed", decided_on: Date.new(2027, 3, 1), decided_by_identifier: DECIDER)
      assert_nil rev_dec.next_level
    end
  end

  test "notice_text states outcome next level and deadline without PHI or regulation cites" do
    with_tenant(TENANT) do
      area = request!(build_denied_referral, new_information: false)
      area_decision = affirm!(area, decided_on: Date.new(2027, 3, 1))
      text = area_decision.notice_text
      assert_includes text.downcase, "affirmed"
      assert_includes text, "IHS Director appeal"
      assert_includes text, "30 days from the day you receive this notice"

      recon_only = affirm!(request!(build_denied_referral("recon_txt"), new_information: true), decided_on: Date.new(2027, 3, 1))
      assert_includes recon_only.notice_text, "Area or program director appeal"
      refute_includes text, "42 CFR"
      refute_includes text, "pt_487"
      refute_includes text, GROUNDS_TEXT

      director = request!(area.prc_referral, received_on: Date.new(2027, 4, 5), prior_notice_received_on: Date.new(2027, 4, 1),
        new_information: false)
      dir_dec = affirm!(director, decided_on: Date.new(2027, 4, 15))
      assert_includes dir_dec.notice_text, "This decision is final. No further appeal is offered."

      reversal = request!(build_denied_referral("rev_n"), new_information: false)
      rev_dec = reversal.decide!(outcome: "reversed", decided_on: Date.new(2027, 3, 1), decided_by_identifier: DECIDER)
      refute_match(/appeal within/i, rev_dec.notice_text)

      notice = dir_dec.notice(received_on: Date.new(2027, 4, 20))
      notice_body = notice.is_a?(Hash) ? notice.fetch(:notice_text) : notice.to_s
      assert_equal dir_dec.notice_text, notice_body
      refute_match(/Deadline:/i, notice_body)

      recon_dec = affirm!(request!(build_denied_referral("n2"), new_information: true), decided_on: Date.new(2027, 3, 1))
      with_deadline = recon_dec.notice(received_on: Date.new(2027, 4, 1))
      assert_includes with_deadline.to_s, "Deadline: 2027-05-01"

      area_dec = affirm!(request!(build_denied_referral("n3"), new_information: false), decided_on: Date.new(2027, 3, 1))
      with_deadline = area_dec.notice(received_on: Date.new(2027, 4, 1))
      assert_includes with_deadline.to_s, "Deadline: 2027-05-01"

      without_receipt = area_dec.notice(received_on: nil)
      assert_includes without_receipt.to_s, "Deadline: could not determine"
    end
  end

  test "a rejected decision is never readable from the appeal" do
    with_tenant(TENANT) do
      appeal = request!(build_denied_referral, new_information: false)
      assert_raises(ActiveRecord::RecordInvalid) do
        appeal.decide!(outcome: "reversed", decided_on: Date.new(2027, 3, 1), decided_by_identifier: " ")
      end
      assert_nil appeal.decision

      affirm!(appeal, decided_on: Date.new(2027, 3, 1))
      assert_raises(ActiveRecord::RecordInvalid) do
        appeal.decide!(outcome: "reversed", decided_on: Date.new(2027, 3, 2), decided_by_identifier: DECIDER)
      end
      assert_equal "affirmed", appeal.decision.outcome
    end
  end

  # -- gate round 1 ------------------------------------------------------------

  test "request! reads the appeal history afresh under a warm query cache" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      Corvid::Appeal.cache do
        Corvid::Appeal.available_level(referral, false)
        # Another session's insert does not expire this session's query cache.
        Corvid::Appeal.connection.raw_connection.exec(<<~SQL)
          INSERT INTO corvid_appeals (tenant_identifier, prc_referral_id, level, received_on,
            new_information, recorded_by_identifier, created_at)
          VALUES ('#{TENANT}', #{referral.id}, 'reconsideration', '2027-02-20', TRUE, '#{STAFF}', NOW())
        SQL
        assert_raises(Corvid::Appeal::NotAvailableError) { request!(referral) }
      end
    end
  end

  test "direct create! locks the referral and a decision needs a denied referral" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      appeal = nil
      statements = capture_sql do
        appeal = Corvid::Appeal.create!(prc_referral: referral, level: "area_appeal",
          received_on: Date.new(2027, 2, 20), recorded_by_identifier: STAFF)
      end
      assert statements.any? { |sql| sql.match?(/corvid_prc_referrals.*FOR UPDATE/m) }

      attrs = { appeal: appeal, outcome: "affirmed", decided_on: Date.new(2027, 3, 1), decided_by_identifier: DECIDER }
      referral.update_column(:status, "authorized")
      assert_raises(ActiveRecord::RecordInvalid) { Corvid::AppealDecision.create!(**attrs) }

      referral.update_column(:status, "denied")
      statements = capture_sql { Corvid::AppealDecision.create!(**attrs) }
      assert statements.any? { |sql| sql.match?(/corvid_prc_referrals.*FOR UPDATE/m) }
    end
  end

  test "delete is refused on appeals and decisions" do
    with_tenant(TENANT) do
      appeal = request!(build_denied_referral)
      decision = affirm!(appeal)
      assert_raises(ActiveRecord::ReadOnlyRecord) { decision.delete }
      assert_raises(ActiveRecord::ReadOnlyRecord) { appeal.delete }
      assert Corvid::AppealDecision.exists?(decision.id)
    end
  end

  test "a request or decision dated in the future is refused" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      assert_raises(ActiveRecord::RecordInvalid) { request!(referral, received_on: Date.current + 2) }
      appeal = request!(referral)
      assert_raises(ActiveRecord::RecordInvalid) { affirm!(appeal, decided_on: Date.current + 2) }
    end
  end

  test "a notice receipt date before the decision is refused" do
    with_tenant(TENANT) do
      decision = affirm!(request!(build_denied_referral), decided_on: Date.new(2027, 3, 1))
      assert_raises(ArgumentError) { decision.notice(received_on: Date.new(2027, 2, 28)) }
      assert_raises(ArgumentError) { decision.next_level_deadline(Date.new(2027, 2, 28)) }
      assert_equal Date.new(2027, 5, 1), decision.next_level_deadline("2027-04-01")
    end
  end

  test "save(validate: false) does not skip the appeal rules" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      attrs = { prc_referral: referral, level: "director_appeal", received_on: Date.new(2027, 2, 20),
                recorded_by_identifier: STAFF }
      assert_not Corvid::Appeal.new(attrs).save(validate: false)
      assert_raises(ActiveRecord::RecordInvalid) { Corvid::Appeal.new(attrs).save!(validate: false) }
      assert_equal 0, Corvid::Appeal.count
    end
  end

  # -- database constraints ---------------------------------------------------

  test "database refuses duplicate level per referral duplicate decision and unknown codes" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      first = request!(referral, new_information: true)
      assert_db_rejects { Corvid::Appeal.insert_all!([ appeal_row(referral) ]) }
      decision = affirm!(first, decided_on: Date.new(2027, 2, 25))
      assert_db_rejects do
        Corvid::AppealDecision.insert_all!([ {
          tenant_identifier: TENANT, appeal_id: first.id, outcome: "affirmed",
          decided_on: Date.new(2027, 3, 1), decided_by_identifier: DECIDER, notice_text: "x", created_at: Time.current
        } ])
      end
      assert_db_rejects { Corvid::Appeal.insert_all!([ appeal_row(referral, level: "bogus_level") ]) }
      assert_db_rejects do
        Corvid::AppealDecision.insert_all!([ {
          tenant_identifier: TENANT, appeal_id: first.id, outcome: "upheld",
          decided_on: Date.new(2027, 3, 1), decided_by_identifier: DECIDER, notice_text: "x", created_at: Time.current
        } ])
      end
      assert decision.persisted?
    end
  end

  # -- append-only tenant isolation referral untouched audit ------------------

  test "appeals and decisions are append-only and block referral destroy" do
    with_tenant(TENANT) do
      appeal = request!(build_denied_referral, new_information: true)
      decision = affirm!(appeal, decided_on: Date.new(2027, 2, 25))

      assert refused? { appeal.update!(level: "area_appeal") }
      assert refused? { appeal.destroy }
      assert refused? { decision.update!(outcome: "reversed") }
      assert refused? { decision.destroy }
      assert refused? { appeal.prc_referral.destroy }
    end
  end

  test "another tenant's appeals are invisible" do
    id = nil
    with_tenant(TENANT) do
      id = request!(build_denied_referral, new_information: true).id
    end
    with_tenant(OTHER_TENANT) do
      assert_nil Corvid::Appeal.find_by(id: id)
      assert_equal 0, Corvid::Appeal.count
    end
  end

  test "creating an appeal or decision does not change referral status or add a determination" do
    with_tenant(TENANT) do
      referral = build_denied_referral
      status_before = referral.status
      det_count = Corvid::Determination.where(determinable: referral).count
      appeal = request!(referral, new_information: true)
      appeal.decide!(outcome: "affirmed", decided_on: Date.new(2027, 2, 25), decided_by_identifier: DECIDER)
      referral.reload
      assert_equal status_before, referral.status
      assert_equal det_count, Corvid::Determination.where(determinable: referral).count
    end
  end

  test "request! and decide! each record audit provenance once" do
    calls = []
    Corvid.configure { |c| c.on_provenance = ->(**attrs) { calls << attrs } }

    with_tenant(TENANT) do
      appeal = request!(build_denied_referral, new_information: true)
      appeal.decide!(outcome: "affirmed", decided_on: Date.new(2027, 2, 25), decided_by_identifier: DECIDER)
    end

    assert_equal 2, calls.size
    assert_equal [ "Corvid::Appeal", "Corvid::AppealDecision" ].sort, calls.map { |c| c[:target_type] }.sort
    calls.each { |c| assert_equal "CREATE", c[:activity] }
  end
end
