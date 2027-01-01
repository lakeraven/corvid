# frozen_string_literal: true

require "digest"

module Corvid
  module Terminology
    class ScbTableParser
      TABLES = {
        "area" => [ "Code", "Area", "Status" ], "community" => [ "Code", "Community", "Status" ],
        "county" => [ "Code", "County", "Status" ], "facility" => [ "ASUFAC Code", "Facility", "Status" ],
        "service-unit" => [ "Code", "Service Unit", "Status" ],
        "services-rendered-by-provider" => [ "Code", "Provider", "Status" ],
        "tribe" => [ "Code", "Tribe", "Active Flag" ]
      }.freeze
      STATUS_PROPERTY = [ { "code" => "status", "uri" => "http://hl7.org/fhir/concept-properties#status",
                           "type" => "code" } ].freeze

      Result = Data.define(:ok, :code_system, :source_rows, :loaded, :errors, :rejected) { def ok? = ok }

      def self.parse(path, table:, loaded_at: Time.now.utc) = new.parse(path, table:, loaded_at:)

      def parse(path, table:, loaded_at:)
        columns = TABLES[table] or return refuse(:unsupported_table)
        bytes = read_local_file(path) or return refuse(:file_unreadable)
        text = bytes.dup.force_encoding(Encoding::UTF_8)
        return refuse(:invalid_encoding) unless text.valid_encoding?

        text = text.delete_prefix("\uFEFF")
        return refuse(:html_page) if text.lstrip.start_with?("<")
        return refuse(:missing_crlf_terminator) unless text.end_with?("\r\n")

        lines = text.split("\r\n", -1)
        lines.pop
        parse_lines(lines, bytes, table, columns, loaded_at)
      end

      private

      def parse_lines(lines, bytes, table, columns, loaded_at)
        header_line = lines.first.to_s
        data = lines.drop(1)
        return header_control(data.size) if control_character?(header_line)

        header = header_line.split(",", -1)
        indexes = required_indexes(header, columns)
        return refuse(:missing_column, data.size) unless indexes
        return refuse(:no_rows, 0) if data.empty?

        concepts, rejected = read_rows(data, header.size, indexes)
        return Result.new(ok: false, code_system: nil, source_rows: data.size, loaded: 0, errors: [], rejected:) if rejected.any?

        version = Digest::SHA256.hexdigest(bytes)
        Result.new(ok: true, code_system: code_system(table, version, loaded_at, concepts),
                   source_rows: data.size, loaded: concepts.size, errors: [], rejected: [])
      end

      def read_local_file(path)
        return unless path.is_a?(String) && !path.match?(/\A[A-Za-z][A-Za-z0-9+.-]+:/) && File.file?(path)

        File.binread(path)
      rescue SystemCallError, IOError
        nil
      end

      def required_indexes(header, columns)
        found = columns.map { |name| header.each_index.select { |i| header[i] == name } }
        found.map(&:first) if found.all?(&:one?)
      end

      def read_rows(data, width, indexes)
        seen = {}
        rejected = []
        concepts = data.each_with_index.filter_map do |line, offset|
          concept, reason = read_row(line, width, indexes, seen)
          rejected << [ offset + 2, reason ] if reason
          seen[concept["code"]] = true if concept
          concept
        end
        [ concepts, rejected ]
      end

      def read_row(line, width, indexes, seen)
        return [ nil, :control_character ] if control_character?(line)

        fields = line.split(",", -1)
        return [ nil, :field_count ] unless fields.size == width

        code = fields[indexes[0]]
        return [ nil, :control_character ] if code.include?("\t")
        return [ nil, :invalid_code ] if invalid_code?(code)
        return [ nil, :duplicate_code ] if seen[code]

        display = fields[indexes[1]]
        return [ nil, :blank_description ] if display.gsub(/[\p{Space}\p{Cf}]/, "").empty?

        display = display.strip

        status = { "active" => "active", "inactive" => "retired" }[fields[indexes[2]].downcase]
        return [ nil, :unknown_status ] unless status

        [ { "code" => code, "display" => display, "property" => [ { "code" => "status", "valueCode" => status } ] }, nil ]
      end

      def invalid_code?(code)
        code.empty? || code != code.strip || code.include?("  ") || !code.unicode_normalized?(:nfc) ||
          code.match?(/[\p{Space}&&[^ ]]|\p{Cf}/)
      end

      def control_character?(text)
        text.match?(/[^\P{Cc}\t]|[\u2028\u2029]/)
      end

      def header_control(source_rows)
        Result.new(ok: false, code_system: nil, source_rows:, loaded: 0, errors: [],
                   rejected: [ [ 1, :control_character ] ])
      end

      def code_system(table, version, loaded_at, concepts)
        { "resourceType" => "CodeSystem", "url" => "https://lakeraven.com/fhir/CodeSystem/ihs-scb-#{table}",
          "version" => version, "status" => "active", "content" => "complete", "date" => loaded_at.utc.iso8601,
          "publisher" => "Indian Health Service", "name" => "IHS-SCB-#{table}", "title" => "IHS SCB #{table}",
          "description" => "IHS Standard Code Book table #{table} (SHA-256 #{version})", "count" => concepts.size,
          "property" => STATUS_PROPERTY, "concept" => concepts, "caseSensitive" => true }
      end

      def refuse(error, source_rows = nil)
        Result.new(ok: false, code_system: nil, source_rows:, loaded: 0, errors: [ error ], rejected: [])
      end
    end
  end
end
