# frozen_string_literal: true

require "test_helper"

class Corvid::ProviderNetworkSearchTest < ActiveSupport::TestCase
  TENANT = "tenant-a"
  OTHER_TENANT = "tenant-b"
  AMBIENT_TENANT = "tenant-ambient"

  SPECIALTY_CARD = "spec_card_001"
  SPECIALTY_DERM = "spec_derm_002"
  NBSP = "\u00A0"

  setup do
    Corvid::TenantContext.reset!
  end

  teardown do
    Corvid::TenantContext.reset!
  end

  test "known match when every applied criterion is known and equal" do
    with_tenant(TENANT) do
      create_network_provider(
        practitioner_identifier: "pr_syn_match",
        specialty_code: SPECIALTY_CARD,
        accepts_ihs_chs: true
      )
    end

    result = search(tenant: TENANT, specialty_code: SPECIALTY_CARD, accepts_ihs_chs: true)
    assert_equal [ "pr_syn_match" ], practitioner_ids(result.matches)
    assert_empty result.unknown
  end

  test "specialty match with unknown acceptance is unknown not match" do
    with_tenant(TENANT) do
      create_network_provider(
        practitioner_identifier: "pr_syn_spec_only",
        specialty_code: SPECIALTY_CARD,
        accepts_ihs_chs: nil
      )
    end

    result = search(tenant: TENANT, specialty_code: SPECIALTY_CARD, accepts_ihs_chs: true)
    assert_empty result.matches
    assert_equal [ "pr_syn_spec_only" ], practitioner_ids(result.unknown)
  end

  test "unknown specialty with known acceptance is unknown" do
    with_tenant(TENANT) do
      create_network_provider(
        practitioner_identifier: "pr_syn_accept_only",
        specialty_code: nil,
        accepts_ihs_chs: true
      )
    end

    result = search(tenant: TENANT, specialty_code: SPECIALTY_CARD, accepts_ihs_chs: true)
    assert_empty result.matches
    assert_equal [ "pr_syn_accept_only" ], practitioner_ids(result.unknown)
  end

  test "known false acceptance when searching true is excluded from both lists" do
    with_tenant(TENANT) do
      create_network_provider(
        practitioner_identifier: "pr_syn_reject",
        specialty_code: SPECIALTY_CARD,
        accepts_ihs_chs: false
      )
    end

    result = search(tenant: TENANT, specialty_code: SPECIALTY_CARD, accepts_ihs_chs: true)
    assert_empty result.matches
    assert_empty result.unknown
  end

  test "searching accepts_ihs_chs false matches known false and unknown nil acceptance" do
    with_tenant(TENANT) do
      create_network_provider(
        practitioner_identifier: "pr_syn_false_known",
        specialty_code: SPECIALTY_CARD,
        accepts_ihs_chs: false
      )
      create_network_provider(
        practitioner_identifier: "pr_syn_false_unknown",
        specialty_code: SPECIALTY_CARD,
        accepts_ihs_chs: nil
      )
    end

    result = search(tenant: TENANT, accepts_ihs_chs: false)
    assert_equal [ "pr_syn_false_known" ], practitioner_ids(result.matches)
    assert_equal [ "pr_syn_false_unknown" ], practitioner_ids(result.unknown)
  end

  test "known specialty mismatch excludes record even when acceptance is unknown" do
    with_tenant(TENANT) do
      create_network_provider(
        practitioner_identifier: "pr_syn_wrong_spec",
        specialty_code: SPECIALTY_DERM,
        accepts_ihs_chs: nil
      )
    end

    result = search(tenant: TENANT, specialty_code: SPECIALTY_CARD, accepts_ihs_chs: true)
    assert_empty result.matches
    assert_empty result.unknown
  end

  test "with no criteria every tenant record is in matches and unknown is empty" do
    with_tenant(TENANT) do
      create_network_provider(practitioner_identifier: "pr_syn_b", specialty_code: nil)
      create_network_provider(
        practitioner_identifier: "pr_syn_a",
        specialty_code: SPECIALTY_CARD,
        accepts_ihs_chs: true
      )
    end

    result = search(tenant: TENANT)
    assert_equal [ "pr_syn_a", "pr_syn_b" ], practitioner_ids(result.matches)
    assert_empty result.unknown
  end

  test "specialty_code request strips surrounding whitespace for comparison" do
    with_tenant(TENANT) do
      create_network_provider(
        practitioner_identifier: "pr_syn_trim",
        specialty_code: SPECIALTY_CARD,
        accepts_ihs_chs: true
      )
    end

    result = search(tenant: TENANT, specialty_code: "  #{SPECIALTY_CARD}  ", accepts_ihs_chs: true)
    assert_equal [ "pr_syn_trim" ], practitioner_ids(result.matches)
  end

  test "stored specialty with surrounding whitespace matches search on trimmed code" do
    with_tenant(TENANT) do
      create_network_provider(
        practitioner_identifier: "pr_syn_padded_spec",
        specialty_code: " #{SPECIALTY_CARD} ",
        accepts_ihs_chs: true
      )
    end

    result = search(tenant: TENANT, specialty_code: SPECIALTY_CARD, accepts_ihs_chs: true)
    assert_equal [ "pr_syn_padded_spec" ], practitioner_ids(result.matches)
    assert_empty result.unknown
  end

  test "other tenant identical record is absent from both lists without ambient tenant" do
    attrs = {
      specialty_code: SPECIALTY_CARD,
      accepts_ihs_chs: true
    }
    with_tenant(TENANT) do
      create_network_provider(practitioner_identifier: "pr_syn_local", **attrs)
    end
    with_tenant(OTHER_TENANT) do
      create_network_provider(practitioner_identifier: "pr_syn_local", **attrs)
    end

    result = search(tenant: TENANT, specialty_code: SPECIALTY_CARD, accepts_ihs_chs: true)
    assert_equal [ "pr_syn_local" ], practitioner_ids(result.matches)
    assert_empty result.unknown
  end

  test "search inside another tenant's ambient context raises and returns nothing" do
    attrs = {
      specialty_code: SPECIALTY_CARD,
      accepts_ihs_chs: true
    }
    with_tenant(TENANT) do
      create_network_provider(practitioner_identifier: "pr_syn_iso", **attrs)
    end
    with_tenant(OTHER_TENANT) do
      create_network_provider(practitioner_identifier: "pr_syn_iso", **attrs)
    end

    assert_raises(Corvid::CrossTenantAccessError) do
      Corvid::TenantContext.with_tenant(OTHER_TENANT) do
        search(tenant: TENANT, specialty_code: SPECIALTY_CARD, accepts_ihs_chs: true)
      end
    end
  end

  test "nil tenant raises MissingTenantContextError and ignores ambient tenant" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      search(tenant: nil)
    end
  end

  test "blank tenant raises MissingTenantContextError and ignores ambient tenant" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      search(tenant: "   ")
    end
  end

  test "ambient tenant mismatch with tenant keyword raises CrossTenantAccessError" do
    Corvid::TenantContext.current_tenant_identifier = OTHER_TENANT
    assert_raises(Corvid::CrossTenantAccessError) do
      search(tenant: TENANT)
    end
  end

  test "matching ambient tenant allows search" do
    with_tenant(TENANT) do
      create_network_provider(practitioner_identifier: "pr_syn_ambient")
    end
    Corvid::TenantContext.current_tenant_identifier = TENANT
    assert_nothing_raised do
      result = search(tenant: TENANT)
      assert_equal [ "pr_syn_ambient" ], practitioner_ids(result.matches)
    end
  end

  test "unset ambient tenant allows search" do
    with_tenant(TENANT) do
      create_network_provider(practitioner_identifier: "pr_syn_no_ambient")
    end
    Corvid::TenantContext.reset!
    result = search(tenant: TENANT)
    assert_equal [ "pr_syn_no_ambient" ], practitioner_ids(result.matches)
  end

  [ "yes", 1 ].each do |invalid_value|
    test "invalid accepts_ihs_chs #{invalid_value.inspect} raises ArgumentError" do
      assert_raises(ArgumentError) do
        search(tenant: TENANT, accepts_ihs_chs: invalid_value)
      end
    end
  end

  test "blank specialty_code string raises ArgumentError" do
    assert_raises(ArgumentError) do
      search(tenant: TENANT, specialty_code: "  ")
    end
  end

  test "unicode-blank specialty_code string raises ArgumentError" do
    assert_raises(ArgumentError) do
      search(tenant: TENANT, specialty_code: NBSP)
    end
  end

  test "binary-tagged NBSP-only specialty_code raises ArgumentError as blank" do
    assert_raises(ArgumentError) do
      search(tenant: TENANT, specialty_code: NBSP.b)
    end
  end

  test "binary-tagged specialty_code with leading whitespace matches stored row" do
    with_tenant(TENANT) do
      create_network_provider(
        practitioner_identifier: "pr_syn_binary_lead_spec",
        specialty_code: SPECIALTY_CARD,
        accepts_ihs_chs: true
      )
    end

    result = search(
      tenant: TENANT,
      specialty_code: "#{NBSP}#{SPECIALTY_CARD}".b,
      accepts_ihs_chs: true
    )
    assert_equal [ "pr_syn_binary_lead_spec" ], practitioner_ids(result.matches)
  end

  test "invalid UTF-8 specialty_code raises ArgumentError mentioning specialty_code" do
    invalid = "\xFF".dup.force_encoding("UTF-8")
    error = assert_raises(ArgumentError) do
      search(tenant: TENANT, specialty_code: invalid)
    end
    assert_match(/specialty_code/, error.message)
  end

  test "specialty_code request with unicode surrounding whitespace matches trimmed stored code" do
    with_tenant(TENANT) do
      create_network_provider(
        practitioner_identifier: "pr_syn_nbsp_spec",
        specialty_code: SPECIALTY_CARD,
        accepts_ihs_chs: true
      )
    end

    result = search(
      tenant: TENANT,
      specialty_code: "#{NBSP}#{SPECIALTY_CARD}#{NBSP}",
      accepts_ihs_chs: true
    )
    assert_equal [ "pr_syn_nbsp_spec" ], practitioner_ids(result.matches)
    assert_empty result.unknown
  end

  [
    [ TENANT, OTHER_TENANT ],
    (TENANT..OTHER_TENANT),
    :"tenant-a"
  ].each do |invalid_tenant|
    test "non-String tenant #{invalid_tenant.inspect} raises ArgumentError and returns nothing" do
      attrs = {
        specialty_code: SPECIALTY_CARD,
        accepts_ihs_chs: true
      }
      with_tenant(TENANT) do
        create_network_provider(practitioner_identifier: "pr_syn_tenant_a", **attrs)
      end
      with_tenant(OTHER_TENANT) do
        create_network_provider(practitioner_identifier: "pr_syn_tenant_b", **attrs)
      end
      Corvid::TenantContext.reset!

      result = nil
      assert_raises(ArgumentError) do
        result = search(tenant: invalid_tenant, specialty_code: SPECIALTY_CARD, accepts_ihs_chs: true)
      end
      assert_nil result
    end
  end

  test "results ordered by practitioner_identifier in matches and unknown" do
    with_tenant(TENANT) do
      create_network_provider(
        practitioner_identifier: "pr_syn_z",
        specialty_code: SPECIALTY_CARD,
        accepts_ihs_chs: true
      )
      create_network_provider(
        practitioner_identifier: "pr_syn_m",
        specialty_code: SPECIALTY_CARD,
        accepts_ihs_chs: true
      )
      create_network_provider(
        practitioner_identifier: "pr_syn_u",
        specialty_code: SPECIALTY_CARD,
        accepts_ihs_chs: nil
      )
    end

    result = search(tenant: TENANT, specialty_code: SPECIALTY_CARD, accepts_ihs_chs: true)
    assert_equal [ "pr_syn_m", "pr_syn_z" ], practitioner_ids(result.matches)
    assert_equal [ "pr_syn_u" ], practitioner_ids(result.unknown)
  end

  test "search does not write records" do
    with_tenant(TENANT) do
      provider = create_network_provider(
        practitioner_identifier: "pr_syn_readonly",
        specialty_code: SPECIALTY_CARD,
        accepts_ihs_chs: true
      )
      before = provider.updated_at
      search(tenant: TENANT, specialty_code: SPECIALTY_CARD, accepts_ihs_chs: true)
      provider.reload
      assert_equal before, provider.updated_at
    end
  end

  private

  def search(**kwargs)
    Corvid::ProviderNetworkSearch.call(**kwargs)
  end

  def create_network_provider(practitioner_identifier:, specialty_code: nil, accepts_ihs_chs: nil)
    Corvid::NetworkProvider.create!(
      practitioner_identifier: practitioner_identifier,
      specialty_code: specialty_code,
      accepts_ihs_chs: accepts_ihs_chs
    )
  end

  def practitioner_ids(providers)
    providers.map(&:practitioner_identifier)
  end
end
