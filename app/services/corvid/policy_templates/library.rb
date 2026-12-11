# frozen_string_literal: true

module Corvid
  module PolicyTemplates
    # Shipped templates and citation blocks. Every version is validated at
    # load and frozen. `Library.default` is the data under the engine root.
    class Library
      def self.default
        @default ||= new(root: Corvid::Engine.root.join("lib/corvid/data/policy_templates"))
      end

      def initialize(root:)
        @root = Pathname(root)
        @records = load_records
        @blocks = load_blocks
        freeze
      end

      def template_keys
        @records.keys.sort.freeze
      end

      def template(key, version: nil)
        record = @records.fetch(key.to_s) {
          raise UnknownTemplateError, "unknown template #{key}"
        }
        chosen = version.nil? ? record[:current] : PolicyTemplates.version!(version, "template #{key} version")
        record[:versions].fetch(chosen) {
          raise UnknownTemplateError, "unknown template #{key} version #{version}"
        }
      end

      def citation_block(key)
        @blocks.fetch(key.to_s) {
          raise UnknownCitationBlockError, "unknown citation block #{key}"
        }
      end

      private

      def load_records
        Dir.glob(@root.join("templates/*.yml").to_s).sort.each_with_object({}) { |path, loaded|
          key, record = load_template_file(path)
          loaded[key] = record
        }.freeze
      end

      def load_template_file(path)
        path = Pathname(path)
        key = path.basename(".yml").to_s
        data = read_yaml(path)
        unless data.is_a?(Hash)
          raise InvalidTemplateError, "template #{key} must be a mapping"
        end

        declared = data["key"]
        unless declared == key
          raise InvalidTemplateError, "template file #{key} declares key #{declared.inspect}"
        end

        versions = load_versions(key, data["versions"])
        current = PolicyTemplates.version!(data["current_version"], "template #{key} current_version")
        unless versions.key?(current)
          raise InvalidTemplateError, "template #{key} current_version is not among versions"
        end

        [ key, { current: current, versions: versions.freeze }.freeze ]
      end

      def load_versions(key, versions)
        unless versions.is_a?(Hash)
          raise InvalidTemplateError, "template #{key} versions must be a mapping"
        end

        loaded = {}
        versions.each do |raw, version_data|
          version = PolicyTemplates.version!(raw, "template #{key} version")
          if loaded.key?(version)
            raise InvalidTemplateError, "template #{key} repeats version #{version}"
          end

          loaded[version] = Template.from_shipped(key, version, version_data)
        end
        loaded
      end

      def load_blocks
        data = read_yaml(@root.join("citation_blocks.yml"))
        unless data.is_a?(Hash)
          raise InvalidTemplateError, "citation_blocks.yml must be a mapping"
        end

        data.each_with_object({}) { |(key, block), loaded|
          loaded[key.to_s] = CitationBlock.from_data(key: key, data: block, source: "default")
        }.freeze
      end

      def read_yaml(path)
        YAML.safe_load_file(path, permitted_classes: [ Date ])
      end
    end
  end
end
