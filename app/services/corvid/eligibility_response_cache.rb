# frozen_string_literal: true

module Corvid
  # Stores and labels vault tokens for parsed 271 responses. The 271 body
  # itself is never stored. lookup returns hit, expired, or miss and carries
  # response_token. degraded always reports could_not_determine. Neither
  # returns an eligibility yes or no: a missing row is a miss. Identifiers
  # are strict strings, checked before any query, and as_of cannot be after
  # the current time.
  class EligibilityResponseCache
    class Lookup
      attr_reader :status, :response_token, :as_of, :payer_identifier, :age

      def self.build(record, query_as_of:, payer_identifier:)
        return miss(payer_identifier) unless record

        responded_at = record.responded_at
        new(
          status: status_at(responded_at, query_as_of),
          response_token: record.response_token,
          as_of: responded_at,
          payer_identifier: payer_identifier,
          age: query_as_of - responded_at
        )
      end

      def initialize(status:, response_token:, as_of:, payer_identifier:, age:)
        @status = status
        # freeze does not freeze these strings. Copy them so the caller
        # cannot change this result.
        @response_token = freeze_string(response_token)
        @as_of = as_of
        @payer_identifier = freeze_string(payer_identifier)
        @age = age
        freeze
      end

      def hit? = status == :hit
      def miss? = status == :miss
      def expired? = status == :expired
      def cached? = !miss?
      def decision_grade? = hit?

      def inspect
        "#<#{self.class.name} status=#{status.inspect} as_of=#{as_of.inspect} " \
          "payer_identifier=#{payer_identifier.inspect}>"
      end
      alias to_s inspect

      class << self
        private

        def miss(payer_identifier)
          new(status: :miss, response_token: nil, as_of: nil, payer_identifier: payer_identifier, age: nil)
        end

        def status_at(responded_at, query_as_of)
          ttl = Corvid.configuration.eligibility_response_ttl
          responded_at >= query_as_of - ttl ? :hit : :expired
        end
      end

      private

      def freeze_string(value)
        value.is_a?(String) ? value.dup.freeze : value
      end
    end

    class DegradedResult
      DETERMINATION = :could_not_determine
      QUEUED_MESSAGE = "payer temporarily unresponsive \u2014 queued for retry"
      UNAVAILABLE_MESSAGE = "payer temporarily unresponsive"

      attr_reader :retry_queued, :payer_identifier, :latest_cached

      def initialize(retry_queued:, payer_identifier:, latest_cached:)
        @retry_queued = retry_queued
        # freeze does not freeze this string. Copy it so the caller cannot
        # change this result.
        @payer_identifier = freeze_string(payer_identifier)
        @latest_cached = latest_cached
        freeze
      end

      def determination = DETERMINATION
      def degraded? = true
      def retry_queued? = retry_queued
      def latest_cached_as_of = latest_cached&.as_of

      def message
        retry_queued ? QUEUED_MESSAGE : UNAVAILABLE_MESSAGE
      end

      def inspect
        "#<#{self.class.name} status=#{determination.inspect} as_of=#{latest_cached_as_of.inspect} " \
          "payer_identifier=#{payer_identifier.inspect}>"
      end
      alias to_s inspect

      private

      def freeze_string(value)
        value.is_a?(String) ? value.dup.freeze : value
      end
    end

    class << self
      def store(member_identifier:, payer_identifier:, response_token:, responded_at:, facility_identifier: nil)
        require_identifier!(member_identifier, "member_identifier")
        require_identifier!(payer_identifier, "payer_identifier")
        require_facility_identifier!(facility_identifier)
        token = require_response_token!(response_token)
        moment = require_time!(responded_at, "responded_at")
        require_not_future!(moment, "responded_at")

        EligibilityResponse.create!(
          member_identifier: member_identifier,
          payer_identifier: payer_identifier,
          facility_identifier: facility_identifier,
          response_token: token,
          responded_at: moment
        )
      end

      # lookup answers as of `as_of`. hit/expired and decision_grade? are
      # relative to that `as_of`, not to the current time, so a caller
      # deciding now must pass the current time (the default).
      def lookup(member_identifier:, payer_identifier:, as_of: Time.current)
        require_identifier!(member_identifier, "member_identifier")
        require_identifier!(payer_identifier, "payer_identifier")
        moment = require_observed_time!(as_of, "as_of")
        record = latest_response(member_identifier, payer_identifier, moment)
        Lookup.build(record, query_as_of: moment, payer_identifier: payer_identifier)
      end

      def degraded(member_identifier:, payer_identifier:, retry_queued:, as_of: Time.current)
        require_identifier!(member_identifier, "member_identifier")
        require_identifier!(payer_identifier, "payer_identifier")
        require_strict_boolean!(retry_queued)
        moment = require_observed_time!(as_of, "as_of")
        found = lookup(member_identifier: member_identifier, payer_identifier: payer_identifier, as_of: moment)
        DegradedResult.new(
          retry_queued: retry_queued,
          payer_identifier: payer_identifier,
          latest_cached: found.cached? ? found : nil
        )
      end

      private

      # EligibilityResponse.acceptable_identifier? is the rule, so a direct
      # save cannot persist a value this cache would refuse. An Array, a
      # Range, or any other non-string must not reach the query or the cast.
      def require_identifier!(value, label)
        return if EligibilityResponse.acceptable_identifier?(value)

        raise ArgumentError, "#{label} must be a non-blank String with no leading or trailing whitespace"
      end

      def require_facility_identifier!(value)
        return if value.nil?

        require_identifier!(value, "facility_identifier")
      end

      # Checked before any database access. The engine stores a token the
      # vault issued; it does not accept or copy the 271 body.
      def require_response_token!(value)
        return value if EligibilityResponse.acceptable_response_token?(value)

        maximum = EligibilityResponse::RESPONSE_TOKEN_MAXIMUM
        raise ArgumentError, "response_token must be a 1..#{maximum} character vault token"
      end

      def require_time!(value, label)
        return value if value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)

        raise ArgumentError, "#{label} must be a Time"
      end

      def require_observed_time!(value, label)
        moment = require_time!(value, label)
        require_not_future!(moment, label)
        moment
      end

      def require_not_future!(time, label)
        raise ArgumentError, "#{label} is in the future" if time > Time.current
      end

      def require_strict_boolean!(value)
        raise ArgumentError, "retry_queued must be true or false" unless value == true || value == false
      end

      # Default scope supplies the tenant. Do not unscope this query.
      def latest_response(member_identifier, payer_identifier, as_of)
        EligibilityResponse.where(
          member_identifier: member_identifier,
          payer_identifier: payer_identifier
        ).where(responded_at: ..as_of).order(responded_at: :desc, id: :desc).first
      end
    end
  end
end
