# frozen_string_literal: true

require "yaml"

module Corvid
  # PIKS (Patient, Institution, Knowledge, System) classifies VA FileMan
  # files shared by VistA and RPMS. S->P and K->P are review boundaries:
  # a system file or a knowledge file crossing into a patient file.
  #
  # Fails closed. category never returns nil or a default. It returns the
  # frozen key from CATEGORIES, never the caller's or YAML's string. A
  # lookup that is not a canonical FileMan file number (no leading zeros,
  # no trailing fractional zeros), is not usable ASCII-compatible text, is
  # absent from the table, or sits on an invalid entry raises
  # UnclassifiedFileError and says the classification could not be
  # determined. Integer and Float lookups keep their own rules; a Float
  # is matched through to_s, so 2.0 stays unclassified. A table key must
  # be a String in that canonical pattern; any other key is named in
  # #errors and is not indexed. verify_access reports the same
  # undetermined result for each unclassified file, for one message naming
  # an access map that is nil, not a Hash, or empty, for an operation name
  # that is nil, unusable, or blank whitespace, and for an operation with
  # no file list (the message names the operation). .load never raises for
  # a missing file, unparseable YAML, a duplicate key, or a top-level that
  # is not a Hash with files; those index nothing. .new does not raise on
  # a bad table; #errors names every bad entry. Absence is not a
  # classification.
  class Piks
    CATEGORIES = {
      "P" => "Patient",
      "I" => "Institution",
      "K" => "Knowledge",
      "S" => "System"
    }.freeze
    REVIEW_BOUNDARIES = %w[S->P K->P].freeze
    CLASSIFICATION_PATH = File.expand_path("data/piks_classification.yml", __dir__).freeze
    FILE_NUMBER = /\A(?:0|[1-9]\d*)(?:\.\d*[1-9])?\z/
    BLANK_TEXT = /\A[[:space:]]*\z/
    private_constant :FILE_NUMBER, :BLANK_TEXT

    class UnclassifiedFileError < StandardError; end

    class << self
      # Missing files, unparseable YAML, duplicate keys, and a top-level
      # that is not a Hash with files become #errors and an empty index.
      def load(path)
        data, duplicates = read_classification(File.read(path))
        classification_from(path, data, duplicates)
      rescue Errno::ENOENT
        load_failure(path, "missing file")
      rescue Psych::Exception
        load_failure(path, "unparseable YAML")
      end

      def default
        @default ||= load(CLASSIFICATION_PATH)
      end

      private

      def read_classification(text)
        duplicates = duplicate_keys(Psych.parse(text))
        data = YAML.safe_load(text, permitted_classes: [], aliases: false)
        [ data, duplicates ]
      end

      # Any duplicate mapping key makes the whole file untrustworthy.
      def duplicate_keys(document)
        found = []
        walk_mappings(document, found)
        found.uniq
      end

      def walk_mappings(node, found)
        case node
        when Psych::Nodes::Mapping
          keys = []
          node.children.each_slice(2) do |key_node, value_node|
            key = mapping_key(key_node)
            found << key if keys.include?(key)
            keys << key
            walk_mappings(value_node, found)
          end
        when Psych::Nodes::Document, Psych::Nodes::Sequence, Psych::Nodes::Stream
          Array(node.children).each { |child| walk_mappings(child, found) }
        end
      end

      def mapping_key(key_node)
        key_node.is_a?(Psych::Nodes::Scalar) ? key_node.value : key_node.to_s
      end

      def classification_from(path, data, duplicates)
        return duplicate_failure(duplicates) unless duplicates.empty?

        files = files_table(data)
        return load_failure(path, "not a Hash with files") unless files

        new(files)
      end

      def files_table(data)
        return unless data.is_a?(Hash)

        files = data["files"]
        files if files.is_a?(Hash)
      end

      def duplicate_failure(keys)
        new(nil, keys.map { |key| undetermined("#{key.inspect} (duplicate key)") })
      end

      def load_failure(path, problem)
        new(nil, [ undetermined("#{path.inspect} (#{problem})") ])
      end

      def undetermined(subject)
        "classification could not be determined for #{subject}"
      end
    end

    attr_reader :errors

    def initialize(entries, load_errors = [])
      @index = {}
      @errors = []
      if load_errors.empty?
        compile(entries)
      else
        @errors.concat(load_errors)
      end
      @index.freeze
      @errors.freeze
    end

    def category(file)
      found = lookup(file)
      return found if found

      raise UnclassifiedFileError, undetermined(file.inspect)
    end

    def boundary(from, to)
      "#{category(from)}->#{category(to)}"
    end

    def review_boundary?(from, to)
      REVIEW_BOUNDARIES.include?(boundary(from, to))
    end

    def verify_access(access_map)
      unless access_map.is_a?(Hash) && !access_map.empty?
        return [ undetermined(access_map_subject(access_map)) ]
      end

      access_map.flat_map { |operation, files| access_errors(operation, files) }
    end

    def verify_access!(access_map)
      problems = verify_access(access_map)
      raise UnclassifiedFileError, problems.join("\n") unless problems.empty?
    end

    private

    def compile(entries)
      unless entries.is_a?(Hash)
        @errors << undetermined(entries.class)
        return
      end

      if entries.empty?
        @errors << undetermined("an empty table")
        return
      end

      entries.each { |key, entry| compile_entry(key, entry) }
    end

    def compile_entry(key, entry)
      problems = entry_problems(key, entry)
      if problems.empty?
        @index[normalize(key)] = canonical_category(entry["category"])
      else
        @errors.concat(problems)
      end
    end

    # Frozen CATEGORIES key. Never the String object from the caller or YAML.
    def canonical_category(category)
      CATEGORIES.assoc(category).first.freeze
    end

    def entry_problems(key, entry)
      label = key.inspect
      return [ undetermined("#{label} (not a FileMan file number)") ] unless table_key?(key)
      return [ undetermined("#{label} (entry is not a record)") ] unless entry.is_a?(Hash)

      problems = []
      problems << undetermined("#{label} (blank name)") if blank?(entry["name"])
      problems << undetermined("#{label} (blank basis)") if blank?(entry["basis"])
      problems << undetermined("#{label} (invalid category)") unless CATEGORIES.key?(entry["category"])
      problems
    end

    def lookup(file)
      key = normalize(file)
      @index[key] if key
    end

    # Canonical file number, with no extra coercion. Integer 2 and String
    # "2" match. A Float goes through to_s, so 2.0 does not. Characters
    # are not stripped. An unusable encoding does not match.
    def normalize(value)
      case value
      when Integer
        integer_file_number(value)
      when Float
        float_file_number(value)
      when String
        value if canonical_file_number?(value)
      end
    end

    def integer_file_number(value)
      return if value.negative?

      value.to_s
    end

    def float_file_number(value)
      return unless value.finite? && !value.negative?

      text = value.to_s
      text if canonical_file_number?(text)
    end

    # Table keys are strings. Lookup still accepts Integer and Float.
    def table_key?(key)
      key.is_a?(String) && canonical_file_number?(key)
    end

    def canonical_file_number?(text)
      usable_text?(text) && FILE_NUMBER.match?(text)
    end

    def usable_text?(text)
      text.valid_encoding? && text.encoding.ascii_compatible?
    end

    def blank?(value)
      !value.is_a?(String) || value.strip.empty?
    end

    def undetermined(subject)
      "classification could not be determined for #{subject}"
    end

    def access_map_subject(access_map)
      return "an access map that is nil" if access_map.nil?
      return "an empty access map" if access_map.is_a?(Hash)

      "an access map that is #{access_map.class}"
    end

    def access_errors(operation, files)
      problems = []
      problems << undetermined("#{operation.inspect} (blank operation name)") if blank_operation?(operation)
      problems.concat(listed_file_errors(operation, files))
    end

    # nil, unusable text, or a String/Symbol of only whitespace.
    def blank_operation?(operation)
      case operation
      when nil
        true
      when Symbol
        blank_text?(operation.to_s)
      when String
        !usable_text?(operation) || blank_text?(operation)
      else
        false
      end
    end

    def blank_text?(text)
      BLANK_TEXT.match?(text)
    end

    def listed_file_errors(operation, files)
      label = operation.inspect
      return [ undetermined("#{label} (no file list)") ] unless listed_files?(files)

      files.filter_map { |file| unclassified_file_error(label, file) }
    end

    def listed_files?(files)
      files.is_a?(Array) && !files.empty?
    end

    def unclassified_file_error(label, file)
      return if lookup(file)

      undetermined("#{label} file #{file.inspect}")
    end
  end
end
