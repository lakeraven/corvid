# frozen_string_literal: true

require "test_helper"
require_relative "../../support/opaque_token_samples"

module Corvid
  # Migration spec for ReplaceFreeTextColumnsWithTokens (#705).
  #
  # Owner decisions on the issue: the migration aborts when an existing
  # claim_reference or evidence ref is not token-shaped and reports counts
  # only, so an operator tokenises those rows first; nothing is copied forward
  # as free text. Existing current_activity text is dropped, never parsed into
  # an identifier.
  #
  # Legacy rows are written with raw SQL: the models describe the new schema,
  # not the one being migrated from.
  class ReplaceFreeTextColumnsWithTokensMigrationTest < ActiveSupport::TestCase
    S = OpaqueTokenSamples
    TENANT = "tnt_free_text_migration"

    FMAP_TABLE = "corvid_fmap_determinations"
    REFERRAL_TABLE = "corvid_prc_referrals"

    NEW_CHECKS = {
      FMAP_TABLE => %w[
        corvid_fmap_determinations_claim_identifier_check
        corvid_fmap_determinations_evidence_refs_check
      ],
      REFERRAL_TABLE => %w[
        corvid_prc_referrals_current_activity_code_check
        corvid_prc_referrals_reviewer_identifier_check
        corvid_prc_referrals_reviewer_activity_pair_check
      ]
    }.freeze

    FREE_TEXT_CLAIMS = [ "SYNTHETIC CLAIM 001", "SYNTHETIC CLAIM 002" ].freeze
    FREE_TEXT_EVIDENCE = [ "SYNTHETIC EVIDENCE 001", "SYNTHETIC EVIDENCE 002", "SYNTHETIC EVIDENCE 003" ].freeze

    teardown do
      restore_up_state!
    end

    test "the migration runs inside a DDL transaction" do
      migration = require_migration!
      refute migration.class.disable_ddl_transaction,
             "a refused migration must roll back whole, so it must not disable the DDL transaction"
    end

    test "migrate up aborts on free-text claim references and evidence refs, reporting counts only" do
      migration = require_migration!
      claim_ids = Array.new(2) { create_fmap_determination! }
      evidence_ids = Array.new(3) { create_fmap_determination! }
      clean_id = create_fmap_determination!
      migrate!(migration, :down)

      claim_ids.zip(FREE_TEXT_CLAIMS).each { |id, text| set_legacy_claim_reference(id, text) }
      evidence_ids.zip(FREE_TEXT_EVIDENCE).each { |id, text| set_evidence_refs(id, [ evidence(text) ]) }
      set_legacy_claim_reference(clean_id, S::ENGINE_CLAIM_IDENTIFIER)
      set_evidence_refs(clean_id, [ evidence(S::EVIDENCE_TOKEN) ])

      error = assert_raises(StandardError) { migrate!(migration, :up) }

      message = error.message
      assert_match(/claim_reference/, message)
      assert_match(/evidence_refs/, message)
      assert_match(/\b2\b/, message, "expected the count of non-token claim references")
      assert_match(/\b3\b/, message, "expected the count of non-token evidence refs")
      (FREE_TEXT_CLAIMS + FREE_TEXT_EVIDENCE).each do |text|
        refute_includes message, text, "the abort message must never carry a stored value"
        refute_includes error.cause.message, text if error.cause
      end
      refute_includes message, "SYNTHETIC"
      refute_includes message, S::ENGINE_CLAIM_IDENTIFIER
      refute_includes message, S::EVIDENCE_TOKEN

      assert_legacy_schema
      claim_ids.zip(FREE_TEXT_CLAIMS).each do |id, text|
        assert_equal text, legacy_claim_reference(id), "an aborted migration must leave the rows as they were"
      end
      evidence_ids.zip(FREE_TEXT_EVIDENCE).each do |id, text|
        assert_equal [ evidence(text) ], evidence_refs(id)
      end
    end

    test "migrate up aborts on a free-text claim reference alone" do
      migration = require_migration!
      id = create_fmap_determination!
      migrate!(migration, :down)
      set_legacy_claim_reference(id, "clm_example_1")

      error = assert_raises(StandardError) { migrate!(migration, :up) }

      assert_match(/claim_reference/, error.message)
      assert_match(/\b1\b/, error.message)
      refute_includes error.message, "clm_example_1"
      assert_legacy_schema
      assert_equal "clm_example_1", legacy_claim_reference(id)
    end

    test "migrate up aborts on a blank claim reference rather than storing it as NULL" do
      migration = require_migration!
      id = create_fmap_determination!
      migrate!(migration, :down)
      set_legacy_claim_reference(id, "")

      error = assert_raises(StandardError) { migrate!(migration, :up) }

      assert_match(/claim_reference/, error.message)
      assert_legacy_schema
      assert_equal "", legacy_claim_reference(id)
    end

    test "migrate up aborts on a malformed evidence entry alone" do
      migration = require_migration!
      malformed = [
        [ evidence("attestation:tok_example_aian") ],
        [ evidence(S::EVIDENCE_TOKEN), evidence(S::EVIDENCE_TOKEN.downcase) ],
        [ evidence(S::EVIDENCE_TOKEN).merge("note" => "SYNTHETIC NOTE 001") ],
        [ { "supports" => "aian_status", "ref" => 123_456 } ],
        [ "SYNTHETIC EVIDENCE 001" ]
      ]
      ids = malformed.map { create_fmap_determination! }
      migrate!(migration, :down)

      malformed.each_with_index do |refs, index|
        ids.each { |id| set_evidence_refs(id, []) }
        set_evidence_refs(ids[index], refs)

        error = assert_raises(StandardError, "expected evidence case #{index} to abort the migration") do
          migrate!(migration, :up)
        end

        assert_match(/evidence_refs/, error.message)
        assert_match(/\b1\b/, error.message)
        [ "tok_example_aian", S::EVIDENCE_TOKEN.downcase, "SYNTHETIC", "123456" ].each do |fragment|
          refute_includes error.message, fragment
        end
        assert_legacy_schema
        assert_equal refs, evidence_refs(ids[index])
      end
    end

    test "migrate up carries token-shaped claim references and evidence refs forward unchanged" do
      migration = require_migration!
      engine_id = create_fmap_determination!
      vault_id = create_fmap_determination!
      unclaimed_id = create_fmap_determination!
      migrate!(migration, :down)

      set_legacy_claim_reference(engine_id, S::ENGINE_CLAIM_IDENTIFIER)
      set_evidence_refs(engine_id, [ evidence(S::EVIDENCE_TOKEN), evidence(S::OTHER_EVIDENCE_TOKEN) ])
      set_legacy_claim_reference(vault_id, S::VAULT_CLAIM_TOKEN)
      set_evidence_refs(vault_id, [ evidence(S::EVIDENCE_TOKEN) ])

      migrate!(migration, :up)

      assert_new_schema
      assert_equal S::ENGINE_CLAIM_IDENTIFIER, claim_identifier(engine_id)
      assert_equal [ evidence(S::EVIDENCE_TOKEN), evidence(S::OTHER_EVIDENCE_TOKEN) ], evidence_refs(engine_id)
      assert_equal S::VAULT_CLAIM_TOKEN, claim_identifier(vault_id)
      assert_equal [ evidence(S::EVIDENCE_TOKEN) ], evidence_refs(vault_id)
      assert_nil claim_identifier(unclaimed_id)
      assert_equal [], evidence_refs(unclaimed_id)
    end

    test "migrate up drops every current_activity value and never parses a reviewer out of it" do
      migration = require_migration!
      legacy_texts = [
        "Submitted via FHIR PAS",
        "Assigned to reviewer 456",
        "Assigned to reviewer #{S::PRACTITIONER_TOKEN}",
        "assigned_to_reviewer",
        "submitted_via_fhir_pas",
        "SYNTHETIC ACTIVITY 001",
        nil
      ]
      ids = legacy_texts.map { create_prc_referral! }
      migrate!(migration, :down)
      ids.zip(legacy_texts).each { |id, text| set_legacy_current_activity(id, text) }

      migrate!(migration, :up)

      assert_new_schema
      ids.zip(legacy_texts).each do |id, text|
        row = referral_row(id)
        assert_nil row["current_activity_code"], "expected #{text.inspect} to be dropped, not mapped to a code"
        assert_nil row["reviewer_identifier"], "expected no reviewer to be parsed out of #{text.inspect}"
        refute row.key?("current_activity")
      end
    end

    test "migrate down restores claim_reference with its values and an empty current_activity column" do
      migration = require_migration!
      claimed_id = create_fmap_determination!
      unclaimed_id = create_fmap_determination!
      set_claim_identifier(claimed_id, S::ENGINE_CLAIM_IDENTIFIER)
      set_evidence_refs(claimed_id, [ evidence(S::EVIDENCE_TOKEN) ])
      assigned_id = create_prc_referral!
      submitted_id = create_prc_referral!
      connection.execute(<<~SQL.squish)
        UPDATE #{REFERRAL_TABLE}
        SET current_activity_code = 'assigned_to_reviewer', reviewer_identifier = #{connection.quote(S::PRACTITIONER_TOKEN)}
        WHERE id = #{assigned_id}
      SQL
      connection.execute(
        "UPDATE #{REFERRAL_TABLE} SET current_activity_code = 'submitted_via_fhir_pas' WHERE id = #{submitted_id}"
      )

      migrate!(migration, :down)

      assert_legacy_schema
      assert_equal S::ENGINE_CLAIM_IDENTIFIER, legacy_claim_reference(claimed_id)
      assert_nil legacy_claim_reference(unclaimed_id)
      assert_equal [ evidence(S::EVIDENCE_TOKEN) ], evidence_refs(claimed_id)

      claim_column = connection.columns(FMAP_TABLE).find { |column| column.name == "claim_reference" }
      assert_equal :string, claim_column.type
      assert claim_column.null

      activity_column = connection.columns(REFERRAL_TABLE).find { |column| column.name == "current_activity" }
      assert_equal :string, activity_column.type
      assert activity_column.null
      [ assigned_id, submitted_id ].each do |id|
        assert_nil referral_row(id)["current_activity"], "down must not write display text back into the column"
      end
    end

    test "migrate down removes the new CHECKs and a down/up replay puts them back" do
      migration = require_migration!
      assert_new_schema

      migrate!(migration, :down)

      assert_legacy_schema
      determination_id = create_legacy_fmap_determination!
      set_legacy_claim_reference(determination_id, "SYNTHETIC CLAIM 001")
      set_evidence_refs(determination_id, [ evidence("SYNTHETIC EVIDENCE 001") ])
      referral_id = create_prc_referral!
      set_legacy_current_activity(referral_id, "Assigned to reviewer 456")
      connection.execute("DELETE FROM #{FMAP_TABLE} WHERE id = #{determination_id}")

      migrate!(migration, :up)

      assert_new_schema
      determination_id = create_fmap_determination!
      assert_check_violation { set_claim_identifier(determination_id, "SYNTHETIC CLAIM 001") }
      assert_check_violation { set_evidence_refs(determination_id, [ evidence("SYNTHETIC EVIDENCE 001") ]) }
      assert_check_violation do
        connection.execute(
          "UPDATE #{REFERRAL_TABLE} SET current_activity_code = 'Assigned to reviewer 456' WHERE id = #{referral_id}"
        )
      end
      assert_check_violation do
        connection.execute(
          "UPDATE #{REFERRAL_TABLE} SET reviewer_identifier = #{connection.quote(S::PRACTITIONER_TOKEN)} " \
          "WHERE id = #{referral_id}"
        )
      end
      assert_check_violation do
        connection.execute(<<~SQL.squish)
          UPDATE #{REFERRAL_TABLE}
          SET current_activity_code = 'assigned_to_reviewer', reviewer_identifier = '456'
          WHERE id = #{referral_id}
        SQL
      end

      migrate!(migration, :down)
      migrate!(migration, :up)
      assert_new_schema
    end

    private

    def migration_paths
      Dir[
        Rails.root.join("db/migrate/*_replace_free_text_columns_with_tokens.rb").to_s,
        Corvid::Engine.root.join("db/migrate/*_replace_free_text_columns_with_tokens.rb").to_s
      ]
    end

    def require_migration!
      paths = migration_paths
      flunk "expected migration file matching *_replace_free_text_columns_with_tokens.rb" if paths.empty?

      require paths.first unless defined?(::ReplaceFreeTextColumnsWithTokens)
      ::ReplaceFreeTextColumnsWithTokens.new
    end

    # Runs the migration the way the migrator does: inside a transaction, so
    # an abort rolls back whole and leaves the connection usable.
    def migrate!(migration, direction)
      ActiveRecord::Base.transaction(requires_new: true) do
        ActiveRecord::Migration.suppress_messages { migration.migrate(direction) }
      end
    ensure
      reset_column_information
    end

    # Leave the schema as it was found: remove this test's rows, which may
    # hold legacy free text, then migrate back up if a test ended on the
    # legacy schema.
    def restore_up_state!
      return if migration_paths.empty? || !defined?(::ReplaceFreeTextColumnsWithTokens)

      connection.execute("DELETE FROM #{FMAP_TABLE} WHERE tenant_identifier = #{connection.quote(TENANT)}")
      connection.execute("DELETE FROM #{REFERRAL_TABLE} WHERE tenant_identifier = #{connection.quote(TENANT)}")
      migrate!(::ReplaceFreeTextColumnsWithTokens.new, :up) if column?(FMAP_TABLE, "claim_reference")
    ensure
      reset_column_information
    end

    def reset_column_information
      connection.schema_cache.clear!
      [ Case, PrcReferral, FmapDetermination, FmapRule ].each(&:reset_column_information)
    end

    def connection
      ActiveRecord::Base.connection
    end

    def column?(table, name)
      connection.columns(table).any? { |column| column.name == name }
    end

    def check_constraint_exists?(table, name)
      sql = <<~SQL.squish
        SELECT 1
        FROM pg_constraint c
        INNER JOIN pg_class t ON c.conrelid = t.oid
        WHERE t.relname = #{connection.quote(table)}
          AND c.conname = #{connection.quote(name)}
          AND c.contype = 'c'
        LIMIT 1
      SQL
      connection.select_value(sql).present?
    end

    def assert_legacy_schema
      assert column?(FMAP_TABLE, "claim_reference"), "expected the legacy claim_reference column"
      refute column?(FMAP_TABLE, "claim_identifier")
      assert column?(REFERRAL_TABLE, "current_activity"), "expected the legacy current_activity column"
      refute column?(REFERRAL_TABLE, "current_activity_code")
      refute column?(REFERRAL_TABLE, "reviewer_identifier")
      NEW_CHECKS.each do |table, names|
        names.each { |name| refute check_constraint_exists?(table, name), "expected no #{name} on the legacy schema" }
      end
    end

    def assert_new_schema
      assert column?(FMAP_TABLE, "claim_identifier"), "expected the claim_identifier column"
      refute column?(FMAP_TABLE, "claim_reference")
      assert column?(REFERRAL_TABLE, "current_activity_code"), "expected the current_activity_code column"
      assert column?(REFERRAL_TABLE, "reviewer_identifier"), "expected the reviewer_identifier column"
      refute column?(REFERRAL_TABLE, "current_activity")
      NEW_CHECKS.each do |table, names|
        names.each { |name| assert check_constraint_exists?(table, name), "expected #{name}" }
      end
    end

    def assert_check_violation(&block)
      error = assert_raises(ActiveRecord::StatementInvalid) do
        ActiveRecord::Base.transaction(requires_new: true, &block)
      end
      message = error.cause&.message || error.message
      assert message.match?(/check constraint/i), "expected a CHECK violation, got: #{error.class}"
    end

    def evidence(ref)
      { "supports" => "aian_status", "ref" => ref }
    end

    # Rows are created through the models on the new schema and read or
    # rewritten with SQL afterwards. Returns the id.
    def create_fmap_determination!
      with_tenant(TENANT) do
        FmapDetermination.create!(
          encounter_identifier: "enc_ftm_#{SecureRandom.hex(4)}",
          date_of_service: Date.new(2022, 6, 1),
          jurisdiction: "XA",
          category: "undetermined",
          determination_reason: FmapClassificationService::NO_RULES_IN_FORCE,
          determined_at: Time.current
        ).id
      end
    end

    # On the legacy schema the model's validations name columns that are not
    # there, so the row is inserted directly.
    def create_legacy_fmap_determination!
      now = connection.quote(Time.current)
      connection.select_value(<<~SQL.squish)
        INSERT INTO #{FMAP_TABLE}
          (tenant_identifier, encounter_identifier, date_of_service, jurisdiction, category,
           determination_reason, determined_at, created_at, updated_at)
        VALUES
          (#{connection.quote(TENANT)}, #{connection.quote("enc_ftm_#{SecureRandom.hex(4)}")}, '2022-06-01', 'XA',
           'undetermined', 'no_rules_in_force', #{now}, #{now}, #{now})
        RETURNING id
      SQL
    end

    def create_prc_referral!
      with_tenant(TENANT) do
        kase = Case.create!(patient_identifier: "pt_ftm_#{SecureRandom.hex(3)}", facility_identifier: "fac_ftm")
        PrcReferral.create!(
          case: kase,
          referral_identifier: "rf_ftm_#{SecureRandom.hex(4)}",
          facility_identifier: "fac_ftm"
        ).id
      end
    end

    def set_legacy_claim_reference(id, value)
      connection.execute("UPDATE #{FMAP_TABLE} SET claim_reference = #{connection.quote(value)} WHERE id = #{id}")
    end

    def set_claim_identifier(id, value)
      connection.execute("UPDATE #{FMAP_TABLE} SET claim_identifier = #{connection.quote(value)} WHERE id = #{id}")
    end

    def set_evidence_refs(id, refs)
      connection.execute(
        "UPDATE #{FMAP_TABLE} SET evidence_refs = #{connection.quote(JSON.generate(refs))}::jsonb WHERE id = #{id}"
      )
    end

    def set_legacy_current_activity(id, value)
      connection.execute("UPDATE #{REFERRAL_TABLE} SET current_activity = #{connection.quote(value)} WHERE id = #{id}")
    end

    def legacy_claim_reference(id)
      connection.select_value("SELECT claim_reference FROM #{FMAP_TABLE} WHERE id = #{id}")
    end

    def claim_identifier(id)
      connection.select_value("SELECT claim_identifier FROM #{FMAP_TABLE} WHERE id = #{id}")
    end

    def evidence_refs(id)
      JSON.parse(connection.select_value("SELECT evidence_refs::text FROM #{FMAP_TABLE} WHERE id = #{id}"))
    end

    def referral_row(id)
      connection.select_one("SELECT * FROM #{REFERRAL_TABLE} WHERE id = #{id}")
    end
  end
end
