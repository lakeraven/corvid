# frozen_string_literal: true

require "test_helper"

class Corvid::NetworkProviderTest < ActiveSupport::TestCase
  TENANT = "tenant-a"
  OTHER_TENANT = "tenant-b"
  NBSP = "\u00A0"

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

  test "practitioner_identifier surrounding whitespace is stripped and enforces uniqueness on normalized value" do
    with_tenant(TENANT) do
      provider = Corvid::NetworkProvider.create!(practitioner_identifier: "  pr_syn_pad\t")
      assert_equal "pr_syn_pad", provider.practitioner_identifier
      provider.reload
      assert_equal "pr_syn_pad", provider.practitioner_identifier

      duplicate = Corvid::NetworkProvider.new(practitioner_identifier: "pr_syn_pad")
      refute duplicate.valid?
      assert duplicate.errors[:practitioner_identifier].any?
    end
  end

  test "invalid practitioner_identifier when unicode whitespace only" do
    with_tenant(TENANT) do
      provider = Corvid::NetworkProvider.new(practitioner_identifier: NBSP)
      refute provider.valid?
      assert provider.errors[:practitioner_identifier].any?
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

  %w[unknown no maybe yes true].each do |invalid_value|
    test "accepts_ihs_chs string #{invalid_value.inspect} is invalid" do
      with_tenant(TENANT) do
        provider = Corvid::NetworkProvider.new(
          practitioner_identifier: "pr_syn_raw",
          accepts_ihs_chs: invalid_value
        )
        refute provider.valid?
        assert provider.errors[:accepts_ihs_chs].any?
      end
    end
  end

  [ 1, 0 ].each do |invalid_value|
    test "accepts_ihs_chs #{invalid_value.inspect} is invalid" do
      with_tenant(TENANT) do
        provider = Corvid::NetworkProvider.new(
          practitioner_identifier: "pr_syn_raw",
          accepts_ihs_chs: invalid_value
        )
        refute provider.valid?
        assert provider.errors[:accepts_ihs_chs].any?
      end
    end
  end

  test "specialty_code surrounding whitespace is stripped before validation" do
    with_tenant(TENANT) do
      provider = Corvid::NetworkProvider.new(
        practitioner_identifier: "pr_syn_spec_trim",
        specialty_code: "  spec_card_001\t"
      )
      assert provider.valid?, provider.errors.full_messages.join(", ")
      provider.save!
      assert_equal "spec_card_001", provider.specialty_code
      provider.reload
      assert_equal "spec_card_001", provider.specialty_code
    end
  end

  test "specialty_code whitespace only is invalid" do
    with_tenant(TENANT) do
      provider = Corvid::NetworkProvider.new(
        practitioner_identifier: "pr_syn_spec_blank",
        specialty_code: "\t "
      )
      refute provider.valid?
      assert provider.errors[:specialty_code].any?
    end
  end

  test "database rejects whitespace-only practitioner_identifier on insert_all" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::NetworkProvider.insert_all([ raw_network_provider_row(practitioner_identifier: "\t") ])
      end
    end
  end

  test "database rejects practitioner_identifier with surrounding whitespace on insert_all" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::NetworkProvider.insert_all([
          raw_network_provider_row(practitioner_identifier: " pr_syn_db_pad")
        ])
      end
    end
  end

  test "database rejects whitespace-only specialty_code on insert_all" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::NetworkProvider.insert_all([
          raw_network_provider_row(
            practitioner_identifier: "pr_syn_db_tab_spec",
            specialty_code: "\t"
          )
        ])
      end
    end
  end

  test "database rejects specialty_code with surrounding whitespace on insert_all" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::NetworkProvider.insert_all([
          raw_network_provider_row(
            practitioner_identifier: "pr_syn_db_pad_spec",
            specialty_code: " spec_card_001"
          )
        ])
      end
    end
  end

  test "binary-tagged NBSP-only specialty_code is invalid" do
    with_tenant(TENANT) do
      provider = Corvid::NetworkProvider.new(
        practitioner_identifier: "pr_syn_binary_nbsp_spec",
        specialty_code: NBSP.b
      )
      refute provider.valid?
      assert provider.errors[:specialty_code].any?
    end
  end

  test "binary-tagged NBSP-only practitioner_identifier is invalid" do
    with_tenant(TENANT) do
      provider = Corvid::NetworkProvider.new(practitioner_identifier: NBSP.b)
      refute provider.valid?
      assert provider.errors[:practitioner_identifier].any?
    end
  end

  test "binary-tagged specialty_code with trailing NBSP saves normalized UTF-8" do
    with_tenant(TENANT) do
      provider = Corvid::NetworkProvider.new(
        practitioner_identifier: "pr_syn_binary_trim_spec",
        specialty_code: "spec_card_001#{NBSP}".b
      )
      assert provider.valid?, provider.errors.full_messages.join(", ")
      provider.save!
      assert_equal "spec_card_001", provider.specialty_code
      assert_equal Encoding::UTF_8, provider.specialty_code.encoding
      provider.reload
      assert_equal "spec_card_001", provider.specialty_code
      assert_equal Encoding::UTF_8, provider.specialty_code.encoding
    end
  end

  test "invalid UTF-8 specialty_code is invalid without raising on valid?" do
    invalid = "\xFF".dup.force_encoding("UTF-8")
    with_tenant(TENANT) do
      provider = Corvid::NetworkProvider.new(
        practitioner_identifier: "pr_syn_invalid_utf8_spec",
        specialty_code: invalid
      )
      assert_nothing_raised { refute provider.valid? }
      assert provider.errors[:specialty_code].any?
    end
  end

  test "invalid UTF-8 practitioner_identifier is invalid without raising on valid?" do
    invalid = "\xFF".dup.force_encoding("UTF-8")
    with_tenant(TENANT) do
      provider = Corvid::NetworkProvider.new(practitioner_identifier: invalid)
      assert_nothing_raised { refute provider.valid? }
      assert provider.errors[:practitioner_identifier].any?
    end
  end

  private

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_network_provider_row(overrides = {})
    {
      tenant_identifier: TENANT,
      practitioner_identifier: "pr_syn_db",
      specialty_code: nil,
      accepts_ihs_chs: nil,
      created_at: Time.current,
      updated_at: Time.current
    }.merge(overrides)
  end
end
