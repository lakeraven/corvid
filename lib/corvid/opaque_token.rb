# frozen_string_literal: true

module Corvid
  # The shape of an opaque identifier (ADR 0001, ADR 0003 section 4). A
  # column that may only hold a token checks it here, so every such column
  # refuses the same things: free text, near-miss tokens, and anything that
  # is not a String.
  #
  # Every predicate is true only for a String that matches exactly. It never
  # strips, coerces or raises: nil, Symbols, Integers, Hashes and objects
  # that merely convert to a String are false.
  module OpaqueToken
    # A vault token: a lowercase two- or three-letter prefix, one underscore,
    # and a 26-character ULID in Crockford base32 (uppercase, no I L O U).
    VAULT_TOKEN = /\A[a-z]{2,3}_[0-9A-HJKMNP-TV-Z]{26}\z/
    # Corvid's own claim id, issued by MockAdapter#submit_claim. Opaque, and
    # carries no PHI (ADR 0003, "Engine identifiers").
    ENGINE_CLAIM_IDENTIFIER = /\ACLM_[0-9A-HJKMNP-TV-Z]{26}\z/
    PRACTITIONER_PREFIX = "pr_"

    module_function

    def vault_token?(value)
      matches?(VAULT_TOKEN, value)
    end

    # What corvid_fmap_determinations.claim_identifier may hold.
    def claim_identifier?(value)
      vault_token?(value) || matches?(ENGINE_CLAIM_IDENTIFIER, value)
    end

    def practitioner_token?(value)
      vault_token?(value) && value.start_with?(PRACTITIONER_PREFIX)
    end

    # A String whose bytes cannot be matched (invalid, or an encoding that is
    # not ASCII-compatible) is refused rather than raising.
    def matches?(pattern, value)
      value.is_a?(String) && value.encoding.ascii_compatible? && value.valid_encoding? && pattern.match?(value)
    end
    private_class_method :matches?
  end
end
