# frozen_string_literal: true

require_relative "lib/corvid/version"

Gem::Specification.new do |spec|
  spec.name        = "corvid"
  spec.version     = Corvid::VERSION
  spec.authors     = [ "Lakeraven" ]
  spec.email       = [ "eng@lakeraven.com" ]
  spec.homepage    = "https://github.com/lakeraven/corvid"
  spec.summary     = "Case management engine for healthcare, social services, and benefit programs"
  spec.description = "EHR-agnostic Rails engine for managing service authorization workflows, " \
                     "referral tracking, eligibility verification, and budget obligations. " \
                     "PHI-tokenized at rest. Works with any FHIR R4 server via pluggable adapters."
  spec.license     = "AGPL-3.0-only"
  spec.metadata    = {
    "homepage_uri"      => "https://github.com/lakeraven/corvid",
    "source_code_uri"   => "https://github.com/lakeraven/corvid",
    "changelog_uri"     => "https://github.com/lakeraven/corvid/blob/main/CHANGELOG.md",
    "documentation_uri" => "https://github.com/lakeraven/corvid/tree/main/docs"
  }

  spec.required_ruby_version = ">= 4.0.0"

  spec.files = Dir.chdir(File.expand_path(__dir__)) do
    Dir["{app,config,db,lib}/**/*", "LICENSE", "NOTICE", "Rakefile", "README.md"]
  end

  # >= 8.1.4 because json 3.x dropped support for passing parser options as a
  # positional Hash. ActiveSupport::JSON.decode through 8.1.3.1 still calls
  # ::JSON.parse(json, options), so json >= 3 raises ArgumentError on every
  # jsonb read and on schema dumps of jsonb columns with defaults (#566).
  # 8.1.4 passes the options as keywords.
  spec.add_dependency "rails", "~> 8.1", ">= 8.1.4"
  spec.add_dependency "aasm", ">= 5.5", "< 7.0"
  spec.add_dependency "csv", ">= 3.0"
  # Migrations declare functions and triggers with create_function /
  # create_trigger, and schema.rb dumps and loads them (#1276).
  spec.add_dependency "fx", "0.13.0"
  spec.add_dependency "json", ">= 2.7", "< 4.0"
  spec.add_dependency "money-rails", "~> 3.0"
  spec.add_dependency "ostruct", "~> 0.6"
  spec.add_dependency "pg", "~> 1.5"
  spec.add_dependency "ulid", "~> 1.4"
end
