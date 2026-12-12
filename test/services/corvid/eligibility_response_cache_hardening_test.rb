# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

# corvid#408 (slice 1): cache regressions for identifier typing, future as_of,
# infinite responded_at, vault-token shape, and frozen lookup strings.
# Checked before any query.
class Corvid::EligibilityResponseCacheHardeningTest < ActiveSupport::TestCase
  TENANT_A = "tnt_408"
  MEMBER = "mbr_408_a"
  OTHER_MEMBER = "mbr_408_b"
  PAYER = "pyr_408_a"
  OTHER_PAYER = "pyr_408_b"
  FACILITY = "fac_408_a"
  RESPONSE_TOKEN = "rsp_408_a"
  AS_OF = Time.utc(2026, 3, 15, 12, 0, 0)

  setup do
    Corvid.reset_configuration!
    if Corvid.const_defined?(:EligibilityResponse, false)
      Corvid::EligibilityResponse.unscoped.delete_all
    end
  end

  teardown do
    Corvid.reset_configuration!
  end

  test "lookup rejects a non-string or padded member_identifier before querying" do
    travel_to(AS_OF) do
      store!(responded_at: AS_OF - 1.hour)
      store!(member: OTHER_MEMBER, responded_at: AS_OF - 30.minutes)
      with_tenant(TENANT_A) do
        Corvid::EligibilityResponse.create!(
          member_identifier: "123",
          payer_identifier: PAYER,
          response_token: RESPONSE_TOKEN,
          responded_at: AS_OF - 2.hours
        )
      end

      [
        [ MEMBER, OTHER_MEMBER ],
        MEMBER..OTHER_MEMBER,
        123,
        :mbr_408_a,
        " #{MEMBER}",
        "#{MEMBER} ",
        " #{MEMBER} ",
        "\t#{MEMBER}"
      ].each do |member|
        assert_no_queries do
          assert_raises(ArgumentError, "member_identifier #{member.inspect}") do
            lookup(member: member)
          end
        end
      end
    end
  end

  test "lookup rejects a non-string or padded payer_identifier before querying" do
    travel_to(AS_OF) do
      store!(responded_at: AS_OF - 1.hour)
      store!(payer: OTHER_PAYER, responded_at: AS_OF - 30.minutes)
      with_tenant(TENANT_A) do
        Corvid::EligibilityResponse.create!(
          member_identifier: MEMBER,
          payer_identifier: "456",
          response_token: RESPONSE_TOKEN,
          responded_at: AS_OF - 2.hours
        )
      end

      [
        [ PAYER, OTHER_PAYER ],
        PAYER..OTHER_PAYER,
        456,
        :pyr_408_a,
        " #{PAYER}",
        "#{PAYER} "
      ].each do |payer|
        assert_no_queries do
          assert_raises(ArgumentError, "payer_identifier #{payer.inspect}") do
            lookup(payer: payer)
          end
        end
      end
    end
  end

  test "store does not persist a coerced or padded member_identifier" do
    travel_to(AS_OF) do
      [ 123, [ " x " ], " #{MEMBER}", "#{MEMBER} ", " #{MEMBER} ", MEMBER..OTHER_MEMBER ].each do |member|
        assert_no_queries do
          assert_raises(ArgumentError, "member_identifier #{member.inspect}") do
            store!(member: member)
          end
        end
      end
      assert_equal 0, with_tenant(TENANT_A) { Corvid::EligibilityResponse.count }
    end
  end

  test "store does not persist a coerced or padded payer_identifier" do
    travel_to(AS_OF) do
      [ 456, [ " y " ], " #{PAYER}", PAYER..OTHER_PAYER ].each do |payer|
        assert_no_queries do
          assert_raises(ArgumentError, "payer_identifier #{payer.inspect}") do
            store!(payer: payer)
          end
        end
      end
      assert_equal 0, with_tenant(TENANT_A) { Corvid::EligibilityResponse.count }
    end
  end

  test "store accepts nil or an internal space and rejects a bad facility_identifier" do
    travel_to(AS_OF) do
      recorded = store!(facility: nil)
      assert_nil recorded.facility_identifier

      spaced = store!(facility: "fac 408", member: OTHER_MEMBER)
      assert_equal "fac 408", spaced.facility_identifier

      [ "", "   ", " #{FACILITY}", "#{FACILITY} ", 12, [ "fac_408_a" ], :fac_408_a ].each do |facility|
        assert_no_queries do
          assert_raises(ArgumentError, "facility_identifier #{facility.inspect}") do
            store!(facility: facility, member: "mbr_408_fac_#{facility.class.name}")
          end
        end
      end
      assert_equal 2, with_tenant(TENANT_A) { Corvid::EligibilityResponse.count }
    end
  end

  test "store and lookup accept an identifier with an internal space" do
    travel_to(AS_OF) do
      responded_at = AS_OF - 1.hour
      store!(member: "mbr 408 a", payer: "pyr 408 a", responded_at: responded_at)

      result = lookup(member: "mbr 408 a", payer: "pyr 408 a")
      assert_equal :hit, result.status
      assert result.decision_grade?
      assert_equal responded_at, result.as_of
    end
  end

  test "degraded rejects a non-string identifier before querying" do
    travel_to(AS_OF) do
      store!(member: OTHER_MEMBER, responded_at: AS_OF - 1.hour)

      assert_no_queries do
        assert_raises(ArgumentError) do
          degraded(retry_queued: true, member: [ MEMBER, OTHER_MEMBER ])
        end
      end
      assert_no_queries do
        assert_raises(ArgumentError) do
          degraded(retry_queued: false, payer: [ PAYER, OTHER_PAYER ])
        end
      end
    end
  end

  test "lookup and degraded reject an as_of after the current time" do
    travel_to(AS_OF) do
      store!(responded_at: AS_OF - 1.hour)

      assert_no_queries do
        error = assert_raises(ArgumentError) { lookup(as_of: AS_OF + 1.second) }
        assert_match(/future/, error.message)
      end
      assert_no_queries do
        error = assert_raises(ArgumentError) { degraded(retry_queued: true, as_of: AS_OF + 1.minute) }
        assert_match(/future/, error.message)
      end
    end
  end

  test "as_of equal to the current time stays allowed" do
    travel_to(AS_OF) do
      responded_at = AS_OF - 1.hour
      store!(responded_at: responded_at)

      result = lookup(as_of: AS_OF)
      assert_equal :hit, result.status
      assert_equal responded_at, result.as_of
      assert_in_delta 1.hour.to_i, result.age, 1

      cached = degraded(retry_queued: false, as_of: AS_OF).latest_cached
      assert_equal :hit, cached.status
      assert_equal responded_at, cached.as_of
      assert_in_delta 1.hour.to_i, cached.age, 1
    end
  end

  test "a past as_of stays a historical lookup and keeps as_of and age" do
    travel_to(AS_OF) do
      responded_at = AS_OF - 5.hours
      store!(responded_at: responded_at)
      query_as_of = AS_OF - 1.hour

      result = lookup(as_of: query_as_of)
      assert_equal :hit, result.status
      assert result.decision_grade?
      assert_equal responded_at, result.as_of
      assert_in_delta 4.hours.to_i, result.age, 1
      assert_equal RESPONSE_TOKEN, result.response_token

      degraded_result = degraded(retry_queued: true, as_of: query_as_of)
      cached = degraded_result.latest_cached
      assert_equal :could_not_determine, degraded_result.determination
      assert_equal :hit, cached.status
      assert_equal responded_at, cached.as_of
      assert_in_delta 4.hours.to_i, cached.age, 1
    end
  end

  test "store rejects a response_token that is not a 1..255 character vault token" do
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

    travel_to(AS_OF) do
      rejected.each do |token|
        assert_no_queries do
          assert_raises(ArgumentError, token.inspect) do
            store!(token: token)
          end
        end
      end
      assert_equal 0, with_tenant(TENANT_A) { Corvid::EligibilityResponse.count }
    end
  end

  test "store accepts the spec's synthetic tokens and a 255 character token" do
    accepted = [ RESPONSE_TOKEN, "rsp_408_changed", "a" * 255, "rsp_408.a:1-b", "9", "Z" ]

    travel_to(AS_OF) do
      accepted.each_with_index do |token, index|
        record = store!(token: token, member: "mbr_408_ok_#{index}")
        assert_equal token, record.response_token
        assert record.persisted?
      end
    end
  end

  test "store accepts responded_at equal to the current time" do
    travel_to(AS_OF) do
      record = store!(responded_at: AS_OF)
      assert_equal AS_OF, record.responded_at
    end
  end

  # A -infinity responded_at used to save as a Float. degraded then raised
  # ArgumentError (Float compared with TimeWithZone) instead of reporting
  # could_not_determine.
  test "an infinite responded_at is not stored and degraded reports could_not_determine" do
    travel_to(AS_OF) do
      with_tenant(TENANT_A) do
        [ "infinity", -Float::INFINITY ].each do |moment|
          entry = Corvid::EligibilityResponse.new(
            member_identifier: MEMBER,
            payer_identifier: PAYER,
            response_token: RESPONSE_TOKEN,
            responded_at: moment
          )

          refute entry.save, moment.inspect
          assert_includes entry.errors[:responded_at], "must be a time"
          refute entry.persisted?
        end
        assert_equal 0, Corvid::EligibilityResponse.count
      end

      result = degraded(retry_queued: true)
      assert_equal :could_not_determine, result.determination
      assert_nil result.latest_cached
      assert result.retry_queued?
    end
  end

  test "unicode whitespace around an identifier is rejected before querying" do
    travel_to(AS_OF) do
      assert_no_queries do
        assert_raises(ArgumentError) { store!(member: "\u00A0#{MEMBER}") }
      end
      assert_no_queries do
        assert_raises(ArgumentError) { store!(payer: "#{PAYER}\u00A0") }
      end
      assert_no_queries do
        assert_raises(ArgumentError) { store!(facility: "\u3000#{FACILITY}") }
      end
      assert_equal 0, with_tenant(TENANT_A) { Corvid::EligibilityResponse.count }

      store!(responded_at: AS_OF - 1.hour)

      [ "\u00A0#{MEMBER}", "#{MEMBER}\u00A0", "\u2003#{MEMBER}" ].each do |member|
        assert_no_queries do
          assert_raises(ArgumentError, member.inspect) { lookup(member: member) }
        end
      end
      [ "\u00A0#{PAYER}", "#{PAYER}\u3000" ].each do |payer|
        assert_no_queries do
          assert_raises(ArgumentError, payer.inspect) { lookup(payer: payer) }
        end
      end
      assert_no_queries do
        assert_raises(ArgumentError) { degraded(retry_queued: true, member: "#{MEMBER}\u00A0") }
      end
      assert_no_queries do
        assert_raises(ArgumentError) { degraded(retry_queued: false, payer: "\u2003#{PAYER}") }
      end
    end
  end

  test "store and lookup accept an identifier with an internal unicode space" do
    travel_to(AS_OF) do
      responded_at = AS_OF - 1.hour
      member = "mbr\u00A0408"
      payer = "pyr\u00A0408"
      store!(member: member, payer: payer, responded_at: responded_at)

      result = lookup(member: member, payer: payer)
      assert_equal :hit, result.status
      assert result.decision_grade?
      assert_equal responded_at, result.as_of
    end
  end

  test "lookup and degraded keep frozen copies of the caller's strings" do
    travel_to(AS_OF) do
      store!(responded_at: AS_OF - 1.hour)

      payer = PAYER.dup
      found = lookup(payer: payer)
      payer << "_changed"

      assert_equal "#{PAYER}_changed", payer
      assert_equal :hit, found.status
      assert_equal PAYER, found.payer_identifier
      assert found.payer_identifier.frozen?
      assert_equal RESPONSE_TOKEN, found.response_token
      assert found.response_token.frozen?

      payer = PAYER.dup
      missed = lookup(payer: payer, member: OTHER_MEMBER)
      payer << "_changed"

      assert missed.miss?
      assert_nil missed.response_token
      assert_equal PAYER, missed.payer_identifier
      assert missed.payer_identifier.frozen?

      payer = PAYER.dup
      degraded_result = degraded(retry_queued: true, payer: payer)
      payer << "_changed"
      cached = degraded_result.latest_cached

      assert_equal PAYER, degraded_result.payer_identifier
      assert degraded_result.payer_identifier.frozen?
      assert_equal PAYER, cached.payer_identifier
      assert cached.payer_identifier.frozen?
      assert cached.response_token.frozen?
      refute_same degraded_result.payer_identifier, cached.payer_identifier
    end
  end

  test "store consults EligibilityResponse.acceptable_identifier?" do
    travel_to(AS_OF) do
      assert_no_queries do
        Corvid::EligibilityResponse.stub(:acceptable_identifier?, false) do
          assert_raises(ArgumentError) { store! }
        end
      end
      assert_equal 0, with_tenant(TENANT_A) { Corvid::EligibilityResponse.count }
    end
  end

  private

  def store!(member: MEMBER, payer: PAYER, responded_at: AS_OF - 1.hour, facility: FACILITY, token: RESPONSE_TOKEN)
    with_tenant(TENANT_A) do
      Corvid::EligibilityResponseCache.store(
        member_identifier: member,
        payer_identifier: payer,
        response_token: token,
        responded_at: responded_at,
        facility_identifier: facility
      )
    end
  end

  def lookup(member: MEMBER, payer: PAYER, as_of: AS_OF)
    with_tenant(TENANT_A) do
      Corvid::EligibilityResponseCache.lookup(
        member_identifier: member,
        payer_identifier: payer,
        as_of: as_of
      )
    end
  end

  def degraded(retry_queued:, member: MEMBER, payer: PAYER, as_of: AS_OF)
    with_tenant(TENANT_A) do
      Corvid::EligibilityResponseCache.degraded(
        member_identifier: member,
        payer_identifier: payer,
        retry_queued: retry_queued,
        as_of: as_of
      )
    end
  end
end
