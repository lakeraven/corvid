# frozen_string_literal: true

require "test_helper"

# Issue #503, round 2: what service_start and notification_date may be
# assigned. Both are instants; a value without an explicit time of day must
# never be read as midnight and make a late notification look timely.
#
# A changed raw value is accepted only when it is nil, a Time or
# TimeWithZone, an ISO 8601 date-time string with an explicit time of day, or
# a multiparameter (date/time select) hash that includes hour and minute.
# Everything else makes the referral invalid and, before save, reads as
# indeterminate (exception review required, never timely).
#
# Also covered: a grace period that is not a plain Integer or Float is
# indeterminate, and a delay a fraction of a second past the grace period is
# late and never shown as the grace period itself.
#
# All data is synthetic. Instants are fixed in UTC.
module Corvid
  class PrcReferralNotificationInputTest < ActiveSupport::TestCase
    TENANT = "tnt_notif_input"
    FACILITY = "fac_notif_input"

    WORKED = Time.utc(2026, 12, 1, 15, 30, 0)
    GRACE_SECONDS = 72 * 3600

    # For a rejected notification_date: care began on 3 November at 08:00, so
    # any reading of "5 November" (midnight or 20:00) would look timely.
    CARE_FOR_NOTIFICATION = Time.utc(2026, 11, 3, 8, 0, 0)
    # For a rejected service_start: notified on 5 November at 20:00, so any
    # reading of "3 November" would look timely.
    NOTIFIED_FOR_SERVICE = Time.utc(2026, 11, 5, 20, 0, 0)

    setup { travel_to WORKED }

    def in_tenant(&block)
      with_tenant(TENANT, &block)
    end

    def new_case
      Case.create!(
        patient_identifier: "pt_notif_input_#{SecureRandom.hex(3)}",
        facility_identifier: FACILITY
      )
    end

    def build_referral(status: "eligibility_review", **attrs)
      PrcReferral.create!(
        case: new_case,
        referral_identifier: "rf_notif_input_#{SecureRandom.hex(3)}",
        facility_identifier: FACILITY,
        emergency_flag: true,
        status: status,
        **attrs
      )
    end

    def persisted_row(referral)
      PrcReferral.unscoped.where(id: referral.id).pick(:service_start, :notification_date)
    end

    def mock_adapter_with(grace_period:)
      mock = Object.new
      mock.define_singleton_method(:get_site_params) { { notification_grace_period: grace_period } }
      mock.define_singleton_method(:store_text) { |**_| "token-#{SecureRandom.hex(4)}" }
      mock.define_singleton_method(:update_referral) { |*_| true }
      mock.define_singleton_method(:find_referral) { |*_| nil }
      original = Corvid.adapter
      Corvid.configure { |c| c.adapter = mock }
      yield
    ensure
      Corvid.configure { |c| c.adapter = original }
    end

    # Values for a calendar day that carry no explicit time of day, or are not
    # an instant at all. Each must be refused on either attribute.
    def rejected_values(year, month, day)
      mm = format("%02d", month)
      dd = format("%02d", day)
      {
        "Date" => Date.new(year, month, day),
        "DateTime at midnight" => DateTime.new(year, month, day),
        "DateTime with a time" => DateTime.new(year, month, day, 12, 0, 0),
        "date-only ISO string" => "#{year}-#{mm}-#{dd}",
        "long-form date" => Date.new(year, month, day).strftime("%B %-d, %Y"),
        "slashed date" => "#{year}/#{mm}/#{dd}",
        "basic-format date" => "#{year}#{mm}#{dd}",
        "unpadded day" => "#{year}-#{mm}-#{day}",
        "date with a bare T" => "#{year}-#{mm}-#{dd}T",
        "date with a bare Z" => "#{year}-#{mm}-#{dd}Z",
        "US date" => "#{mm}/#{dd}/#{year}",
        "dotted day-first date" => "#{day}.#{month}.#{year}",
        "week date" => Date.new(year, month, day).strftime("%G-W%V-%u"),
        "ordinal date" => Date.new(year, month, day).strftime("%Y-%j"),
        "impossible calendar date" => "#{year}-02-30T12:00:00Z",
        "impossible hour" => "#{year}-#{mm}-#{dd}T25:00:00Z",
        "Integer epoch" => Time.utc(year, month, day, 12).to_i,
        "Float epoch" => Time.utc(year, month, day, 12).to_f,
        "Symbol" => :today,
        "Array" => [ year, month, day ],
        "true" => true,
        "false" => false,
        "date-only hash" => { 1 => year, 2 => month, 3 => day },
        "hash without minute" => { 1 => year, 2 => month, 3 => day, 4 => 12 }
      }
    end

    def assert_rejected_before_save(referral, attr, label)
      refute referral.valid?, "#{label} on #{attr} must make the referral invalid"
      assert referral.errors[attr].any?, "#{label}: expected an error on #{attr}, got #{referral.errors.to_hash.inspect}"
      refute_equal "timely", referral.notification_status, "#{label} on #{attr} must never read timely"
      refute referral.notification_within_72_hours?, "#{label} on #{attr}"
      assert referral.requires_exception_review?, "#{label} on #{attr} must require exception review"
    end

    # -- 1. Rejected inputs ----------------------------------------------------

    test "every value without an explicit time of day is refused on notification_date and never reads timely" do
      in_tenant do
        rejected_values(2026, 11, 5).each do |label, value|
          referral = build_referral(service_start: CARE_FOR_NOTIFICATION)

          referral.notification_date = value

          assert_rejected_before_save referral, :notification_date, label
          assert_empty referral.errors[:service_start], "#{label}: service_start is not at fault"
        end
      end
    end

    test "every value without an explicit time of day is refused on service_start and never reads timely" do
      in_tenant do
        rejected_values(2026, 11, 3).each do |label, value|
          referral = build_referral(notification_date: NOTIFIED_FOR_SERVICE)

          referral.service_start = value

          assert_rejected_before_save referral, :service_start, label
          assert_empty referral.errors[:notification_date], "#{label}: notification_date is not at fault"
        end
      end
    end

    test "a date select without hour and minute is refused on either attribute" do
      in_tenant do
        { notification_date: [ 2026, 11, 5, CARE_FOR_NOTIFICATION ],
          service_start: [ 2026, 11, 3, NOTIFIED_FOR_SERVICE ] }.each do |attr, (y, m, d, other_value)|
          other = attr == :notification_date ? :service_start : :notification_date
          [
            { "#{attr}(1i)" => y.to_s, "#{attr}(2i)" => m.to_s, "#{attr}(3i)" => d.to_s },
            { "#{attr}(1i)" => y.to_s, "#{attr}(2i)" => m.to_s, "#{attr}(3i)" => d.to_s, "#{attr}(4i)" => "12" },
            { "#{attr}(1i)" => y.to_s, "#{attr}(2i)" => m.to_s, "#{attr}(3i)" => d.to_s,
              "#{attr}(4i)" => "", "#{attr}(5i)" => "" }
          ].each do |params|
            referral = build_referral(other => other_value)

            referral.assign_attributes(params)

            assert_rejected_before_save referral, attr, "date select #{params.keys.inspect}"
          end
        end
      end
    end

    test "a rejected value is not written and the earlier timestamps are kept" do
      in_tenant do
        referral = build_referral(service_start: CARE_FOR_NOTIFICATION, notification_date: CARE_FOR_NOTIFICATION + 10.hours)
        before = persisted_row(referral)

        referral.notification_date = "November 5, 2026"
        refute referral.save
        referral.service_start = Date.new(2026, 11, 3)
        refute referral.save

        assert_equal before, persisted_row(referral)
      end
    end

    test "an Integer or Float epoch does not raise at save: save returns false and the row is unchanged" do
      in_tenant do
        [ Time.utc(2026, 11, 5, 20).to_i, Time.utc(2026, 11, 5, 20).to_f ].each do |epoch|
          %i[service_start notification_date].each do |attr|
            referral = build_referral(service_start: CARE_FOR_NOTIFICATION, notification_date: CARE_FOR_NOTIFICATION + 10.hours)
            before = persisted_row(referral)

            referral.public_send(:"#{attr}=", epoch)

            result = nil
            assert_nothing_raised { result = referral.save }
            assert_equal false, result, "#{epoch.class} on #{attr}"
            assert referral.errors[attr].any?, "#{epoch.class} on #{attr}"
            assert_equal before, persisted_row(referral), "#{epoch.class} on #{attr}"
          end
        end
      end
    end

    test "a new referral is not created from a rejected value" do
      in_tenant do
        referral = PrcReferral.new(
          case: new_case,
          referral_identifier: "rf_notif_input_#{SecureRandom.hex(3)}",
          facility_identifier: FACILITY,
          emergency_flag: true,
          status: "eligibility_review",
          service_start: CARE_FOR_NOTIFICATION,
          notification_date: "November 5, 2026"
        )

        refute referral.save
        refute referral.persisted?
        assert referral.errors[:notification_date].any?
      end
    end

    test "an unsaved rejected value does not open a gated approval" do
      in_tenant do
        referral = build_referral(service_start: CARE_FOR_NOTIFICATION, notification_date: CARE_FOR_NOTIFICATION + 10.hours)
        referral.define_singleton_method(:checklist_items_except_approval_complete?) { true }
        assert referral.may_request_management_approval?, "setup: a timely referral may request approval"

        referral.notification_date = Date.new(2026, 11, 5)

        assert_equal "indeterminate", referral.notification_status
        assert referral.exception_review_pending?
        refute referral.may_request_management_approval?
      end
    end

    # -- 2. Accepted inputs ----------------------------------------------------

    def accepted_values
      zoned = Time.use_zone("Asia/Kolkata") { Time.zone.local(2026, 11, 6, 1, 30, 0) }
      assert_kind_of ActiveSupport::TimeWithZone, zoned
      refute_equal "UTC", zoned.time_zone.name
      {
        "Time.utc" => [ Time.utc(2026, 11, 5, 20, 0, 0), Time.utc(2026, 11, 5, 20, 0, 0) ],
        "TimeWithZone (Asia/Kolkata)" => [ zoned, Time.utc(2026, 11, 5, 20, 0, 0) ],
        "ISO 8601 with Z" => [ "2026-11-05T20:00:00Z", Time.utc(2026, 11, 5, 20, 0, 0) ],
        "ISO 8601 with a space, no seconds" => [ "2026-11-05 20:00", Time.utc(2026, 11, 5, 20, 0, 0) ],
        "ISO 8601 with an offset" => [ "2026-11-05T20:00+05:30", Time.utc(2026, 11, 5, 14, 30, 0) ],
        "ISO 8601 with a compact offset" => [ "2026-11-05T20:00-0130", Time.utc(2026, 11, 5, 21, 30, 0) ],
        "ISO 8601 with fractional seconds" => [ "2026-11-05T20:00:00.123456Z", Time.utc(2026, 11, 5, 20, 0, 0, 123_456) ],
        "ISO 8601 with surrounding spaces" => [ "  2026-11-05T20:00:00Z ", Time.utc(2026, 11, 5, 20, 0, 0) ]
      }
    end

    test "accepted values for notification_date are stored as the instant they name" do
      in_tenant do
        accepted_values.each do |label, (value, instant)|
          referral = build_referral(service_start: Time.utc(2026, 11, 5, 8, 0, 0))

          referral.notification_date = value

          assert referral.valid?, "#{label}: #{referral.errors.full_messages.inspect}"
          assert_equal "timely", referral.notification_status, label
          assert referral.save, label
          assert_equal instant, PrcReferral.find(referral.id).notification_date.utc, label
          assert_equal "timely", PrcReferral.find(referral.id).notification_status, label
        end
      end
    end

    test "accepted values for service_start are stored as the instant they name" do
      in_tenant do
        accepted_values.each do |label, (value, instant)|
          referral = build_referral(notification_date: Time.utc(2026, 11, 6, 8, 0, 0))

          referral.service_start = value

          assert referral.valid?, "#{label}: #{referral.errors.full_messages.inspect}"
          assert_equal "timely", referral.notification_status, label
          assert referral.save, label
          assert_equal instant, PrcReferral.find(referral.id).service_start.utc, label
        end
      end
    end

    test "a date and time select with hour and minute is accepted on either attribute" do
      in_tenant do
        referral = build_referral

        referral.assign_attributes(
          "service_start(1i)" => "2026", "service_start(2i)" => "11", "service_start(3i)" => "5",
          "service_start(4i)" => "08", "service_start(5i)" => "15",
          "notification_date(1i)" => "2026", "notification_date(2i)" => "11", "notification_date(3i)" => "5",
          "notification_date(4i)" => "20", "notification_date(5i)" => "00"
        )

        assert referral.valid?, referral.errors.full_messages.inspect
        assert_equal "timely", referral.notification_status
        assert referral.save
        row = PrcReferral.find(referral.id)
        assert_equal Time.utc(2026, 11, 5, 8, 15, 0), row.service_start.utc
        assert_equal Time.utc(2026, 11, 5, 20, 0, 0), row.notification_date.utc
      end
    end

    test "nil is accepted and reads as missing" do
      in_tenant do
        referral = build_referral(service_start: CARE_FOR_NOTIFICATION, notification_date: CARE_FOR_NOTIFICATION + 10.hours)

        referral.notification_date = nil

        assert referral.valid?, referral.errors.full_messages.inspect
        assert_equal "missing", referral.notification_status
        assert referral.requires_exception_review?
      end
    end

    test "a valid assignment after a rejected one is accepted" do
      in_tenant do
        referral = build_referral(service_start: CARE_FOR_NOTIFICATION)

        referral.assign_attributes("notification_date(1i)" => "2026", "notification_date(2i)" => "11",
                                   "notification_date(3i)" => "5")
        refute referral.valid?

        referral.notification_date = Time.utc(2026, 11, 5, 20, 0, 0)
        assert referral.valid?, referral.errors.full_messages.inspect
        assert_equal "timely", referral.notification_status
      end
    end

    # -- 3. Grace period must be a plain Integer or Float ---------------------

    test "a grace period given as a Duration, Rational, BigDecimal or Complex is indeterminate" do
      in_tenant do
        referral = build_referral(service_start: CARE_FOR_NOTIFICATION, notification_date: CARE_FOR_NOTIFICATION + 10.hours)

        [ 72.hours, 3.days, Rational(72, 1), BigDecimal("72"), Complex(72, 0) ].each do |grace|
          mock_adapter_with(grace_period: grace) do
            assert_equal "indeterminate", referral.notification_status, grace.inspect
            refute referral.notification_within_72_hours?, grace.inspect
            assert referral.requires_exception_review?, grace.inspect
          end
        end
      end
    end

    test "a grace period given as an Integer or Float still decides, and nil or false falls back to 72" do
      in_tenant do
        referral = build_referral(service_start: CARE_FOR_NOTIFICATION, notification_date: CARE_FOR_NOTIFICATION + 80.hours)

        { 96 => "timely", 96.0 => "timely", 72 => "late", 72.0 => "late", nil => "late", false => "late" }.each do |grace, expected|
          mock_adapter_with(grace_period: grace) do
            assert_equal expected, referral.notification_status, grace.inspect
          end
        end
      end
    end

    # -- 4. Sub-second excess --------------------------------------------------

    test "a delay half a second past the grace period is late, before and after a round-trip" do
      in_tenant do
        referral = build_referral(service_start: CARE_FOR_NOTIFICATION,
                                  notification_date: CARE_FOR_NOTIFICATION + GRACE_SECONDS + 0.5)

        assert_equal "late", referral.notification_status
        assert_equal "late", PrcReferral.find(referral.id).notification_status
        assert referral.reload.requires_exception_review?
      end
    end

    def exception_task_description(referral)
      assert referral.submit!
      assert referral.begin_eligibility_review!
      task = referral.tasks.reload.find { |t| t.description.match?(/exception/i) }
      refute_nil task, "expected an exception review task, found #{referral.tasks.map(&:description).inspect}"
      task.description
    end

    test "a delay 0.4 seconds past the grace period is never described as the grace period itself" do
      in_tenant do
        referral = build_referral(status: "draft", service_start: CARE_FOR_NOTIFICATION,
                                  notification_date: CARE_FOR_NOTIFICATION + GRACE_SECONDS + 0.4)
        referral = PrcReferral.find(referral.id)
        assert_equal "late", referral.notification_status

        description = exception_task_description(referral)

        assert_match(/late notification/, description)
        refute_match(/\(72 hours after service start\)/, description)
        refute_match(/\(72 hours\)/, description)
      end
    end

    # -- 5. Indeterminate task text claims no specific cause -------------------

    test "the indeterminate exception task says timing could not be determined" do
      in_tenant do
        # Notified before the care began: an impossible ordering.
        referral = build_referral(status: "draft", service_start: CARE_FOR_NOTIFICATION,
                                  notification_date: CARE_FOR_NOTIFICATION - 1.hour)
        assert_equal "indeterminate", referral.notification_status

        description = exception_task_description(referral)

        assert_match(/could not be determined/, description)
      end
    end
  end
end
