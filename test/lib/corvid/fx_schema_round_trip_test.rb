# frozen_string_literal: true

require "test_helper"
require "stringio"

# Issue 1276: fx-backed functions/triggers must dump to and load from schema.rb.
class Corvid::FxSchemaRoundTripTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  SCHEMA_PATH = File.expand_path("../../dummy/db/schema.rb", __dir__)

  test "corvid gemspec declares fx 0.13.0" do
    spec = Gem::Specification.load(File.expand_path("../../../corvid.gemspec", __dir__))
    dep = spec.dependencies.find { |d| d.name == "fx" }
    assert dep, "corvid.gemspec must add dependency \"fx\", \"0.13.0\""
    assert_includes dep.requirement.to_s, "0.13.0"
  end

  test "create_function and create_trigger load into a fresh database" do
    base_config = ActiveRecord::Base.connection_db_config.configuration_hash
    maint_config = base_config.merge(database: "postgres")
    tag = SecureRandom.hex(4)
    fresh_db = "fx_spec_#{tag}"
    table = "fx_spec_evt_#{tag}"
    fn = "fx_spec_fn_#{tag}"
    tr = "fx_spec_tr_#{tag}"
    migration = Class.new(ActiveRecord::Migration[8.1]) do
      define_method(:up) do
        create_table table, force: true do |t|
          t.integer :n, null: false, default: 0
        end
        create_function fn, sql_definition: <<~SQL.squish
          CREATE OR REPLACE FUNCTION #{fn}() RETURNS trigger AS $$
          BEGIN NEW.n := OLD.n + 1; RETURN NEW; END; $$ LANGUAGE plpgsql;
        SQL
        create_trigger tr, on: table.to_sym, sql_definition: <<~SQL.squish
          CREATE TRIGGER #{tr} BEFORE UPDATE ON #{table}
          FOR EACH ROW EXECUTE FUNCTION #{fn}();
        SQL
      end
      define_method(:down) do
        drop_trigger tr, on: table.to_sym
        drop_function fn
        drop_table table
      end
    end.new

    dump = nil
    migrated = false
    begin
      migration.up
      migrated = true
      io = StringIO.new
      ActiveRecord::SchemaDumper.dump(ActiveRecord::Base.connection_pool, io)
      dump = io.string
      assert_match(/create_function\s+:?#{fn}/, dump)
      assert_match(/create_trigger\s+:?#{tr}/, dump)
      migration.down
      migrated = false
    ensure
      migration.down if migrated
    end

    fn_chunk = dump[/^\s*create_function\s+:?#{fn}\b.*?^\s*SQL\s*$/m]
    tr_chunk = dump[/^\s*create_trigger\s+:?#{tr}\b.*?^\s*SQL\s*$/m]
    assert fn_chunk, "schema dumper must emit create_function #{fn}"
    assert tr_chunk, "schema dumper must emit create_trigger #{tr}"

    saved_config = ActiveRecord::Base.connection_db_config
    begin
      ActiveRecord::Base.establish_connection(maint_config)
      ActiveRecord::Base.connection.execute("CREATE DATABASE #{fresh_db}")

      ActiveRecord::Base.establish_connection(base_config.merge(database: fresh_db))
      conn = ActiveRecord::Base.connection
      conn.execute("CREATE EXTENSION IF NOT EXISTS plpgsql")

      ActiveRecord::Schema[8.1].define(version: 0) do
        create_table table, force: true do |t|
          t.integer :n, null: false, default: 0
        end
        instance_eval(fn_chunk)
        instance_eval(tr_chunk)
      end

      assert_operator conn.select_value(<<~SQL.squish), :>, 0
        SELECT COUNT(*) FROM pg_trigger WHERE tgname = '#{tr}' AND NOT tgisinternal
      SQL
      conn.execute("INSERT INTO #{table} (n) VALUES (0)")
      row = conn.select_one("SELECT ctid, n FROM #{table} LIMIT 1")
      conn.execute("UPDATE #{table} SET n = n WHERE ctid = '#{row['ctid']}'::tid")
      assert_equal 1, conn.select_value("SELECT n FROM #{table} LIMIT 1").to_i
    ensure
      ActiveRecord::Base.remove_connection if ActiveRecord::Base.connected?
      ActiveRecord::Base.establish_connection(maint_config)
      ActiveRecord::Base.connection.execute(<<~SQL.squish)
        SELECT pg_terminate_backend(pid)
        FROM pg_stat_activity
        WHERE datname = '#{fresh_db}' AND pid <> pg_backend_pid()
      SQL
      ActiveRecord::Base.connection.execute("DROP DATABASE IF EXISTS #{fresh_db}")
      ActiveRecord::Base.remove_connection
      ActiveRecord::Base.establish_connection(saved_config)
    end
  end
end
