# frozen_string_literal: true

require "securerandom"
require "tmpdir"

# Compare PostgreSQL triggers and functions after full migration replay vs schema.rb load.
module FxSchemaParity
  module_function

  TRIGGER_SQL = <<~SQL.gsub(/\s+/, " ").strip
    SELECT
      ns.nspname AS schema_name,
      cls.relname AS table_name,
      trg.tgname AS trigger_name,
      pg_get_triggerdef(trg.oid) AS definition
    FROM pg_trigger trg
    INNER JOIN pg_class cls ON cls.oid = trg.tgrelid
    INNER JOIN pg_namespace ns ON ns.oid = cls.relnamespace
    WHERE NOT trg.tgisinternal
      AND ns.nspname <> 'information_schema'
      AND ns.nspname NOT LIKE 'pg\\_%%' ESCAPE '\\'
    ORDER BY 1, 2, 3
  SQL

  FUNCTION_SQL = <<~SQL.gsub(/\s+/, " ").strip
    SELECT
      ns.nspname AS schema_name,
      p.proname AS function_name,
      pg_get_function_identity_arguments(p.oid) AS identity_args,
      pg_get_functiondef(p.oid) AS definition
    FROM pg_proc p
    INNER JOIN pg_namespace ns ON ns.oid = p.pronamespace
    WHERE p.prokind <> 'a'
      AND ns.nspname <> 'information_schema'
      AND ns.nspname NOT LIKE 'pg\\_%%' ESCAPE '\\'
      AND NOT EXISTS (
        SELECT 1 FROM pg_depend d
        WHERE d.classid = 'pg_proc'::regclass
          AND d.objid = p.oid
          AND d.refclassid = 'pg_extension'::regclass
          AND d.deptype = 'e'
      )
    ORDER BY 1, 2, 3
  SQL

  def compare(migration_paths:, schema_path:)
    ActiveRecord::Migration.verbose = false
    errors = []
    with_scratch_pair do |migrated_db, schema_db, base_hash|
      replay_migrations!(base_hash.merge(database: migrated_db), migration_paths)
      load_schema!(base_hash.merge(database: schema_db), schema_path)

      mig_tr = nil
      mig_fn = nil
      with_temporary_connection(base_hash.merge(database: migrated_db)) do |conn|
        mig_tr = trigger_map(conn)
        mig_fn = function_map(conn)
      end

      sch_tr = nil
      sch_fn = nil
      with_temporary_connection(base_hash.merge(database: schema_db)) do |conn|
        sch_tr = trigger_map(conn)
        sch_fn = function_map(conn)
      end

      errors.concat(diff_triggers(mig_tr, sch_tr, label_a: "migrations", label_b: "schema.rb"))
      errors.concat(diff_functions(mig_fn, sch_fn, label_a: "migrations", label_b: "schema.rb"))
    end
    errors
  rescue StandardError => e
    [ "fx schema parity: #{e.class}: #{e.message}" ]
  end

  def trigger_map(conn)
    conn.select_all(TRIGGER_SQL).each_with_object({}) do |row, acc|
      key = [ row["schema_name"], row["table_name"], row["trigger_name"] ].join("\0")
      acc[key] = normalize_def(row["definition"])
    end
  end

  def function_map(conn)
    conn.select_all(FUNCTION_SQL).each_with_object({}) do |row, acc|
      key = [ row["schema_name"], row["function_name"], row["identity_args"] ].join("\0")
      acc[key] = normalize_def(row["definition"])
    end
  end

  def normalize_def(sql)
    sql.to_s.lines.map(&:strip).reject(&:empty?).join("\n")
  end

  def diff_triggers(left, right, label_a:, label_b:)
    diff_named_objects(left, right, label_a:, label_b:, kind: "trigger") { |key|
      parts = key.split("\0", 3)
      "#{parts[0]}.#{parts[1]}.#{parts[2]}"
    }
  end

  def diff_functions(left, right, label_a:, label_b:)
    diff_named_objects(left, right, label_a:, label_b:, kind: "function") { |key|
      parts = key.split("\0", 3)
      parts[2].to_s.empty? ? "#{parts[0]}.#{parts[1]}()" : "#{parts[0]}.#{parts[1]}(#{parts[2]})"
    }
  end

  def diff_named_objects(left, right, label_a:, label_b:, kind:)
    errors = []
    (left.keys | right.keys).sort.each do |key|
      a_def = left[key]
      b_def = right[key]
      name = yield(key)
      if a_def && !b_def
        errors << "#{kind} #{name} present after #{label_a} but missing after #{label_b}"
      elsif b_def && !a_def
        errors << "#{kind} #{name} present after #{label_b} but missing after #{label_a}"
      elsif a_def && b_def && a_def != b_def
        errors << "#{kind} #{name} definition differs (#{label_a} vs #{label_b}):\n" \
                  "  #{label_a}: #{a_def}\n" \
                  "  #{label_b}: #{b_def}"
      end
    end
    errors
  end

  def replay_migrations!(config_hash, migration_paths)
    paths = Array(migration_paths).map(&:to_s)
    with_temporary_connection(config_hash) do
      ActiveRecord::MigrationContext.new(paths).migrate
    end
  end

  def load_schema!(config_hash, schema_path)
    path = File.expand_path(schema_path)
    raise "schema file not found: #{path}" unless File.file?(path)

    with_temporary_connection(config_hash) do
      load path # rubocop:disable Security/Load
    end
  end

  def with_temporary_connection(config_hash)
    saved = ActiveRecord::Base.connection_db_config
    ActiveRecord::Base.establish_connection(config_hash)
    yield ActiveRecord::Base.connection
  ensure
    ActiveRecord::Base.remove_connection if ActiveRecord::Base.connected?
    ActiveRecord::Base.establish_connection(saved) if saved
  end

  def with_scratch_pair
    base_hash = ActiveRecord::Base.connection_db_config.configuration_hash.dup
    maint_hash = base_hash.merge(database: maintenance_database)
    tag = SecureRandom.hex(8)
    migrated_db = safe_db_name("corvid_fx_spec_m_#{tag}")
    schema_db = safe_db_name("corvid_fx_spec_s_#{tag}")
    created = []
    saved = ActiveRecord::Base.connection_db_config

    begin
      with_temporary_connection(maint_hash) do |conn|
        conn.execute("CREATE DATABASE #{quote_identifier(migrated_db)}")
        created << migrated_db
        conn.execute("CREATE DATABASE #{quote_identifier(schema_db)}")
        created << schema_db
      end

      yield migrated_db, schema_db, base_hash
    ensure
      with_temporary_connection(maint_hash) do
        drop_databases_on_connection(ActiveRecord::Base.connection, created)
      end
      ActiveRecord::Base.remove_connection if ActiveRecord::Base.connected?
      ActiveRecord::Base.establish_connection(saved) if saved
    end
  end

  def drop_databases_on_connection(conn, names)
    Array(names).reverse_each do |name|
      safe_db_name(name)
      conn.execute(<<~SQL.gsub(/\s+/, " ").strip)
        SELECT pg_terminate_backend(pid)
        FROM pg_stat_activity
        WHERE datname = #{conn.quote(name)} AND pid <> pg_backend_pid()
      SQL
      conn.execute("DROP DATABASE IF EXISTS #{quote_identifier(name)}")
    end
  rescue StandardError
    nil
  end

  def maintenance_database
    "postgres"
  end

  def safe_db_name(name)
    raise ArgumentError, "unsafe database name: #{name.inspect}" unless name.match?(/\Acorvid_fx_spec_[a-z0-9_]+\z/)

    name
  end

  def quote_identifier(name)
    safe_db_name(name)
    %("#{name}")
  end

  def run_cli!(argv)
    command = argv.first || "check"
    case command
    when "check"
      run_default_check!
    when "prove-missing-trigger"
      run_prove_missing_trigger!
    when "prove-stale-function"
      run_prove_stale_function!
    else
      abort "unknown fx_schema_parity command: #{command.inspect}"
    end
  end

  def run_default_check!
    repo = File.expand_path("../..", __dir__)
    paths = [ File.join(repo, "db/migrate") ]
    schema = File.join(repo, "test/dummy/db/schema.rb")
    emit_compare_result(compare(migration_paths: paths, schema_path: schema))
  end

  def run_prove_missing_trigger!
    Dir.mktmpdir("fx_spec_tr_") do |dir|
      write_migration(dir, "20200101000001_syn_fx_spec_missing_trigger.rb", <<~RUBY)
        class SynFxSpecMissingTrigger < ActiveRecord::Migration[8.1]
          def up
            create_table :syn_fx_spec_miss_tbl, force: true do |t|
              t.timestamps null: false
            end
            execute <<~SQL
              CREATE FUNCTION syn_fx_spec_miss_fn() RETURNS trigger AS $$
              BEGIN RETURN NEW; END;
              $$ LANGUAGE plpgsql;
              CREATE OR REPLACE TRIGGER syn_fx_spec_miss_tr
              BEFORE INSERT ON syn_fx_spec_miss_tbl
              FOR EACH ROW EXECUTE FUNCTION syn_fx_spec_miss_fn();
            SQL
          end

          def down
            execute "DROP TRIGGER IF EXISTS syn_fx_spec_miss_tr ON syn_fx_spec_miss_tbl"
            execute "DROP FUNCTION IF EXISTS syn_fx_spec_miss_fn()"
            drop_table :syn_fx_spec_miss_tbl
          end
        end
      RUBY
      schema = File.join(dir, "schema.rb")
      File.write(schema, <<~RUBY)
        ActiveRecord::Schema[8.1].define(version: 0) do
          create_table :syn_fx_spec_miss_tbl, force: true do |t|
            t.timestamps null: false
          end
          execute <<~SQL
            CREATE FUNCTION syn_fx_spec_miss_fn() RETURNS trigger AS $$
            BEGIN RETURN NEW; END;
            $$ LANGUAGE plpgsql;
          SQL
        end
      RUBY
      errors = compare(migration_paths: [ dir ], schema_path: schema)
      abort "expected missing-trigger failure, parity succeeded" if errors.empty?

      emit_compare_result(errors)
    end
  end

  def run_prove_stale_function!
    Dir.mktmpdir("fx_spec_fn_") do |dir|
      write_migration(dir, "20200101000002_syn_fx_spec_stale_function.rb", <<~RUBY)
        class SynFxSpecStaleFunction < ActiveRecord::Migration[8.1]
          def up
            execute <<~SQL
              CREATE OR REPLACE FUNCTION syn_fx_spec_stale_fn() RETURNS integer AS $$
              SELECT 42;
              $$ LANGUAGE sql;
            SQL
          end

          def down
            execute "DROP FUNCTION IF EXISTS syn_fx_spec_stale_fn()"
          end
        end
      RUBY
      schema = File.join(dir, "schema.rb")
      File.write(schema, <<~RUBY)
        ActiveRecord::Schema[8.1].define(version: 0) do
          execute <<~SQL
            CREATE OR REPLACE FUNCTION syn_fx_spec_stale_fn() RETURNS integer AS $$
            SELECT 99;
            $$ LANGUAGE sql;
          SQL
        end
      RUBY
      errors = compare(migration_paths: [ dir ], schema_path: schema)
      abort "expected stale-function failure, parity succeeded" if errors.empty?

      emit_compare_result(errors)
    end
  end

  def write_migration(dir, filename, body)
    File.write(File.join(dir, filename), body)
  end

  def emit_compare_result(errors)
    if errors.empty?
      puts "fx schema parity: ok"
      exit 0
    end
    $stderr.puts "fx schema parity failed:"
    errors.each { |line| $stderr.puts "  #{line}" }
    exit 1
  end
end

if $PROGRAM_NAME == __FILE__
  ENV["RAILS_ENV"] ||= "test"
  require_relative "../dummy/config/environment"
  FxSchemaParity.run_cli!(ARGV)
end
