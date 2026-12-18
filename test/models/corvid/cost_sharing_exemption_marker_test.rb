# frozen_string_literal: true

require "test_helper"

# corvid#439 round 6: pins how the stored open-ended marker
# (effective_through_open_ended) is set, so a write path cannot mark a bad
# or missing end date open-ended.
class Corvid::CostSharingExemptionMarkerTest < ActiveSupport::TestCase
  TENANT = "tnt_439_marker"
  PERSON = "pt_439_marker"
  FAR_DAY = Date.new(2099, 1, 1)

  def build_exemption(**attrs)
    Corvid::CostSharingExemption.new(
      {
        person_identifier: PERSON,
        status: "exempt",
        effective_on: Date.new(2026, 1, 1),
        effective_through: Date.new(2026, 12, 31),
        evidence_reference: "evd_439_marker",
        recorded_by_identifier: "usr_439_marker",
        recorded_at: Time.utc(2026, 1, 5, 12, 0, 0)
      }.merge(attrs)
    )
  end

  def attempt_write(&block)
    ActiveRecord::Base.transaction(requires_new: true, &block)
  rescue ActiveRecord::ActiveRecordError
    false
  end

  def assert_refused_and_never_exempt(via)
    assert_equal 0, Corvid::CostSharingExemption.unscoped.where(person_identifier: PERSON).count, "#{via}: stored"
    refute_equal "exempt", Corvid::CostSharingExemption.status_on(PERSON, on: FAR_DAY).value, via
  end

  test "the marker follows effective_through: true for an explicit nil, false for a date or a bad value" do
    with_tenant(TENANT) do
      assert_equal true, build_exemption(effective_through: nil).effective_through_open_ended
      assert_equal false, build_exemption.effective_through_open_ended
      assert_equal false, build_exemption(effective_through: "garbage").effective_through_open_ended
      assert_equal false, build_exemption(effective_through: "").effective_through_open_ended
      assert_equal false, build_exemption(effective_through: { "1" => "x" }).effective_through_open_ended
    end
  end

  test "assigning the marker true is ignored, false lowers it for good" do
    with_tenant(TENANT) do
      row = build_exemption
      row.effective_through_open_ended = true
      assert_equal false, row.effective_through_open_ended

      lowered = build_exemption(effective_through: nil)
      lowered.effective_through_open_ended = "0"
      assert_equal false, lowered.effective_through_open_ended
      lowered.effective_through = nil
      assert_equal false, lowered.effective_through_open_ended, "a later nil must not raise a lowered marker"

      [ {}, { validate: false } ].each do |options|
        attempt_write do
          row = build_exemption(effective_through: nil)
          row.effective_through_open_ended = false
          row.effective_through = nil
          row.save(**options)
        end
        assert_refused_and_never_exempt("lowered then nil, save(#{options})")
      end
    end
  end

  test "a bad value written through [] =, write_attribute or _write_attribute after an open end is refused" do
    with_tenant(TENANT) do
      writers = {
        "[]=" => ->(row, value) { row[:effective_through] = value },
        "write_attribute" => ->(row, value) { row.write_attribute(:effective_through, value) },
        "_write_attribute" => ->(row, value) { row._write_attribute("effective_through", value) }
      }
      writers.each do |name, write|
        [ {}, { validate: false } ].each do |options|
          attempt_write do
            row = build_exemption(effective_through: nil)
            write.call(row, "garbage")
            row.save(**options)
          end
          assert_refused_and_never_exempt("#{name}, save(#{options})")
        end
      end
    end
  end

  test "_write_attribute cannot raise the marker next to a bad value" do
    with_tenant(TENANT) do
      attempt_write do
        row = build_exemption(effective_through: "garbage")
        row._write_attribute("effective_through_open_ended", true)
        row.save(validate: false)
      end
      assert_refused_and_never_exempt("_write_attribute marker, save(validate: false)")
    end
  end

  test "a normal save of an unmarked null end is a validation error on effective_through, not a database error" do
    with_tenant(TENANT) do
      row = build_exemption(effective_through: nil)
      row.effective_through_open_ended = false

      assert_equal false, row.save
      assert_includes row.errors[:effective_through],
        "must be a valid date (YYYY-MM-DD), or nil for open-ended effective_through"
    end
  end

  test "a full multiparameter effective_through after an explicit nil stores the date, not an open end" do
    with_tenant(TENANT) do
      row = build_exemption(effective_through: nil)
      row.assign_attributes(
        "effective_through(1i)" => "2026", "effective_through(2i)" => "12", "effective_through(3i)" => "31"
      )
      assert row.save, row.errors.full_messages.to_sentence

      assert_equal false, row.effective_through_open_ended
      assert_equal "unknown", Corvid::CostSharingExemption.status_on(PERSON, on: FAR_DAY).value
    end
  end

  test "a whitespace-only tenant context is refused the same way at lookup and at write" do
    [ "   ", " ", "　" ].each do |blank|
      with_tenant(blank) do
        assert_raises(Corvid::MissingTenantContextError) do
          Corvid::CostSharingExemption.status_on(PERSON, on: FAR_DAY)
        end
        assert_equal false, build_exemption(tenant_identifier: blank).save(validate: false)
      end
    end
    assert_equal 0, Corvid::CostSharingExemption.unscoped.count
  end
end
