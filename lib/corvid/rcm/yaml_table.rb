# frozen_string_literal: true

require "yaml"

module Corvid
  module Rcm
    # Loads a YAML data table deep-frozen, after refusing anything that could
    # make the loaded table differ from the rows written in it, or that holds
    # no data where data is expected:
    #
    # - a file that cannot be read, or that is not valid UTF-8;
    # - text that is not well-formed YAML;
    # - no document (an empty or comment-only file), or more than one document;
    # - a document whose root is not a mapping, or an empty root mapping;
    # - a mapping that repeats a key (quoted and plain spellings are one key);
    # - any node with an explicit tag (`!!str`, `!binary`, `!!map`, `!!seq`,
    #   `!!merge`, a local `!tag`, ...);
    # - a `<<` key, quoted or not, which a reader could take for a merge;
    # - an anchor or an alias;
    # - a mapping key that is not a scalar;
    # - an empty or whitespace-only scalar, an empty mapping or an empty
    #   sequence as a value or item, at any depth: absence of data is refused;
    # - a plain (unquoted) scalar, key or value, that YAML 1.1 would read as
    #   anything other than the exact string written (`yes`, `010`, `~`,
    #   `1:30`, `585`, `2026-01-01`, `:sym`, ...).
    #
    # Quoted and block scalars are taken as written. The table is built from
    # the node tree itself, so every key is a String and every value is a
    # String, an Array or a Hash, all frozen. Each refusal is an ArgumentError
    # whose message is one of the constants below, naming no key, value or
    # path, and carrying no cause.
    module YamlTable
      DUPLICATE_KEY = "YAML table repeats a mapping key"
      NON_SCALAR_KEY = "YAML table mapping keys must be scalars"
      MERGE_KEY = "YAML table must not use merge keys"
      EXPLICIT_TAG = "YAML table must not use explicit tags"
      ALIAS_OR_ANCHOR = "YAML table must not use anchors or aliases"
      NOT_ONE_DOCUMENT = "YAML table must hold exactly one document"
      NOT_A_MAPPING = "YAML table must be a mapping"
      PLAIN_SCALAR_RETYPED = "YAML table plain scalars must read as the string written"
      EMPTY_TABLE = "YAML table must not be empty"
      EMPTY_VALUE = "YAML table must not hold empty values"
      MALFORMED = "YAML table is not well-formed YAML"
      UNREADABLE = "YAML table could not be read"

      module_function

      def load_file(path)
        root = parse_root(read_text(path))
        check_node!(root)
        raise ArgumentError, EMPTY_TABLE if root.children.empty?

        build(root)
      end

      # Read and parse failures are rescued into a flag and raised afterwards,
      # so the refusal carries no cause that could name the path or the text.
      def read_text(path)
        text = begin
          File.read(path, encoding: Encoding::UTF_8)
        rescue SystemCallError, IOError
          nil
        end
        raise ArgumentError, UNREADABLE if text.nil? || !text.valid_encoding?

        text
      end

      def parse_root(text)
        stream = begin
          Psych.parse_stream(text)
        rescue Psych::SyntaxError
          nil
        end
        raise ArgumentError, MALFORMED if stream.nil?

        documents = stream.children
        raise ArgumentError, NOT_ONE_DOCUMENT unless documents.size == 1

        root = documents.first.root
        raise ArgumentError, NOT_A_MAPPING unless root.is_a?(Psych::Nodes::Mapping)

        root
      end

      def check_node!(node)
        raise ArgumentError, ALIAS_OR_ANCHOR if node.is_a?(Psych::Nodes::Alias)
        raise ArgumentError, ALIAS_OR_ANCHOR if node.respond_to?(:anchor) && !node.anchor.nil?
        raise ArgumentError, EXPLICIT_TAG if node.respond_to?(:tag) && !node.tag.nil?

        check_mapping!(node) if node.is_a?(Psych::Nodes::Mapping)
        Array(node.children).each { |child| check_node!(child) }
      end

      # Keys compare by their scalar text, so "F1" and F1 count as the same
      # key. Any `<<` key is refused, quoted or not, so no reader can take
      # it for a merge.
      def check_mapping!(mapping)
        seen = {}
        mapping.children.each_slice(2) do |key, _value|
          raise ArgumentError, NON_SCALAR_KEY unless key.is_a?(Psych::Nodes::Scalar)
          raise ArgumentError, MERGE_KEY if key.value == "<<"
          raise ArgumentError, DUPLICATE_KEY if seen.key?(key.value)

          seen[key.value] = true
        end
      end

      # Builds the frozen table from an already checked node tree. Only
      # Mapping, Sequence and Scalar nodes remain after check_node!.
      def build(node)
        case node
        when Psych::Nodes::Mapping
          raise ArgumentError, EMPTY_VALUE if node.children.empty?

          node.children.each_slice(2).to_h { |key, value| [ scalar(key), build(value) ] }.freeze
        when Psych::Nodes::Sequence
          raise ArgumentError, EMPTY_VALUE if node.children.empty?

          node.children.map { |child| build(child) }.freeze
        else
          scalar(node)
        end
      end

      def scalar(node)
        text = node.value
        raise ArgumentError, EMPTY_VALUE if text.strip.empty?
        raise ArgumentError, PLAIN_SCALAR_RETYPED if node.style == Psych::Nodes::Scalar::PLAIN && retyped?(text)

        text.dup.freeze
      end

      # True unless YAML 1.1 would read the plain scalar as exactly `text`.
      # The scanner only builds core values; any error counts as retyped.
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
