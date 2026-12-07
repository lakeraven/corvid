# frozen_string_literal: true

require "yaml"

# corvid#977 data dictionary steps. Scenarios are not wrapped in
# transactions, so schema changes happen inside a rolled-back transaction.

def dd_connection
  ActiveRecord::Base.connection
end

def dd_real_descriptions
  YAML.safe_load_file(Corvid::DataDictionary::DESCRIPTIONS_PATH)
end

def dd_full_descriptions
  dd_connection.tables.grep(/\Acorvid_/).sort.to_h do |table|
    columns = dd_connection.columns(table).to_h do |col|
      entry = if Corvid::DataDictionary::FORBIDDEN_FREE_TEXT_NAMES.include?(col.name)
                { "description" => "Synthetic description.", "adr_0003_exception" => "Synthetic reason." }
      else
                "Synthetic description."
      end
      [ col.name, entry ]
    end
    [ table, { "description" => "Synthetic table.", "columns" => columns } ]
  end
end

When("the dictionary task runs against the test schema") do
  @dd_output = Corvid::DataDictionary.new(
    connection: dd_connection, descriptions: dd_real_descriptions
  ).render
end

Then(%r{^its output equals docs/data-dictionary\.md$}) do
  assert_equal File.read(Corvid::DataDictionary::OUTPUT_PATH), @dd_output
end

Given("a corvid table with a column that has no description") do
  @dd_descriptions = dd_full_descriptions
  @dd_descriptions["corvid_care_teams"]["columns"].delete("status")
  @dd_committed = Corvid::DataDictionary.new(
    connection: dd_connection, descriptions: @dd_descriptions
  ).render
end

Given(%r{^docs/data-dictionary\.md was generated before a migration added a column$}) do
  @dd_descriptions = dd_full_descriptions
  @dd_committed = Corvid::DataDictionary.new(
    connection: dd_connection, descriptions: @dd_descriptions
  ).render
  @dd_add_column = true
end

When("the dictionary check runs") do
  if @dd_add_column
    dd_connection.transaction do
      dd_connection.add_column :corvid_care_teams, :synthetic_stale_probe, :string
      @dd_messages = Corvid::DataDictionary.verify(
        connection: dd_connection, descriptions: @dd_descriptions, committed: @dd_committed
      )
      raise ActiveRecord::Rollback
    end
  else
    @dd_messages = Corvid::DataDictionary.verify(
      connection: dd_connection, descriptions: @dd_descriptions, committed: @dd_committed
    )
  end
end

Then("it fails naming the table and column") do
  assert(@dd_messages.any? { |m| m.include?("corvid_care_teams.status") }, @dd_messages.inspect)
end

Then("it fails saying the dictionary must be regenerated") do
  assert(@dd_messages.any? { |m| m.include?("regenerate") }, @dd_messages.inspect)
end

Then("every column whose name ends in _token is marked token") do
  dictionary = Corvid::DataDictionary.new(connection: dd_connection, descriptions: dd_real_descriptions)
  dd_connection.tables.grep(/\Acorvid_/).each do |table|
    dd_connection.columns(table).select { |c| c.name.end_with?("_token") }.each do |col|
      assert_equal :token, dictionary.marking(table, col.name), "#{table}.#{col.name}"
    end
  end
end

Then("no column marked value has a name ADR 0003 forbids for free text") do
  descriptions = dd_real_descriptions
  dictionary = Corvid::DataDictionary.new(connection: dd_connection, descriptions: descriptions)
  dd_connection.tables.grep(/\Acorvid_/).each do |table|
    dd_connection.columns(table).each do |col|
      next unless dictionary.marking(table, col.name) == :value
      next unless Corvid::DataDictionary::FORBIDDEN_FREE_TEXT_NAMES.include?(col.name)

      entry = descriptions.dig(table, "columns", col.name)
      reason = entry.is_a?(Hash) ? entry["adr_0003_exception"].to_s.strip : ""
      assert_not_empty reason, "#{table}.#{col.name} needs an adr_0003_exception"
    end
  end
end
