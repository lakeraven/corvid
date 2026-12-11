# frozen_string_literal: true

require "test_helper"
require "digest"
require "fileutils"

class Corvid::PolicyTemplates::ReviewRound3Test < ActiveSupport::TestCase
  TENANT_A = "tenant-a"
  TENANT_B = "tenant-b"
  TEMPLATE_KEY = "authorization_expired_notice"
  CITATION_KEY = "prc_authorization_expiry"
  SYNTHETIC_CITATION_TEXT = "SYNTHETIC CITATION TEXT FOR TESTS"
  BAD_TEMPLATE_OVERRIDE_KEY = "authorisation_expired_notice"
  LONE_COMBINING_ACUTE = "\u0301"

  # One assertion per value, four contexts each (table-driven below).
  POSITIVE_VISIBILITY_BLANK_CASES = [
    [ "U+1D159 musical null notehead", "\u{1D159}" ],
    [ "U+13441", "\u{13441}" ],
    [ "U+13442", "\u{13442}" ],
    [ "U+16FE4", "\u{16FE4}" ],
    [ "lone combining acute", LONE_COMBINING_ACUTE ],
    [ "tifinagh YAZZ with hamza", "\u2D7F" ],
    [ "three hyphens", "---" ],
    [ "section sign alone", "\u00A7" ]
  ].freeze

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

  teardown do
    Corvid.reset_configuration!
  end

  def valid_fields
    {
      notice_date: "2026-03-01",
      recipient_name: "Test Patient Alpha",
      authorization_number: "AUTH-0001",
      expiration_date: "2026-02-15",
      program_contact: "PRC Contact Line"
    }
  end

  def filled_citation_override(overrides = {})
    {
      "version" => 1,
      "status" => "filled",
      "cfr_sections" => [ "42 CFR 136.TEST" ],
      "retrieved_on" => "2026-12-01",
      "text" => SYNTHETIC_CITATION_TEXT
    }.merge(overrides)
  end

  def with_citation_override(citation_data)
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => { "citation_blocks" => { CITATION_KEY => citation_data } }
      }
    end
  end

  def with_bad_template_override_key(extra_templates: {})
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "templates" => {
            BAD_TEMPLATE_OVERRIDE_KEY => template_override_payload(
              body: "OVERRIDE BODY MUST NOT APPEAR {{citation_block}}"
            )
          }.merge(extra_templates),
          "citation_blocks" => { CITATION_KEY => filled_citation_override }
        }
      }
    end
  end

  def filled_library_root(citation_data: nil)
    root = Dir.mktmpdir("policy_templates_round3")
    templates_dir = File.join(root, "templates")
    FileUtils.mkdir_p(templates_dir)
    body = <<~BODY.strip
      For {{recipient_name}} on {{notice_date}} auth {{authorization_number}} exp {{expiration_date}}.
      {{program_contact}}.
      {{citation_block}}
    BODY
    File.write(
      File.join(templates_dir, "#{TEMPLATE_KEY}.yml"),
      {
        "key" => TEMPLATE_KEY,
        "current_version" => 1,
        "versions" => {
          "1" => {
            "citation_block" => CITATION_KEY,
            "required_fields" => %w[
              notice_date recipient_name authorization_number expiration_date program_contact
            ],
            "body" => body
          }
        }
      }.to_yaml(line_width: -1)
    )
    citation = citation_data || {
      "version" => 1,
      "status" => "filled",
      "cfr_sections" => [ "42 CFR 136.TEST" ],
      "retrieved_on" => "2026-12-01",
      "text" => SYNTHETIC_CITATION_TEXT,
      "note" => "Filled for round-3 tests."
    }
    File.write(
      File.join(root, "citation_blocks.yml"),
      { CITATION_KEY => citation }.to_yaml(line_width: -1)
    )
    root
  end

  def render_filled_letter(**options)
    with_citation_override(filled_citation_override)
    Corvid::PolicyTemplates.render(
      TEMPLATE_KEY,
      tenant: TENANT_A,
      fields: valid_fields,
      **options
    )
  end

  # -- 1. Template override keys must be shipped templates -------------------

  test "non-shipped template override key raises InvalidTemplateError naming key for any render" do
    with_bad_template_override_key
    error = assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
    assert_includes error.message, BAD_TEMPLATE_OVERRIDE_KEY
  end

  test "non-shipped template override key does not fall back to shipped body" do
    with_bad_template_override_key
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "another tenant without bad template override keys still refuses placeholder citation" do
    with_bad_template_override_key
    assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_B, fields: valid_fields)
    end
  end

  test "unknown requested template key raises UnknownTemplateError before override key validation" do
    with_bad_template_override_key
    assert_raises(Corvid::PolicyTemplates::UnknownTemplateError) do
      Corvid::PolicyTemplates.render("not_in_library", tenant: TENANT_A, fields: {})
    end
  end

  # -- 2. Positive visibility (table-driven) ---------------------------------

  POSITIVE_VISIBILITY_BLANK_CASES.each do |label, blank|
    test "positive visibility blank #{label} as citation override text refuses render" do
      with_citation_override(filled_citation_override("text" => blank))
      assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
        Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
      end
    end

    test "positive visibility blank #{label} as sole cfr_sections entry refuses render" do
      with_citation_override(filled_citation_override("cfr_sections" => [ blank ]))
      assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
        Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
      end
    end

    test "positive visibility blank #{label} as recipient_name raises MissingFieldError" do
      root = filled_library_root
      library = Corvid::PolicyTemplates::Library.new(root: root)
      fields = valid_fields.merge(recipient_name: blank)
      assert_raises(Corvid::PolicyTemplates::MissingFieldError) do
        Corvid::PolicyTemplates.render(
          TEMPLATE_KEY, tenant: TENANT_A, fields: fields, library: library
        )
      end
    ensure
      FileUtils.remove_entry(root) if root
    end

    test "positive visibility blank #{label} as tenant raises MissingTenantContextError" do
      assert_raises(Corvid::MissingTenantContextError) do
        Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: blank, fields: valid_fields)
      end
    end
  end

  test "positive visibility section sign with digit still renders citation text" do
    with_citation_override(filled_citation_override("text" => "\u00A7 1"))
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    assert_includes letter.text, "\u00A7 1"
  end

  test "positive visibility capital N with tilde still renders citation text" do
    with_citation_override(filled_citation_override("text" => "\u00D1"))
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    assert_includes letter.text, "\u00D1"
  end

  test "positive visibility recipient_name O'Test-Name still renders" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    fields = valid_fields.merge(recipient_name: "O'Test-Name")
    letter = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: TENANT_A, fields: fields, library: library
    )
    assert_includes letter.text, "O'Test-Name"
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "positive visibility cfr section 42 CFR 136.TEST still renders" do
    with_citation_override(filled_citation_override)
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    assert_includes letter.text, "42 CFR 136.TEST"
  end

  test "positive visibility tenant tenant-a still renders" do
    with_citation_override(filled_citation_override)
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    assert_equal TENANT_A, letter.audit["tenant"]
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

  # -- 5. RenderedLetter#to_yaml omits letter and field values ---------------

  test "RenderedLetter to_yaml contains template_key not letter or field values" do
    letter = render_filled_letter
    yaml = letter.to_yaml

    refute_includes yaml, "Test Patient Alpha"
    refute_includes yaml, "AUTH-0001"
    refute_includes yaml, letter.text
    assert_includes yaml, "template_key"
  end

  private

  def template_override_payload(body:)
    {
      "version" => 1,
      "body" => body,
      "citation_block" => CITATION_KEY,
      "required_fields" => %w[
        notice_date recipient_name authorization_number expiration_date program_contact
      ]
    }
  end
end
