# frozen_string_literal: true

require "test_helper"
require "digest"
require "fileutils"
require_relative "../../../support/policy_template_fixtures"

class Corvid::PolicyTemplates::BlankValueRefusalTest < ActiveSupport::TestCase
  NBSP = "\u00A0"
  ZWSP = "\u200B"
  BRAILLE_BLANK = "\u2800"
  LONE_COMBINING_ACUTE = "\u0301"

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
      tmpdir_prefix: "policy_templates_blank_value"
    )
  end

  # -- 1. Unicode blankness --------------------------------------------------

  test "unicode-blank citation override text refuses render" do
    with_citation_override(filled_citation_override("text" => "#{NBSP}#{ZWSP}"))
    assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "unicode-blank citation override cfr_sections entry refuses render" do
    with_citation_override(filled_citation_override("cfr_sections" => [ NBSP ]))
    assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "unicode-blank recipient_name raises MissingFieldError" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    fields = valid_fields.merge(recipient_name: "#{NBSP}#{ZWSP}")
    assert_raises(Corvid::PolicyTemplates::MissingFieldError) do
      Corvid::PolicyTemplates.render(
        TEMPLATE_KEY, tenant: TENANT_A, fields: fields, library: library
      )
    end
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "unicode-blank tenant nbsp raises MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: NBSP, fields: valid_fields)
    end
  end

  test "unicode-blank tenant zero-width space raises MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: ZWSP, fields: valid_fields)
    end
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
end
