# frozen_string_literal: true

require "test_helper"

# corvid#1004: transition! reads the trail after it locks the item row. Inside
# a query cache block the trail must still be read from the database, so a
# step committed on another connection while this one waited is seen and a
# terminal status is not stepped past.
module Corvid
  class ReferralReturnItemsConcurrencyTest < ActiveSupport::TestCase
    self.use_transactional_tests = false

    TENANT = "tnt_1004_conc"
    FACILITY = "fac_1004_conc"
    STAFF = "staff_1004_conc"
    T0 = Time.utc(2026, 12, 1, 15, 0, 0)
    DOC = "dc_01JF1004000000000000000CNC"
    JOIN_TIMEOUT = 15

    setup do
      delete_tenant_rows!
    end

    teardown do
      delete_tenant_rows!
    end

    test "inside a query cache block transition! sees a rejection committed on another connection" do
      item = with_tenant(TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_1004_conc", facility_identifier: FACILITY)
        referral = Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_1004_conc", facility_identifier: FACILITY)
        Corvid::ReferralReturnItems.record!(
          referral, kind: "order", source_channel: "fax", status: "expected", occurred_at: T0, actor_identifier: STAFF
        )
      end

      ActiveRecord::Base.cache do
        with_tenant(TENANT) do
          assert_equal "expected", Corvid::ReferralReturnItems.status(item)

          writer = Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do
              with_tenant(TENANT) do
                Corvid::ReferralReturnItems.transition!(
                  Corvid::ReferralReturnItem.find(item.id), to: "rejected", occurred_at: T0 + 1.minute,
                                                            actor_identifier: STAFF, rejection_reason: "wrong_patient"
                )
              end
            end
          end
          join_value(writer)

          assert_raises(Corvid::ReferralReturnItems::InvalidTransition) do
            Corvid::ReferralReturnItems.transition!(
              item, to: "received", occurred_at: T0 + 2.minutes, actor_identifier: STAFF,
                    source_document_token: DOC, match_identifier_kinds: %w[name date_of_birth]
            )
          end
        end
      end

      ActiveRecord::Base.uncached do
        with_tenant(TENANT) do
          assert_equal %w[expected rejected],
                       Corvid::ReferralReturnItemEvent.unscoped.where(referral_return_item_id: item.id).order(:id).pluck(:status)
          assert_equal "rejected", Corvid::ReferralReturnItems.status(item)
        end
      end
    end

    private

    def join_value(thread)
      assert thread.join(JOIN_TIMEOUT), "thread did not finish within #{JOIN_TIMEOUT}s"
      thread.value
    end

    def delete_tenant_rows!
      item_ids = Corvid::ReferralReturnItem.unscoped.where(tenant_identifier: TENANT).pluck(:id)
      Corvid::ReferralReturnItemEvent.unscoped
                                     .where(tenant_identifier: TENANT)
                                     .or(Corvid::ReferralReturnItemEvent.unscoped.where(referral_return_item_id: item_ids))
                                     .delete_all
      Corvid::ReferralReturnItem.unscoped.where(tenant_identifier: TENANT).delete_all
      Corvid::PrcReferral.unscoped.where(tenant_identifier: TENANT).delete_all
      Corvid::Case.unscoped.where(tenant_identifier: TENANT).delete_all
    end
  end
end
