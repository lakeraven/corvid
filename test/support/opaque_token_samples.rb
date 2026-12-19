# frozen_string_literal: true

# Synthetic token samples shared by the #705 specs (token-only columns).
# Every value here is made up; none is issued by a real vault.
module OpaqueTokenSamples
  # 26 Crockford base32 characters (no I, L, O, U).
  BODY = "01HK8B7Z9XCQVG3F8N5K0R4MWE"

  EVIDENCE_TOKEN = "dc_#{BODY}".freeze
  OTHER_EVIDENCE_TOKEN = "dc_01HK8B7Z9XCQVG3F8N5K0R4MWG"
  PRACTITIONER_TOKEN = "pr_01HK8B7Z9XCQVG3F8N5K0R4MWC"
  PATIENT_TOKEN = "pt_01HK8B7Z9XCQVG3F8N5K0R4MWB"
  TENANT_TOKEN = "tnt_01HK8B7Z9XCQVG3F8N5K0R4MWK"
  ENGINE_CLAIM_IDENTIFIER = "CLM_01HK8B7Z9XCQVG3F8N5K0R4MWF"
  VAULT_CLAIM_TOKEN = "cl_01HK8B7Z9XCQVG3F8N5K0R4MWF"

  VALID_VAULT_TOKENS = [ EVIDENCE_TOKEN, OTHER_EVIDENCE_TOKEN, PRACTITIONER_TOKEN, PATIENT_TOKEN, TENANT_TOKEN,
                         VAULT_CLAIM_TOKEN ].freeze

  # label => value. Each is one mutation away from a vault token, or is the
  # kind of free text these columns held before #705.
  NOT_VAULT_TOKENS = {
    "one-letter prefix" => "d_#{BODY}",
    "four-letter prefix" => "docs_#{BODY}",
    "uppercase prefix" => "DC_#{BODY}",
    "mixed-case prefix" => "Dc_#{BODY}",
    "digit in prefix" => "d1_#{BODY}",
    "no prefix" => "_#{BODY}",
    "no underscore" => "dc#{BODY}",
    "hyphen separator" => "dc-#{BODY}",
    "two underscores" => "dc__#{BODY}",
    "underscore inside the body" => "dc_01HK8B7Z9XCQV_3F8N5K0R4MWE",
    "body with I" => "dc_01HK8B7Z9XCQVG3F8N5K0R4MWI",
    "body with L" => "dc_01HK8B7Z9XCQVG3F8N5K0R4MWL",
    "body with O" => "dc_01HK8B7Z9XCQVG3F8N5K0R4MWO",
    "body with U" => "dc_01HK8B7Z9XCQVG3F8N5K0R4MWU",
    "lowercase body" => "dc_#{BODY.downcase}",
    "25-character body" => "dc_#{BODY[0, 25]}",
    "27-character body" => "dc_#{BODY}0",
    "trailing newline" => "dc_#{BODY}\n",
    "leading newline" => "\ndc_#{BODY}",
    "token on a second line" => "SYNTHETIC LINE\ndc_#{BODY}",
    "leading space" => " dc_#{BODY}",
    "trailing space" => "dc_#{BODY} ",
    "empty string" => "",
    "blank string" => "   ",
    "bare body" => BODY,
    "colon-qualified reference" => "attestation:tok_example_aian",
    "example claim slug" => "clm_example_1",
    "free text" => "Assigned to reviewer 456",
    "bare number" => "456"
  }.freeze

  # Not a claim identifier: neither a vault token nor CLM_<ULID>.
  NOT_CLAIM_IDENTIFIERS = NOT_VAULT_TOKENS.merge(
    "CLM with a hyphen" => "CLM-#{BODY}",
    "CLM without separator" => "CLM#{BODY}",
    "CLM with two underscores" => "CLM__#{BODY}",
    "lowercase clm with 25 characters" => "clm_#{BODY[0, 25]}",
    "CLM with 25 characters" => "CLM_#{BODY[0, 25]}",
    "CLM with 27 characters" => "CLM_#{BODY}0",
    "CLM with lowercase body" => "CLM_#{BODY.downcase}",
    "CLM body with I" => "CLM_01HK8B7Z9XCQVG3F8N5K0R4MWI",
    "CLM body with L" => "CLM_01HK8B7Z9XCQVG3F8N5K0R4MWL",
    "CLM body with O" => "CLM_01HK8B7Z9XCQVG3F8N5K0R4MWO",
    "CLM body with U" => "CLM_01HK8B7Z9XCQVG3F8N5K0R4MWU",
    "CLM with trailing newline" => "CLM_#{BODY}\n",
    "CLM with trailing space" => "CLM_#{BODY} ",
    "CLM with leading space" => " CLM_#{BODY}",
    "mixed-case Clm" => "Clm_#{BODY}",
    "four uppercase letters" => "CLMS_#{BODY}",
    "synthetic claim text" => "SYNTHETIC CLAIM 001"
  ).freeze

  NON_STRINGS = [ nil, 456, 4.56, :"dc_#{BODY}", { "ref" => "dc_#{BODY}" }, [ "dc_#{BODY}" ], true, false ].freeze

  # The readable part of a sample, for "the message does not echo it" checks.
  # Whitespace-only samples have nothing to echo.
  def self.echoable(value)
    text = value.to_s.strip
    text.length >= 3 ? text : nil
  end
end
