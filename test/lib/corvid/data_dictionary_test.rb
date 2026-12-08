# frozen_string_literal: true

require "test_helper"
require "yaml"

# corvid#977: generated data dictionary, built mechanically from the schema
# plus one descriptions file.
class Corvid::DataDictionaryTest < ActiveSupport::TestCase
  DD = Corvid::DataDictionary

  setup do
    @connection = ActiveRecord::Base.connection
  end

  # Every corvid table/column described with a synthetic line. Free-text-named
  # value columns carry a synthetic ADR 0003 exception so the hash is clean.
  def full_descriptions
    @connection.tables.grep(/\Acorvid_/).sort.to_h do |table|
      columns = @connection.columns(table).to_h do |col|
        entry =
          if DD::FORBIDDEN_FREE_TEXT_NAMES.include?(col.name)
            { "description" => "Synthetic description.", "adr_0003_exception" => "Synthetic reason." }
          else
            "Synthetic description."
          end
        [ col.name, entry ]
      end
      [ table, { "description" => "Synthetic table.", "columns" => columns } ]
    end
  end

  def dictionary(descriptions = full_descriptions)
    DD.new(connection: @connection, descriptions: descriptions)
  end

  def set_column(descriptions, table, column, entry)
    descriptions[table]["columns"][column] = entry
    descriptions
  end

  # --- constants ---

  test "constants match the contract" do
    assert_equal %w[name notes reason rationale narrative], DD::FORBIDDEN_FREE_TEXT_NAMES
    assert_equal "bundle exec rake data_dictionary:generate", DD::REGENERATE_COMMAND
    assert DD::DESCRIPTIONS_PATH.to_s.end_with?("db/data_dictionary.yml")
    assert DD::OUTPUT_PATH.to_s.end_with?("docs/data-dictionary.md")
  end

  # --- marking ---

  test "a *_token column is marked token" do
    assert_equal :token, dictionary.marking("corvid_cases", "notes_token")
  end

  test "id, *_id, *_identifier and foreign key columns are marked identifier" do
    d = dictionary
    assert_equal :identifier, d.marking("corvid_cases", "id")
    assert_equal :identifier, d.marking("corvid_cases", "care_team_id")
    assert_equal :identifier, d.marking("corvid_cases", "patient_identifier")
    assert_equal :identifier, d.marking("corvid_care_team_members", "care_team_id")
  end

  test "code: true marks a plain column code" do
    descriptions = set_column(full_descriptions, "corvid_cases", "status",
                              { "description" => "Workflow state.", "code" => true })
    assert_equal :code, dictionary(descriptions).marking("corvid_cases", "status")
  end

  test "any other column is marked value" do
    assert_equal :value, dictionary.marking("corvid_cases", "status")
    assert_equal :value, dictionary.marking("corvid_cases", "created_at")
  end

  test "code: true on a token column cannot re-mark it" do
    descriptions = set_column(full_descriptions, "corvid_cases", "notes_token",
                              { "description" => "Synthetic.", "code" => true })
    d = dictionary(descriptions)
    assert_equal :token, d.marking("corvid_cases", "notes_token")
    assert_includes d.errors, "corvid_cases.notes_token cannot be marked code"
  end

  test "code: true on an identifier column yields the cannot be marked code error" do
    descriptions = set_column(full_descriptions, "corvid_cases", "patient_identifier",
                              { "description" => "Synthetic.", "code" => true })
    assert_includes dictionary(descriptions).errors, "corvid_cases.patient_identifier cannot be marked code"
  end

  # --- errors ---

  test "a complete descriptions hash has no errors" do
    assert_equal [], dictionary.errors
  end

  test "an undocumented column fails naming table.column" do
    descriptions = full_descriptions
    descriptions["corvid_cases"]["columns"].delete("status")
    assert_includes dictionary(descriptions).errors, "corvid_cases.status has no description"
  end

  test "a blank column description counts as undocumented" do
    descriptions = set_column(full_descriptions, "corvid_cases", "status", "   ")
    assert_includes dictionary(descriptions).errors, "corvid_cases.status has no description"
    descriptions = set_column(full_descriptions, "corvid_cases", "status", { "description" => "" })
    assert_includes dictionary(descriptions).errors, "corvid_cases.status has no description"
  end

  test "an undocumented table fails naming the table" do
    descriptions = full_descriptions
    descriptions.delete("corvid_cases")
    assert_includes dictionary(descriptions).errors, "corvid_cases has no description"
  end

  test "a described column absent from the schema fails" do
    descriptions = set_column(full_descriptions, "corvid_cases", "ghost_column", "Synthetic.")
    assert_includes dictionary(descriptions).errors, "corvid_cases.ghost_column is described but not in the schema"
  end

  test "a described table absent from the schema fails" do
    descriptions = full_descriptions
    descriptions["corvid_ghost_table"] = { "description" => "Synthetic.", "columns" => {} }
    assert_includes dictionary(descriptions).errors, "corvid_ghost_table is described but not in the schema"
  end

  test "a free-text-named value column without an ADR 0003 exception fails" do
    descriptions = set_column(full_descriptions, "corvid_care_teams", "name", "Synthetic description.")
    assert_includes dictionary(descriptions).errors, "corvid_care_teams.name is free text forbidden by ADR 0003"
  end

  test "a blank ADR 0003 exception does not excuse a free-text-named column" do
    descriptions = set_column(full_descriptions, "corvid_care_teams", "name",
                              { "description" => "Synthetic.", "adr_0003_exception" => " " })
    assert_includes dictionary(descriptions).errors, "corvid_care_teams.name is free text forbidden by ADR 0003"
  end

  test "an ADR 0003 exception reason clears the error and is rendered" do
    descriptions = set_column(full_descriptions, "corvid_care_teams", "name",
                              { "description" => "Synthetic.", "adr_0003_exception" => "Holds a synthetic label only." })
    d = dictionary(descriptions)
    assert_equal [], d.errors
    rendered = d.render
    section = rendered.split("## ADR 0003 exceptions", 2).last
    assert_includes section, "Holds a synthetic label only."
    assert_includes section, "corvid_care_teams"
  end

  # --- amendment after gate round 1 ---

  FakeColumn = Struct.new(:name, :sql_type, :null)
  FakeForeignKey = Struct.new(:column, :to_table, :primary_key)

  # Duck-typed connection: only the calls DataDictionary makes.
  class FakeConnection
    def initialize(schema)
      @schema = schema
    end

    def tables
      @schema.keys
    end

    def columns(table)
      @schema.fetch(table).map { |name| FakeColumn.new(name, "character varying", true) }
    end

    def foreign_keys(_table)
      []
    end
  end

  def fake_dictionary(schema, descriptions)
    DD.new(connection: FakeConnection.new(schema), descriptions: descriptions)
  end

  def fake_descriptions(table, column, entry)
    { table => { "description" => "Synthetic table.",
                 "columns" => { "id" => "Synthetic key.", column => entry } } }
  end

  DD::FORBIDDEN_FREE_TEXT_NAMES.each do |forbidden|
    test "#{forbidden} marked value without an exception is an ADR 0003 error" do
      d = fake_dictionary({ "corvid_fakes" => [ "id", forbidden ] },
                          fake_descriptions("corvid_fakes", forbidden, "Synthetic."))
      assert_includes d.errors, "corvid_fakes.#{forbidden} is free text forbidden by ADR 0003"
    end

    test "#{forbidden} with code: true and no exception still errors" do
      entry = { "description" => "Synthetic.", "code" => true }
      d = fake_dictionary({ "corvid_fakes" => [ "id", forbidden ] },
                          fake_descriptions("corvid_fakes", forbidden, entry))
      assert_includes d.errors, "corvid_fakes.#{forbidden} is free text forbidden by ADR 0003"
    end

    test "#{forbidden} with code: true and a blank exception still errors" do
      entry = { "description" => "Synthetic.", "code" => true, "adr_0003_exception" => "  " }
      d = fake_dictionary({ "corvid_fakes" => [ "id", forbidden ] },
                          fake_descriptions("corvid_fakes", forbidden, entry))
      assert_includes d.errors, "corvid_fakes.#{forbidden} is free text forbidden by ADR 0003"
    end

    test "#{forbidden} with code: true plus an exception passes and is listed in exceptions" do
      entry = { "description" => "Synthetic.", "code" => true, "adr_0003_exception" => "Closed synthetic set." }
      d = fake_dictionary({ "corvid_fakes" => [ "id", forbidden ] },
                          fake_descriptions("corvid_fakes", forbidden, entry))
      assert_equal [], d.errors
      section = d.render.split("## ADR 0003 exceptions", 2).last
      assert_includes section, "corvid_fakes.#{forbidden}"
      assert_includes section, "Closed synthetic set."
    end
  end

  test "an exception on a column with an allowed name is still listed in exceptions" do
    entry = { "description" => "Synthetic.", "adr_0003_exception" => "Synthetic allowed-name reason." }
    d = fake_dictionary({ "corvid_fakes" => %w[id amount] }, fake_descriptions("corvid_fakes", "amount", entry))
    section = d.render.split("## ADR 0003 exceptions", 2).last
    assert_includes section, "corvid_fakes.amount"
    assert_includes section, "Synthetic allowed-name reason."
  end

  test "a non-string or blank exception on an allowed-name column is an invalid exception error" do
    [ [ "Synthetic reason" ], 5, nil, "", "   " ].each do |value|
      entry = { "description" => "Synthetic.", "adr_0003_exception" => value }
      d = fake_dictionary({ "corvid_fakes" => %w[id amount] }, fake_descriptions("corvid_fakes", "amount", entry))
      assert_includes d.errors, "corvid_fakes.amount has an invalid adr_0003_exception",
                      "adr_0003_exception: #{value.inspect}"
    end
  end

  test "an invalid exception on a forbidden-name column keeps the free-text error too" do
    entry = { "description" => "Synthetic.", "adr_0003_exception" => [ "Synthetic reason" ] }
    d = fake_dictionary({ "corvid_fakes" => %w[id notes] }, fake_descriptions("corvid_fakes", "notes", entry))
    assert_includes d.errors, "corvid_fakes.notes has an invalid adr_0003_exception"
    assert_includes d.errors, "corvid_fakes.notes is free text forbidden by ADR 0003"
  end

  test "a non-blank string exception on an allowed-name column is not an invalid exception" do
    entry = { "description" => "Synthetic.", "adr_0003_exception" => "Synthetic reason." }
    d = fake_dictionary({ "corvid_fakes" => %w[id amount] }, fake_descriptions("corvid_fakes", "amount", entry))
    assert_not_includes d.errors, "corvid_fakes.amount has an invalid adr_0003_exception"
  end

  test "a code flag that is not exactly true is an invalid code flag error" do
    [ "true", 1, "yes", false, [ true ] ].each do |flag|
      descriptions = set_column(full_descriptions, "corvid_cases", "status",
                                { "description" => "Workflow state.", "code" => flag })
      assert_includes dictionary(descriptions).errors, "corvid_cases.status has an invalid code flag",
                      "code: #{flag.inspect}"
    end
  end

  test "code: true and an absent code key are not invalid code flags" do
    descriptions = set_column(full_descriptions, "corvid_cases", "status",
                              { "description" => "Workflow state.", "code" => true })
    assert_equal [], dictionary(descriptions).errors
    descriptions = set_column(full_descriptions, "corvid_cases", "status", { "description" => "Workflow state." })
    assert_equal [], dictionary(descriptions).errors
  end

  test "an unknown column key is an error naming the key" do
    descriptions = set_column(full_descriptions, "corvid_cases", "status",
                              { "description" => "Workflow state.", "bogus" => "x" })
    assert_includes dictionary(descriptions).errors, "corvid_cases.status has unknown key bogus"
  end

  test "an unknown table key is an error naming the key" do
    descriptions = full_descriptions
    descriptions["corvid_cases"]["bogus"] = "x"
    assert_includes dictionary(descriptions).errors, "corvid_cases has unknown key bogus"
  end

  test "the known column and table keys are not unknown" do
    assert(dictionary.errors.none? { |m| m.include?("unknown key") })
  end

  test "a blank table description is an error even when its columns are described" do
    [ "  ", "", nil ].each do |blank|
      descriptions = full_descriptions
      descriptions["corvid_cases"]["description"] = blank
      assert_includes dictionary(descriptions).errors, "corvid_cases has no description", blank.inspect
    end
    descriptions = full_descriptions
    descriptions["corvid_cases"].delete("description")
    assert_includes dictionary(descriptions).errors, "corvid_cases has no description"
  end

  test "descriptions that are not a Hash never raise and name every corvid table" do
    tables = @connection.tables.grep(/\Acorvid_/)
    assert tables.any?
    [ nil, [], "x", 5 ].each do |bad|
      messages = dictionary(bad).errors
      tables.each do |table|
        assert_includes messages, "#{table} has no description", "descriptions: #{bad.inspect}"
      end
    end
  end

  test "a connection with zero corvid_ tables reports the schema lookup failure" do
    d = fake_dictionary({}, full_descriptions)
    assert_includes d.errors, "no corvid_ tables found; the schema lookup failed"
    d = fake_dictionary({ "users" => [ "id" ] }, {})
    assert_includes d.errors, "no corvid_ tables found; the schema lookup failed"
  end

  test "the real schema does not report the schema lookup failure" do
    assert_not_includes dictionary.errors, "no corvid_ tables found; the schema lookup failed"
  end

  test "a table that merely contains corvid_ is neither rendered nor reported" do
    schema = { "corvid_fakes" => %w[id amount], "legacy_corvid_x" => %w[id amount] }
    descriptions = fake_descriptions("corvid_fakes", "amount", "Synthetic.")
    d = fake_dictionary(schema, descriptions)
    assert_equal [], d.errors
    assert_not_includes d.render, "legacy_corvid_x"
    assert_includes d.render, "## corvid_fakes"
  end

  # --- render ---

  test "render is deterministic and ends with exactly one newline" do
    d = dictionary
    assert_equal d.render, dictionary.render
    assert d.render.end_with?("\n")
    assert_not d.render.end_with?("\n\n")
  end

  test "render header names the descriptions file, regenerate command and markings" do
    rendered = dictionary.render
    assert_match(/generated/i, rendered.lines.first(15).join)
    assert_includes rendered, "db/data_dictionary.yml"
    assert_includes rendered, DD::REGENERATE_COMMAND
    %w[token code identifier value].each { |word| assert_includes rendered, word }
  end

  test "render has a section and table per corvid table with the contract columns" do
    rendered = dictionary.render
    assert_includes rendered, "## corvid_cases"
    assert_includes rendered, "Synthetic table."
    assert_includes rendered, "| Column | Type | Null | Foreign key | Marking | Description |"
    assert_match(/^\| notes_token \| [^|]+ \| yes \| *\| token \| Synthetic description\. \|$/, rendered)
    assert_match(/^\| care_team_id \| bigint \| yes \| corvid_care_teams\.id \| identifier \|/, rendered)
    assert_match(/^\| tenant_identifier \| [^|]+ \| no \| *\| identifier \|/, rendered)
  end

  test "render lists id first, then remaining columns sorted, tables sorted" do
    rendered = dictionary.render
    section = rendered.split("## corvid_cases\n", 2).last.split(/^## /, 2).first
    names = section.lines.grep(/\A\| /).map { |l| l.split("|")[1].strip } - [ "Column" ]
    assert_equal "id", names.first
    assert_equal names.drop(1).sort, names.drop(1)
    tables = rendered.scan(/^## (corvid_\S+)$/).flatten
    assert_equal tables.sort, tables
  end

  test "render covers only corvid_ tables" do
    headings = dictionary.render.scan(/^## (\S+)$/).flatten
    assert headings.any?
    other = headings.reject { |h| h.start_with?("corvid_") || h == "ADR" }
    assert_empty other
  end

  test "render never contains removed cached patient columns" do
    rendered = dictionary.render
    assert_not_includes rendered, "patient_name_cached"
    assert_not_includes rendered, "patient_dob_cached"
  end

  test "render has an ADR 0003 exceptions section even when there are none" do
    descriptions = full_descriptions
    descriptions.each_value do |t|
      t["columns"].transform_values! { |v| v.is_a?(Hash) ? v["description"] : v }
    end
    rendered = dictionary(descriptions).render
    assert_includes rendered, "## ADR 0003 exceptions"
  end

  # --- verify ---

  test "verify returns errors plus nothing when committed matches render" do
    d = dictionary
    assert_equal [], DD.verify(connection: @connection, descriptions: full_descriptions, committed: d.render)
  end

  test "verify reports a nil committed file as stale" do
    messages = DD.verify(connection: @connection, descriptions: full_descriptions, committed: nil)
    assert(messages.any? { |m| m.include?("regenerate") })
  end

  test "verify includes descriptions errors" do
    descriptions = full_descriptions
    descriptions["corvid_cases"]["columns"].delete("status")
    messages = DD.verify(connection: @connection, descriptions: descriptions, committed: dictionary(descriptions).render)
    assert_includes messages, "corvid_cases.status has no description"
  end

  test "verify flags a dictionary rendered before a migration added a column" do
    committed = dictionary.render
    @connection.add_column :corvid_care_teams, :synthetic_stale_probe, :string
    messages = DD.verify(connection: @connection, descriptions: full_descriptions, committed: committed)
    assert(messages.any? { |m| m.include?("regenerate") }, messages.inspect)
    assert(messages.any? { |m| m.include?("docs/data-dictionary.md is stale") }, messages.inspect)
  end

  # --- real schema (CI check) ---

  test "committed dictionary matches the real schema and descriptions" do
    descriptions = YAML.safe_load_file(DD::DESCRIPTIONS_PATH)
    committed = File.read(DD::OUTPUT_PATH)
    messages = DD.verify(connection: @connection, descriptions: descriptions, committed: committed)
    assert_equal [], messages, messages.join("\n")
  end

  test "every real *_token column is marked token" do
    d = dictionary(YAML.safe_load_file(DD::DESCRIPTIONS_PATH))
    tokens = @connection.tables.grep(/\Acorvid_/).flat_map do |t|
      @connection.columns(t).select { |c| c.name.end_with?("_token") }.map { |c| [ t, c.name ] }
    end
    assert tokens.any?
    tokens.each { |t, c| assert_equal :token, d.marking(t, c), "#{t}.#{c}" }
  end

  test "no real value column has a forbidden free-text name without an exception" do
    descriptions = YAML.safe_load_file(DD::DESCRIPTIONS_PATH)
    d = dictionary(descriptions)
    @connection.tables.grep(/\Acorvid_/).each do |t|
      @connection.columns(t).each do |col|
        next unless d.marking(t, col.name) == :value && DD::FORBIDDEN_FREE_TEXT_NAMES.include?(col.name)

        entry = descriptions.dig(t, "columns", col.name)
        reason = entry.is_a?(Hash) ? entry["adr_0003_exception"].to_s.strip : ""
        assert_not_empty reason, "#{t}.#{col.name} needs an adr_0003_exception"
      end
    end
  end
end
