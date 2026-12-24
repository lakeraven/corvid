# frozen_string_literal: true

require "set"

# Pure check: every function/trigger declared in migrations must appear in schema.rb.
module FxSchemaDeclarations
  module_function

  FX_NAME = /(?:"([^"]+)"|'([^']+)'|:(\w+))/
  FX_KEY = Struct.new(:kind, :name)

  def missing_fx_in_schema(migration_sources, schema_text)
    wanted = {}
    migration_sources.each { |src| apply_migration(src, wanted) }
    present_fn, present_tr = schema_fx_keys(sans_comments(schema_text))
    wanted.keys.sort_by { |k| [ k.kind, k.name ] }.reject { |key|
      case key.kind
      when :function then present_fn.include?(key.name)
      when :trigger then present_tr.include?(key.name)
      else false
      end
    }.map(&:name)
  end

  def sans_comments(text)
    text.lines.map { |l| l.match?(/^\s*#/) ? "\n" : l }.join
  end

  # Whole migration source minus rollback-only regions (def down, dir.down blocks).
  def without_rollback(text)
    lines = sans_comments(text).lines
    kept = []
    i = 0
    while i < lines.size
      line = lines[i]
      if (m = line.match(/^(\s*)def\s+(?:self\.)?down\b/)) ||
          (m = line.match(/^(\s*).*dir\.down\s+do\b/))
        indent = m[1]
        i += 1
        end_re = /^#{Regexp.escape(indent)}end\s*(?:#.*)?$/
        while i < lines.size && !lines[i].match?(end_re)
          i += 1
        end
        i += 1 if i < lines.size
      elsif line.match?(/dir\.down\s*\{/)
        i += 1
      else
        kept << line
        i += 1
      end
    end
    kept.join
  end

  def apply_migration(src, wanted)
    apply_events_in_order(without_rollback(src), wanted)
  end

  def apply_events_in_order(text, wanted)
    events = []
    scan_fx_events(text, events)
    events.sort_by(&:first).each { |_, op| op.call(wanted) }
  end

  def scan_fx_events(text, events)
    scan_with_index(text, /create_function\s*\(?\s*#{FX_NAME}/) do |m|
      events << [ m.begin(0), ->(w) { w[fx_key(:function, m)] = true } ]
    end
    scan_with_index(text, /create_trigger\s*\(?\s*#{FX_NAME}/) do |m|
      events << [ m.begin(0), ->(w) { w[fx_key(:trigger, m)] = true } ]
    end
    scan_with_index(text, /CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:\w+\.)?(\w+)/i) do |m|
      events << [ m.begin(0), ->(w) { w[FX_KEY.new(:function, m[1])] = true } ]
    end
    scan_with_index(text, /CREATE\s+TRIGGER\s+(\w+)/i) do |m|
      events << [ m.begin(0), ->(w) { w[FX_KEY.new(:trigger, m[1])] = true } ]
    end
    scan_with_index(text, /drop_function\s*\(?\s*#{FX_NAME}/) do |m|
      events << [ m.begin(0), ->(w) { w.delete(fx_key(:function, m)) } ]
    end
    scan_with_index(text, /drop_trigger\s*\(?\s*#{FX_NAME}/) do |m|
      events << [ m.begin(0), ->(w) { w.delete(fx_key(:trigger, m)) } ]
    end
  end

  def scan_with_index(text, pattern)
    text.to_enum(:scan, pattern).each { yield Regexp.last_match }
  end

  def fx_key(kind, match)
    FX_KEY.new(kind, match[1] || match[2] || match[3])
  end

  def schema_fx_keys(text)
    functions = Set.new
    triggers = Set.new
    text.scan(/create_function\s*\(?\s*#{FX_NAME}/) { |a, b, c| functions << (a || b || c) }
    text.scan(/create_trigger\s*\(?\s*#{FX_NAME}/) { |a, b, c| triggers << (a || b || c) }
    [ functions, triggers ]
  end

  def schema_trigger_names(text)
    _, triggers = schema_fx_keys(sans_comments(text))
    triggers.to_a
  end
end
