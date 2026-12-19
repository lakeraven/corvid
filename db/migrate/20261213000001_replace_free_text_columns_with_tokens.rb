# frozen_string_literal: true

# corvid#705 (ADR 0001, ADR 0003): three columns could hold arbitrary text at
# rest. After this migration each holds only a token or a code, and a CHECK
# refuses anything else.
#
#   corvid_fmap_determinations.claim_reference -> claim_identifier. A vault
#     token or Corvid's own CLM_<ULID> claim id. Values are kept (a rename).
#   corvid_fmap_determinations.evidence_refs. Every element is
#     { "supports": <caller kind>, "ref": <vault token> } and nothing else.
#     Values are kept.
#   corvid_prc_referrals.current_activity -> current_activity_code (a code)
#     plus reviewer_identifier (a pr_ practitioner token). The old free text
#     is DROPPED, never parsed: no code or reviewer is derived from it,
#     including the "Submitted via FHIR PAS" literal.
#
# Owner decision on #705: up refuses to run while any claim_reference
# (blank included) or evidence entry is not token-shaped. It raises with
# counts only, never a value or row content, before any schema change. An
# operator tokenises those rows first.
#
# The vocabularies and patterns are written out here, not read from the
# models, so a replay builds what shipped. The migration runs in the
# migrator's DDL transaction: a refusal rolls back whole.
class ReplaceFreeTextColumnsWithTokens < ActiveRecord::Migration[8.1]
  FMAP_TABLE = :corvid_fmap_determinations
  REFERRAL_TABLE = :corvid_prc_referrals

  # Crockford base32, spelled out rather than as ranges.
  CROCKFORD = "[0123456789ABCDEFGHJKMNPQRSTVWXYZ]"
  VAULT_TOKEN = "^[a-z]{2,3}_#{CROCKFORD}{26}$".freeze
  ENGINE_CLAIM_IDENTIFIER = "^CLM_#{CROCKFORD}{26}$".freeze
  PRACTITIONER_TOKEN = "^pr_#{CROCKFORD}{26}$".freeze
  # FmapRule::CALLER_EVIDENCE_KINDS when this shipped.
  CALLER_EVIDENCE_KINDS = %w[aian_status].freeze
  # PrcReferral::ACTIVITY_CODES when this shipped.
  ACTIVITY_CODES = %w[submitted_via_fhir_pas assigned_to_reviewer].freeze
  REVIEWER_CODE = "assigned_to_reviewer"

  CLAIM_IDENTIFIER_CHECK = "corvid_fmap_determinations_claim_identifier_check"
  EVIDENCE_REFS_CHECK = "corvid_fmap_determinations_evidence_refs_check"
  ACTIVITY_CODE_CHECK = "corvid_prc_referrals_current_activity_code_check"
  REVIEWER_IDENTIFIER_CHECK = "corvid_prc_referrals_reviewer_identifier_check"
  REVIEWER_PAIR_CHECK = "corvid_prc_referrals_reviewer_activity_pair_check"

  # Raised by up while legacy rows hold values that are not token-shaped.
  class UntokenisedRowsError < StandardError; end

  def up
    refuse_untokenised_rows!

    rename_column FMAP_TABLE, :claim_reference, :claim_identifier
    add_check_constraint FMAP_TABLE, claim_identifier_expression(:claim_identifier), name: CLAIM_IDENTIFIER_CHECK
    add_check_constraint FMAP_TABLE, evidence_refs_expression, name: EVIDENCE_REFS_CHECK

    # Dropped, not copied: the free text is never parsed into a code or an
    # identifier.
    remove_column REFERRAL_TABLE, :current_activity, :string
    add_column REFERRAL_TABLE, :current_activity_code, :string
    add_column REFERRAL_TABLE, :reviewer_identifier, :string
    add_check_constraint REFERRAL_TABLE, activity_code_expression, name: ACTIVITY_CODE_CHECK
    add_check_constraint REFERRAL_TABLE, reviewer_identifier_expression, name: REVIEWER_IDENTIFIER_CHECK
    add_check_constraint REFERRAL_TABLE, reviewer_pair_expression, name: REVIEWER_PAIR_CHECK

    reset_column_caches!
  end

  # The legacy current_activity column comes back empty: down never writes
  # display text derived from the codes.
  def down
    remove_check_constraint REFERRAL_TABLE, name: REVIEWER_PAIR_CHECK, if_exists: true
    remove_check_constraint REFERRAL_TABLE, name: REVIEWER_IDENTIFIER_CHECK, if_exists: true
    remove_check_constraint REFERRAL_TABLE, name: ACTIVITY_CODE_CHECK, if_exists: true
    remove_column REFERRAL_TABLE, :reviewer_identifier, :string
    remove_column REFERRAL_TABLE, :current_activity_code, :string
    add_column REFERRAL_TABLE, :current_activity, :string

    remove_check_constraint FMAP_TABLE, name: EVIDENCE_REFS_CHECK, if_exists: true
    remove_check_constraint FMAP_TABLE, name: CLAIM_IDENTIFIER_CHECK, if_exists: true
    rename_column FMAP_TABLE, :claim_identifier, :claim_reference

    reset_column_caches!
  end

  private

  # Counts only. The message names the table, the columns and how many rows
  # each would refuse; it never carries a stored value.
  def refuse_untokenised_rows!
    claims = count_where("claim_reference IS NOT NULL AND NOT (#{claim_identifier_expression(:claim_reference)})")
    evidence = count_where("NOT (#{evidence_refs_expression})")
    return if claims.zero? && evidence.zero?

    raise UntokenisedRowsError,
          "#{FMAP_TABLE} has #{claims} #{'row'.pluralize(claims)} whose claim_reference is not an opaque " \
          "identifier and #{evidence} #{'row'.pluralize(evidence)} whose evidence_refs are not vault-token " \
          "entries; tokenise them before migrating (values are not shown)"
  end

  def count_where(where_sql)
    select_value("SELECT COUNT(*) FROM #{quote_table_name(FMAP_TABLE)} WHERE #{where_sql}").to_i
  end

  def claim_identifier_expression(column)
    "#{column} IS NULL OR #{column} ~ #{quote(VAULT_TOKEN)} OR #{column} ~ #{quote(ENGINE_CLAIM_IDENTIFIER)}"
  end

  # A JSON array whose every element is an object with exactly the keys
  # supports and ref, supports a caller kind, ref a string vault token.
  # Strict mode, with explicit type checks, so an array is never unwrapped
  # into a match (["aian_status"] is not "aian_status"). A key test uses
  # keyvalue(), because a missing key in strict mode is an error, which a
  # filter reads as unknown rather than as a refusal. CASE fixes the order:
  # the path runs only on an array, where $[*] cannot raise, and a
  # non-array is false, never NULL (a NULL CHECK passes).
  def evidence_refs_expression
    <<~SQL.squish
      CASE WHEN jsonb_typeof(evidence_refs) = 'array'
        THEN NOT jsonb_path_exists(evidence_refs, #{quote(evidence_refs_path)}::jsonpath)
        ELSE false END
    SQL
  end

  def evidence_refs_path
    kinds = CALLER_EVIDENCE_KINDS.map { |kind| "@.supports == #{kind.to_json}" }.join(" || ")
    <<~JSONPATH.squish
      strict $[*] ? (
        @.type() != "object"
        || exists(@.keyvalue() ? (@.key != "supports" && @.key != "ref"))
        || !exists(@.keyvalue() ? (@.key == "supports"))
        || !exists(@.keyvalue() ? (@.key == "ref"))
        || @.supports.type() != "string"
        || !(#{kinds})
        || @.ref.type() != "string"
        || !(@.ref like_regex #{VAULT_TOKEN.to_json})
      )
    JSONPATH
  end

  def activity_code_expression
    "current_activity_code IS NULL OR current_activity_code IN (#{ACTIVITY_CODES.map { |code| quote(code) }.join(', ')})"
  end

  def reviewer_identifier_expression
    "reviewer_identifier IS NULL OR reviewer_identifier ~ #{quote(PRACTITIONER_TOKEN)}"
  end

  def reviewer_pair_expression
    "(reviewer_identifier IS NOT NULL) = (current_activity_code IS NOT DISTINCT FROM #{quote(REVIEWER_CODE)})"
  end

  def quote(value)
    connection.quote(value)
  end

  def reset_column_caches!
    Corvid::FmapDetermination.reset_column_information if defined?(Corvid::FmapDetermination)
    Corvid::PrcReferral.reset_column_information if defined?(Corvid::PrcReferral)
  end
end
