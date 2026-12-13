# frozen_string_literal: true

require "yaml"

module Corvid
  module Rcm
    # Loads a YAML data table safely and deep-frozen, after refusing anything
    # that could make the loaded table differ from the rows written in it:
    #
    # - a mapping that repeats a key (Psych keeps only the last of the two);
    # - a merge key, plain `<<` or tagged `!!merge`, which can replace a row's
    #   fields from elsewhere;
    # - an anchor or an alias;
    # - a mapping key that is not a plain scalar;
    # - no document (an empty or comment-only file), or more than one
    #   document (`safe_load` would read only the first);
    # - a document whose root is not a mapping.
    #
    # The file is read once. The node tree of that text is checked first, and
    # only then is the same text safe-loaded. Refusals are an ArgumentError
    # with a fixed message that names no key.
    module YamlTable
      DUPLICATE_KEY = "YAML table repeats a mapping key"
      NON_SCALAR_KEY = "YAML table mapping keys must be plain scalars"
      MERGE_KEY = "YAML table must not use merge keys"
      ALIAS_OR_ANCHOR = "YAML table must not use anchors or aliases"
      NOT_ONE_DOCUMENT = "YAML table must hold exactly one document"
      NOT_A_MAPPING = "YAML table must be a mapping"

      MERGE_TAGS = [ "tag:yaml.org,2002:merge", "!!merge", "!merge" ].freeze

      module_function

      def load_file(path)
        text = File.read(path, encoding: Encoding::UTF_8)
        documents = Psych.parse_stream(text).children
        raise ArgumentError, NOT_ONE_DOCUMENT unless documents.size == 1

        root = documents.first.root
        raise ArgumentError, NOT_A_MAPPING unless root.is_a?(Psych::Nodes::Mapping)

        check_node!(root)
        YAML.safe_load(text, freeze: true)
      end

      def check_node!(node)
        raise ArgumentError, ALIAS_OR_ANCHOR if node.is_a?(Psych::Nodes::Alias)
        raise ArgumentError, ALIAS_OR_ANCHOR if node.respond_to?(:anchor) && !node.anchor.nil?
        raise ArgumentError, MERGE_KEY if merge_tagged?(node)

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

      def merge_tagged?(node)
        node.respond_to?(:tag) && MERGE_TAGS.include?(node.tag)
      end
    end
  end
end
