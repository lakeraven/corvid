# frozen_string_literal: true

require "test_helper"

class Corvid::NetworkProviderTest < ActiveSupport::TestCase
  TENANT = "tenant-a"
  OTHER_TENANT = "tenant-b"

  test "valid with tenant and practitioner_identifier; specialty and acceptance may be nil" do
    with_tenant(TENANT) do
      provider = Corvid::NetworkProvider.new(
        practitioner_identifier: "pr_syn_001",
        specialty_code: nil,
        accepts_ihs_chs: nil
      )
      assert provider.valid?, provider.errors.full_messages.join(", ")
      provider.save!
      assert provider.persisted?
      assert_nil provider.specialty_code
      assert_nil provider.accepts_ihs_chs
    end
  end

  test "invalid without practitioner_identifier when blank" do
    with_tenant(TENANT) do
      provider = Corvid::NetworkProvider.new(practitioner_identifier: "")
      refute provider.valid?
      assert provider.errors[:practitioner_identifier].any?
    end
  end

  test "invalid without practitioner_identifier when whitespace only" do
    with_tenant(TENANT) do
      provider = Corvid::NetworkProvider.new(practitioner_identifier: "   \t  ")
      refute provider.valid?
      assert provider.errors[:practitioner_identifier].any?
    end
  end

  test "practitioner_identifier is unique within a tenant" do
    with_tenant(TENANT) do
      Corvid::NetworkProvider.create!(practitioner_identifier: "pr_syn_dup")
      duplicate = Corvid::NetworkProvider.new(practitioner_identifier: "pr_syn_dup")
      refute duplicate.valid?
      assert duplicate.errors[:practitioner_identifier].any?
    end
  end

  test "same practitioner_identifier may exist in another tenant" do
    with_tenant(TENANT) do
      Corvid::NetworkProvider.create!(practitioner_identifier: "pr_syn_shared")
    end
    with_tenant(OTHER_TENANT) do
      other = Corvid::NetworkProvider.new(practitioner_identifier: "pr_syn_shared")
      assert other.valid?, other.errors.full_messages.join(", ")
      other.save!
    end
  end

  test "accepts_ihs_chs nil stays nil after save and reload" do
    with_tenant(TENANT) do
      provider = Corvid::NetworkProvider.create!(
        practitioner_identifier: "pr_syn_nil_accept",
        accepts_ihs_chs: nil
      )
      provider.reload
      assert_nil provider.accepts_ihs_chs
    end
  end

  test "reading all without tenant context raises MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::NetworkProvider.all.to_a
    end
  end
end
