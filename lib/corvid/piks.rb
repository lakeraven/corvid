# frozen_string_literal: true

require "yaml"

module Corvid
  # PIKS (Patient, Institution, Knowledge, System) classifies VA FileMan
  # files shared by VistA and RPMS. S->P and K->P are review boundaries:
  # a system file or a knowledge file crossing into a patient file.
  #
  # Fails closed. category never returns nil or a default. It returns the
  # frozen key from CATEGORIES, never the caller's or YAML's string. A
  # lookup value that is not a FileMan file number (digits with an optional
  # decimal part, non-negative), is absent from the table, or sits on an
  # invalid entry raises UnclassifiedFileError and says the classification
  # could not be determined. Integer, Float, and String lookups are
  # accepted with no extra coercion, so a whole-number Float
  # stays unclassified. A table key must be a String in that file-number
  # pattern; any other key is named in #errors and is not indexed.
  # verify_access reports the same undetermined result for each
  # unclassified file, for one message naming an access map that is nil,
  # not a Hash, or empty, for an operation name that is nil or a String or
  # Symbol blank after strip, and for an operation with no file list. .new
  # does not raise on a bad table; #errors names every bad entry. Absence
  # is not a classification.
  class Piks
    CATEGORIES = {
      "P" => "Patient",
      "I" => "Institution",
      "K" => "Knowledge",
      "S" => "System"
    }.freeze
    REVIEW_BOUNDARIES = %w[S->P K->P].freeze
    CLASSIFICATION_PATH = File.expand_path("data/piks_classification.yml", __dir__).freeze
    FILE_NUMBER = /\A\d+(?:\.\d+)?\z/
    private_constant :FILE_NUMBER

    class UnclassifiedFileError < StandardError; end

    class << self
      def default
        @default ||= new(load_entries)
      end

      private

      def load_entries
        data = YAML.safe_load_file(CLASSIFICATION_PATH, permitted_classes: [], aliases: false)
        data.is_a?(Hash) ? data["files"] : nil
      end
    end

    attr_reader :errors

    def initialize(entries)
      @index = {}
      @errors = []
      compile(entries)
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

    # Digits with an optional decimal part. Integer 2, String "2", and
    # Float 5001.07 match the table key. Characters are not stripped.
    def normalize(value)
      case value
      when Integer
        integer_file_number(value)
      when Float
        float_file_number(value)
      when String
        value if FILE_NUMBER.match?(value)
      end
    end

    def integer_file_number(value)
      return if value.negative?

      value.to_s
    end

    def float_file_number(value)
      return unless value.finite? && !value.negative?

      text = value.to_s
      text if FILE_NUMBER.match?(text)
    end

    # Table keys are strings. Lookup still accepts Integer and Float.
    def table_key?(key)
      key.is_a?(String) && FILE_NUMBER.match?(key)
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

    # nil, or a String/Symbol that is empty after strip. Other names stay.
    def blank_operation?(operation)
      case operation
      when nil
        true
      when String, Symbol
        operation.to_s.strip.empty?
      else
        false
      end
    end

    def listed_file_errors(operation, files)
      return [ undetermined(operation) ] unless files.is_a?(Array) && !files.empty?

      files.filter_map do |file|
        next if lookup(file)

        undetermined("#{operation} file #{file.inspect}")
      end
    end
  end
end
