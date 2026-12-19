# frozen_string_literal: true

require "test_helper"
require "digest"
require "fileutils"
require "json"

class Corvid::PolicyTemplates::ReviewRound1Test < ActiveSupport::TestCase
  TENANT_A = "tenant-a"
  TEMPLATE_KEY = "authorization_expired_notice"
  CITATION_KEY = "prc_authorization_expiry"
  SYNTHETIC_CITATION_TEXT = "SYNTHETIC CITATION TEXT FOR TESTS"
  NBSP = "\u00A0"
  ZWSP = "\u200B"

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

  def minimal_override_body(extra_content = "")
    <<~BODY.strip
      For {{recipient_name}} on {{notice_date}} auth {{authorization_number}} exp {{expiration_date}}.
      {{program_contact}}.
      #{extra_content}
      {{citation_block}}
    BODY
  end

  def filled_library_root(citation_data: nil)
    root = Dir.mktmpdir("policy_templates_round1")
    templates_dir = File.join(root, "templates")
    FileUtils.mkdir_p(templates_dir)
    body = minimal_override_body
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
      "note" => "Filled for round-1 tests."
    }
    File.write(
      File.join(root, "citation_blocks.yml"),
      { CITATION_KEY => citation }.to_yaml(line_width: -1)
    )
    root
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

  # -- 2. Audit pins citation as rendered ------------------------------------

  test "audit includes citation_block_retrieved_on matching rendered citation" do
    with_citation_override(filled_citation_override)
    rendered_at = Time.zone.parse("2026-04-01 12:00:00 UTC")
    letter = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields, rendered_at: rendered_at
    )
    assert_equal "2026-12-01", letter.audit["citation_block_retrieved_on"]
  end

  test "audit differs when retrieved_on differs but rendered_at is the same" do
    rendered_at = Time.zone.parse("2026-04-01 12:00:00 UTC")

    with_citation_override(filled_citation_override("retrieved_on" => "2026-12-01"))
    audit_a = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields, rendered_at: rendered_at
    ).audit

    Corvid.reset_configuration!
    with_citation_override(filled_citation_override("retrieved_on" => "2020-01-01"))
    audit_b = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields, rendered_at: rendered_at
    ).audit

    assert_equal rendered_at.iso8601, audit_a["rendered_at"]
    assert_equal audit_a["rendered_at"], audit_b["rendered_at"]
    refute_equal audit_a, audit_b
  end

  test "citation text digest uses stripped text and padded override matches unpadded" do
    stripped_digest = Digest::SHA256.hexdigest(SYNTHETIC_CITATION_TEXT)
    padded_text = "  #{SYNTHETIC_CITATION_TEXT} \n\n"

    root = filled_library_root(
      citation_data: {
        "version" => 1,
        "status" => "filled",
        "cfr_sections" => [ "42 CFR 136.TEST" ],
        "retrieved_on" => "2026-12-01",
        "text" => padded_text,
        "note" => "Padded text."
      }
    )
    library = Corvid::PolicyTemplates::Library.new(root: root)
    citation = library.citation_block(CITATION_KEY)
    letter_padded = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields, library: library
    )

    assert_equal SYNTHETIC_CITATION_TEXT, citation.text
    assert_equal stripped_digest, citation.digest
    assert_equal stripped_digest, letter_padded.audit["citation_block_digest"]

    root_plain = filled_library_root
    library_plain = Corvid::PolicyTemplates::Library.new(root: root_plain)
    letter_plain = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields, library: library_plain
    )
    assert_equal stripped_digest, letter_plain.audit["citation_block_digest"]
  ensure
    FileUtils.remove_entry(root) if root
    FileUtils.remove_entry(root_plain) if defined?(root_plain) && root_plain
  end

  # -- 3. Audit immutability and no input aliasing ---------------------------

  test "audit tenant is not aliased to caller mutable string" do
    with_citation_override(filled_citation_override)
    t = +"tenant-a"
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: t, fields: valid_fields)
    t << "-changed"
    assert_equal "tenant-a", letter.audit["tenant"]
  end

  test "audit string values and cfr_sections are deeply frozen" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    letter = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY,
      tenant: TENANT_A,
      fields: valid_fields,
      library: library,
      rendered_at: Time.zone.parse("2026-04-01 12:00:00 UTC")
    )
    audit = letter.audit
    audit.each_value do |value|
      assert value.frozen?, "expected frozen audit value #{value.inspect}" if value.is_a?(String)
    end
    assert_raises(FrozenError) { audit["rendered_at"] << "x" }
    assert audit["cfr_sections"].frozen?
    audit["cfr_sections"].each { |section| assert section.frozen? }
  ensure
    FileUtils.remove_entry(root) if root
  end

  # -- 4. Malformed template tokens ------------------------------------------

  test "tenant template override with spaced token raises InvalidTemplateError at render" do
    body = minimal_override_body("{{ recipient_name }}")
    configure_template_override(body)
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "tenant template override with hyphenated token raises InvalidTemplateError at render" do
    body = minimal_override_body("{{recipient-name}}")
    configure_template_override(body)
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "tenant template override with stray open brace raises InvalidTemplateError at render" do
    body = minimal_override_body("stray {{ before cite")
    configure_template_override(body)
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "tmpdir library body with malformed token raises InvalidTemplateError at load" do
    body = minimal_override_body("{{ recipient_name }}")
    root = build_library_root_with_body(body)
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates::Library.new(root: root)
    end
  ensure
    FileUtils.remove_entry(root) if root
  end

  # -- 5. Strict versions ----------------------------------------------------

  %w[1_0 1.0].each do |bad_version|
    test "template override version #{bad_version.inspect} raises InvalidTemplateError at render" do
      configure_template_override(minimal_override_body, version: bad_version)
      assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
        Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
      end
    end
  end

  test "template override version with surrounding spaces raises InvalidTemplateError at render" do
    configure_template_override(minimal_override_body, version: " 7 ")
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "template override version zero raises InvalidTemplateError at render" do
    configure_template_override(minimal_override_body, version: 0)
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "template override version true raises InvalidTemplateError at render" do
    configure_template_override(minimal_override_body, version: true)
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "citation override version 1_0 raises InvalidTemplateError at render" do
    with_citation_override(filled_citation_override("version" => "1_0"))
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "citation override accepts Integer 3 as version 3" do
    with_citation_override(filled_citation_override("version" => 3))
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    assert_equal 3, letter.audit["citation_block_version"]
  end

  test "citation override accepts String 3 as version 3" do
    with_citation_override(filled_citation_override("version" => "3"))
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    assert_equal 3, letter.audit["citation_block_version"]
  end

  test "template override accepts String 3 as version 3" do
    configure_template_override(minimal_override_body, version: "3")
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    assert_equal 3, letter.audit["template_version"]
  end

  test "template override accepts Integer 3 as version 3" do
    configure_template_override(minimal_override_body, version: 3)
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    assert_equal 3, letter.audit["template_version"]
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

  # -- 7. RenderedLetter inspect / to_s --------------------------------------

  test "RenderedLetter inspect and to_s omit field values but mention template key" do
    with_citation_override(filled_citation_override)
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    [ letter.inspect, letter.to_s ].each do |form|
      refute_includes form, "Test Patient Alpha"
      refute_includes form, "AUTH-0001"
      assert_includes form, TEMPLATE_KEY
    end
  end

  private

  def configure_template_override(body, version: 1)
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "templates" => {
            TEMPLATE_KEY => {
              "version" => version,
              "body" => body,
              "citation_block" => CITATION_KEY,
              "required_fields" => %w[
                notice_date recipient_name authorization_number expiration_date program_contact
              ]
            }
          },
          "citation_blocks" => { CITATION_KEY => filled_citation_override }
        }
      }
    end
  end

  def build_library_root_with_body(body)
    root = Dir.mktmpdir("policy_templates_round1_lib")
    templates_dir = File.join(root, "templates")
    FileUtils.mkdir_p(templates_dir)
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
    File.write(
      File.join(root, "citation_blocks.yml"),
      {
        CITATION_KEY => {
          "version" => 1,
          "status" => "filled",
          "cfr_sections" => [ "42 CFR 136.TEST" ],
          "retrieved_on" => "2026-12-01",
          "text" => SYNTHETIC_CITATION_TEXT,
          "note" => "Filled."
        }
      }.to_yaml(line_width: -1)
    )
    root
  end
end
