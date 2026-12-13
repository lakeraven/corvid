# frozen_string_literal: true

require "test_helper"
require_relative "../../support/opaque_token_samples"

# Red-first spec for issue #705: one place that says what an opaque token
# looks like (ADR 0003 section 4), so every column that may only hold a token
# checks the same shape and fails closed on anything else.
class Corvid::OpaqueTokenTest < ActiveSupport::TestCase
  S = OpaqueTokenSamples

  ADR_0003 = Corvid::Engine.root.join("docs/adr/0003-phi-tokenization.md")

  test "VAULT_TOKEN is the ADR 0003 prefixed ULID pattern" do
    assert_equal(/\A[a-z]{2,3}_[0-9A-HJKMNP-TV-Z]{26}\z/, Corvid::OpaqueToken::VAULT_TOKEN)
  end

  test "ENGINE_CLAIM_IDENTIFIER is CLM_ plus a ULID" do
    assert_equal(/\ACLM_[0-9A-HJKMNP-TV-Z]{26}\z/, Corvid::OpaqueToken::ENGINE_CLAIM_IDENTIFIER)
  end

  test "vault_token? accepts two- and three-letter prefixed ULIDs" do
    S::VALID_VAULT_TOKENS.each do |token|
      assert_equal true, Corvid::OpaqueToken.vault_token?(token), "expected #{token} to be a vault token"
    end
  end

  test "vault_token? accepts a freshly generated ULID under several prefixes" do
    %w[pt pr rf nt rn rs po py cn dc tnt fac].each do |prefix|
      token = "#{prefix}_#{ULID.generate}"
      assert_equal true, Corvid::OpaqueToken.vault_token?(token), "expected #{token} to be a vault token"
    end
  end

  test "vault_token? accepts every Crockford base32 character in the body" do
    alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
    assert_equal 32, alphabet.length
    [ alphabet[0, 26], alphabet[6, 26] ].each do |body|
      assert_equal true, Corvid::OpaqueToken.vault_token?("dc_#{body}")
    end
  end

  S::NOT_VAULT_TOKENS.each do |label, value|
    test "vault_token? rejects #{label}" do
      assert_equal false, Corvid::OpaqueToken.vault_token?(value)
    end
  end

  test "vault_token? rejects the engine claim identifier" do
    assert_equal false, Corvid::OpaqueToken.vault_token?(S::ENGINE_CLAIM_IDENTIFIER)
  end

  test "vault_token? is false for non-strings and never raises" do
    S::NON_STRINGS.each do |value|
      assert_equal false, Corvid::OpaqueToken.vault_token?(value), "expected #{value.class} to be refused"
    end
  end

  test "vault_token? never strips or coerces its argument" do
    padded = " #{S::EVIDENCE_TOKEN} "
    assert_equal false, Corvid::OpaqueToken.vault_token?(padded)
    assert_equal " #{S::EVIDENCE_TOKEN} ", padded, "the argument must be left as given"

    looks_like_token = Object.new
    def looks_like_token.to_s = OpaqueTokenSamples::EVIDENCE_TOKEN
    def looks_like_token.to_str = OpaqueTokenSamples::EVIDENCE_TOKEN
    assert_equal false, Corvid::OpaqueToken.vault_token?(looks_like_token)
  end

  test "claim_identifier? accepts a vault token" do
    S::VALID_VAULT_TOKENS.each do |token|
      assert_equal true, Corvid::OpaqueToken.claim_identifier?(token)
    end
  end

  test "claim_identifier? accepts the engine claim identifier the mock adapter issues" do
    assert_equal true, Corvid::OpaqueToken.claim_identifier?(S::ENGINE_CLAIM_IDENTIFIER)
    assert_equal true, Corvid::OpaqueToken.claim_identifier?("CLM_#{ULID.generate}")

    issued = Corvid::Adapters::MockAdapter.new.submit_claim({})[:claim_identifier]
    assert_equal true, Corvid::OpaqueToken.claim_identifier?(issued),
                 "MockAdapter#submit_claim must issue an identifier the column accepts"
  end

  S::NOT_CLAIM_IDENTIFIERS.each do |label, value|
    test "claim_identifier? rejects #{label}" do
      assert_equal false, Corvid::OpaqueToken.claim_identifier?(value)
    end
  end

  test "claim_identifier? is false for non-strings and never raises" do
    (S::NON_STRINGS + [ :"#{S::ENGINE_CLAIM_IDENTIFIER}" ]).each do |value|
      assert_equal false, Corvid::OpaqueToken.claim_identifier?(value), "expected #{value.class} to be refused"
    end
  end

  test "practitioner_token? accepts only a vault token with the pr prefix" do
    assert_equal true, Corvid::OpaqueToken.practitioner_token?(S::PRACTITIONER_TOKEN)
    assert_equal true, Corvid::OpaqueToken.practitioner_token?("pr_#{ULID.generate}")
  end

  test "practitioner_token? rejects other prefixes" do
    [
      S::PATIENT_TOKEN, S::EVIDENCE_TOKEN, S::TENANT_TOKEN, S::ENGINE_CLAIM_IDENTIFIER,
      "pra_#{S::BODY}", "prx_#{S::BODY}", "p_#{S::BODY}", "rp_#{S::BODY}", "PR_#{S::BODY}", "Pr_#{S::BODY}"
    ].each do |value|
      assert_equal false, Corvid::OpaqueToken.practitioner_token?(value), "expected #{value} to be refused"
    end
  end

  S::NOT_VAULT_TOKENS.each do |label, value|
    test "practitioner_token? rejects a pr token mutated to #{label}" do
      mutated = value.sub(/\Adc/, "pr").sub(/\ADC/, "PR").sub(/\ADc/, "Pr")
      assert_equal false, Corvid::OpaqueToken.practitioner_token?(mutated)
    end
  end

  test "practitioner_token? is false for non-strings and never raises" do
    (S::NON_STRINGS + [ :"#{S::PRACTITIONER_TOKEN}" ]).each do |value|
      assert_equal false, Corvid::OpaqueToken.practitioner_token?(value), "expected #{value.class} to be refused"
    end
  end

  # Owner decision 3 on #705: the ADR's own examples must be valid tokens.
  test "every example token in ADR 0003 section 4 matches VAULT_TOKEN" do
    examples = adr_section_4_examples
    assert_operator examples.size, :>=, 11, "expected the ADR's token-format block to list its examples"

    invalid = examples.reject { |example| Corvid::OpaqueToken::VAULT_TOKEN.match?(example) }
    assert_empty invalid, "ADR 0003 section 4 examples are not valid Crockford base32 prefixed ULIDs"
  end

  private

  def adr_section_4_examples
    section = ADR_0003.read[/^### 4\. Token format.*?(?=^### 5\.)/m]
    flunk "ADR 0003 has no '### 4. Token format' section" if section.nil?
    block = section[/^```\n(.*?)^```/m, 1]
    flunk "ADR 0003 section 4 has no fenced example block" if block.nil?

    block.lines.filter_map { |line| line.split.first }
  end
end
