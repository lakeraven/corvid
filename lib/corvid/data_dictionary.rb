# frozen_string_literal: true

module Corvid
  # Builds docs/data-dictionary.md mechanically from the database schema plus
  # one descriptions file (db/data_dictionary.yml), and reports what is missing
  # (corvid#977). Every corvid_* column is marked token, identifier, code or
  # value; the marking comes from the column name and foreign keys first, so a
  # description can never re-mark a *_token column (ADR 0003).
  #
  # Fails closed: an undescribed table or column, a stale description, an
  # unknown key, a code flag that is not exactly true, a free-text-named code
  # or value column without a disclosed ADR 0003 exception, or a schema with
  # no corvid_ tables at all is an error, never a silent pass.
  class DataDictionary
    ROOT = File.expand_path("../..", __dir__)
    DESCRIPTIONS_PATH = File.join(ROOT, "db", "data_dictionary.yml")
    OUTPUT_PATH = File.join(ROOT, "docs", "data-dictionary.md")
    FORBIDDEN_FREE_TEXT_NAMES = %w[name notes reason rationale narrative].freeze
    TABLE_KEYS = %w[description columns].freeze
    COLUMN_KEYS = %w[description code adr_0003_exception].freeze
    NO_TABLES_MESSAGE = "no corvid_ tables found; the schema lookup failed"
    REGENERATE_COMMAND = "bundle exec rake data_dictionary:generate"
    STALE_MESSAGE = "docs/data-dictionary.md is stale; regenerate it with #{REGENERATE_COMMAND}".freeze

    MARKINGS = {
      token: "a reference into the host's vault, resolved through the adapter (ADR 0003)",
      identifier: "a Rails key, a foreign key, or an opaque external `*_identifier` (ADR 0001)",
      code: "a value from a closed set: a status enum or an external code system",
      value: "anything else: amounts, counts, dates, flags and reference-data values"
    }.freeze

    def self.verify(connection:, descriptions:, committed:)
      dictionary = new(connection: connection, descriptions: descriptions)
      messages = dictionary.errors
      messages += [ STALE_MESSAGE ] unless committed == dictionary.render
      messages
    end

    def initialize(connection:, descriptions:)
      @connection = connection
      @descriptions = descriptions.is_a?(Hash) ? descriptions : {}
    end

    def tables
      @tables ||= @connection.tables.grep(/\Acorvid_/).sort
    end

    def columns(table)
      @columns ||= {}
      @columns[table] ||= begin
        cols = @connection.columns(table)
        cols.select { |c| c.name == "id" } + cols.reject { |c| c.name == "id" }.sort_by(&:name)
      end
    end

    def marking(table, column)
      name_marking(table, column) || (column_entry(table, column)["code"] == true ? :code : :value)
    end

    def errors
      errors = tables.empty? ? [ NO_TABLES_MESSAGE ] : []
      tables.each { |table| errors.concat(table_errors(table)) }
      (@descriptions.keys - tables).sort.each { |table| errors << "#{table} is described but not in the schema" }
      errors
    end

    def render
      out = [ header ]
      tables.each { |table| out << table_section(table) }
      out << exceptions_section
      "#{out.join("\n").rstrip}\n"
    end

    private

    def name_marking(table, column)
      return :token if column.end_with?("_token")
      return :identifier if column == "id" || column.end_with?("_id", "_identifier")

      :identifier if foreign_keys(table).key?(column)
    end

    def table_entry(table)
      entry = @descriptions[table]
      entry.is_a?(Hash) ? entry : {}
    end

    def described_columns(table)
      cols = table_entry(table)["columns"]
      cols.is_a?(Hash) ? cols : {}
    end

    def column_entry(table, column)
      entry = described_columns(table)[column]
      entry.is_a?(Hash) ? entry : { "description" => entry }
    end

    def text(value)
      value.is_a?(String) ? value.strip : ""
    end

    def foreign_keys(table)
      @foreign_keys ||= {}
      @foreign_keys[table] ||= @connection.foreign_keys(table).to_h do |fk|
        [ fk.column.to_s, "#{fk.to_table}.#{fk.primary_key}" ]
      end
    end

    def unknown_keys(entry, allowed, label)
      return [] unless entry.is_a?(Hash)

      (entry.keys.map(&:to_s) - allowed).sort.map { |key| "#{label} has unknown key #{key}" }
    end

    def table_errors(table)
      errors = unknown_keys(@descriptions[table], TABLE_KEYS, table)
      return errors << "#{table} has no description" if text(table_entry(table)["description"]).empty?

      names = columns(table).map(&:name)
      errors.concat(names.flat_map { |column| column_errors(table, column) })
      (described_columns(table).keys - names).sort.each do |column|
        errors << "#{table}.#{column} is described but not in the schema"
      end
      errors
    end

    def column_errors(table, column)
      entry = column_entry(table, column)
      label = "#{table}.#{column}"
      errors = unknown_keys(described_columns(table)[column], COLUMN_KEYS, label)
      errors << "#{label} has no description" if text(entry["description"]).empty?
      errors << "#{label} has an invalid code flag" if entry.key?("code") && entry["code"] != true
      errors << "#{label} cannot be marked code" if entry["code"] == true && name_marking(table, column)
      if entry.key?("adr_0003_exception") && text(entry["adr_0003_exception"]).empty?
        errors << "#{label} has an invalid adr_0003_exception"
      end
      if %i[code value].include?(marking(table, column)) && FORBIDDEN_FREE_TEXT_NAMES.include?(column) &&
         text(entry["adr_0003_exception"]).empty?
        errors << "#{label} is free text forbidden by ADR 0003"
      end
      errors
    end

    def header
      markings = MARKINGS.map { |word, meaning| "- **#{word}**: #{meaning}." }
      <<~MD
        # Corvid data dictionary

        This file is generated. Do not edit it by hand. Descriptions live in
        `db/data_dictionary.yml`; after a migration, describe new columns there and run
        `#{REGENERATE_COMMAND}`. `bundle exec rake data_dictionary:check` (and the test
        suite) fails when a column has no description or this file is stale.

        Each column carries one marking, decided mechanically from its name and foreign keys
        before the descriptions file is consulted:

        #{markings.join("\n")}
      MD
    end

    def table_section(table)
      rows = columns(table).map do |col|
        cells = [ col.name, sql_type(col), col.null ? "yes" : "no", foreign_keys(table)[col.name].to_s,
                  marking(table, col.name).to_s, cell(column_entry(table, col.name)["description"]) ]
        "| #{cells.join(' | ')} |"
      end
      <<~MD
        ## #{table}

        #{cell(table_entry(table)['description'])}

        | Column | Type | Null | Foreign key | Marking | Description |
        |---|---|---|---|---|---|
        #{rows.join("\n")}
      MD
    end

    def exceptions_section
      lines = tables.flat_map do |table|
        columns(table).filter_map do |col|
          reason = text(column_entry(table, col.name)["adr_0003_exception"])
          "- `#{table}.#{col.name}`: #{cell(reason)}" unless reason.empty?
        end
      end
      lines = [ "None." ] if lines.empty?
      "## ADR 0003 exceptions\n\nColumns that carry a disclosed ADR 0003 exception, with the reason.\n\n" \
        "#{lines.join("\n")}\n"
    end

    def sql_type(col)
      col.respond_to?(:array?) && col.array? ? "#{col.sql_type}[]" : col.sql_type
    end

    def cell(value)
      text(value).gsub(/\s+/, " ").gsub("|", "\\|")
    end
  end
end
