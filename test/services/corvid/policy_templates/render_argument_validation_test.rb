# frozen_string_literal: true

require "test_helper"
require "fileutils"
require_relative "../../../support/policy_template_fixtures"

class Corvid::PolicyTemplates::RenderArgumentValidationTest < ActiveSupport::TestCase
  SINGLE_LINE_VIOLATIONS = [
    [ "LF newline", "\n" ],
    [ "CR carriage return", "\r" ],
    [ "U+2028 line separator", "\u2028" ],
    [ "U+2029 paragraph separator", "\u2029" ]
  ].freeze

  INVALID_TENANT_VALUES = [
    [ "false", false ],
    [ "empty array", [] ],
    [ "empty hash", {} ],
    [ "integer", 123 ],
    [ "plain object", Object.new ]
  ].freeze

  include PolicyTemplateFixtures

  teardown do
    Corvid.reset_configuration!
  end

  def filled_library_root(citation_data: nil)
    body = <<~BODY.strip
      For {{recipient_name}} on {{notice_date}} auth {{authorization_number}} exp {{expiration_date}}.
      {{program_contact}}.
      {{citation_block}}
    BODY
    write_policy_template_library(
      body: body,
      citation: citation_data || filled_citation_override("note" => "Filled for tests."),
      tmpdir_prefix: "policy_templates_render_args"
    )
  end

  # -- 6. rendered_at nil ----------------------------------------------------

  test "rendered_at nil raises ArgumentError without producing a letter" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    assert_raises(ArgumentError) do
      Corvid::PolicyTemplates.render(
        TEMPLATE_KEY,
        tenant: TENANT_A,
        fields: valid_fields,
        library: library,
        rendered_at: nil
      )
    end
  ensure
    FileUtils.remove_entry(root) if root
  end

  # -- 2. rendered_at must not mutate caller Time ----------------------------

  test "rendered_at does not mutate caller Time timezone" do
    with_citation_override(filled_citation_override)
    t = Time.new(2026, 12, 11, 9, 0, 0, "-07:00")
    letter = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields, rendered_at: t
    )

    refute t.utc?
    assert_equal(-7 * 3600, t.utc_offset)
    assert_equal "2026-12-11T16:00:00Z", letter.audit["rendered_at"]
  end

  test "frozen Time renders with UTC audit timestamp" do
    with_citation_override(filled_citation_override)
    t = Time.new(2026, 12, 11, 9, 0, 0, "-07:00").freeze
    letter = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields, rendered_at: t
    )
    assert_equal "2026-12-11T16:00:00Z", letter.audit["rendered_at"]
  end

  test "DateTime rendered_at is accepted" do
    with_citation_override(filled_citation_override)
    rendered_at = DateTime.new(2026, 12, 11, 9, 0, 0, Rational(-7, 24))
    letter = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields, rendered_at: rendered_at
    )
    assert_equal "2026-12-11T16:00:00Z", letter.audit["rendered_at"]
  end

  test "Time.current rendered_at is accepted" do
    with_citation_override(filled_citation_override)
    rendered_at = Time.current
    letter = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields, rendered_at: rendered_at
    )
    assert_equal rendered_at.utc.iso8601, letter.audit["rendered_at"]
  end

  # -- 3. rendered_at type strictness ----------------------------------------

  test "rendered_at impostor with utc and iso8601 raises ArgumentError" do
    with_citation_override(filled_citation_override)
    impostor = Class.new do
      def utc
        Time.utc(2026, 12, 11, 16, 0, 0)
      end

      def iso8601
        "2026-12-11T16:00:00Z"
      end
    end.new

    refute impostor.is_a?(Time)
    refute impostor.is_a?(DateTime)
    refute impostor.is_a?(ActiveSupport::TimeWithZone)

    assert_raises(ArgumentError) do
      Corvid::PolicyTemplates.render(
        TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields, rendered_at: impostor
      )
    end
  end

  test "rendered_at Date raises ArgumentError" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    assert_raises(ArgumentError) do
      Corvid::PolicyTemplates.render(
        TEMPLATE_KEY,
        tenant: TENANT_A,
        fields: valid_fields,
        library: library,
        rendered_at: Date.new(2026, 12, 11)
      )
    end
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "rendered_at String raises ArgumentError" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    assert_raises(ArgumentError) do
      Corvid::PolicyTemplates.render(
        TEMPLATE_KEY,
        tenant: TENANT_A,
        fields: valid_fields,
        library: library,
        rendered_at: "2026-12-11T16:00:00Z"
      )
    end
  ensure
    FileUtils.remove_entry(root) if root
  end

  # -- 3. Field values are single line ---------------------------------------

  SINGLE_LINE_VIOLATIONS.each do |label, separator|
    test "field value with #{label} raises ArgumentError naming field without value" do
      root = filled_library_root
      library = Corvid::PolicyTemplates::Library.new(root: root)
      secret = "SYNTH-SECRET#{separator}TAIL"
      fields = valid_fields.merge(recipient_name: "Prefix#{secret}Suffix")
      error = assert_raises(ArgumentError) do
        Corvid::PolicyTemplates.render(
          TEMPLATE_KEY, tenant: TENANT_A, fields: fields, library: library
        )
      end
      assert_includes error.message, "recipient_name"
      refute_includes error.message, secret
    ensure
      FileUtils.remove_entry(root) if root
    end
  end

  # -- 4. tenant must be String or Symbol ------------------------------------

  INVALID_TENANT_VALUES.each do |label, bad_tenant|
    test "tenant #{label} raises MissingTenantContextError before other checks" do
      Corvid.configure do |c|
        c.policy_template_overrides = {
          TENANT_A => {
            "templates" => { TEMPLATE_KEY => false },
            "citation_blocks" => { CITATION_KEY => filled_citation_override }
          }
        }
      end
      assert_raises(Corvid::MissingTenantContextError) do
        Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: bad_tenant, fields: valid_fields)
      end
    end
  end

  test "tenant Symbol tenant-a resolves tenant-a citation override" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => { "citation_blocks" => { CITATION_KEY => filled_citation_override } }
      }
    end
    letter = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: :"tenant-a", fields: valid_fields
    )
    assert_equal "tenant_override", letter.audit["citation_block_source"]
    assert_includes letter.text, SYNTHETIC_CITATION_TEXT
  end
end
