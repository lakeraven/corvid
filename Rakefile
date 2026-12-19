# frozen_string_literal: true

require "bundler/setup"
require "bundler/gem_tasks"
require "rake/testtask"

# Lib-only tests don't need Rails
Rake::TestTask.new(:test_lib) do |t|
  t.libs << "test"
  t.libs << "lib"
  t.test_files = FileList["test/corvid_test.rb", "test/corvid/**/*_test.rb"]
  t.verbose = false
end

# Model and integration tests use the dummy Rails app
Rake::TestTask.new(:test_models) do |t|
  t.libs << "test"
  t.libs << "lib"
  t.test_files = FileList[
    "test/models/**/*_test.rb",
    "test/jobs/**/*_test.rb",
    "test/services/**/*_test.rb",
    "test/controllers/**/*_test.rb",
    "test/rulesets/**/*_test.rb",
    "test/lib/tasks/**/*_test.rb",
    "test/lib/corvid/**/*_test.rb"
  ]
  t.verbose = false
end

# Changelog fragment tooling (tools/, changelog.d/); no Rails needed
Rake::TestTask.new(:test_tools) do |t|
  t.libs << "test"
  t.test_files = FileList["test/tools/**/*_test.rb"]
  t.verbose = false
end

task test: [ :test_lib, :test_models, :test_tools ]
load File.expand_path("tools/release_guard.rake", __dir__)

# Changelog fragments (changelog.d/): one file per PR, assembled into CHANGELOG.md at release.
namespace :changelog do
  fragments_dir = File.expand_path("changelog.d", __dir__)
  changelog = File.expand_path("CHANGELOG.md", __dir__)

  desc "Validate every changelog fragment in changelog.d/"
  task :check do
    require_relative "tools/changelog_fragments"
    puts "changelog:check: #{Fragments.check(fragments_dir)} fragment(s) valid"
  rescue Fragments::Error => e
    abort "changelog:check: #{e.message}"
  end

  desc "Insert the fragments under [Unreleased] in CHANGELOG.md and delete them (the release step commits)"
  task :assemble do
    require_relative "tools/changelog_fragments"
    result = Fragments.apply(changelog_path: changelog, dir: fragments_dir)
    if result.files.empty?
      puts "changelog:assemble: no fragments, CHANGELOG.md unchanged"
    else
      puts "changelog:assemble: wrote #{result.files.size} fragment(s) into CHANGELOG.md and deleted #{result.files.map { |f| File.basename(f) }.join(', ')}"
    end
  rescue Fragments::Error => e
    abort "changelog:assemble: #{e.message}"
  end
end

# Generated data dictionary (corvid#977): docs/data-dictionary.md from the test schema
# plus db/data_dictionary.yml. The dummy app loads inside the tasks so the rest of this
# Rakefile stays Rails-free.
namespace :data_dictionary do
  load_dictionary = lambda do
    ENV["RAILS_ENV"] ||= "test"
    require File.expand_path("test/dummy/config/environment", __dir__)
    require "yaml"
    path = Corvid::DataDictionary::DESCRIPTIONS_PATH
    abort "data_dictionary: #{path} is missing" unless File.exist?(path)
    [ ActiveRecord::Base.connection, YAML.safe_load_file(path) || {} ]
  end

  desc "Write docs/data-dictionary.md from the test schema and db/data_dictionary.yml"
  task :generate do
    connection, descriptions = load_dictionary.call
    dictionary = Corvid::DataDictionary.new(connection: connection, descriptions: descriptions)
    errors = dictionary.errors
    abort "data_dictionary:generate: fix db/data_dictionary.yml first:\n  #{errors.join("\n  ")}" if errors.any?

    File.write(Corvid::DataDictionary::OUTPUT_PATH, dictionary.render)
    puts "data_dictionary:generate: wrote #{Corvid::DataDictionary::OUTPUT_PATH}"
  end

  desc "Fail when a column is undescribed or docs/data-dictionary.md is stale"
  task :check do
    connection, descriptions = load_dictionary.call
    output = Corvid::DataDictionary::OUTPUT_PATH
    committed = File.exist?(output) ? File.read(output) : nil
    messages = Corvid::DataDictionary.verify(connection: connection, descriptions: descriptions, committed: committed)
    abort "data_dictionary:check: failed:\n  #{messages.join("\n  ")}" if messages.any?

    puts "data_dictionary:check: ok"
  end
end

task default: :test
