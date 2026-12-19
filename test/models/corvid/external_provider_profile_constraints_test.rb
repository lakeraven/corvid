# frozen_string_literal: true

require "test_helper"

# corvid#921: the database refuses a malformed identity even when model
# validations are skipped. Synthetic identifiers only.
class Corvid::ExternalProviderProfileConstraintsTest < ActiveSupport::TestCase
  TENANT = "tnt_921_db"
  ISSUER = "https://idp.example.test/realm-c"
  SUBJECT = "sub-921-c0ffee"

  def insert(**attrs)
    now = Time.current
    row = { tenant_identifier: TENANT, identity_issuer: ISSUER, identity_subject: SUBJECT,
            created_at: now, updated_at: now }.merge(attrs)
    ActiveRecord::Base.transaction(requires_new: true) do
      Corvid::ExternalProviderProfile.unscoped.insert_all!([ row ])
    end
  end

  test "a well-formed row is accepted" do
    insert
    assert_equal 1, Corvid::ExternalProviderProfile.unscoped.where(tenant_identifier: TENANT).count
  end

  {
    "blank tenant" => { tenant_identifier: "  " },
    "blank issuer" => { identity_issuer: " " },
    "http issuer" => { identity_issuer: "http://idp.example.test/realm-c" },
    "blank subject" => { identity_subject: "" }
  }.each do |label, attrs|
    test "database rejects a #{label}" do
      assert_raises(ActiveRecord::StatementInvalid) { insert(**attrs) }
    end
  end

  test "a profile built in a tenant context takes that tenant" do
    profile = with_tenant(TENANT) { Corvid::ExternalProviderProfile.new(identity_issuer: ISSUER, identity_subject: SUBJECT) }
    assert_equal TENANT, profile.tenant_identifier
  end
end
