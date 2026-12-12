# frozen_string_literal: true

require "test_helper"

# corvid#408 (slice 1): labelled cache lookup and degraded-mode result shape.
class Corvid::EligibilityResponseCacheTest < ActiveSupport::TestCase
  TENANT_A = "tnt_408"
  TENANT_B = "tnt_408_b"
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

  def store!(member: MEMBER, payer: PAYER, responded_at: AS_OF - 1.hour, **opts)
    with_tenant(TENANT_A) do
      Corvid::EligibilityResponseCache.store(
        member_identifier: member,
        payer_identifier: payer,
        response_token: RESPONSE_TOKEN,
        responded_at: responded_at,
        facility_identifier: FACILITY,
        **opts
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

  # -- store -----------------------------------------------------------------

  test "store persists a vault token and returns the record" do
    travel_to(AS_OF) do
      with_tenant(TENANT_A) do
        record = Corvid::EligibilityResponseCache.store(
          member_identifier: MEMBER,
          payer_identifier: PAYER,
          response_token: RESPONSE_TOKEN,
          responded_at: AS_OF - 30.minutes,
          facility_identifier: FACILITY
        )

        assert_kind_of Corvid::EligibilityResponse, record
        assert record.persisted?
        assert_equal RESPONSE_TOKEN, record.response_token
        assert_equal MEMBER, record.member_identifier
        assert_equal PAYER, record.payer_identifier
        assert_equal FACILITY, record.facility_identifier
      end
    end
  end

  test "store accepts nil facility_identifier" do
    travel_to(AS_OF) do
      with_tenant(TENANT_A) do
        record = Corvid::EligibilityResponseCache.store(
          member_identifier: MEMBER,
          payer_identifier: PAYER,
          response_token: RESPONSE_TOKEN,
          responded_at: AS_OF - 1.hour,
          facility_identifier: nil
        )

        assert_nil record.facility_identifier
      end
    end
  end

  test "store raises ArgumentError when response_token is not a String and persists nothing" do
    travel_to(AS_OF) do
      with_tenant(TENANT_A) do
        assert_raises(ArgumentError) do
          Corvid::EligibilityResponseCache.store(
            member_identifier: MEMBER,
            payer_identifier: PAYER,
            response_token: { "a" => 1 },
            responded_at: AS_OF - 1.hour
          )
        end
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "store raises ArgumentError when response_token is blank and persists nothing" do
    travel_to(AS_OF) do
      with_tenant(TENANT_A) do
        assert_raises(ArgumentError) do
          Corvid::EligibilityResponseCache.store(
            member_identifier: MEMBER,
            payer_identifier: PAYER,
            response_token: "  ",
            responded_at: AS_OF - 1.hour
          )
        end
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "store raises ArgumentError when response keyword is passed instead of response_token" do
    travel_to(AS_OF) do
      with_tenant(TENANT_A) do
        assert_raises(ArgumentError) do
          Corvid::EligibilityResponseCache.store(
            member_identifier: MEMBER,
            payer_identifier: PAYER,
            response: { "synthetic_271" => "SYNTH_408", "status" => "synthetic_active" },
            responded_at: AS_OF - 1.hour
          )
        end
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "store raises ArgumentError when responded_at is nil and persists nothing" do
    travel_to(AS_OF) do
      with_tenant(TENANT_A) do
        assert_raises(ArgumentError) do
          Corvid::EligibilityResponseCache.store(
            member_identifier: MEMBER,
            payer_identifier: PAYER,
            response_token: RESPONSE_TOKEN,
            responded_at: nil
          )
        end
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "store raises ArgumentError when member_identifier is blank and persists nothing" do
    travel_to(AS_OF) do
      with_tenant(TENANT_A) do
        assert_raises(ArgumentError) do
          Corvid::EligibilityResponseCache.store(
            member_identifier: "",
            payer_identifier: PAYER,
            response_token: RESPONSE_TOKEN,
            responded_at: AS_OF - 1.hour
          )
        end
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "store raises ArgumentError when payer_identifier is blank and persists nothing" do
    travel_to(AS_OF) do
      with_tenant(TENANT_A) do
        assert_raises(ArgumentError) do
          Corvid::EligibilityResponseCache.store(
            member_identifier: MEMBER,
            payer_identifier: nil,
            response_token: RESPONSE_TOKEN,
            responded_at: AS_OF - 1.hour
          )
        end
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "store raises ArgumentError when responded_at is in the future" do
    travel_to(AS_OF) do
      with_tenant(TENANT_A) do
        assert_raises(ArgumentError) do
          Corvid::EligibilityResponseCache.store(
            member_identifier: MEMBER,
            payer_identifier: PAYER,
            response_token: RESPONSE_TOKEN,
            responded_at: AS_OF + 1.minute
          )
        end
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  # -- lookup: miss / hit / expired -----------------------------------------

  test "lookup returns miss when no cached response exists" do
    travel_to(AS_OF) do
      result = lookup

      assert_equal :miss, result.status
      assert result.miss?
      refute result.hit?
      refute result.expired?
      assert_nil result.response_token
      refute result.respond_to?(:response)
      assert_nil result.as_of
      refute result.cached?
      refute result.decision_grade?
      assert_nil result.age
    end
  end

  test "lookup returns hit when the latest response is within TTL at as_of" do
    travel_to(AS_OF) do
      responded_at = AS_OF - 12.hours
      store!(responded_at: responded_at)

      result = lookup

      assert_equal :hit, result.status
      assert result.hit?
      refute result.expired?
      refute result.miss?
      assert_equal RESPONSE_TOKEN, result.response_token
      assert_equal responded_at, result.as_of
      assert result.cached?
      assert result.decision_grade?
      assert_in_delta 12.hours.to_i, result.age, 1
    end
  end

  test "lookup returns expired when the latest response is older than TTL at as_of" do
    travel_to(AS_OF) do
      responded_at = AS_OF - 25.hours
      store!(responded_at: responded_at)

      result = lookup

      assert_equal :expired, result.status
      assert result.expired?
      refute result.hit?
      refute result.miss?
      assert_equal RESPONSE_TOKEN, result.response_token
      assert_equal responded_at, result.as_of
      assert result.cached?
      refute result.decision_grade?
    end
  end

  test "lookup treats responded_at exactly TTL before as_of as still a hit" do
    travel_to(AS_OF) do
      responded_at = AS_OF - 24.hours
      store!(responded_at: responded_at)

      result = lookup

      assert_equal :hit, result.status
      assert result.decision_grade?
    end
  end

  test "lookup treats responded_at one second older than TTL before as_of as expired" do
    travel_to(AS_OF) do
      responded_at = AS_OF - 24.hours - 1.second
      store!(responded_at: responded_at)

      result = lookup

      assert_equal :expired, result.status
      refute result.decision_grade?
    end
  end

  test "lookup reads TTL from configuration at lookup time" do
    travel_to(AS_OF) do
      responded_at = AS_OF - 2.hours
      store!(responded_at: responded_at)

      Corvid.configure { |c| c.eligibility_response_ttl = 1.hour }

      result = lookup
      assert_equal :expired, result.status
    end
  end

  test "lookup picks the most recent responded_at for member and payer" do
    travel_to(AS_OF) do
      older = AS_OF - 20.hours
      newer = AS_OF - 2.hours
      store!(responded_at: older)
      store!(responded_at: newer)

      result = lookup

      assert_equal :hit, result.status
      assert_equal newer, result.as_of
    end
  end

  test "lookup ignores responses for another payer" do
    travel_to(AS_OF) do
      store!(payer: OTHER_PAYER, responded_at: AS_OF - 1.hour)

      result = lookup(payer: PAYER)

      assert_equal :miss, result.status
    end
  end

  test "lookup ignores responses for another member" do
    travel_to(AS_OF) do
      store!(member: OTHER_MEMBER, responded_at: AS_OF - 1.hour)

      result = lookup(member: MEMBER)

      assert_equal :miss, result.status
    end
  end

  test "lookup ignores responses with responded_at after as_of" do
    travel_to(AS_OF + 2.hours) do
      store!(responded_at: AS_OF + 1.hour)
      store!(responded_at: AS_OF - 1.hour)

      result = lookup(as_of: AS_OF)

      assert_equal :hit, result.status
      assert_equal AS_OF - 1.hour, result.as_of
    end
  end

  test "lookup returns miss when the only cached row has responded_at after as_of" do
    travel_to(AS_OF + 2.hours) do
      store!(responded_at: AS_OF + 1.hour)

      result = lookup(as_of: AS_OF)

      assert_equal :miss, result.status

      degraded_result = degraded(retry_queued: true, as_of: AS_OF)
      assert_nil degraded_result.latest_cached
    end
  end

  test "lookup does not return rows from another tenant" do
    travel_to(AS_OF) do
      with_tenant(TENANT_B) do
        Corvid::EligibilityResponseCache.store(
          member_identifier: MEMBER,
          payer_identifier: PAYER,
          response_token: RESPONSE_TOKEN,
          responded_at: AS_OF - 1.hour
        )
      end

      result = lookup
      assert_equal :miss, result.status
    end
  end

  test "lookup raises MissingTenantContextError when tenant is not set" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::EligibilityResponseCache.lookup(
        member_identifier: MEMBER,
        payer_identifier: PAYER
      )
    end
  end

  test "lookup raises ArgumentError on blank member_identifier" do
    travel_to(AS_OF) do
      assert_raises(ArgumentError) do
        lookup(member: "")
      end
    end
  end

  test "lookup raises ArgumentError on blank payer_identifier" do
    travel_to(AS_OF) do
      assert_raises(ArgumentError) do
        lookup(payer: "  ")
      end
    end
  end

  test "Lookup has no fresh? predicate" do
    travel_to(AS_OF) do
      store!(responded_at: AS_OF - 1.hour)
      result = lookup

      refute result.respond_to?(:fresh?)
    end
  end

  test "Lookup inspect and to_s omit member identifier" do
    travel_to(AS_OF) do
      store!(responded_at: AS_OF - 1.hour)
      result = lookup

      [ result.inspect, result.to_s ].each do |text|
        refute_includes text, MEMBER
      end
    end
  end

  # -- degraded --------------------------------------------------------------

  test "degraded always reports could_not_determine as determination" do
    travel_to(AS_OF) do
      result = degraded(retry_queued: true)

      assert_equal :could_not_determine, result.determination
    end
  end

  test "degraded is always degraded" do
    travel_to(AS_OF) do
      assert degraded(retry_queued: true).degraded?
      assert degraded(retry_queued: false).degraded?
    end
  end

  test "degraded requires retry_queued to be true or false" do
    travel_to(AS_OF) do
      with_tenant(TENANT_A) do
        assert_raises(ArgumentError) do
          Corvid::EligibilityResponseCache.degraded(
            member_identifier: MEMBER,
            payer_identifier: PAYER,
            retry_queued: nil
          )
        end
      end
    end
  end

  test "degraded raises ArgumentError when retry_queued is the string true" do
    travel_to(AS_OF) do
      with_tenant(TENANT_A) do
        assert_raises(ArgumentError) do
          Corvid::EligibilityResponseCache.degraded(
            member_identifier: MEMBER,
            payer_identifier: PAYER,
            retry_queued: "true"
          )
        end
      end
    end
  end

  test "degraded message when retry is queued uses the exact em dash wording" do
    travel_to(AS_OF) do
      result = degraded(retry_queued: true)

      assert_equal "payer temporarily unresponsive \u2014 queued for retry", result.message
    end
  end

  test "degraded message when retry is not queued omits queued for retry" do
    travel_to(AS_OF) do
      result = degraded(retry_queued: false)

      assert_equal "payer temporarily unresponsive", result.message
    end
  end

  test "degraded exposes retry_queued flag" do
    travel_to(AS_OF) do
      assert degraded(retry_queued: true).retry_queued?
      refute degraded(retry_queued: false).retry_queued?
    end
  end

  test "degraded latest_cached is nil when no cache row exists" do
    travel_to(AS_OF) do
      result = degraded(retry_queued: true)

      assert_nil result.latest_cached
      assert_nil result.latest_cached_as_of
    end
  end

  test "degraded latest_cached returns a hit Lookup within TTL" do
    travel_to(AS_OF) do
      responded_at = AS_OF - 3.hours
      store!(responded_at: responded_at)

      result = degraded(retry_queued: true)
      cached = result.latest_cached

      assert_kind_of Corvid::EligibilityResponseCache::Lookup, cached
      assert_equal :hit, cached.status
      assert_equal responded_at, result.latest_cached_as_of
      assert_equal responded_at, cached.as_of
    end
  end

  test "degraded latest_cached returns an expired Lookup when only stale cache exists" do
    travel_to(AS_OF) do
      responded_at = AS_OF - 48.hours
      store!(responded_at: responded_at)

      result = degraded(retry_queued: false)
      cached = result.latest_cached

      assert_equal :expired, cached.status
      assert_equal responded_at, result.latest_cached_as_of
      assert cached.cached?
      refute cached.decision_grade?
    end
  end

  test "degraded inspect and to_s omit member identifier" do
    travel_to(AS_OF) do
      store!(responded_at: AS_OF - 1.hour)
      result = degraded(retry_queued: true)

      [ result.inspect, result.to_s ].each do |text|
        refute_includes text, MEMBER
      end
    end
  end
end
