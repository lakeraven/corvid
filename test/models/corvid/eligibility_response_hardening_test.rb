# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

# corvid#408 (slice 1): model regressions for cross-tenant creates, future and
# non-time responded_at, identifier shape, vault-token shape, and
# append-only bypasses.
class Corvid::EligibilityResponseHardeningTest < ActiveSupport::TestCase
  TENANT_A = "tnt_408"
  TENANT_B = "tnt_408_b"
  MEMBER = "mbr_408_a"
  OTHER_MEMBER = "mbr_408_b"
  PAYER = "pyr_408_a"
  FACILITY = "fac_408_a"
  RESPONSE_TOKEN = "rsp_408_a"
  RESPONDED_AT = Time.utc(2026, 3, 15, 12, 0, 0)

  setup do
    if Corvid.const_defined?(:EligibilityResponse, false)
      Corvid::EligibilityResponse.unscoped.delete_all
    end
  end

  test "validate false cannot save a row for a different tenant with save bang" do
    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        foreign = build_record(tenant_identifier: TENANT_B)

        assert_raises(ActiveRecord::RecordNotSaved) do
          foreign.save!(validate: false)
        end
        refute foreign.persisted?
      end
    end

    assert_equal 0, Corvid::EligibilityResponse.unscoped.count
    assert_equal 0, with_tenant(TENANT_B) { Corvid::EligibilityResponse.count }

    cache = with_tenant(TENANT_B) do
      Corvid::EligibilityResponseCache.lookup(
        member_identifier: MEMBER,
        payer_identifier: PAYER
      )
    end
    assert_equal :miss, cache.status
  end

  test "validate false cannot save a row for a different tenant with save" do
    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        foreign = build_record(tenant_identifier: TENANT_B)

        refute foreign.save(validate: false)
        refute foreign.persisted?
      end
    end

    assert_equal 0, Corvid::EligibilityResponse.unscoped.count
    assert_equal 0, with_tenant(TENANT_B) { Corvid::EligibilityResponse.count }
  end

  test "validate false cannot save a zone-less responded_at string" do
    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        entry = build_record(responded_at: "2026-03-15 12:00:00")

        refute entry.save(validate: false)
        refute entry.persisted?
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "validate false still persists a valid row in the current tenant" do
    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        saved = build_record(tenant_identifier: TENANT_A).tap { |entry| entry.save!(validate: false) }

        assert saved.persisted?
        assert_equal TENANT_A, saved.tenant_identifier
        assert_equal 1, Corvid::EligibilityResponse.count
      end
    end
  end

  test "create cannot write a row for a different tenant" do
    travel_to(RESPONDED_AT) do
      foreign = nil
      assert_raises(ActiveRecord::RecordInvalid) do
        with_tenant(TENANT_A) do
          foreign = build_record(tenant_identifier: TENANT_B)
          foreign.save!
        end
      end
      assert foreign.errors[:tenant_identifier].any?,
        "a different tenant_identifier must be rejected on create"
      assert_empty foreign.errors[:responded_at]
    end

    assert_equal 0, Corvid::EligibilityResponse.unscoped.count
    assert_equal 0, with_tenant(TENANT_B) { Corvid::EligibilityResponse.count }
  end

  test "create without a tenant context fails and writes nothing" do
    travel_to(RESPONDED_AT) do
      assert_raises(Corvid::MissingTenantContextError) do
        build_record.save!
      end

      assert_raises(
        Corvid::MissingTenantContextError,
        "an explicit tenant with no current tenant must be rejected"
      ) do
        build_record(tenant_identifier: TENANT_B).save!
      end
    end

    assert_equal 0, with_tenant(TENANT_A) { Corvid::EligibilityResponse.count }
    assert_equal 0, with_tenant(TENANT_B) { Corvid::EligibilityResponse.count }
  end

  test "create in the current tenant stores that tenant" do
    travel_to(RESPONDED_AT) do
      stamped = with_tenant(TENANT_A) { build_record.tap(&:save!) }
      assert_equal TENANT_A, stamped.tenant_identifier

      named = with_tenant(TENANT_A) do
        build_record(tenant_identifier: TENANT_A, member_identifier: OTHER_MEMBER).tap(&:save!)
      end
      assert_equal TENANT_A, named.tenant_identifier
    end
  end

  test "import context cannot save a row for a different tenant" do
    travel_to(RESPONDED_AT) do
      foreign = nil
      assert_raises(ActiveRecord::RecordInvalid) do
        with_tenant(TENANT_A) do
          foreign = build_record(tenant_identifier: TENANT_B)
          foreign.save!(context: :import)
        end
      end
      assert foreign.errors[:tenant_identifier].any?,
        "a different tenant_identifier must be rejected on create in any validation context"
      assert_empty foreign.errors[:responded_at]
    end

    assert_equal 0, Corvid::EligibilityResponse.unscoped.count
    assert_equal 0, with_tenant(TENANT_B) { Corvid::EligibilityResponse.count }
  end

  test "import validation context rejects a different tenant without persisting" do
    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        foreign = build_record(tenant_identifier: TENANT_B)

        refute foreign.valid?(:import)
        assert foreign.errors[:tenant_identifier].any?

        foreign = build_record(tenant_identifier: TENANT_B)
        refute foreign.save(context: [ :import, :backfill ])
        assert foreign.errors[:tenant_identifier].any?
        refute foreign.persisted?
      end
    end

    assert_equal 0, Corvid::EligibilityResponse.unscoped.count
    assert_equal 0, with_tenant(TENANT_B) { Corvid::EligibilityResponse.count }
  end

  test "import context rejects a zone-less responded_at string without persisting" do
    zone_less = "2026-03-15 12:00:00"

    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        entry = build_record(responded_at: zone_less)

        refute entry.save(context: :import)
        assert_includes entry.errors[:responded_at], "must be a time"
        refute entry.persisted?
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "import context persists a valid new row in the current tenant" do
    travel_to(RESPONDED_AT) do
      saved = with_tenant(TENANT_A) do
        build_record.tap { |entry| entry.save!(context: :import) }
      end

      assert saved.persisted?
      assert_equal TENANT_A, saved.tenant_identifier
      assert_equal 1, with_tenant(TENANT_A) { Corvid::EligibilityResponse.count }
    end
  end

  test "responded_at after the current time is not saved" do
    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        entry = build_record(responded_at: Time.current + 1.second)

        refute entry.save
        assert entry.errors[:responded_at].any?
        refute entry.persisted?
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "responded_at equal to the current time is saved" do
    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        entry = build_record(responded_at: Time.current)

        assert entry.save, entry.errors.full_messages.inspect
        assert_equal Time.current, entry.responded_at
      end
    end
  end

  # "2026-03-14 15:00:00" is the +09:00 wall clock of a moment 30 hours
  # earlier. Casting that zone-less string as UTC would store a response
  # only 21 hours old.
  test "responded_at on create must already be a Time or TimeWithZone" do
    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        thirty_hours_earlier = RESPONDED_AT - 30.hours
        zone_less = thirty_hours_earlier.in_time_zone("Tokyo").strftime("%Y-%m-%d %H:%M:%S")
        assert_equal "2026-03-14 15:00:00", zone_less

        [
          zone_less,
          Date.new(2026, 3, 14),
          DateTime.new(2026, 3, 14, 15, 0, 0, "+09:00"),
          thirty_hours_earlier.to_i,
          { 1 => 2026, 2 => 3, 3 => 14, 4 => 15, 5 => 0, 6 => 0 }
        ].each do |moment|
          entry = build_record(responded_at: moment)

          refute entry.save, moment.inspect
          assert_includes entry.errors[:responded_at], "must be a time", moment.inspect
          refute_includes entry.errors[:responded_at], "must not be after the current time"
          refute entry.persisted?
        end
        assert_equal 0, Corvid::EligibilityResponse.count

        zoned = thirty_hours_earlier.in_time_zone("Tokyo")
        saved = build_record(responded_at: zoned)
        assert saved.save, saved.errors.full_messages.inspect
        assert_equal thirty_hours_earlier, saved.responded_at
      end
    end
  end

  test "response_token must be a 1..255 character vault token" do
    rejected = [
      " rsp_408_a",
      "rsp_408_a ",
      "rsp 408",
      "rsp*408",
      "rsp~408",
      "rsp^408",
      "_rsp",
      ".rsp",
      "-rsp",
      ":rsp",
      "a" * 256,
      ("a" * 254) + "*",
      "ISA*00*SYNTH"
    ]

    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        rejected.each do |token|
          entry = build_record(response_token: token)
          refute entry.save, "expected #{token.inspect} to be rejected"
          assert entry.errors[:response_token].any?, token.inspect
          refute entry.persisted?
        end
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "response_token must be a String rather than a value that casts to one" do
    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        entry = build_record(response_token: 123)

        refute entry.save
        assert entry.errors[:response_token].any?
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "the spec's synthetic tokens and a 255 character token are valid" do
    accepted = [ RESPONSE_TOKEN, "rsp_408_changed", "a" * 255, "rsp_408.a:1-b", "9", "Z" ]

    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        accepted.each_with_index do |token, index|
          entry = build_record(response_token: token, member_identifier: "mbr_408_ok_#{index}")
          assert entry.save, "#{token.inspect} #{entry.errors.full_messages.inspect}"
          assert_equal token, entry.response_token
        end
      end
    end
  end

  test "instance delete raises and leaves the persisted row" do
    entry = persist!
    token = entry.response_token

    with_tenant(TENANT_A) do
      assert_no_queries do
        assert_raises(ActiveRecord::ReadOnlyRecord) { entry.delete }
      end

      refute entry.destroyed?
      refute entry.frozen?
      assert_equal token, entry.response_token
      assert Corvid::EligibilityResponse.exists?(entry.id)
    end
  end

  test "class delete always raises and does not remove rows" do
    first = persist!
    second = persist!(member_identifier: OTHER_MEMBER)

    with_tenant(TENANT_A) do
      assert_no_queries do
        assert_raises(ActiveRecord::ReadOnlyRecord) do
          Corvid::EligibilityResponse.delete(first.id)
        end
      end
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        Corvid::EligibilityResponse.delete([ first.id, second.id ])
      end
      assert_raises(ActiveRecord::ReadOnlyRecord) { Corvid::EligibilityResponse.delete(nil) }
      assert_raises(ActiveRecord::ReadOnlyRecord) { Corvid::EligibilityResponse.delete([]) }

      assert Corvid::EligibilityResponse.exists?(first.id)
      assert Corvid::EligibilityResponse.exists?(second.id)
    end
  end

  test "class delete raises without a tenant context" do
    entry = persist!

    assert_no_queries do
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        Corvid::EligibilityResponse.delete(entry.id)
      end
    end
    assert_equal 1, Corvid::EligibilityResponse.unscoped.where(id: entry.id).count
  end

  test "increment! on a persisted row raises and leaves the id" do
    entry = persist!
    original_id = entry.id

    with_tenant(TENANT_A) do
      assert_no_queries do
        assert_raises(ActiveRecord::ReadOnlyRecord) { entry.increment!(:id) }
      end
      assert_equal original_id, entry.id
      assert_equal original_id, Corvid::EligibilityResponse.find(original_id).id
    end
  end

  test "decrement! on a persisted row raises and leaves the id" do
    entry = persist!
    original_id = entry.id

    with_tenant(TENANT_A) do
      assert_no_queries do
        assert_raises(ActiveRecord::ReadOnlyRecord) { entry.decrement!(:id) }
      end
      assert_equal original_id, entry.id
      assert_equal original_id, Corvid::EligibilityResponse.find(original_id).id
    end
  end

  test "toggle! on a persisted row raises and does not change the token" do
    entry = persist!
    token = entry.response_token

    with_tenant(TENANT_A) do
      assert_raises(ActiveRecord::ReadOnlyRecord) { entry.toggle!(:response_token) }
      assert_equal token, entry.response_token
      assert_equal token, Corvid::EligibilityResponse.find(entry.id).response_token
    end
  end

  test "class update_counters raises and leaves the persisted row" do
    entry = persist!
    original = with_tenant(TENANT_A) { Corvid::EligibilityResponse.find(entry.id).attributes }

    with_tenant(TENANT_A) do
      assert_no_queries do
        assert_raises(ActiveRecord::ReadOnlyRecord) do
          Corvid::EligibilityResponse.update_counters(entry.id, id: 1)
        end
        assert_raises(ActiveRecord::ReadOnlyRecord) do
          Corvid::EligibilityResponse.update_counters([ entry.id ], touch: true)
        end
      end

      assert_equal original, Corvid::EligibilityResponse.find(entry.id).attributes
    end
  end

  test "class update_counters raises without a tenant context" do
    entry = persist!

    assert_no_queries do
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        Corvid::EligibilityResponse.update_counters(entry.id, id: 1)
      end
    end
    assert_equal 1, Corvid::EligibilityResponse.unscoped.where(id: entry.id).count
  end

  test "bulk relation SQL is not guarded" do
    entry = persist!

    with_tenant(TENANT_A) do
      Corvid::EligibilityResponse.where(id: entry.id).update_all(response_token: "rsp_408_bulk")
      assert_equal "rsp_408_bulk", entry.reload.response_token

      Corvid::EligibilityResponse.where(id: entry.id).delete_all
      refute Corvid::EligibilityResponse.exists?(entry.id)
    end

    persist!
    Corvid::EligibilityResponse.unscoped.delete_all
    assert_equal 0, Corvid::EligibilityResponse.unscoped.count
  end

  test "an infinite responded_at is not a time and is not saved" do
    moments = [ "infinity", "-infinity", Float::INFINITY, -Float::INFINITY ]

    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        moments.each do |moment|
          entry = build_record(responded_at: moment)

          assert entry.responded_at.present?, "#{moment.inspect} cast to #{entry.responded_at.inspect}"
          refute entry.save, moment.inspect
          assert_includes entry.errors[:responded_at], "must be a time"
          refute_includes entry.errors[:responded_at], "must not be after the current time"
          refute entry.persisted?
        end
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "the database rejects an infinite responded_at" do
    with_tenant(TENANT_A) do
      [ "infinity", "-infinity", Float::INFINITY, -Float::INFINITY ].each do |moment|
        error = assert_raises(ActiveRecord::StatementInvalid, moment.inspect) do
          ActiveRecord::Base.transaction(requires_new: true) do
            Corvid::EligibilityResponse.insert_all([ raw_response(responded_at: moment) ])
          end
        end
        assert_match("corvid_elig_responses_responded_at_finite_check", error.message)
      end

      assert_equal 0, Corvid::EligibilityResponse.count

      Corvid::EligibilityResponse.insert_all([ raw_response(responded_at: RESPONDED_AT) ])
      stored = Corvid::EligibilityResponse.order(:id).last
      assert_equal RESPONDED_AT, stored.responded_at
      assert_equal 1, Corvid::EligibilityResponse.count
    end
  end

  test "acceptable_identifier? is a non-blank string with no edge whitespace" do
    assert Corvid::EligibilityResponse.acceptable_identifier?(MEMBER)
    assert Corvid::EligibilityResponse.acceptable_identifier?("mbr 408 a")
    assert Corvid::EligibilityResponse.acceptable_identifier?("mbr\u00A0408")

    rejected = [
      nil,
      "",
      "   ",
      " #{MEMBER}",
      "#{MEMBER} ",
      "\t#{MEMBER}",
      "#{MEMBER}\n",
      "\0#{MEMBER}",
      "\u00A0#{MEMBER}",
      "#{MEMBER}\u00A0",
      "\u2003#{MEMBER}",
      "#{MEMBER}\u3000",
      "\u00A0",
      [ " a", "b" ],
      123,
      :mbr_408_a,
      MEMBER..OTHER_MEMBER
    ]
    rejected.each do |value|
      refute Corvid::EligibilityResponse.acceptable_identifier?(value), value.inspect
    end
  end

  test "member payer and facility identifiers are checked before cast" do
    message = "must be a non-blank String with no leading or trailing whitespace"
    rejected = {
      member_identifier: [
        [ " a", "b" ],
        " #{MEMBER}",
        "#{MEMBER} ",
        "\t#{MEMBER}",
        "\u00A0#{MEMBER}",
        "#{MEMBER}\u00A0",
        123,
        :mbr_408_a,
        MEMBER..OTHER_MEMBER
      ],
      payer_identifier: [
        [ " a", "b" ],
        " #{PAYER}",
        "#{PAYER}\u00A0",
        456
      ],
      facility_identifier: [
        [ " a", "b" ],
        " #{FACILITY}",
        "#{FACILITY} ",
        "\u3000#{FACILITY}",
        "",
        "   ",
        "\u00A0"
      ]
    }

    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        rejected.each do |attribute, values|
          values.each do |value|
            entry = build_record(attribute => value)

            refute entry.save, "#{attribute} #{value.inspect}"
            assert_includes entry.errors[attribute], message
            refute entry.persisted?
          end
        end
        assert_equal 0, Corvid::EligibilityResponse.count

        absent_facility = build_record(facility_identifier: nil)
        assert absent_facility.save, absent_facility.errors.full_messages.inspect
        assert_nil absent_facility.facility_identifier

        internal = build_record(
          member_identifier: "mbr\u00A0408",
          payer_identifier: "pyr\u00A0408",
          facility_identifier: "fac 408"
        )
        assert internal.save, internal.errors.full_messages.inspect
        assert_equal "mbr\u00A0408", internal.member_identifier
        assert_equal "pyr\u00A0408", internal.payer_identifier
        assert_equal "fac 408", internal.facility_identifier
      end
    end
  end

  test "identifier validation consults acceptable_identifier?" do
    message = "must be a non-blank String with no leading or trailing whitespace"

    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        Corvid::EligibilityResponse.stub(:acceptable_identifier?, false) do
          entry = build_record

          refute entry.save
          assert_includes entry.errors[:member_identifier], message
          assert_includes entry.errors[:payer_identifier], message
          assert_includes entry.errors[:facility_identifier], message
        end
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  private

  def build_record(**attrs)
    Corvid::EligibilityResponse.new(
      {
        member_identifier: MEMBER,
        payer_identifier: PAYER,
        response_token: RESPONSE_TOKEN,
        responded_at: RESPONDED_AT,
        facility_identifier: FACILITY
      }.merge(attrs)
    )
  end

  def persist!(**attrs)
    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) { build_record(**attrs).tap(&:save!) }
    end
  end

  def raw_response(responded_at:)
    {
      tenant_identifier: TENANT_A,
      facility_identifier: FACILITY,
      member_identifier: MEMBER,
      payer_identifier: PAYER,
      response_token: RESPONSE_TOKEN,
      responded_at: responded_at,
      created_at: RESPONDED_AT,
      updated_at: RESPONDED_AT
    }
  end
end
