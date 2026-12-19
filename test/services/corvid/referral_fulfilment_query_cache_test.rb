# frozen_string_literal: true

require "test_helper"

# corvid#1004: Rails enables the query cache per request. Inside one cache
# block, a receipt committed on another connection must be seen on the next
# read: return_items and return_item_receipt read the database, not rows
# cached before the other connection committed.
module Corvid
  class ReferralFulfilmentQueryCacheTest < ActiveSupport::TestCase
    self.use_transactional_tests = false

    TENANT = "tnt_1004_qc"
    FACILITY = "fac_1004_qc"
    STAFF = "staff_1004_qc"
    T0 = Time.utc(2026, 12, 1, 15, 0, 0)
    DOC = "dc_01JF1004000000000000000QCR"
    JOIN_TIMEOUT = 15

    setup do
      delete_tenant_rows!
    end

    teardown do
      delete_tenant_rows!
    end

    test "inside a query cache block return_item_receipt sees a receipt committed on another connection" do
      referral = build_referral

      ActiveRecord::Base.cache do
        with_tenant(TENANT) do
          assert_equal "not received", Corvid::ReferralFulfilment.return_item_receipt(referral, kind: "order").label

          join_value(record_received_on_another_connection(referral))

          answer = Corvid::ReferralFulfilment.return_item_receipt(referral, kind: "order")
          assert_equal "received", answer.label
          assert_equal T0, answer.received_at
        end
      end
    end

    test "inside a query cache block return_items lists an item committed on another connection" do
      referral = build_referral

      ActiveRecord::Base.cache do
        with_tenant(TENANT) do
          assert_equal [], Corvid::ReferralFulfilment.return_items(referral)

          item_id = join_value(record_received_on_another_connection(referral))

          assert_equal [ item_id ], Corvid::ReferralFulfilment.return_items(referral).map(&:id)
        end
      end
    end

    private

    def build_referral
      with_tenant(TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_1004_qc", facility_identifier: FACILITY)
        Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_1004_qc", facility_identifier: FACILITY)
      end
    end

    # Raw rows on a connection of its own, so this thread's query cache is
    # not cleared by the write. Returns the new item's id.
    def record_received_on_another_connection(referral)
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          item_id = conn.select_value(<<~SQL)
            INSERT INTO corvid_referral_return_items
              (tenant_identifier, facility_identifier, referral_type, referral_id, kind, source_channel,
               recorded_by_identifier, created_at, updated_at)
            VALUES (#{conn.quote(TENANT)}, #{conn.quote(FACILITY)}, 'Corvid::PrcReferral', #{referral.id},
                    'order', 'fax', #{conn.quote(STAFF)}, NOW(), NOW())
            RETURNING id
          SQL
          conn.execute(<<~SQL)
            INSERT INTO corvid_referral_return_item_events
              (tenant_identifier, facility_identifier, referral_return_item_id, status, occurred_at,
               actor_identifier, source_document_token, match_identifier_kinds, rejection_reason, created_at, updated_at)
            VALUES (#{conn.quote(TENANT)}, #{conn.quote(FACILITY)}, #{item_id}, 'received', #{conn.quote(T0)},
                    #{conn.quote(STAFF)}, #{conn.quote(DOC)}, ARRAY['name','date_of_birth']::varchar[], NULL,
                    NOW(), NOW())
          SQL
          item_id.to_i
        end
      end
    end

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
