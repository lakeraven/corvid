# frozen_string_literal: true

require "test_helper"

# Issue #503, recorded decision: lateness of an emergency notification is
# measured against the care, not the clock (42 CFR 136.24, 72-hour rule).
#
#   delay = notification_date - service_start
#
# A referral notified in time never needs an exception because it was worked
# later. When the delay cannot be determined (a timestamp is missing, or the
# ordering is impossible) the referral routes to exception review and is never
# treated as timely. While an exception review is pending, every later approval
# and authorization event is refused.
#
# All instants are synthetic and fixed in UTC. Grace period: the MockAdapter
# installed by test_helper reports 72 hours.
module Corvid
  class PrcReferralNotificationTimingTest < ActiveSupport::TestCase
    TENANT = "tnt_notif_timing"
    FACILITY = "fac_notif_timing"

    # Care began here. Every other instant is derived from it.
    CARE = Time.utc(2026, 11, 2, 8, 0, 0)
    # The referral is "worked" here unless a test travels elsewhere: long
    # after the care and the notification, so a clock-based measure would call
    # every referral in this file late.
    WORKED = Time.utc(2026, 12, 1, 15, 30, 0)

    GRACE_SECONDS = 72 * 3600

    setup { travel_to WORKED }

    # -- helpers -------------------------------------------------------------

    def in_tenant(&block)
      with_tenant(TENANT, &block)
    end

    def new_case
      Case.create!(
        patient_identifier: "pt_notif_timing_#{SecureRandom.hex(3)}",
        facility_identifier: FACILITY
      )
    end

    # service_start and notification_date are only passed to create! when a
    # value is given, so a test that leaves service_start out exercises a nil
    # column rather than an assignment.
    def build_referral(status: "eligibility_review", emergency: true, service_start: nil, notification_date: nil, **attrs)
      timing = { service_start: service_start, notification_date: notification_date }.compact
      PrcReferral.create!(
        case: new_case,
        referral_identifier: "rf_notif_timing_#{SecureRandom.hex(3)}",
        facility_identifier: FACILITY,
        emergency_flag: emergency,
        status: status,
        **timing,
        **attrs
      )
    end

    # An emergency referral notified `seconds` after the care began.
    def notified_after(seconds, **attrs)
      build_referral(service_start: CARE, notification_date: CARE + seconds, **attrs)
    end

    def persisted_status(referral)
      PrcReferral.unscoped.where(id: referral.id).pick(:status)
    end

    def assert_timely(referral, message = nil)
      assert_equal "timely", referral.notification_status, message
      assert referral.notification_within_72_hours?, message
      refute referral.requires_exception_review?, message
    end

    def assert_late(referral, message = nil)
      assert_equal "late", referral.notification_status, message
      refute referral.notification_within_72_hours?, message
      assert referral.requires_exception_review?, message
    end

    # Could not determine: routes to exception review, never timely.
    def assert_cannot_determine(referral, status, message = nil)
      assert_equal status, referral.notification_status, message
      refute referral.notification_within_72_hours?, message
      assert referral.requires_exception_review?, message
      assert referral.exception_review_pending?, message
    end

    # -- 1. Lateness is measured against the care, not the clock --------------

    test "notification 10 hours after care, worked 5 days later, is timely and needs no exception" do
      in_tenant do
        referral = notified_after(10.hours)

        travel_to CARE + 10.hours + 5.days do
          referral.reload
          assert_timely referral
          refute referral.exception_review_pending?
          refute referral.may_begin_exception_review?
          assert_in_delta 10.0, referral.notification_delay_hours, 1e-9
        end
      end
    end

    test "notification 80 hours after care needs an exception" do
      in_tenant do
        referral = notified_after(80.hours)

        travel_to CARE + 80.hours + 1.minute do
          referral.reload
          assert_late referral, "late even when worked a minute after the notification"
          assert referral.exception_review_pending?
          assert referral.may_begin_exception_review?
          assert_in_delta 80.0, referral.notification_delay_hours, 1e-9
        end
      end
    end

    test "a missing service start needs an exception and is never timely" do
      in_tenant do
        referral = build_referral(notification_date: CARE + 10.hours)
        assert_nil referral.service_start

        assert_cannot_determine referral, "missing"
        assert referral.may_begin_exception_review?
        assert_nil referral.notification_delay_hours
      end
    end

    test "a missing notification date needs an exception and is never timely" do
      in_tenant do
        referral = build_referral(service_start: CARE)

        assert_cannot_determine referral, "missing"
        assert_nil referral.notification_delay_hours
      end
    end

    test "both timestamps missing needs an exception and is never timely" do
      in_tenant do
        referral = build_referral
        assert_nil referral.service_start

        assert_cannot_determine referral, "missing"
        assert_nil referral.notification_delay_hours
      end
    end

    test "the result does not change with the time the referral is worked" do
      in_tenant do
        timely = notified_after(10.hours)
        late = notified_after(80.hours)

        [ CARE + 80.hours + 1.second, CARE + 30.days, CARE + 2.years ].each do |now|
          travel_to now do
            assert_timely timely.reload, "timely referral read at #{now.iso8601}"
            assert_late late.reload, "late referral read at #{now.iso8601}"
          end
        end
      end
    end

    test "a non-emergency referral needs no notification whatever its timestamps" do
      in_tenant do
        [
          { service_start: CARE, notification_date: CARE + 200.hours },
          { service_start: CARE },
          {}
        ].each do |timing|
          referral = build_referral(emergency: false, **timing)

          assert_equal "not_required", referral.notification_status, timing.inspect
          assert referral.notification_within_72_hours?, timing.inspect
          refute referral.requires_exception_review?, timing.inspect
        end
      end
    end

    # -- 2. The boundary, exactly, with no rounding ---------------------------

    test "a delay of exactly 72 hours is timely in UTC" do
      in_tenant do
        referral = notified_after(GRACE_SECONDS)

        assert_equal Time.utc(2026, 11, 5, 8, 0, 0), referral.notification_date.utc
        assert_timely referral
        assert_in_delta 72.0, referral.notification_delay_hours, 1e-9
      end
    end

    test "a delay of 72 hours and one second is late in UTC" do
      in_tenant do
        referral = notified_after(GRACE_SECONDS + 1)

        assert_equal Time.utc(2026, 11, 5, 8, 0, 1), referral.notification_date.utc
        assert_late referral
        assert_operator referral.notification_delay_hours, :>, 72.0
      end
    end

    test "a delay under an hour past the grace period is late, not rounded down" do
      in_tenant do
        # 72h 29m rounds to 72 whole hours; the comparison is in seconds.
        assert_late notified_after(GRACE_SECONDS + 29.minutes)
        # 71h 31m rounds to 72 whole hours and is inside the grace period.
        assert_timely notified_after(GRACE_SECONDS - 29.minutes)
      end
    end

    test "the 72-hour boundary gives the same answer in a non-UTC zone and long after the notification" do
      in_tenant do
        at_boundary = notified_after(GRACE_SECONDS)
        past_boundary = notified_after(GRACE_SECONDS + 1)

        Time.use_zone("Pacific/Honolulu") do
          travel_to Time.utc(2027, 6, 15, 3, 0, 0) do
            assert_equal "Pacific/Honolulu", Time.zone.name
            assert_timely PrcReferral.find(at_boundary.id), "exactly 72h, read in Honolulu time months later"
            assert_late PrcReferral.find(past_boundary.id), "72h + 1s, read in Honolulu time months later"
            assert_in_delta 72.0, PrcReferral.find(at_boundary.id).notification_delay_hours, 1e-9
          end
        end
      end
    end

    test "instants written in a non-UTC zone are measured as instants" do
      in_tenant do
        Time.use_zone("Pacific/Honolulu") do
          # 2026-11-01 22:00 in Honolulu is 2026-11-02 08:00 UTC.
          care_local = Time.zone.local(2026, 11, 1, 22, 0, 0)
          assert_equal CARE, care_local.utc

          at_boundary = build_referral(service_start: care_local, notification_date: care_local + GRACE_SECONDS)
          past_boundary = build_referral(service_start: care_local, notification_date: care_local + GRACE_SECONDS + 1)

          assert_timely at_boundary.reload
          assert_late past_boundary.reload
        end
      end
    end

    test "the boundary follows the configured grace period in seconds" do
      in_tenant do
        Corvid.adapter.define_singleton_method(:get_site_params) { { notification_grace_period: 48 } }

        assert_timely notified_after(48 * 3600), "exactly 48h with a 48h grace period"
        assert_late notified_after(48 * 3600 + 1), "48h + 1s with a 48h grace period"
      end
    end

    # -- 3. notification_delay_hours and hours_since_notification -------------

    test "notification_delay_hours is the notification minus the service start, in hours, as a Float" do
      in_tenant do
        referral = notified_after(10.hours + 30.minutes)

        assert_kind_of Float, referral.notification_delay_hours
        assert_in_delta 10.5, referral.notification_delay_hours, 1e-9
      end
    end

    test "notification_delay_hours is nil when either timestamp is missing" do
      in_tenant do
        assert_nil build_referral(notification_date: CARE + 10.hours).notification_delay_hours
        assert_nil build_referral(service_start: CARE).notification_delay_hours
        assert_nil build_referral(emergency: false).notification_delay_hours
      end
    end

    test "hours_since_notification stays the age of the notification and does not decide lateness" do
      in_tenant do
        referral = notified_after(10.hours)

        travel_to CARE + 10.hours + 200.hours do
          referral.reload
          assert_equal 200, referral.hours_since_notification
          assert_in_delta 10.0, referral.notification_delay_hours, 1e-9
          assert_timely referral, "a 200-hour-old notification that came 10h after care is timely"
        end
      end
    end

    # -- 4. Impossible orderings fail closed -----------------------------------

    test "a notification earlier than the service start is indeterminate and needs an exception" do
      in_tenant do
        referral = build_referral(service_start: CARE, notification_date: CARE - 5.hours)

        assert_cannot_determine referral, "indeterminate"
        assert referral.may_begin_exception_review?
        # The delay is still the plain difference; a negative delay is never timely.
        assert_in_delta(-5.0, referral.notification_delay_hours, 1e-9)
      end
    end

    test "a notification one second before the service start is indeterminate" do
      in_tenant do
        assert_cannot_determine build_referral(service_start: CARE, notification_date: CARE - 1), "indeterminate"
      end
    end

    test "a notification at the same instant as the service start is timely" do
      in_tenant do
        assert_timely notified_after(0)
      end
    end

    test "a notification date later than now is indeterminate and needs an exception" do
      in_tenant do
        referral = notified_after(10.hours)

        travel_to CARE + 9.hours do
          assert_cannot_determine referral.reload, "indeterminate", "notification an hour in the future"
        end
        travel_to CARE + 10.hours do
          assert_timely referral.reload, "notification at exactly now is not in the future"
        end
      end
    end

    test "a service start later than now is indeterminate and needs an exception" do
      in_tenant do
        referral = notified_after(10.hours)

        travel_to CARE - 1.second do
          assert_cannot_determine referral.reload, "indeterminate", "care a second in the future"
        end
      end
    end

    test "a future service start with no notification date needs an exception and is never timely" do
      in_tenant do
        referral = build_referral(service_start: WORKED + 1.day)

        # Both a missing value and an impossible ordering apply; either name
        # is acceptable, a timely or late answer is not.
        assert_includes %w[missing indeterminate], referral.notification_status
        refute referral.notification_within_72_hours?
        assert referral.requires_exception_review?
        assert referral.exception_review_pending?
      end
    end

    # -- 5. A date without a time is refused, not read as midnight -------------

    test "a Date assigned to service_start makes the referral invalid" do
      in_tenant do
        referral = notified_after(10.hours)

        referral.service_start = Date.new(2026, 11, 2)

        refute referral.valid?
        assert referral.errors[:service_start].any?, "expected an error on service_start"
        refute referral.save
        assert_equal CARE, PrcReferral.find(referral.id).service_start.utc
      end
    end

    test "a Date assigned to notification_date makes the referral invalid" do
      in_tenant do
        referral = notified_after(10.hours)

        referral.notification_date = Date.new(2026, 11, 2)

        refute referral.valid?
        assert referral.errors[:notification_date].any?, "expected an error on notification_date"
        refute referral.save
        assert_equal CARE + 10.hours, PrcReferral.find(referral.id).notification_date.utc
      end
    end

    test "a date-only string assigned to service_start makes the referral invalid" do
      in_tenant do
        referral = notified_after(10.hours)

        referral.service_start = "2026-11-02"

        refute referral.valid?
        assert referral.errors[:service_start].any?, "expected an error on service_start"
      end
    end

    test "a date-only string assigned to notification_date makes the referral invalid" do
      in_tenant do
        referral = notified_after(10.hours)

        referral.notification_date = "2026-11-02"

        refute referral.valid?
        assert referral.errors[:notification_date].any?, "expected an error on notification_date"
      end
    end

    test "a new referral is not created from a date-only service start or notification date" do
      in_tenant do
        [
          { service_start: "2026-11-02", notification_date: CARE + 10.hours },
          { service_start: Date.new(2026, 11, 2), notification_date: CARE + 10.hours },
          { service_start: CARE, notification_date: "2026-11-02" },
          { service_start: CARE, notification_date: Date.new(2026, 11, 2) }
        ].each do |timing|
          date_only = timing.find { |_, value| !value.is_a?(Time) }.first
          referral = PrcReferral.new(
            case: new_case,
            referral_identifier: "rf_notif_timing_#{SecureRandom.hex(3)}",
            facility_identifier: FACILITY,
            emergency_flag: true,
            status: "eligibility_review",
            **timing
          )

          refute referral.save, "#{timing.inspect} must not be saved"
          assert referral.errors[date_only].any?, "expected an error on #{date_only} for #{timing.inspect}"
          assert_empty referral.errors[(timing.keys - [ date_only ]).first], "the full timestamp is not at fault"
        end
      end
    end

    test "a date-only value does not make a referral timely by becoming midnight" do
      in_tenant do
        # Care at 08:00 UTC on 2 November; "2026-11-05" read as midnight would
        # be 64 hours later and look timely.
        referral = build_referral(service_start: CARE)

        referral.notification_date = "2026-11-05"

        refute referral.valid?
        refute referral.save
        assert_cannot_determine PrcReferral.find(referral.id), "missing"
      end
    end

    test "a Time, a TimeWithZone and a full ISO 8601 timestamp string are accepted for both attributes" do
      in_tenant do
        zoned = Time.use_zone("Pacific/Honolulu") { Time.zone.local(2026, 11, 1, 22, 0, 0) }
        assert_kind_of ActiveSupport::TimeWithZone, zoned

        {
          "Time" => CARE,
          "TimeWithZone" => zoned,
          "ISO 8601 with Z" => "2026-11-02T08:00:00Z",
          "ISO 8601 with offset" => "2026-11-01T22:00:00-10:00"
        }.each do |label, value|
          referral = build_referral

          referral.service_start = value
          referral.notification_date = value
          assert referral.valid?, "#{label}: #{referral.errors.full_messages.inspect}"
          assert referral.save, label

          row = PrcReferral.find(referral.id)
          assert_equal CARE, row.service_start.utc, label
          assert_equal CARE, row.notification_date.utc, label
        end
      end
    end

    test "a persisted midnight timestamp is not re-validated when another attribute changes" do
      in_tenant do
        referral = build_referral
        midnight = Time.utc(2026, 11, 2, 0, 0, 0)
        referral.update_columns(service_start: midnight, notification_date: midnight + 10.hours)

        row = PrcReferral.find(referral.id)
        assert row.valid?, row.errors.full_messages.inspect
        assert row.update(estimated_cost: 1200)
        assert_equal midnight, PrcReferral.find(referral.id).service_start.utc
      end
    end

    # -- 6. The exception-review task describes the delay ----------------------

    def exception_task_description(referral)
      assert referral.submit!
      assert referral.begin_eligibility_review!
      task = referral.tasks.reload.find { |t| t.description.match?(/exception/i) }
      refute_nil task, "expected an exception review task, found #{referral.tasks.map(&:description).inspect}"
      task.description
    end

    test "the exception review task reports the delay after care, not the age of the notification" do
      in_tenant do
        referral = notified_after(80.hours, status: "draft")

        # Worked 300 hours after the notification.
        travel_to CARE + 80.hours + 300.hours do
          description = exception_task_description(referral)

          assert_match(/\b80(\.0)? hours/, description)
          refute_match(/300/, description)
        end
      end
    end

    test "the exception review task says missing when the service start is missing" do
      in_tenant do
        referral = build_referral(status: "draft", notification_date: CARE + 10.hours)

        description = exception_task_description(referral)

        assert_match(/missing/, description)
        refute_match(/\d+(\.\d+)? hours/, description)
      end
    end

    test "no exception review task is created for a timely referral worked days later" do
      in_tenant do
        referral = notified_after(10.hours, status: "draft")

        travel_to CARE + 10.hours + 5.days do
          assert referral.submit!
          assert referral.begin_eligibility_review!

          assert_empty referral.tasks.reload.select { |t| t.description.match?(/exception/i) }
        end
      end
    end

    # -- 7. The gate covers every later approval and authorization event ------
    #
    # Each row: the event, the state it leaves, the state it reaches, and the
    # other guards and callbacks forced on the instance so that only the
    # exception-review gate decides.

    GATED = [
      { event: :request_management_approval, from: "eligibility_review", to: "management_approval",
        stubs: { checklist_items_except_approval_complete?: true } },
      { event: :approve_management, from: "management_approval", to: "alternate_resource_review",
        stubs: { approver_distinct_from_submitter?: true, record_management_approval: true } },
      { event: :verify_alternate_resources, from: "alternate_resource_review", to: "priority_assignment",
        stubs: { alternate_resources_exhausted?: true, reverify_before_verify_alternate_resources: true } },
      { event: :complete_priority_assignment, from: "priority_assignment", to: "committee_review",
        stubs: { requires_committee?: true, alternate_resources_exhausted?: true,
                 reverify_before_complete_priority_assignment: true } },
      { event: :complete_priority_assignment, from: "priority_assignment", to: "authorized",
        stubs: { requires_committee?: false, alternate_resources_exhausted?: true,
                 reverify_before_complete_priority_assignment: true } },
      { event: :authorize, from: "priority_assignment", to: "authorized",
        stubs: { alternate_resources_exhausted?: true, reverify_before_authorize: true } },
      { event: :authorize, from: "committee_review", to: "authorized",
        stubs: { alternate_resources_exhausted?: true, reverify_before_authorize: true } }
    ].freeze

    def isolate_gate(referral, stubs)
      stubs.each { |name, value| referral.define_singleton_method(name) { value } }
      referral
    end

    def label(row)
      "#{row[:event]} (#{row[:from]} -> #{row[:to]})"
    end

    def assert_event_refused(referral, row, why)
      refute referral.public_send(:"may_#{row[:event]}?"), "#{label(row)} must not be offered: #{why}"
      refute referral.public_send(:"#{row[:event]}!"), "#{label(row)} must be refused: #{why}"
      assert_equal row[:from], referral.status, "#{label(row)} must leave the status alone: #{why}"
      assert_equal row[:from], persisted_status(referral), "#{label(row)} must not be persisted: #{why}"
    end

    def assert_event_allowed(referral, row, why)
      assert referral.public_send(:"may_#{row[:event]}?"), "#{label(row)} must be offered: #{why}"
      assert referral.public_send(:"#{row[:event]}!"), "#{label(row)} must fire: #{why}"
      assert_equal row[:to], referral.status, "#{label(row)}: #{why}"
      assert_equal row[:to], persisted_status(referral), "#{label(row)}: #{why}"
    end

    # Setup check for every gated row: with the other guards forced, the
    # event fires for a referral that needs no exception review.
    test "setup: each gated event fires for a non-emergency referral once the other guards are forced" do
      in_tenant do
        GATED.each do |row|
          control = isolate_gate(build_referral(status: row[:from], emergency: false), row[:stubs])

          assert_event_allowed control, row, "control with no exception review"
        end
      end
    end

    GATED.each do |row|
      name = "#{row[:event]} from #{row[:from]} to #{row[:to]}"

      # The pending review here comes from a missing notification date with
      # no service start assigned, which already needs review today, so this
      # fails only for the missing guard.
      test "#{name} is refused while exception review is pending" do
        in_tenant do
          referral = isolate_gate(build_referral(status: row[:from]), row[:stubs])
          assert referral.exception_review_pending?, "setup: exception review must be pending"

          assert_event_refused referral, row, "exception review pending, never reviewed"
        end
      end

      test "#{name} is refused when the exception was reviewed and not approved" do
        in_tenant do
          referral = isolate_gate(build_referral(status: row[:from], exception_approved: false), row[:stubs])

          assert_event_refused referral, row, "exception_approved is false"
        end
      end

      test "#{name} is allowed once the exception approval is recorded" do
        in_tenant do
          referral = isolate_gate(build_referral(status: row[:from]), row[:stubs])
          assert_event_refused referral, row, "before the approval"

          referral.update_columns(exception_approved: true)

          assert_event_allowed referral, row, "exception_approved is true"
        end
      end

      test "#{name} is refused for a notification 80 hours after care and allowed for one 10 hours after care" do
        in_tenant do
          late = isolate_gate(notified_after(80.hours, status: row[:from]), row[:stubs])
          timely = isolate_gate(notified_after(10.hours, status: row[:from]), row[:stubs])

          assert_event_refused late, row, "notified 80h after care"
          assert_event_allowed timely, row, "notified 10h after care and worked weeks later"
        end
      end

      test "#{name} is refused when timeliness cannot be determined" do
        in_tenant do
          {
            "missing service start" => { notification_date: CARE + 10.hours },
            "notification before care" => { service_start: CARE, notification_date: CARE - 1.hour },
            "notification in the future" => { service_start: CARE, notification_date: WORKED + 1.hour }
          }.each do |why, timing|
            referral = isolate_gate(build_referral(status: row[:from], **timing), row[:stubs])

            assert_event_refused referral, row, why
          end
        end
      end
    end

    # -- 8. Events that are not gated -------------------------------------------

    NOT_GATED = [
      { event: :cancel, from: "eligibility_review", to: "cancelled" },
      { event: :cancel, from: "management_approval", to: "cancelled" },
      { event: :cancel, from: "alternate_resource_review", to: "cancelled" },
      { event: :cancel, from: "priority_assignment", to: "cancelled" },
      { event: :cancel, from: "committee_review", to: "cancelled" },
      { event: :mark_denied, from: "eligibility_review", to: "denied" },
      { event: :mark_denied, from: "priority_assignment", to: "denied" },
      { event: :mark_denied, from: "committee_review", to: "denied" },
      { event: :mark_deferred, from: "priority_assignment", to: "deferred" },
      { event: :mark_deferred, from: "committee_review", to: "deferred" },
      { event: :return_to_eligibility_review, from: "alternate_resource_review", to: "eligibility_review" },
      { event: :return_to_eligibility_review, from: "priority_assignment", to: "eligibility_review" },
      { event: :return_to_eligibility_review, from: "committee_review", to: "eligibility_review" }
    ].freeze

    NOT_GATED.each do |row|
      test "#{row[:event]} from #{row[:from]} is not gated while exception review is pending" do
        in_tenant do
          referral = notified_after(80.hours, status: row[:from])
          assert referral.exception_review_pending?, "setup: exception review must be pending"

          assert_event_allowed referral, row, "cancel, deny, defer and return are not gated"
        end
      end
    end
  end
end
