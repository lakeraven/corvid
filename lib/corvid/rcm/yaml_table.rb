# frozen_string_literal: true

require "yaml"

module Corvid
  module Rcm
    # Loads a YAML data table safely and deep-frozen, refusing any mapping
    # that repeats a key. Psych keeps only the last of two equal keys, so a
    # repeated claim identifier or field would otherwise replace the earlier
    # row without a word. The file is read once; the same text is checked for
    # repeated keys and then safe-loaded. Refusals are an ArgumentError with a
    # fixed message that names no key.
    module YamlTable
      DUPLICATE_KEY = "YAML table repeats a mapping key"
      NON_SCALAR_KEY = "YAML table mapping keys must be plain scalars"

      module_function

      def load_file(path)
        text = File.read(path, encoding: Encoding::UTF_8)
        refuse_duplicate_keys!(Psych.parse(text))
        YAML.safe_load(text, freeze: true)
      end

      def refuse_duplicate_keys!(node)
        return if node.nil?

        check_mapping!(node) if node.is_a?(Psych::Nodes::Mapping)
        Array(node.children).each { |child| refuse_duplicate_keys!(child) }
      end

      # Keys compare by their scalar text, so "F1" and F1 count as the same key.
      def check_mapping!(mapping)
        seen = {}
        mapping.children.each_slice(2) do |key, _value|
          raise ArgumentError, NON_SCALAR_KEY unless key.is_a?(Psych::Nodes::Scalar)
          raise ArgumentError, DUPLICATE_KEY if seen.key?(key.value)

          seen[key.value] = true
        end
      end
    end
  end
end
