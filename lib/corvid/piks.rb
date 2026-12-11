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
  # #errors and is not indexed. An entry Hash with a default value or
  # default proc is an error and is not indexed. Name and basis are blank
  # when they are not a String, not usable ASCII-compatible text, or only
  # whitespace; usability is checked before any regex, so a bad encoding
  # does not raise. verify_access reports the same undetermined result for
  # each unclassified file, for one message naming an access map that is
  # nil, not a Hash, or empty, for an operation that is not a usable
  # non-blank String or Symbol (a Symbol is judged by to_s; the message
  # names it with inspect), and for an operation with no file list (the
  # message names the operation). .load accepts one plain YAML document:
  # no merge key, explicit tag, alias, anchor, or duplicate mapping key.
  # A SystemCallError (missing, directory, or permission), a
  # Psych::Exception, or a top-level that is not a Hash with files indexes
  # nothing and does not raise. .new does not raise on a bad table;
  # #errors names every bad entry. Absence is not a classification.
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
    YamlScan = Struct.new(:documents, :merge_key, :tagged, :anchored, :duplicates)
    private_constant :FILE_NUMBER, :BLANK_TEXT, :YamlScan

    class UnclassifiedFileError < StandardError; end

    class << self
      # Unreadable paths, YAML that is not one plain document, and a top-level
      # that is not a Hash with files become #errors and an empty index.
      def load(path)
        text = File.read(path)
        rejection = reject_yaml(path, Psych.parse_stream(text))
        return rejection if rejection

        classification_from(path, YAML.safe_load(text, permitted_classes: [], aliases: false))
      rescue SystemCallError
        load_failure(path, "unreadable file")
      rescue Psych::Exception
        load_failure(path, "unparseable YAML")
      end

      def default
        @default ||= load(CLASSIFICATION_PATH)
      end

      private

      # Plain data is one document: no merge key, explicit tag, alias, anchor,
      # or duplicate mapping key. A rejection indexes nothing.
      def reject_yaml(path, node)
        scan = scan_yaml(node)
        problem = yaml_problem(scan)
        return load_failure(path, problem) if problem

        keys = scan.duplicates.uniq
        duplicate_failure(keys) unless keys.empty?
      end

      def yaml_problem(scan)
        return "more than one document" if scan.documents > 1
        return "merge key" if scan.merge_key
        return "explicit tag" if scan.tagged

        "alias or anchor" if scan.anchored
      end

      def scan_yaml(node)
        scan = YamlScan.new(0, false, false, false, [])
        walk_yaml(node, scan)
        scan
      end

      def walk_yaml(node, scan)
        return unless node

        note_yaml_node(node, scan)
        case node
        when Psych::Nodes::Mapping
          walk_mapping(node, scan)
        when Psych::Nodes::Document, Psych::Nodes::Sequence, Psych::Nodes::Stream
          Array(node.children).each { |child| walk_yaml(child, scan) }
        end
      end

      def note_yaml_node(node, scan)
        scan.documents += 1 if node.is_a?(Psych::Nodes::Document)
        scan.tagged = true if explicit_tag?(node)
        scan.anchored = true if alias_or_anchor?(node)
      end

      def explicit_tag?(node)
        node.respond_to?(:tag) && node.tag
      end

      def alias_or_anchor?(node)
        node.is_a?(Psych::Nodes::Alias) || (node.respond_to?(:anchor) && node.anchor)
      end

      def walk_mapping(node, scan)
        keys = []
        node.children.each_slice(2) do |key_node, value_node|
          note_mapping_pair(scan, keys, key_node, value_node)
        end
      end

      def note_mapping_pair(scan, keys, key_node, value_node)
        key = mapping_key(key_node)
        scan.duplicates << key if keys.include?(key)
        keys << key
        scan.merge_key = true if merge_key?(key_node)
        walk_yaml(key_node, scan)
        walk_yaml(value_node, scan)
      end

      def merge_key?(key_node)
        key_node.is_a?(Psych::Nodes::Scalar) && key_node.value == "<<"
      end

      def mapping_key(key_node)
        key_node.is_a?(Psych::Nodes::Scalar) ? key_node.value : key_node.to_s
      end

      def classification_from(path, data)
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
      return [ undetermined("#{label} (entry has a default)") ] if defaulted_entry?(entry)

      problems = []
      problems << undetermined("#{label} (blank name)") if blank?(entry["name"])
      problems << undetermined("#{label} (blank basis)") if blank?(entry["basis"])
      problems << undetermined("#{label} (invalid category)") unless CATEGORIES.key?(entry["category"])
      problems
    end

    def defaulted_entry?(entry)
      !entry.default.nil? || !entry.default_proc.nil?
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

    # Not a String, not usable text, or only whitespace. Usability first, so a
    # bad encoding never reaches the regex.
    def blank?(value)
      return true unless value.is_a?(String) && usable_text?(value)

      blank_text?(value)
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
      unless operation_name?(operation)
        problems << undetermined("#{operation.inspect} (not an operation name)")
      end
      problems.concat(listed_file_errors(operation, files))
    end

    # A String or Symbol whose text is usable and not only whitespace.
    # A Symbol is judged by to_s, and usability is checked before the regex.
    def operation_name?(operation)
      text = operation_text(operation)
      return false unless text

      usable_text?(text) && !blank_text?(text)
    end

    def operation_text(operation)
      case operation
      when String then operation
      when Symbol then operation.to_s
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
