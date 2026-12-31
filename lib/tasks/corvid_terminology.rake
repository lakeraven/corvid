# frozen_string_literal: true

namespace :corvid do
  namespace :terminology do
    desc "Load a local IHS SCB table: rake corvid:terminology:load[path,table]"
    task :load, [ :path, :table ] => :environment do |_t, args|
      table = args[:table].to_s
      parsed = Corvid::Terminology::ScbTableParser.parse(args[:path].to_s, table:)
      puts "table: #{table}"
      puts(parsed.source_rows.nil? ? "source rows: not read" : "source rows: #{parsed.source_rows}")
      unless parsed.ok?
        puts "loaded concepts: 0"
        puts "rejected rows: #{parsed.rejected.size}"
        parsed.rejected.each { |line, reason| puts "  line #{line}: #{reason}" }
        parsed.errors.each { |error| puts "refused: #{error}" }
        puts "result: refused"
        exit 1
      end
      published = Corvid::Terminology::CodeSystemPublisher.new.publish(parsed.code_system)
      loaded = %i[published unchanged].include?(published.status) ? parsed.loaded : 0
      puts "loaded concepts: #{loaded}"
      puts "rejected rows: 0"
      if published.status == :published then puts "result: published"
      elsif published.status == :unchanged then puts "result: unchanged"
      else
        puts "result: could-not-publish (#{published.reason})"
        exit 1
      end
    end
  end
end
