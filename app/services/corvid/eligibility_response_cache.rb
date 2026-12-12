# frozen_string_literal: true

module Corvid
  # Stores and labels vault tokens for parsed 271 responses. The 271 body
  # itself is never stored. lookup returns hit, expired, or miss and carries
  # response_token. degraded always reports could_not_determine. Neither
  # returns an eligibility yes or no: a missing row is a miss.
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
        @response_token = response_token
        @as_of = as_of
        @payer_identifier = payer_identifier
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
    end

    class DegradedResult
      DETERMINATION = :could_not_determine
      QUEUED_MESSAGE = "payer temporarily unresponsive \u2014 queued for retry"
      UNAVAILABLE_MESSAGE = "payer temporarily unresponsive"

      attr_reader :retry_queued, :payer_identifier, :latest_cached

      def initialize(retry_queued:, payer_identifier:, latest_cached:)
        @retry_queued = retry_queued
        @payer_identifier = payer_identifier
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
    end

    class << self
      def store(member_identifier:, payer_identifier:, response_token:, responded_at:, facility_identifier: nil)
        require_identifier!(member_identifier, "member_identifier")
        require_identifier!(payer_identifier, "payer_identifier")
        token = require_response_token!(response_token)
        moment = require_time!(responded_at, "responded_at")
        require_not_future!(moment)

        EligibilityResponse.create!(
          member_identifier: member_identifier,
          payer_identifier: payer_identifier,
          facility_identifier: facility_identifier,
          response_token: token,
          responded_at: moment
        )
      end

      def lookup(member_identifier:, payer_identifier:, as_of: Time.current)
        require_identifier!(member_identifier, "member_identifier")
        require_identifier!(payer_identifier, "payer_identifier")
        moment = require_time!(as_of, "as_of")
        record = latest_response(member_identifier, payer_identifier, moment)
        Lookup.build(record, query_as_of: moment, payer_identifier: payer_identifier)
      end

      def degraded(member_identifier:, payer_identifier:, retry_queued:, as_of: Time.current)
        require_strict_boolean!(retry_queued)
        found = lookup(member_identifier: member_identifier, payer_identifier: payer_identifier, as_of: as_of)
        DegradedResult.new(
          retry_queued: retry_queued,
          payer_identifier: payer_identifier,
          latest_cached: found.cached? ? found : nil
        )
      end

      private

      def require_identifier!(value, label)
        raise ArgumentError, "#{label} is blank" if value.blank?
      end

      # Checked before any database access. The engine stores a token the
      # vault issued; it does not accept or copy the 271 body.
      def require_response_token!(value)
        return value if value.is_a?(String) && value.present?

        raise ArgumentError, "response_token must be a non-blank String"
      end

      def require_time!(value, label)
        return value if value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)

        raise ArgumentError, "#{label} must be a Time"
      end

      def require_not_future!(time)
        raise ArgumentError, "responded_at is in the future" if time > Time.current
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
