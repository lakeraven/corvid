# frozen_string_literal: true

require "test_helper"

# corvid#439 (slice 1): structured, effective-dated AI/AN cost-sharing exemption
# status per person, distinct from PRC eligibility. Append-only, tenant-scoped.
# "unknown" is never stored: it is the absence of a record effective on the day.
class Corvid::CostSharingExemptionTest < ActiveSupport::TestCase
  TENANT = "tnt_439"
  OTHER_TENANT = "tnt_439_other"
  FACILITY = "fac_439"
  PERSON = "pt_439_a"
  EVIDENCE = "evd_439_a"
  RECORDER = "usr_439"
  EFFECTIVE_ON = Date.new(2026, 1, 1)
  EFFECTIVE_THROUGH = Date.new(2026, 12, 31)
  RECORDED_AT = Time.utc(2026, 1, 5, 12, 0, 0)

  def build_exemption(**attrs)
    Corvid::CostSharingExemption.new(
      {
        facility_identifier: FACILITY,
        person_identifier: PERSON,
        status: "exempt",
        effective_on: EFFECTIVE_ON,
        effective_through: EFFECTIVE_THROUGH,
        evidence_reference: EVIDENCE,
        recorded_by_identifier: RECORDER,
        recorded_at: RECORDED_AT
      }.merge(attrs)
    )
  end

  def record(**attrs)
    build_exemption(**attrs).tap(&:save!)
  end

  def raw_row(overrides = {})
    {
      tenant_identifier: TENANT,
      facility_identifier: FACILITY,
      person_identifier: "pt_439_raw",
      status: "exempt",
      effective_on: EFFECTIVE_ON,
      effective_through: EFFECTIVE_THROUGH,
      evidence_reference: "evd_439_raw",
      recorded_by_identifier: RECORDER,
      recorded_at: RECORDED_AT
    }.merge(overrides)
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  # A literal SQL insert, for values the attribute types would rewrite
  # before they reach the database (a timestamp of 'infinity').
  def raw_sql_insert(overrides = {})
    row = raw_row(overrides).merge(created_at: RECORDED_AT, updated_at: RECORDED_AT)
    connection = Corvid::CostSharingExemption.connection
    columns = row.keys.map { |name| connection.quote_column_name(name) }.join(", ")
    values = row.values.map { |value| connection.quote(value) }.join(", ")
    connection.execute("INSERT INTO corvid_cost_sharing_exemptions (#{columns}) VALUES (#{values})")
  end

  # The values of field that the model wrongly accepts as valid or saves.
  def wrongly_accepted(field, values)
    values.select do |bad|
      row = build_exemption(field => bad)
      row.valid? || row.errors[field].none? || row.save
    end
  end

  # True when the operation returned false or raised a refusal.
  def refused?
    result = yield
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError, Corvid::MissingTenantContextError
    true
  end

  def stored_count
    Corvid::CostSharingExemption.unscoped.count
  end

  def stored_attributes(id)
    Corvid::CostSharingExemption.unscoped.find(id).attributes
  end

  def status_on(person = PERSON, on:)
    Corvid::CostSharingExemption.status_on(person, on: on)
  end

  # -- constants and schema -------------------------------------------------

  test "statuses are exactly exempt and not_exempt; unknown is not a stored status" do
    assert_equal %w[exempt not_exempt], Corvid::CostSharingExemption::STATUSES
  end

  test "table is corvid_cost_sharing_exemptions with the pinned columns" do
    assert_equal "corvid_cost_sharing_exemptions", Corvid::CostSharingExemption.table_name
    expected = %w[
      id tenant_identifier facility_identifier person_identifier status effective_on
      effective_through evidence_reference recorded_by_identifier recorded_at
      created_at updated_at
    ]
    assert_equal expected.sort, Corvid::CostSharingExemption.column_names.sort
  end

  # -- validations ----------------------------------------------------------

  test "a valid record saves and reads back" do
    with_tenant(TENANT) do
      row = record
      stored = Corvid::CostSharingExemption.find(row.id)

      assert_equal TENANT, stored.tenant_identifier
      assert_equal FACILITY, stored.facility_identifier
      assert_equal PERSON, stored.person_identifier
      assert_equal "exempt", stored.status
      assert_equal EFFECTIVE_ON, stored.effective_on
      assert_equal EFFECTIVE_THROUGH, stored.effective_through
      assert_equal EVIDENCE, stored.evidence_reference
      assert_equal RECORDER, stored.recorded_by_identifier
      assert_equal RECORDED_AT, stored.recorded_at
    end
  end

  test "not_exempt is a recordable finding" do
    with_tenant(TENANT) do
      assert build_exemption(status: "not_exempt").save
    end
  end

  test "facility_identifier and effective_through may be nil" do
    with_tenant(TENANT) do
      row = build_exemption(facility_identifier: nil, effective_through: nil)

      assert row.save, row.errors.full_messages.inspect
    end
  end

  %i[status effective_on evidence_reference recorded_by_identifier recorded_at person_identifier].each do |field|
    test "#{field} is required" do
      with_tenant(TENANT) do
        row = build_exemption(field => nil)

        refute row.valid?, "nil #{field} should be invalid"
        assert row.errors[field].any?, "expected an error on #{field}"
        refute row.save
        assert_equal 0, stored_count
      end
    end
  end

  test "a status outside the set is invalid" do
    with_tenant(TENANT) do
      [ "unknown", "EXEMPT", "" ].each do |bad|
        row = build_exemption(status: bad)

        refute row.valid?, "status #{bad.inspect} should be invalid"
        assert row.errors[:status].any?
      end
    end
  end

  test "an evidence_reference with no letter or digit is invalid" do
    with_tenant(TENANT) do
      [ "   ", "---", "" ].each do |bad|
        row = build_exemption(evidence_reference: bad)

        refute row.valid?, "evidence_reference #{bad.inspect} should be invalid"
        assert row.errors[:evidence_reference].any?
      end
    end
  end

  test "effective_through before effective_on is invalid" do
    with_tenant(TENANT) do
      row = build_exemption(effective_through: EFFECTIVE_ON - 1)

      refute row.valid?
      assert row.errors[:effective_through].any?
    end
  end

  test "effective_through equal to effective_on is valid" do
    with_tenant(TENANT) do
      row = build_exemption(effective_through: EFFECTIVE_ON)

      assert row.save, row.errors.full_messages.inspect
    end
  end

  # -- effective period bounds ------------------------------------------------

  test "effective_on before 2000-01-01 is invalid" do
    with_tenant(TENANT) do
      row = build_exemption(effective_on: Date.new(1999, 12, 31))

      refute row.valid?
      assert row.errors[:effective_on].any?, row.errors.full_messages.inspect
      refute row.save
      assert_equal 0, stored_count
    end
  end

  test "effective_on after 9999-12-31 is invalid" do
    with_tenant(TENANT) do
      row = build_exemption(effective_on: Date.new(10_000, 1, 1), effective_through: nil)

      refute row.valid?
      assert row.errors[:effective_on].any?, row.errors.full_messages.inspect
      refute row.save
      assert_equal 0, stored_count
    end
  end

  test "effective_through after 9999-12-31 is invalid" do
    with_tenant(TENANT) do
      row = build_exemption(effective_through: Date.new(10_000, 1, 1))

      refute row.valid?
      assert row.errors[:effective_through].any?, row.errors.full_messages.inspect
      refute row.save
      assert_equal 0, stored_count
    end
  end

  test "effective_through before 2000-01-01 is invalid in its own right" do
    with_tenant(TENANT) do
      row = build_exemption(effective_on: Date.new(1999, 12, 30), effective_through: Date.new(1999, 12, 31))

      refute row.valid?
      assert row.errors[:effective_on].any?, row.errors.full_messages.inspect
      assert row.errors[:effective_through].any?, row.errors.full_messages.inspect
    end
  end

  test "an effective period of exactly 2000-01-01 through 9999-12-31 is valid" do
    with_tenant(TENANT) do
      row = build_exemption(effective_on: Date.new(2000, 1, 1), effective_through: Date.new(9999, 12, 31))

      assert row.save, row.errors.full_messages.inspect
    end
  end

  # -- recorded_at bounds ----------------------------------------------------

  test "recorded_at more than 5 minutes after now is invalid" do
    with_tenant(TENANT) do
      now = Time.utc(2026, 6, 1, 9, 0, 0)

      travel_to(now) do
        [ now + 5.minutes + 1.second, now + 1.day, Time.utc(2999, 1, 1) ].each do |bad|
          row = build_exemption(recorded_at: bad)

          refute row.valid?, "recorded_at #{bad.iso8601} should be invalid at #{now.iso8601}"
          assert row.errors[:recorded_at].any?, "expected an error on recorded_at for #{bad.iso8601}"
          refute row.save
        end
        assert_equal 0, stored_count
      end
    end
  end

  test "recorded_at up to 5 minutes after now is valid" do
    with_tenant(TENANT) do
      now = Time.utc(2026, 6, 1, 9, 0, 0)

      travel_to(now) do
        [ now, now + 5.minutes ].each do |good|
          row = build_exemption(recorded_at: good)

          assert row.valid?, "recorded_at #{good.iso8601} should be valid: #{row.errors.full_messages.inspect}"
        end
      end
    end
  end

  test "recorded_at before 2000-01-01 UTC is invalid" do
    with_tenant(TENANT) do
      [ Time.utc(1999, 12, 31, 23, 59, 59), Time.utc(1970, 1, 1) ].each do |bad|
        row = build_exemption(recorded_at: bad)

        refute row.valid?, "recorded_at #{bad.iso8601} should be invalid"
        assert row.errors[:recorded_at].any?, "expected an error on recorded_at for #{bad.iso8601}"
        refute row.save
      end
      assert_equal 0, stored_count
    end
  end

  test "recorded_at of exactly 2000-01-01 UTC is valid" do
    with_tenant(TENANT) do
      row = build_exemption(recorded_at: Time.utc(2000, 1, 1))

      assert row.valid?, row.errors.full_messages.inspect
    end
  end

  # -- identifiers are exact, non-blank Strings ------------------------------

  NOT_AN_EXACT_IDENTIFIER = [ 123, :pt_439_sym, " pt_439_a", "pt_439_a ", "", "   " ].freeze

  %i[person_identifier recorded_by_identifier].each do |field|
    test "#{field} must be a non-blank String with no surrounding whitespace" do
      with_tenant(TENANT) do
        accepted = wrongly_accepted(field, NOT_AN_EXACT_IDENTIFIER)

        assert_empty accepted, "#{field} accepted #{accepted.inspect}"
        assert_equal 0, stored_count
      end
    end
  end

  # -- database constraints (raw inserts that skip the model) ----------------

  test "control: a well-formed raw insert is accepted" do
    with_tenant(TENANT) do
      Corvid::CostSharingExemption.unscoped.insert_all([ raw_row ])

      assert_equal 1, stored_count
    end
  end

  test "database refuses a status outside the set" do
    with_tenant(TENANT) do
      [ "unknown", "EXEMPT", "" ].each do |bad|
        assert_db_rejects { Corvid::CostSharingExemption.unscoped.insert_all([ raw_row(status: bad) ]) }
      end
      assert_equal 0, stored_count
    end
  end

  test "database refuses effective_through before effective_on" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::CostSharingExemption.unscoped.insert_all([ raw_row(effective_through: EFFECTIVE_ON - 1) ])
      end
      assert_equal 0, stored_count
    end
  end

  test "database accepts effective_through equal to effective_on and a nil effective_through" do
    with_tenant(TENANT) do
      Corvid::CostSharingExemption.unscoped.insert_all(
        [
          raw_row(effective_through: EFFECTIVE_ON),
          raw_row(effective_through: nil)
        ]
      )

      assert_equal 2, stored_count
    end
  end

  test "database refuses an evidence_reference with no letter or digit" do
    with_tenant(TENANT) do
      [ "   ", "---", "" ].each do |bad|
        assert_db_rejects do
          Corvid::CostSharingExemption.unscoped.insert_all([ raw_row(evidence_reference: bad) ])
        end
      end
      assert_equal 0, stored_count
    end
  end

  test "database refuses nulls in the required columns" do
    with_tenant(TENANT) do
      %i[
        tenant_identifier person_identifier status effective_on evidence_reference
        recorded_by_identifier recorded_at
      ].each do |column|
        assert_db_rejects { Corvid::CostSharingExemption.unscoped.insert_all([ raw_row(column => nil) ]) }
      end
      assert_equal 0, stored_count
    end
  end

  test "control: a well-formed literal SQL insert is accepted" do
    with_tenant(TENANT) do
      raw_sql_insert

      assert_equal 1, stored_count
    end
  end

  test "database refuses a recorded_at before 2000-01-01" do
    with_tenant(TENANT) do
      assert_db_rejects { raw_sql_insert(recorded_at: "1999-12-31 23:59:59") }
      assert_equal 0, stored_count
    end
  end

  test "database accepts a recorded_at of exactly 2000-01-01" do
    with_tenant(TENANT) do
      raw_sql_insert(recorded_at: "2000-01-01 00:00:00")

      assert_equal 1, stored_count
    end
  end

  test "database refuses a recorded_at of infinity" do
    with_tenant(TENANT) do
      assert_db_rejects { raw_sql_insert(recorded_at: "infinity") }
      assert_equal 0, stored_count
    end
  end

  test "database refuses an effective_on of -infinity" do
    with_tenant(TENANT) do
      assert_db_rejects { raw_sql_insert(effective_on: "-infinity") }
      assert_equal 0, stored_count
    end
  end

  test "database refuses an effective_through of infinity" do
    with_tenant(TENANT) do
      assert_db_rejects { raw_sql_insert(effective_through: "infinity") }
      assert_equal 0, stored_count
    end
  end

  %i[person_identifier recorded_by_identifier].each do |column|
    test "database refuses a blank #{column}" do
      with_tenant(TENANT) do
        [ "", "   " ].each do |bad|
          assert_db_rejects { Corvid::CostSharingExemption.unscoped.insert_all([ raw_row(column => bad) ]) }
        end
        assert_equal 0, stored_count
      end
    end
  end

  # -- tenant ---------------------------------------------------------------

  test "tenant_identifier is prefilled from the tenant context at build" do
    with_tenant(TENANT) do
      row = build_exemption
      assert_equal TENANT, row.tenant_identifier

      row.save!

      assert_equal TENANT, row.tenant_identifier
      assert_equal TENANT, stored_attributes(row.id)["tenant_identifier"]
    end
  end

  test "save refuses a record for another tenant" do
    with_tenant(TENANT) do
      row = build_exemption(tenant_identifier: OTHER_TENANT)

      assert refused? { row.save }, "save should refuse a foreign tenant"
      assert_equal 0, stored_count
    end
  end

  test "save without validation refuses a record for another tenant" do
    with_tenant(TENANT) do
      row = build_exemption(tenant_identifier: OTHER_TENANT)

      assert refused? { row.save(validate: false) }, "save(validate: false) should refuse a foreign tenant"
      assert_equal 0, stored_count
    end
  end

  test "write_attribute then save without validation refuses another tenant" do
    with_tenant(TENANT) do
      row = build_exemption
      row.write_attribute(:tenant_identifier, OTHER_TENANT)

      assert refused? { row.save(validate: false) }, "write_attribute + save(validate: false) should be refused"
      assert_equal 0, stored_count
    end
  end

  test "a row built under one tenant is refused when saved under another, with or without validation" do
    {
      "save" => ->(row) { row.save },
      "save(validate: false)" => ->(row) { row.save(validate: false) }
    }.each do |label, save|
      row = with_tenant(TENANT) { build_exemption }

      with_tenant(OTHER_TENANT) do
        assert refused? { save.call(row) }, "#{label} under another tenant context should be refused"
      end

      refute row.persisted?, "#{label} should not persist the row"
      assert_equal 0, Corvid::CostSharingExemption.unscoped.where(tenant_identifier: OTHER_TENANT).count,
                   "#{label} stored a row under the saving context's tenant"
      assert_equal 0, Corvid::CostSharingExemption.unscoped.where(tenant_identifier: TENANT).count,
                   "#{label} stored a row under the building context's tenant"
      assert_equal 0, stored_count
    end
  end

  test "create is refused when no tenant context is set" do
    assert_nil Corvid::TenantContext.current_tenant_identifier

    assert refused? { build_exemption(tenant_identifier: TENANT).save }, "save without context should be refused"
    assert refused? { build_exemption(tenant_identifier: TENANT).save(validate: false) }
    assert refused? { build_exemption.save }
    assert_equal 0, stored_count
  end

  test "reading without a tenant context raises" do
    assert_raises(Corvid::MissingTenantContextError) { Corvid::CostSharingExemption.count }
  end

  # -- a blank tenant context is not a tenant ---------------------------------

  BLANK_TENANTS = { "an empty String" => "", "whitespace" => " " }.freeze

  BLANK_TENANTS.each do |label, blank|
    test "save without validation is refused when the tenant context is #{label}" do
      with_tenant(blank) do
        assert_equal blank, Corvid::TenantContext.current_tenant_identifier
        row = build_exemption(tenant_identifier: blank)

        assert_equal false, row.save(validate: false), "save(validate: false) stored a row under a blank tenant"
        refute row.persisted?
        assert_equal 0, stored_count
      end
    end

    test "control: save with validation is refused when the tenant context is #{label}" do
      with_tenant(blank) do
        row = build_exemption

        assert refused? { row.save }, "save under a blank tenant context should be refused"
        assert_equal 0, stored_count
      end
    end
  end

  test "database refuses a blank tenant_identifier" do
    with_tenant(TENANT) do
      [ "", "  " ].each do |bad|
        assert_db_rejects { raw_sql_insert(tenant_identifier: bad) }
        assert_db_rejects { Corvid::CostSharingExemption.unscoped.insert_all([ raw_row(tenant_identifier: bad) ]) }
      end
      assert_equal 0, stored_count
    end
  end

  # -- the id is assigned by the database, never by the caller ----------------
  # Supersession is by entry order (highest id), so a caller-chosen id could
  # pin a row above every later correction, or slip one below earlier rows.

  HIGH_ID = 9_000_000_000_000

  test "a new record with a caller-assigned high id is invalid" do
    with_tenant(TENANT) do
      row = build_exemption(id: HIGH_ID)

      refute row.valid?, "a caller-assigned id should be invalid"
      assert row.errors[:id].any?, "expected an error on id, got #{row.errors.full_messages.inspect}"
      assert refused? { row.save }
      assert_equal 0, stored_count
    end
  end

  test "a new record with a caller-assigned high id is refused under save without validation" do
    with_tenant(TENANT) do
      row = build_exemption(id: HIGH_ID)

      assert_equal false, row.save(validate: false), "save(validate: false) stored a caller-assigned id"
      refute row.persisted?
      assert_equal 0, stored_count
    end
  end

  test "a new record with a caller-assigned low id is refused, with or without validation" do
    with_tenant(TENANT) do
      first = record
      low_id = first.id - 1

      row = build_exemption(id: low_id, status: "not_exempt", evidence_reference: "evd_439_b")
      refute row.valid?, "a caller-assigned low id should be invalid"
      assert row.errors[:id].any?, "expected an error on id, got #{row.errors.full_messages.inspect}"

      unvalidated = build_exemption(id: low_id, status: "not_exempt", evidence_reference: "evd_439_b")
      assert_equal false, unvalidated.save(validate: false), "save(validate: false) stored a caller-assigned low id"

      assert_equal 1, stored_count
      assert_equal [ first.id ], Corvid::CostSharingExemption.unscoped.pluck(:id)
    end
  end

  test "an id assigned after build is refused too" do
    with_tenant(TENANT) do
      row = build_exemption
      row.id = HIGH_ID

      refute row.valid?
      assert row.errors[:id].any?, "expected an error on id, got #{row.errors.full_messages.inspect}"
      assert_equal false, row.save(validate: false)
      assert_equal 0, stored_count
    end
  end

  test "control: a new record with a nil id saves and takes its id from the database" do
    with_tenant(TENANT) do
      row = build_exemption(id: nil)

      assert_nil row.id
      assert row.valid?, row.errors.full_messages.inspect
      assert row.save
      assert_kind_of Integer, row.id
      assert_operator row.id, :<, HIGH_ID

      unvalidated = build_exemption(evidence_reference: "evd_439_b")
      assert unvalidated.save(validate: false)
      assert_operator unvalidated.id, :>, row.id
      assert_equal 2, stored_count
    end
  end

  test "an exempt row cannot be pinned above a later correction by choosing a huge id" do
    with_tenant(TENANT) do
      first = record(status: "exempt")

      pinned = Corvid::CostSharingExemption.create(
        build_exemption(status: "exempt", evidence_reference: "evd_439_pin").attributes.merge("id" => HIGH_ID)
      )
      refute pinned.persisted?, "create with a caller-assigned id should be refused"
      assert pinned.errors[:id].any?, "expected an error on id, got #{pinned.errors.full_messages.inspect}"
      assert_equal 1, stored_count

      correction = record(status: "not_exempt", evidence_reference: "evd_439_b")
      assert_operator correction.id, :>, first.id
      assert_operator correction.id, :<, HIGH_ID

      result = status_on(on: Date.new(2026, 6, 15))
      assert_equal "not_exempt", result.value
      assert_equal :recorded, result.reason
      assert_equal false, result.exempt?
    end
  end

  # -- append-only ----------------------------------------------------------

  APPEND_ONLY_OPERATIONS = {
    "save after an attribute change" => ->(row) { row.status = "not_exempt"; row.save },
    "save without validation" => ->(row) { row.status = "not_exempt"; row.save(validate: false) },
    "update" => ->(row) { row.update(status: "not_exempt") },
    "update of the effective period" => ->(row) { row.update(effective_through: Date.new(2030, 1, 1)) },
    "update_column" => ->(row) { row.update_column(:status, "not_exempt") },
    "update_columns" => ->(row) { row.update_columns(status: "not_exempt", evidence_reference: "evd_439_z") },
    "touch" => ->(row) { row.touch },
    "destroy" => ->(row) { row.destroy },
    "delete" => ->(row) { row.delete }
  }.freeze

  APPEND_ONLY_OPERATIONS.each do |label, operation|
    test "a persisted row refuses #{label} and is unchanged" do
      with_tenant(TENANT) do
        row = record
        before = stored_attributes(row.id)

        travel_to(Time.utc(2026, 6, 1, 9, 0, 0)) do
          assert refused? { operation.call(row) }, "#{label} should be refused"
        end

        assert_equal 1, stored_count
        assert_equal before, stored_attributes(row.id)
      end
    end
  end

  COUNTER_OPERATIONS = {
    "increment!(:id, 0)" => ->(row) { row.increment!(:id, 0) },
    "increment!(:id)" => ->(row) { row.increment!(:id) },
    "decrement!(:id)" => ->(row) { row.decrement!(:id) }
  }.freeze

  COUNTER_OPERATIONS.each do |label, operation|
    test "a persisted row refuses #{label} with ReadOnlyRecord and is unchanged" do
      with_tenant(TENANT) do
        id = record.id
        before = stored_attributes(id)
        row = Corvid::CostSharingExemption.find(id)

        assert_raises(ActiveRecord::ReadOnlyRecord, "#{label} should be refused") { operation.call(row) }

        assert_equal 1, stored_count
        assert_equal [ id ], Corvid::CostSharingExemption.unscoped.pluck(:id)
        assert_equal before, stored_attributes(id)
      end
    end
  end

  TENANT_MOVES = {
    "update_column" => ->(row) { row.update_column(:tenant_identifier, OTHER_TENANT) },
    "update_columns" => ->(row) { row.update_columns(tenant_identifier: OTHER_TENANT) },
    "write_attribute then save without validation" => lambda { |row|
      row.write_attribute(:tenant_identifier, OTHER_TENANT)
      row.save(validate: false)
    },
    "update" => ->(row) { row.update(tenant_identifier: OTHER_TENANT) }
  }.freeze

  TENANT_MOVES.each do |label, operation|
    test "a persisted row cannot be moved to another tenant by #{label}" do
      with_tenant(TENANT) do
        row = record
        before = stored_attributes(row.id)

        assert refused? { operation.call(row) }, "#{label} should be refused"

        assert_equal TENANT, stored_attributes(row.id)["tenant_identifier"]
        assert_equal before, stored_attributes(row.id)
        assert_equal 0, Corvid::CostSharingExemption.unscoped.where(tenant_identifier: OTHER_TENANT).count
      end
    end
  end

  # -- identifiers kept out of inspect --------------------------------------

  test "inspect omits the person_identifier and evidence_reference values" do
    with_tenant(TENANT) do
      [ build_exemption, record ].each do |row|
        text = row.inspect

        refute_includes text, PERSON
        refute_includes text, EVIDENCE
      end
    end
  end

  test "evidence_reference is in ActiveRecord::Base.filter_attributes, so SQL bind logging filters it" do
    assert_includes ActiveRecord::Base.filter_attributes.map(&:to_s), "evidence_reference"
  end

  # -- status_on ------------------------------------------------------------

  test "status_on returns a frozen value object for a recorded exemption" do
    with_tenant(TENANT) do
      record

      result = status_on(on: Date.new(2026, 6, 15))

      assert result.frozen?
      assert_equal "exempt", result.value
      assert_equal :recorded, result.reason
      assert_equal true, result.exempt?
    end
  end

  test "status_on reports a recorded not_exempt finding, and it is not exempt" do
    with_tenant(TENANT) do
      record(status: "not_exempt")

      result = status_on(on: Date.new(2026, 6, 15))

      assert_equal "not_exempt", result.value
      assert_equal :recorded, result.reason
      assert_equal false, result.exempt?
    end
  end

  test "no row for the person is unknown with reason no_record, never not_exempt" do
    with_tenant(TENANT) do
      record(person_identifier: "pt_439_b")

      result = status_on(on: Date.new(2026, 6, 15))

      assert_equal "unknown", result.value
      assert_equal :no_record, result.reason
      assert_equal false, result.exempt?
      assert result.frozen?
    end
  end

  test "a date before effective_on is unknown with reason none_effective" do
    with_tenant(TENANT) do
      record

      result = status_on(on: EFFECTIVE_ON - 1)

      assert_equal "unknown", result.value
      assert_equal :none_effective, result.reason
      assert_equal false, result.exempt?
    end
  end

  test "a date after effective_through is unknown with reason none_effective" do
    with_tenant(TENANT) do
      record
      record(status: "not_exempt", effective_on: Date.new(2025, 1, 1), effective_through: Date.new(2025, 6, 30))

      result = status_on(on: EFFECTIVE_THROUGH + 1)

      assert_equal "unknown", result.value
      assert_equal :none_effective, result.reason
      assert_equal false, result.exempt?
    end
  end

  test "effective_on is an inclusive boundary" do
    with_tenant(TENANT) do
      record

      assert_equal "exempt", status_on(on: EFFECTIVE_ON).value
      assert_equal :recorded, status_on(on: EFFECTIVE_ON).reason
      assert_equal "unknown", status_on(on: EFFECTIVE_ON - 1).value
    end
  end

  test "effective_through is an inclusive boundary" do
    with_tenant(TENANT) do
      record

      assert_equal "exempt", status_on(on: EFFECTIVE_THROUGH).value
      assert_equal :recorded, status_on(on: EFFECTIVE_THROUGH).reason
      assert_equal "unknown", status_on(on: EFFECTIVE_THROUGH + 1).value
    end
  end

  test "a single-day period is effective on that day only" do
    with_tenant(TENANT) do
      record(effective_through: EFFECTIVE_ON)

      assert_equal "exempt", status_on(on: EFFECTIVE_ON).value
      assert_equal "unknown", status_on(on: EFFECTIVE_ON + 1).value
      assert_equal "unknown", status_on(on: EFFECTIVE_ON - 1).value
    end
  end

  test "a nil effective_through is effective on every day from effective_on onward" do
    with_tenant(TENANT) do
      record(effective_through: nil)

      assert_equal "exempt", status_on(on: EFFECTIVE_ON).value
      assert_equal "exempt", status_on(on: Date.new(2040, 2, 29)).value
      assert_equal "unknown", status_on(on: EFFECTIVE_ON - 1).value
      assert_equal :none_effective, status_on(on: EFFECTIVE_ON - 1).reason
    end
  end

  test "a later not_exempt supersedes an earlier exempt" do
    with_tenant(TENANT) do
      record(status: "exempt", recorded_at: RECORDED_AT)
      record(status: "not_exempt", recorded_at: RECORDED_AT + 1.day, evidence_reference: "evd_439_b")

      result = status_on(on: Date.new(2026, 6, 15))

      assert_equal "not_exempt", result.value
      assert_equal :recorded, result.reason
      assert_equal false, result.exempt?
    end
  end

  test "a later exempt supersedes an earlier not_exempt" do
    with_tenant(TENANT) do
      record(status: "not_exempt", recorded_at: RECORDED_AT)
      record(status: "exempt", recorded_at: RECORDED_AT + 1.day, evidence_reference: "evd_439_b")

      result = status_on(on: Date.new(2026, 6, 15))

      assert_equal "exempt", result.value
      assert_equal true, result.exempt?
    end
  end

  test "a correction saved later wins even when its recorded_at is earlier" do
    with_tenant(TENANT) do
      first = record(status: "exempt", recorded_at: Time.utc(2026, 6, 1, 12, 0, 0))
      correction = record(
        status: "not_exempt",
        recorded_at: Time.utc(2026, 5, 1, 12, 0, 0),
        evidence_reference: "evd_439_b"
      )
      assert_operator correction.id, :>, first.id

      result = status_on(on: Date.new(2026, 6, 15))

      assert_equal "not_exempt", result.value
      assert_equal :recorded, result.reason
    end
  end

  test "entry order decides in the other direction too: a later exempt row with an earlier recorded_at wins" do
    with_tenant(TENANT) do
      record(status: "not_exempt", recorded_at: Time.utc(2026, 6, 1, 12, 0, 0))
      record(status: "exempt", recorded_at: Time.utc(2026, 5, 1, 12, 0, 0), evidence_reference: "evd_439_b")

      assert_equal "exempt", status_on(on: Date.new(2026, 6, 15)).value
    end
  end

  test "the highest id wins when recorded_at is the same" do
    with_tenant(TENANT) do
      record(status: "exempt", recorded_at: RECORDED_AT)
      record(status: "not_exempt", recorded_at: RECORDED_AT, evidence_reference: "evd_439_b")

      assert_equal "not_exempt", status_on(on: Date.new(2026, 6, 15)).value
    end

    clean_corvid_tables!

    with_tenant(TENANT) do
      record(status: "not_exempt", recorded_at: RECORDED_AT)
      record(status: "exempt", recorded_at: RECORDED_AT, evidence_reference: "evd_439_b")

      assert_equal "exempt", status_on(on: Date.new(2026, 6, 15)).value
    end
  end

  test "a later row that is not effective on the date does not hide an earlier row that is" do
    with_tenant(TENANT) do
      record(status: "exempt", recorded_at: RECORDED_AT)
      record(
        status: "not_exempt",
        effective_on: Date.new(2027, 1, 1),
        effective_through: nil,
        recorded_at: RECORDED_AT + 30.days,
        evidence_reference: "evd_439_b"
      )

      on_2026 = status_on(on: Date.new(2026, 6, 15))
      assert_equal "exempt", on_2026.value
      assert_equal :recorded, on_2026.reason

      assert_equal "not_exempt", status_on(on: Date.new(2027, 1, 1)).value
    end
  end

  test "another person's rows are never used" do
    with_tenant(TENANT) do
      record(person_identifier: "pt_439_b", status: "exempt")
      record(status: "not_exempt")

      assert_equal "not_exempt", status_on(on: Date.new(2026, 6, 15)).value
      assert_equal "exempt", status_on("pt_439_b", on: Date.new(2026, 6, 15)).value
    end
  end

  test "rows in another tenant are never seen" do
    with_tenant(OTHER_TENANT) { record(status: "exempt") }

    with_tenant(TENANT) do
      result = status_on(on: Date.new(2026, 6, 15))

      assert_equal "unknown", result.value
      assert_equal :no_record, result.reason
      assert_equal false, result.exempt?
    end
  end

  test "another tenant's later row does not supersede this tenant's row" do
    with_tenant(TENANT) { record(status: "not_exempt", recorded_at: RECORDED_AT) }
    with_tenant(OTHER_TENANT) { record(status: "exempt", recorded_at: RECORDED_AT + 1.day) }

    with_tenant(TENANT) do
      assert_equal "not_exempt", status_on(on: Date.new(2026, 6, 15)).value
    end
  end

  test "status_on without a tenant context raises" do
    assert_raises(Corvid::MissingTenantContextError) { status_on(on: Date.new(2026, 6, 15)) }
  end

  test "a blank or nil person_identifier raises ArgumentError" do
    with_tenant(TENANT) do
      record

      [ nil, "", "   " ].each do |bad|
        assert_raises(ArgumentError, "person_identifier #{bad.inspect} should raise") do
          status_on(bad, on: Date.new(2026, 6, 15))
        end
      end
    end
  end

  test "on must be a Date: a String, a Time, or nil raises ArgumentError" do
    with_tenant(TENANT) do
      record

      [ "2026-06-15", Time.utc(2026, 6, 15, 12, 0, 0), nil ].each do |bad|
        assert_raises(ArgumentError, "on: #{bad.inspect} should raise") { status_on(on: bad) }
      end
    end
  end

  test "on must be on the default calendar reform: a Julian-reform Date raises ArgumentError" do
    with_tenant(TENANT) do
      record

      assert_raises(ArgumentError) { status_on(on: Date.new(2026, 6, 15, Date::JULIAN)) }
    end
  end

  test "on must be a whole day: a Date with a day fraction raises ArgumentError" do
    with_tenant(TENANT) do
      record

      assert_raises(ArgumentError) { status_on(on: Date.new(2026, 6, 15) + Rational(1, 2)) }
    end
  end

  test "on outside 0001-01-01..9999-12-31 raises ArgumentError before any query" do
    with_tenant(TENANT) do
      record

      [ Date.new(-5000, 1, 1), Date.new(0, 12, 31), Date.new(10_000, 1, 1) ].each do |bad|
        assert_no_queries do
          assert_raises(ArgumentError, "on: #{bad.iso8601} should raise") { status_on(on: bad) }
        end
      end
    end
  end

  test "on of exactly 0001-01-01 or 9999-12-31 is accepted" do
    with_tenant(TENANT) do
      record(effective_through: nil)

      first_day = status_on(on: Date.new(1, 1, 1))
      assert_equal "unknown", first_day.value
      assert_equal :none_effective, first_day.reason
      assert_equal "exempt", status_on(on: Date.new(9999, 12, 31)).value
    end
  end

  test "on is a required keyword" do
    with_tenant(TENANT) do
      assert_raises(ArgumentError) { Corvid::CostSharingExemption.status_on(PERSON) }
    end
  end

  test "the result's inspect and to_s do not contain the person_identifier" do
    with_tenant(TENANT) do
      record

      [ status_on(on: Date.new(2026, 6, 15)), status_on(on: EFFECTIVE_ON - 1), status_on("pt_439_none", on: EFFECTIVE_ON) ].each do |result|
        [ result.inspect, result.to_s ].each do |text|
          refute_includes text, PERSON
          refute_includes text, "pt_439_none"
          refute_includes text, EVIDENCE
        end
      end
    end
  end

  # -- round 5: an unparseable effective date is refused, never open-ended ----
  #
  # Open-ended is an explicit nil only. A value ActiveRecord would cast to
  # nil (or cannot cast at all) is refused at write, with and without
  # validation, so it can never read as exempt indefinitely.

  UNPARSEABLE_DATE_STRINGS = {
    "a US-style string" => "12/31/2026",
    "an impossible ISO day" => "2026-02-30",
    "a non-date word" => "garbage"
  }.freeze

  BLANK_DATE_STRINGS = { "an empty string" => "", "a whitespace-only string" => "   " }.freeze

  NON_DATE_RAW_VALUES = { "an Integer" => 20_261_231, "a Symbol" => :"2026-12-31" }.freeze

  UNPARSEABLE_DATE_STRINGS.merge(BLANK_DATE_STRINGS).each do |label, bad|
    test "effective_through given #{label} is invalid, not open-ended" do
      with_tenant(TENANT) do
        row = build_exemption(effective_through: bad)

        refute row.valid?, "effective_through #{bad.inspect} should be invalid"
        assert row.errors[:effective_through].any?, "expected an error on effective_through"
        refute row.save
        assert_raises(ActiveRecord::RecordInvalid) { build_exemption(effective_through: bad).save! }
        assert_equal 0, stored_count
      end
    end

    test "effective_through given #{label} is not stored under save without validation" do
      with_tenant(TENANT) do
        assert refused? { build_exemption(effective_through: bad).save(validate: false) },
          "effective_through #{bad.inspect} should be refused without validation"
        assert_equal 0, stored_count
      end
    end

    test "effective_through given #{label} never reads as exempt afterwards" do
      with_tenant(TENANT) do
        refused? { build_exemption(effective_through: bad).save }
        refused? { build_exemption(effective_through: bad).save(validate: false) }

        result = status_on(on: Date.new(2030, 1, 1))

        assert_equal "unknown", result.value
        assert_equal :no_record, result.reason
      end
    end
  end

  NON_DATE_RAW_VALUES.each do |label, bad|
    test "effective_through given #{label} is a validation error, not an exception" do
      with_tenant(TENANT) do
        row = build_exemption(effective_through: bad)

        valid = assert_nothing_raised { row.valid? }
        refute valid, "effective_through #{bad.inspect} should be invalid"
        assert row.errors[:effective_through].any?, "expected an error on effective_through"
        assert_equal false, assert_nothing_raised { row.save }
        assert_raises(ActiveRecord::RecordInvalid) { build_exemption(effective_through: bad).save! }
        assert_equal 0, stored_count
      end
    end

    test "effective_through given #{label} is not stored under save without validation" do
      with_tenant(TENANT) do
        assert refused? { build_exemption(effective_through: bad).save(validate: false) },
          "effective_through #{bad.inspect} should be refused without validation"
        assert_equal 0, stored_count
      end
    end

    test "effective_on given #{label} is a validation error, not an exception" do
      with_tenant(TENANT) do
        row = build_exemption(effective_on: bad)

        valid = assert_nothing_raised { row.valid? }
        refute valid, "effective_on #{bad.inspect} should be invalid"
        assert row.errors[:effective_on].any?, "expected an error on effective_on"
        assert_equal false, assert_nothing_raised { row.save }
        assert_equal 0, stored_count
      end
    end
  end

  UNPARSEABLE_DATE_STRINGS.merge(BLANK_DATE_STRINGS).each do |label, bad|
    test "effective_on given #{label} is invalid with the error on effective_on" do
      with_tenant(TENANT) do
        row = build_exemption(effective_on: bad)

        refute row.valid?, "effective_on #{bad.inspect} should be invalid"
        assert row.errors[:effective_on].any?, "expected an error on effective_on"
        refute row.save
        assert_raises(ActiveRecord::RecordInvalid) { build_exemption(effective_on: bad).save! }
        assert refused? { build_exemption(effective_on: bad).save(validate: false) }
        assert_equal 0, stored_count
      end
    end
  end

  test "an unparseable effective_through assigned after build is refused too" do
    with_tenant(TENANT) do
      row = build_exemption
      row.effective_through = "12/31/2026"

      refute row.valid?
      assert row.errors[:effective_through].any?
      assert refused? { row.save(validate: false) }
      assert_equal 0, stored_count
    end
  end

  test "control: an explicit nil effective_through is still open-ended" do
    with_tenant(TENANT) do
      row = record(effective_through: nil)

      assert_nil Corvid::CostSharingExemption.find(row.id).effective_through
      assert_equal "exempt", status_on(on: Date.new(2030, 1, 1)).value
    end
  end

  test "control: a valid ISO string and a Date are still accepted for both effective dates" do
    with_tenant(TENANT) do
      from_strings = record(effective_on: "2026-01-01", effective_through: "2026-12-31")
      from_dates = record(effective_on: Date.new(2026, 1, 1), effective_through: Date.new(2026, 12, 31))

      [ from_strings, from_dates ].each do |row|
        stored = Corvid::CostSharingExemption.find(row.id)
        assert_equal EFFECTIVE_ON, stored.effective_on
        assert_equal EFFECTIVE_THROUGH, stored.effective_through
      end
      assert_equal "unknown", status_on(on: Date.new(2027, 1, 1)).value
    end
  end

  # -- round 5: status_on ignores any scope the caller chained ----------------
  #
  # status_on builds its own tenant-scoped query. A narrowed relation, a
  # scoping block or unscoped cannot hide a not_exempt correction or an
  # exempt row, and cannot widen the read past the current tenant.

  LOOKUP_DAY = Date.new(2026, 6, 15)

  def exemptions
    Corvid::CostSharingExemption
  end

  test "status_on chained on where(status: exempt) still sees a later not_exempt correction" do
    with_tenant(TENANT) do
      record(status: "exempt")
      record(status: "not_exempt")

      result = exemptions.where(status: "exempt").status_on(PERSON, on: LOOKUP_DAY)

      assert_equal "not_exempt", result.value
      assert_equal :recorded, result.reason
    end
  end

  test "status_on chained on where(status: not_exempt) still sees the only, exempt row" do
    with_tenant(TENANT) do
      record(status: "exempt")

      result = exemptions.where(status: "not_exempt").status_on(PERSON, on: LOOKUP_DAY)

      assert_equal "exempt", result.value
      assert_equal :recorded, result.reason
    end
  end

  test "status_on chained on for_facility still sees the person's rows from any facility" do
    with_tenant(TENANT) do
      record(facility_identifier: FACILITY, status: "exempt")

      assert_equal "exempt", exemptions.for_facility("fac_other").status_on(PERSON, on: LOOKUP_DAY).value
    end

    clean_corvid_tables!

    with_tenant(TENANT) do
      record(facility_identifier: "fac_other", status: "exempt")
      record(facility_identifier: FACILITY, status: "not_exempt")

      assert_equal "not_exempt", exemptions.for_facility("fac_other").status_on(PERSON, on: LOOKUP_DAY).value
    end
  end

  test "status_on chained on where(effective_through: nil) still sees a bounded correction" do
    with_tenant(TENANT) do
      record(status: "exempt", effective_through: nil)
      record(status: "not_exempt", effective_through: EFFECTIVE_THROUGH)

      assert_equal "not_exempt", exemptions.where(effective_through: nil).status_on(PERSON, on: LOOKUP_DAY).value
    end
  end

  test "status_on chained on limit(0) does not turn a recorded finding into unknown" do
    with_tenant(TENANT) do
      record(status: "exempt")

      result = exemptions.limit(0).status_on(PERSON, on: LOOKUP_DAY)

      assert_equal "exempt", result.value
      assert_equal :recorded, result.reason
    end
  end

  test "status_on chained on none does not turn a recorded finding into unknown" do
    with_tenant(TENANT) do
      record(status: "not_exempt")

      result = exemptions.none.status_on(PERSON, on: LOOKUP_DAY)

      assert_equal "not_exempt", result.value
      assert_equal :recorded, result.reason
    end
  end

  test "status_on chained on order(id: :asc) still lets the last-entered row win" do
    with_tenant(TENANT) do
      record(status: "exempt")
      record(status: "not_exempt")

      assert_equal "not_exempt", exemptions.order(id: :asc).status_on(PERSON, on: LOOKUP_DAY).value
    end
  end

  test "status_on chained on where(person_identifier: another person) still reads the person asked about" do
    with_tenant(TENANT) do
      record(status: "not_exempt")
      record(person_identifier: "pt_439_b", status: "exempt")

      result = exemptions.where(person_identifier: "pt_439_b").status_on(PERSON, on: LOOKUP_DAY)

      assert_equal "not_exempt", result.value
    end
  end

  test "status_on inside a where(status: exempt).scoping block still sees a later not_exempt correction" do
    with_tenant(TENANT) do
      record(status: "exempt")
      record(status: "not_exempt")

      result = exemptions.where(status: "exempt").scoping { exemptions.status_on(PERSON, on: LOOKUP_DAY) }

      assert_equal "not_exempt", result.value
    end
  end

  test "status_on inside a where(status: not_exempt).scoping block still sees the only, exempt row" do
    with_tenant(TENANT) do
      record(status: "exempt")

      result = exemptions.where(status: "not_exempt").scoping { exemptions.status_on(PERSON, on: LOOKUP_DAY) }

      assert_equal "exempt", result.value
    end
  end

  test "status_on inside unscoped does not read another tenant's row for the same person" do
    with_tenant(OTHER_TENANT) { record(status: "exempt") }

    with_tenant(TENANT) do
      result = exemptions.unscoped { exemptions.status_on(PERSON, on: LOOKUP_DAY) }

      assert_equal "unknown", result.value
      assert_equal :no_record, result.reason
    end
  end

  test "status_on inside unscoped is not superseded by another tenant's later row" do
    with_tenant(TENANT) { record(status: "not_exempt") }
    with_tenant(OTHER_TENANT) { record(status: "exempt") }

    with_tenant(TENANT) do
      assert_equal "not_exempt", exemptions.unscoped { exemptions.status_on(PERSON, on: LOOKUP_DAY) }.value
    end

    clean_corvid_tables!

    with_tenant(TENANT) { record(status: "exempt") }
    with_tenant(OTHER_TENANT) { record(status: "not_exempt") }

    with_tenant(TENANT) do
      assert_equal "exempt", exemptions.unscoped { exemptions.status_on(PERSON, on: LOOKUP_DAY) }.value
    end
  end

  test "status_on chained on unscoped does not read another tenant's row for the same person" do
    with_tenant(OTHER_TENANT) { record(status: "exempt") }

    with_tenant(TENANT) do
      result = exemptions.unscoped.status_on(PERSON, on: LOOKUP_DAY)

      assert_equal "unknown", result.value
      assert_equal :no_record, result.reason
    end
  end

  test "status_on inside unscoped without a tenant context raises MissingTenantContextError" do
    with_tenant(TENANT) { record }

    assert_nil Corvid::TenantContext.current_tenant_identifier
    assert_raises(Corvid::MissingTenantContextError) do
      exemptions.unscoped { exemptions.status_on(PERSON, on: LOOKUP_DAY) }
    end
  end

  test "status_on chained on unscoped without a tenant context raises MissingTenantContextError" do
    with_tenant(TENANT) { record }

    assert_nil Corvid::TenantContext.current_tenant_identifier
    assert_raises(Corvid::MissingTenantContextError) do
      exemptions.unscoped.status_on(PERSON, on: LOOKUP_DAY)
    end
  end

  test "status_on chained on a relation without a tenant context raises MissingTenantContextError" do
    with_tenant(TENANT) { record }

    assert_nil Corvid::TenantContext.current_tenant_identifier
    assert_raises(Corvid::MissingTenantContextError) do
      exemptions.where(status: "exempt").status_on(PERSON, on: LOOKUP_DAY)
    end
  end

  # -- round 5 (build): edge cases of the two rules above ---------------------

  test "status_on with a blank tenant context raises MissingTenantContextError, also inside unscoped" do
    with_tenant(TENANT) { record }

    [ "", "   " ].each do |blank|
      with_tenant(blank) do
        assert_raises(Corvid::MissingTenantContextError) { status_on(on: LOOKUP_DAY) }
        assert_raises(Corvid::MissingTenantContextError) do
          exemptions.unscoped { exemptions.status_on(PERSON, on: LOOKUP_DAY) }
        end
      end
    end
  end

  test "status_on inside an all_queries scoping block still sees a later not_exempt correction" do
    with_tenant(TENANT) do
      record(status: "exempt")
      record(status: "not_exempt")

      result = exemptions.where(status: "exempt").scoping(all_queries: true) do
        exemptions.status_on(PERSON, on: LOOKUP_DAY)
      end

      assert_equal "not_exempt", result.value
    end
  end

  test "a DateTime or Time assigned to an effective date is cast to its day and accepted" do
    with_tenant(TENANT) do
      row = record(
        effective_on: DateTime.new(2026, 1, 1, 10, 0, 0),
        effective_through: Time.utc(2026, 12, 31, 10, 0, 0)
      )

      stored = Corvid::CostSharingExemption.find(row.id)
      assert_equal EFFECTIVE_ON, stored.effective_on
      assert_equal EFFECTIVE_THROUGH, stored.effective_through
    end
  end

  test "an unparseable effective_through replaced by an explicit nil is open-ended again" do
    with_tenant(TENANT) do
      row = build_exemption(effective_through: "garbage")
      row.effective_through = nil

      assert row.save
      assert_equal "exempt", status_on(on: Date.new(2030, 1, 1)).value
    end
  end

  test "an unparseable effective_on is refused even when effective_through is valid" do
    with_tenant(TENANT) do
      row = build_exemption(effective_on: "garbage", effective_through: EFFECTIVE_THROUGH)

      refute row.valid?
      assert row.errors[:effective_on].any?
      assert refused? { build_exemption(effective_on: :garbage).save(validate: false) }
      assert_equal 0, stored_count
    end
  end
end
