# frozen_string_literal: true

require "pathname"
require "yaml"

module Corvid
  module Rcm
    # Loads a YAML data table deep-frozen, after refusing anything that could
    # make the loaded table differ from the rows written in it, or that holds
    # no data where data is expected:
    #
    # - a path that is not a String or Pathname, or that holds a NUL byte;
    # - a file that cannot be read, or that is not valid UTF-8;
    # - text holding U+0085, U+2028, U+2029 or a CR not followed by LF (CRLF
    #   loads), or text that is not well-formed YAML;
    # - no document (an empty or comment-only file), or more than one document;
    # - a document whose root is not a mapping, or an empty root mapping;
    # - mappings or sequences nested deeper than MAX_DEPTH (the root mapping
    #   is depth 1);
    # - a mapping that repeats a key (quoted and plain spellings are one key);
    # - any node with an explicit tag (`!!str`, `!binary`, `!!map`, `!!seq`,
    #   `!!merge`, a local `!tag`, ...);
    # - a `<<` key, quoted or not, which a reader could take for a merge;
    # - an anchor or an alias;
    # - a mapping key that is not a scalar, or that starts or ends with a space
    #   or format character, holds a format character, or is not NFC;
    # - a scalar made only of space and format characters (or empty), an empty
    #   mapping or an empty sequence, as a key, value or item at any depth:
    #   absence of data is refused;
    # - a plain (unquoted) scalar, key or value, that Psych's YAML 1.1 scalar
    #   reading (Psych::ScalarScanner) would read as anything other than the
    #   exact string written (`yes`, `010`, `~`, `1:30`, `585`, `2026-01-01`,
    #   `:sym`, ...); `y` and `n` load as strings.
    #
    # Quoted scalars are taken as written; block scalars too, keeping their
    # chomping newline (`|` gives "yes\n"). The table is built from the node
    # tree itself, so every key is a String and every value is a String, an
    # Array or a Hash, all frozen. Each refusal is an ArgumentError whose
    # message is one of the constants below, naming no key, value or path, and
    # carrying no cause.
    module YamlTable
      DUPLICATE_KEY = "YAML table repeats a mapping key"
      NON_SCALAR_KEY = "YAML table mapping keys must be scalars"
      UNCLEAR_KEY = "YAML table mapping keys must be NFC with no format or edge space characters"
      MERGE_KEY = "YAML table must not use merge keys"
      EXPLICIT_TAG = "YAML table must not use explicit tags"
      ALIAS_OR_ANCHOR = "YAML table must not use anchors or aliases"
      NOT_ONE_DOCUMENT = "YAML table must hold exactly one document"
      NOT_A_MAPPING = "YAML table must be a mapping"
      PLAIN_SCALAR_RETYPED = "YAML table plain scalars must read as the string written"
      EMPTY_TABLE = "YAML table must not be empty"
      EMPTY_VALUE = "YAML table must not hold empty values"
      TOO_DEEP = "YAML table is nested too deeply"
      MALFORMED = "YAML table is not well-formed YAML"
      UNREADABLE = "YAML table could not be read"

      MAX_DEPTH = 32

      BLANK = /\A[\p{Space}\p{Cf}]*\z/
      UNCLEAR_KEY_TEXT = /\A[\p{Space}\p{Cf}]|[\p{Space}\p{Cf}]\z|\p{Cf}/
      STRAY_LINE_BREAK = /[\u0085\u2028\u2029]|\r(?!\n)/

      module_function

      def load_file(path)
        root = parse_root(read_text(path))
        check_node!(root, 1)
        refuse(EMPTY_TABLE) if root.children.empty?

        build(root)
      end

      # Every refusal is raised with no cause, so neither a rescued read or
      # parse error nor a caller's own `$!` can name the path or the text.
      def refuse(message)
        raise ArgumentError, message, cause: nil
      end

      def read_text(path)
        name = file_name(path)
        text = begin
          File.read(name, encoding: Encoding::UTF_8)
        rescue SystemCallError, IOError
          nil
        end
        refuse(UNREADABLE) if text.nil? || !text.valid_encoding?
        refuse(MALFORMED) if text.match?(STRAY_LINE_BREAK)

        text
      end

      # Only a String or a plain Pathname is a path; nothing else is converted.
      def file_name(path)
        name = if path.is_a?(String)
          path
        elsif path.instance_of?(Pathname)
          path.to_s
        end
        refuse(UNREADABLE) if name.nil? || name.include?("\0")

        name
      end

      def parse_root(text)
        stream = begin
          Psych.parse_stream(text)
        rescue Psych::SyntaxError
          nil
        end
        refuse(MALFORMED) if stream.nil?

        documents = stream.children
        refuse(NOT_ONE_DOCUMENT) unless documents.size == 1

        root = documents.first.root
        refuse(NOT_A_MAPPING) unless root.is_a?(Psych::Nodes::Mapping)

        root
      end

      # Depth counts mappings and sequences, the root mapping being 1. A
      # node past MAX_DEPTH is refused before its children are visited, so
      # neither this walk nor build recurses deeper than MAX_DEPTH.
      def check_node!(node, depth)
        collection = node.is_a?(Psych::Nodes::Mapping) || node.is_a?(Psych::Nodes::Sequence)
        refuse(TOO_DEEP) if collection && depth > MAX_DEPTH
        refuse(ALIAS_OR_ANCHOR) if node.respond_to?(:anchor) && !node.anchor.nil?
        refuse(EXPLICIT_TAG) if node.respond_to?(:tag) && !node.tag.nil?

        check_mapping!(node) if node.is_a?(Psych::Nodes::Mapping)
        Array(node.children).each { |child| check_node!(child, depth + 1) }
      end

      # Keys compare by their scalar text, so "F1" and F1 count as the same
      # key. Any `<<` key is refused, quoted or not, so no reader can take
      # it for a merge.
      def check_mapping!(mapping)
        seen = {}
        mapping.children.each_slice(2) do |key, _value|
          refuse(NON_SCALAR_KEY) unless key.is_a?(Psych::Nodes::Scalar)
          refuse(EMPTY_VALUE) if blank?(key.value)
          refuse(UNCLEAR_KEY) if unclear_key?(key.value)
          refuse(MERGE_KEY) if key.value == "<<"
          refuse(DUPLICATE_KEY) if seen.key?(key.value)

          seen[key.value] = true
        end
      end

      def blank?(text)
        text.match?(BLANK)
      end

      def unclear_key?(text)
        text.match?(UNCLEAR_KEY_TEXT) || !text.unicode_normalized?(:nfc)
      end

      # Builds the frozen table from an already checked node tree. Only
      # Mapping, Sequence and Scalar nodes remain after check_node!.
      def build(node)
        case node
        when Psych::Nodes::Mapping
          refuse(EMPTY_VALUE) if node.children.empty?

          node.children.each_slice(2).to_h { |key, value| [ scalar(key), build(value) ] }.freeze
        when Psych::Nodes::Sequence
          refuse(EMPTY_VALUE) if node.children.empty?

          node.children.map { |child| build(child) }.freeze
        else
          scalar(node)
        end
      end

      def scalar(node)
        text = node.value
        refuse(EMPTY_VALUE) if blank?(text)
        refuse(PLAIN_SCALAR_RETYPED) if node.style == Psych::Nodes::Scalar::PLAIN && retyped?(text)

        text.dup.freeze
      end

      # True unless Psych's YAML 1.1 scalar reading would read the plain
      # scalar as exactly `text`. The scanner only builds core values; any
      # error counts as retyped.
      def retyped?(text)
        read = begin
          Psych::ScalarScanner.new(Psych::ClassLoader.new).tokenize(text)
        rescue StandardError
          nil
        end
        !(read.is_a?(String) && read == text)
      end
    end
  end
end
