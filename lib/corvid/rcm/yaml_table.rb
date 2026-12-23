# frozen_string_literal: true

require "pathname"
require "yaml"

module Corvid
  module Rcm
    # Loads a YAML data table deep-frozen, after refusing anything that could
    # make the loaded table differ from the rows written in it, or that holds
    # no data where data is expected:
    #
    # - a path that is not a String (or subclass) or Pathname, whose encoding
    #   is not ASCII-compatible, or that holds a NUL byte;
    # - a path that is not a regular file (directories, FIFOs and devices are
    #   never opened), a file that cannot be read, or that is not valid UTF-8;
    # - a file larger than MAX_BYTES, checked on the bytes read before parsing;
    #   one leading U+FEFF is then stripped, and the rest is what is parsed;
    # - text holding U+0085, U+2028, U+2029 or a CR not followed by LF (CRLF
    #   loads), text that is not well-formed YAML, or a `%YAML` or `%TAG`
    #   directive;
    # - no document (an empty or comment-only file), or more than one document;
    # - a document whose root is not a mapping, or an empty root mapping;
    # - mappings or sequences nested deeper than MAX_DEPTH (the root mapping
    #   is depth 1);
    # - a mapping that repeats a key (quoted and plain spellings are one key);
    # - any node with an explicit tag (`!!str`, `!binary`, `!!map`, `!!seq`,
    #   `!!merge`, a local `!tag`, ...);
    # - a `<<` key, quoted or not, which a reader could take for a merge;
    # - an anchor or an alias;
    # - a mapping key that is not a scalar;
    # - a scalar value that cannot be converted to UTF-8 (Psych exports node
    #   values in Encoding.default_internal when it is set) is unreadable;
    # - a scalar made only of space and format characters (or empty), an empty
    #   mapping or an empty sequence, as a key, value or item at any depth:
    #   absence of data is refused;
    # - a scalar, key or value, that is not lines of printable ASCII runs
    #   joined by single spaces, the lines joined by LF, with at most one
    #   trailing LF (ALLOWED_TEXT); a key must also hold no LF;
    # - a scalar, key or value, that does not read as the characters written:
    #   a folded (`>`) block scalar, or a single- or double-quoted scalar that
    #   spans source lines or whose value differs from the source text
    #   between its quotes (an escape such as `\x41` or `\\`, or a doubled
    #   `''`);
    # - a plain (unquoted) scalar, key or value, written across source lines;
    # - a plain (unquoted) scalar, key or value, that Psych's YAML 1.1 scalar
    #   reading (Psych::ScalarScanner) would read as anything other than the
    #   exact string written (`yes`, `010`, `~`, `1:30`, `585`, `2026-01-01`,
    #   `:sym`, ...); `y` and `n` load as strings;
    # - last, once every other check and the build have passed, text (after
    #   the stripped leading U+FEFF) holding any character other than
    #   printable ASCII, tab, LF or CR, in comments too (NON_ASCII). Running
    #   it last keeps the more specific messages above for scalars.
    #
    # Single-line quoted scalars without escapes and literal (`|`) block
    # scalars load as written, a literal block keeping its chomping newline
    # (`|` gives "yes\n"). The file is read as bytes and taken as UTF-8, and
    # every scalar is converted back to UTF-8, so Encoding.default_internal
    # changes no result. The table is built from the node tree itself, so
    # every key is a UTF-8 String and every value is a UTF-8 String, an
    # Array or a Hash, all frozen. The source lines are passed as arguments,
    # never kept in module state, so concurrent callers do not share them.
    # Each refusal is an ArgumentError whose message is one of the constants
    # below, naming no key, value or path, and carrying no cause.
    module YamlTable
      DUPLICATE_KEY = "YAML table repeats a mapping key"
      NON_SCALAR_KEY = "YAML table mapping keys must be scalars"
      UNCLEAR_KEY = "YAML table mapping keys must be printable ASCII words separated by single spaces"
      UNCLEAR_VALUE = "YAML table values must be printable ASCII words separated by single spaces"
      FOLDED_PLAIN = "YAML table plain scalars must be written on one line"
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
      TOO_LARGE = "YAML table file is too large"
      NOT_AS_WRITTEN = "YAML table scalars must read as the characters written"
      NON_ASCII = "YAML table text must be printable ASCII, tab or line breaks"

      MAX_DEPTH = 32
      MAX_BYTES = 65_536

      BLANK = /\A[\p{Space}\p{Cf}]*\z/
      ALLOWED_TEXT = /\A(?:[\x21-\x7E]+(?: [\x21-\x7E]+)*)(?:\n[\x21-\x7E]+(?: [\x21-\x7E]+)*)*\n?\z/
      STRAY_LINE_BREAK = /[\u0085\u2028\u2029]|\r(?!\n)/
      ASCII_TEXT = /\A[\x20-\x7E\t\n\r]*\z/
      BYTE_ORDER_MARK = "\uFEFF"

      module_function

      def load_file(path)
        text = read_text(path)
        lines = source_lines(text)
        root = parse_root(text)
        check_node!(root, 1)
        refuse(EMPTY_TABLE) if root.children.empty?

        table = build(root, lines)
        refuse(NON_ASCII) unless text.match?(ASCII_TEXT)

        table
      end

      # Every refusal is raised with no cause, so neither a rescued read or
      # parse error nor a caller's own `$!` can name the path or the text.
      def refuse(message)
        raise ArgumentError, message, cause: nil
      end

      # Reads at most MAX_BYTES + 1 bytes in binary, so neither a large file
      # nor Encoding.default_internal reaches the parser, then takes the
      # bytes as UTF-8 and strips one leading byte order mark.
      def read_text(path)
        name = file_name(path)
        bytes = begin
          File.open(name, "rb") { |file| file.read(MAX_BYTES + 1) || String.new } if File.file?(name)
        rescue SystemCallError, IOError, EncodingError
          nil
        end
        refuse(UNREADABLE) if bytes.nil?
        refuse(TOO_LARGE) if bytes.bytesize > MAX_BYTES

        text = bytes.force_encoding(Encoding::UTF_8)
        refuse(UNREADABLE) unless text.valid_encoding?
        refuse(MALFORMED) if text.match?(STRAY_LINE_BREAK)

        text.delete_prefix(BYTE_ORDER_MARK)
      end

      # The parsed text split on LF, a CRLF line losing its CR, so that a
      # node's line and columns index the characters written.
      def source_lines(text)
        text.split("\n", -1).map { |line| line.delete_suffix("\r") }
      end

      # Only a String (or subclass) or a Pathname is a path; nothing else is
      # converted. The encoding is checked before any other string operation.
      def file_name(path)
        name = if path.is_a?(String)
          path
        elsif path.is_a?(Pathname)
          path.to_s
        end
        refuse(UNREADABLE) unless name.is_a?(String) && name.encoding.ascii_compatible?
        refuse(UNREADABLE) if name.include?("\0")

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

        document = documents.first
        refuse(MALFORMED) if directive?(document)

        root = document.root
        refuse(NOT_A_MAPPING) unless root.is_a?(Psych::Nodes::Mapping)

        root
      end

      def directive?(document)
        !Array(document.version).empty? || !Array(document.tag_directives).empty?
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
      # it for a merge. Whether a key reads as written is checked when the
      # table is built, after every node's tag has been checked.
      def check_mapping!(mapping)
        seen = {}
        mapping.children.each_slice(2) do |key, _value|
          refuse(NON_SCALAR_KEY) unless key.is_a?(Psych::Nodes::Scalar)
          text = allowed_text(key, key: true)
          refuse(MERGE_KEY) if text == "<<"
          refuse(DUPLICATE_KEY) if seen.key?(text)

          seen[text] = true
        end
      end

      # The scalar's value in UTF-8, after refusing it if blank or outside
      # ALLOWED_TEXT (a key also holding LF). Keys and values both pass
      # through here.
      def allowed_text(node, key:)
        text = utf8(node.value)
        refuse(EMPTY_VALUE) if blank?(text)
        refuse(key ? UNCLEAR_KEY : UNCLEAR_VALUE) unless allowed?(text) && !(key && text.include?("\n"))

        text
      end

      def utf8(value)
        value.encode(Encoding::UTF_8)
      rescue EncodingError
        refuse(UNREADABLE)
      end

      # A folded block scalar never reads as written. A quoted scalar does
      # only on one line, its value equal to the characters between its
      # quotes; a missing source line counts as not as written.
      def not_as_written?(node, text, lines)
        case node.style
        when Psych::Nodes::Scalar::FOLDED
          true
        when Psych::Nodes::Scalar::SINGLE_QUOTED, Psych::Nodes::Scalar::DOUBLE_QUOTED
          node.start_line != node.end_line || between_quotes(node, lines) != text
        else
          false
        end
      end

      def between_quotes(node, lines)
        line = lines[node.start_line]
        return nil if line.nil? || node.end_column - node.start_column < 2

        line[(node.start_column + 1)...(node.end_column - 1)]
      end

      def blank?(text)
        text.match?(BLANK)
      end

      def allowed?(text)
        text.match?(ALLOWED_TEXT)
      end

      # Builds the frozen table from an already checked node tree. Only
      # Mapping, Sequence and Scalar nodes remain after check_node!.
      def build(node, lines)
        case node
        when Psych::Nodes::Mapping
          refuse(EMPTY_VALUE) if node.children.empty?

          node.children.each_slice(2).to_h { |key, value| [ scalar(key, lines, key: true), build(value, lines) ] }.freeze
        when Psych::Nodes::Sequence
          refuse(EMPTY_VALUE) if node.children.empty?

          node.children.map { |child| build(child, lines) }.freeze
        else
          scalar(node, lines, key: false)
        end
      end

      def scalar(node, lines, key:)
        text = allowed_text(node, key: key)
        refuse(NOT_AS_WRITTEN) if not_as_written?(node, text, lines)

        plain = node.style == Psych::Nodes::Scalar::PLAIN
        refuse(FOLDED_PLAIN) if plain && node.start_line != node.end_line
        refuse(PLAIN_SCALAR_RETYPED) if plain && retyped?(text)

        text.freeze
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
