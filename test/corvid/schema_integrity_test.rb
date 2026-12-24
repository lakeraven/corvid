# frozen_string_literal: true

require "minitest/autorun"
require_relative "fx_schema_declarations"

# Guards the dummy app's checked-in schema.rb against silent corruption.
#
# Why this matters: on a fresh database `rails db:migrate` does NOT run the
# migrations. ActiveRecord::Tasks::DatabaseTasks#initialize_database sees an
# uninitialized database, loads db/schema.rb, and stamps every version at or
# below the file's `define(version:)` into schema_migrations. Only migrations
# newer than that version are then executed. CI builds its test database
# exactly that way, so schema.rb -- not db/migrate -- is what CI actually runs.
#
# The consequence is that a table which goes missing from schema.rb is never
# created in CI, and the matching migration is never re-run to fix it: its
# timestamp sits below the recorded version, so it is not "pending". Boot then
# dies in maintain_test_schema with PG::UndefinedTable when the model loads its
# columns -- a failure a long way from its cause.
#
# That is not hypothetical. json 3.x dropped positional-Hash parser options,
# which broke ActiveSupport::JSON.decode and therefore the schema dumper's
# rendering of jsonb column defaults. `db:migrate` auto-invokes `db:_dump`, so
# anyone who ran migrations with json 3.x installed silently rewrote the
# corvid_prc_eligibility_decisions table into a "Could not dump table" comment.
#
# These assertions are pure text checks: no Rails boot and no database, so they
# still report the real problem when the app itself can no longer boot.
class SchemaIntegrityTest < Minitest::Test
  ENGINE_ROOT = File.expand_path("../..", __dir__)
  SCHEMA_PATH = File.join(ENGINE_ROOT, "test/dummy/db/schema.rb")
  MIGRATION_GLOB = File.join(ENGINE_ROOT, "db/migrate/*.rb")

  def wrap_migration(body)
    inner = body.strip.lines.map { |l| l.empty? ? l : "  #{l}" }.join
    <<~RUBY
      class SynFxSpecMig < ActiveRecord::Migration[8.1]
      #{inner}
      end
    RUBY
  end

  def schema
    @schema ||= File.read(SCHEMA_PATH)
  end

  # The dumper swallows per-table exceptions and leaves a comment in place of
  # the table, so a broken dump looks like a plausible file. Catch the marker.
  def test_schema_has_no_failed_table_dumps
    failures = schema.scan(/^#\s*Could not dump table "([^"]+)".*$/).flatten

    assert_empty failures,
      "test/dummy/db/schema.rb contains failed table dumps for " \
      "#{failures.join(', ')}. The schema dumper raised while writing these " \
      "tables, so they are absent from the schema CI loads and every test " \
      "run will die at boot with PG::UndefinedTable. Do not commit this file: " \
      "fix the dumper error first (a jsonb default plus an incompatible json " \
      "gem is the known cause), then regenerate with `rails db:migrate`."
  end

  # Every table a migration creates has to survive into schema.rb, because a
  # migration older than the recorded schema version will never be replayed.
  def test_every_migrated_table_is_present_in_schema
    dumped = schema.scan(/^\s*create_table "([^"]+)"/).flatten

    missing = Dir[MIGRATION_GLOB].sort.flat_map { |path|
      File.read(path).scan(/^\s*create_table[( ]+[:"']([a-z0-9_]+)/).flatten
    }.uniq.reject { |table| dumped.include?(table) }

    assert_empty missing,
      "db/migrate creates #{missing.join(', ')} but test/dummy/db/schema.rb " \
      "does not define #{missing.one? ? 'it' : 'them'}. On a fresh database " \
      "db:migrate loads schema.rb and stamps the recorded version, so these " \
      "migrations will never run and the tables will never exist in CI. " \
      "Regenerate schema.rb from a full migration run."
  end

  def test_every_migrated_fx_object_is_present_in_schema
    sources = Dir[MIGRATION_GLOB].sort.map { |path| File.read(path) }
    missing = FxSchemaDeclarations.missing_fx_in_schema(sources, schema)

    assert_empty missing,
      "db/migrate declares functions/triggers #{missing.join(', ')} missing from " \
      "test/dummy/db/schema.rb. CI loads schema.rb only; undeclared triggers never " \
      "exist in the test database."
  end

  def test_fx_checker_reports_missing_trigger
    miss = FxSchemaDeclarations.missing_fx_in_schema(
      [ wrap_migration("def change\n  create_trigger :syn_alpha_tr, on: :syn_tbl\nend") ],
      ""
    )
    assert_equal %w[syn_alpha_tr], miss
  end

  def test_fx_checker_reports_missing_function
    miss = FxSchemaDeclarations.missing_fx_in_schema(
      [ wrap_migration('def change
  create_function("syn_beta_fn", sql_definition: "CREATE FUNCTION syn_beta_fn()")
end') ],
      ""
    )
    assert_equal %w[syn_beta_fn], miss
  end

  def test_fx_checker_skips_present_objects
    mig = wrap_migration("def change\n  create_function :syn_gamma_fn\n  create_trigger(:syn_gamma_tr)\nend")
    sch = "create_function :syn_gamma_fn\ncreate_trigger :syn_gamma_tr"
    assert_empty FxSchemaDeclarations.missing_fx_in_schema([ mig ], sch)
  end

  def test_drop_trigger_in_change_removes_requirement
    one = wrap_migration("def change\n  create_trigger :syn_delta_tr\nend")
    two = wrap_migration("def change\n  drop_trigger(\"syn_delta_tr\")\nend")
    assert_empty FxSchemaDeclarations.missing_fx_in_schema([ one, two ], "")
  end

  def test_name_forms_are_recognized
    mig = wrap_migration("def change\n  create_function(:syn_kappa_fn)\n  create_trigger :syn_lambda_tr\nend")
    sch = "create_function :syn_kappa_fn\ncreate_trigger :syn_lambda_tr"
    miss = FxSchemaDeclarations.missing_fx_in_schema([ mig ], sch)
    assert_empty miss, "expected both names recognized, got missing: #{miss.inspect}"
  end

  def test_drop_trigger_in_down_does_not_remove_requirement
    mig = wrap_migration(<<~RUBY)
      def up
        create_trigger :syn_eps_tr
      end
      def down
        drop_trigger :syn_eps_tr
      end
    RUBY
    assert_equal %w[syn_eps_tr], FxSchemaDeclarations.missing_fx_in_schema([ mig ], "")
  end

  def test_commented_declarations_are_ignored
    mig = wrap_migration("def change\n  # create_trigger :syn_zeta_tr\nend")
    assert_empty FxSchemaDeclarations.missing_fx_in_schema([ mig ], "")
  end

  def test_drop_in_down_does_not_cancel_requirement_from_up
    mig = wrap_migration(<<~RUBY)
      def up
        create_trigger :syn_eta_tr
      end
      def down
        drop_trigger :syn_eta_tr
      end
    RUBY
    assert_equal %w[syn_eta_tr], FxSchemaDeclarations.missing_fx_in_schema([ mig ], "")
  end

  def test_drop_then_create_in_same_method_still_requires
    mig = wrap_migration(<<~RUBY)
      def change
        drop_trigger :syn_theta_tr
        create_trigger :syn_theta_tr, on: :syn_tbl
      end
    RUBY
    assert_equal %w[syn_theta_tr], FxSchemaDeclarations.missing_fx_in_schema([ mig ], "")
  end

  def test_drop_function_in_later_migration_removes_requirement
    one = wrap_migration("def change\n  create_function :syn_iota_fn\nend")
    two = wrap_migration("def change\n  drop_function :syn_iota_fn\nend")
    assert_empty FxSchemaDeclarations.missing_fx_in_schema([ one, two ], "")
  end

  def test_function_and_trigger_same_name_tracked_separately
    mig = wrap_migration(<<~RUBY)
      def change
        create_function :syn_omicron_nm
        create_trigger :syn_omicron_nm, on: :syn_tbl
      end
    RUBY
    sch = "create_function :syn_omicron_nm"
    assert_equal %w[syn_omicron_nm], FxSchemaDeclarations.missing_fx_in_schema([ mig ], sch)
  end

  def test_interpolation_in_string_not_stripped_as_comment
    mig = wrap_migration(<<~RUBY)
      def change
        lbl = "syn_#{0}_pi_tr"
        create_trigger :syn_pi_tr, sql_definition: "CREATE TRIGGER syn_pi_tr"
      end
    RUBY
    assert_equal %w[syn_pi_tr], FxSchemaDeclarations.missing_fx_in_schema([ mig ], "")
  end

  def test_redrop_then_recreate_across_migrations
    a = wrap_migration("def change\n  create_trigger :syn_rho_tr\nend")
    b = wrap_migration("def change\n  drop_trigger :syn_rho_tr\nend")
    c = wrap_migration("def change\n  create_trigger :syn_rho_tr, on: :syn_tbl\nend")
    assert_equal %w[syn_rho_tr], FxSchemaDeclarations.missing_fx_in_schema([ a, b, c ], "")
  end

  def test_fx_checker_finds_trigger_in_private_helper
    mig = wrap_migration(<<~RUBY)
      def change
        install_trigger
      end

      private

      def install_trigger
        create_trigger :syn_helper_tr, on: :syn_tbl
      end
    RUBY
    assert_equal %w[syn_helper_tr], FxSchemaDeclarations.missing_fx_in_schema([ mig ], "")
  end

  def test_fx_checker_finds_trigger_in_self_up
    mig = wrap_migration(<<~RUBY)
      def self.up
        create_trigger :syn_self_up_tr, on: :syn_tbl
      end

      def self.down
        drop_trigger :syn_self_up_tr
      end
    RUBY
    assert_equal %w[syn_self_up_tr], FxSchemaDeclarations.missing_fx_in_schema([ mig ], "")
  end

  def test_drop_trigger_in_dir_down_does_not_remove_requirement
    mig = wrap_migration(<<~RUBY)
      def change
        reversible do |dir|
          dir.up do
            create_trigger :syn_phi_tr, on: :syn_tbl
          end
          dir.down do
            drop_trigger :syn_phi_tr
          end
        end
      end
    RUBY
    assert_equal %w[syn_phi_tr], FxSchemaDeclarations.missing_fx_in_schema([ mig ], "")
  end
end
