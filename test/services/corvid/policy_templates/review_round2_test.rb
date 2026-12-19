# frozen_string_literal: true

require "test_helper"
require "digest"
require "fileutils"
require "json"

class Corvid::PolicyTemplates::ReviewRound2Test < ActiveSupport::TestCase
  TENANT_A = "tenant-a"
  TENANT_B = "tenant-b"
  TEMPLATE_KEY = "authorization_expired_notice"
  CITATION_KEY = "prc_authorization_expiry"
  SYNTHETIC_CITATION_TEXT = "SYNTHETIC CITATION TEXT FOR TESTS"
  BRAILLE_BLANK = "\u2800"

  # One assertion per code point, four contexts each (table-driven below).
  VISIBLY_BLANK_CASES = [
    [ "U+2800 braille blank", "\u2800" ],
    [ "U+3164 hangul filler", "\u3164" ],
    [ "U+115F hangul choseong filler", "\u115F" ],
    [ "U+1160 hangul jungseong filler", "\u1160" ],
    [ "U+FFA0 halfwidth hangul filler", "\uFFA0" ],
    [ "U+00AD soft hyphen", "\u00AD" ],
    [ "U+034F grapheme joiner", "\u034F" ],
    [ "U+180E mongolian vowel separator", "\u180E" ],
    [ "U+2063 invisible separator", "\u2063" ],
    [ "U+200E left-to-right mark", "\u200E" ],
    [ "U+200F right-to-left mark", "\u200F" ],
    [ "U+E0020 tag space", "\u{E0020}" ],
    [ "U+001F unit separator", "\u001F" ],
    [ "U+0000 null", "\u0000" ],
    [ "mixed nbsp braille hangul", "\u00A0\u2800\u3164" ]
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

  def filled_library_root(citation_data: nil)
    root = Dir.mktmpdir("policy_templates_round2")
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
      "note" => "Filled for round-2 tests."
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

  # -- 1. Visibly blank (table-driven) ---------------------------------------

  VISIBLY_BLANK_CASES.each do |label, blank|
    test "visibly blank #{label} as citation override text refuses render" do
      with_citation_override(filled_citation_override("text" => blank))
      assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
        Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
      end
    end

    test "visibly blank #{label} as sole cfr_sections entry refuses render" do
      with_citation_override(filled_citation_override("cfr_sections" => [ blank ]))
      assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
        Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
      end
    end

    test "visibly blank #{label} as recipient_name raises MissingFieldError" do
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

    test "visibly blank #{label} as tenant raises MissingTenantContextError" do
      assert_raises(Corvid::MissingTenantContextError) do
        Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: blank, fields: valid_fields)
      end
    end
  end

  # Positive controls (must still render or accept content).

  test "visibly non-blank citation text A still renders" do
    with_citation_override(filled_citation_override("text" => "A"))
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    assert_includes letter.text, "A"
  end

  test "visibly non-blank citation text section symbol and digit still renders" do
    with_citation_override(filled_citation_override("text" => "\u00A7 1"))
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    assert_includes letter.text, "\u00A7 1"
  end

  test "citation text padded with braille blank on both ends uses unpadded digest" do
    stripped_digest = Digest::SHA256.hexdigest(SYNTHETIC_CITATION_TEXT)
    padded_text = "#{BRAILLE_BLANK}#{SYNTHETIC_CITATION_TEXT}#{BRAILLE_BLANK}"

    with_citation_override(filled_citation_override("text" => padded_text))
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    block = Corvid::PolicyTemplates::CitationBlock.from_data(
      key: CITATION_KEY,
      data: filled_citation_override("text" => padded_text),
      source: "tenant_override"
    )

    assert_equal SYNTHETIC_CITATION_TEXT, block.text
    assert_equal stripped_digest, block.digest
    assert_equal stripped_digest, letter.audit["citation_block_digest"]
  end

  test "recipient_name with non-Latin letter still renders" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    fields = valid_fields.merge(recipient_name: "\u00D1ame Test")
    letter = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: TENANT_A, fields: fields, library: library
    )
    assert_includes letter.text, "\u00D1ame Test"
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

  # -- 4. Override shape strict at render ------------------------------------

  test "tenant override entry with typo key template raises InvalidTemplateError at render" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "template" => {
            TEMPLATE_KEY => template_override_payload
          },
          "citation_blocks" => { CITATION_KEY => filled_citation_override }
        }
      }
    end
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "templates bucket that is not a Hash raises InvalidTemplateError at render" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "templates" => [ template_override_payload ],
          "citation_blocks" => { CITATION_KEY => filled_citation_override }
        }
      }
    end
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "citation_blocks bucket that is not a Hash raises InvalidTemplateError at render" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "citation_blocks" => [ filled_citation_override ]
        }
      }
    end
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "template override entry that is not a Hash raises InvalidTemplateError at render" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "templates" => { TEMPLATE_KEY => false },
          "citation_blocks" => { CITATION_KEY => filled_citation_override }
        }
      }
    end
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "tenant override entry that is not a Hash raises InvalidTemplateError at render" do
    Corvid.configure do |c|
      c.policy_template_overrides = { TENANT_A => "not-a-hash" }
    end
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "another tenant without overrides still refuses placeholder citation" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "templates" => { TEMPLATE_KEY => false },
          "citation_blocks" => { CITATION_KEY => filled_citation_override }
        }
      }
    end
    assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_B, fields: valid_fields)
    end
  end

  # -- 5. RenderedLetter JSON omits letter and field values --------------------

  test "RenderedLetter as_json and to_json contain audit not letter or field values" do
    letter = render_filled_letter
    json_hash = letter.as_json
    json_string = letter.to_json

    [ json_hash, json_string ].each do |form|
      payload = form.is_a?(Hash) ? form.to_json : form
      refute_includes payload, "Test Patient Alpha"
      refute_includes payload, "AUTH-0001"
      refute_includes payload, letter.text
      assert_includes payload, "template_key"
    end
  end

  private

  def template_override_payload
    {
      "version" => 1,
      "body" => <<~BODY.strip,
        For {{recipient_name}} on {{notice_date}}.
        {{citation_block}}
      BODY
      "citation_block" => CITATION_KEY,
      "required_fields" => %w[notice_date recipient_name]
    }
  end
end
