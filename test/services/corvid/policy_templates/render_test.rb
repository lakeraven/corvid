# frozen_string_literal: true

require "test_helper"
require "digest"
require "fileutils"

class Corvid::PolicyTemplates::RenderTest < ActiveSupport::TestCase
  TENANT = "tenant-render-test"
  AMBIENT_TENANT = "tenant-ambient-unused"
  TEMPLATE_KEY = "authorization_expired_notice"
  CITATION_KEY = "prc_authorization_expiry"

  def filled_library_root
    root = Dir.mktmpdir("policy_templates_render")
    templates_dir = File.join(root, "templates")
    FileUtils.mkdir_p(templates_dir)
    body = <<~BODY.strip
      Date: {{notice_date}}

      Dear {{recipient_name}},

      Authorization {{authorization_number}} expired on {{expiration_date}}.
      Contact {{program_contact}}.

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
    File.write(
      File.join(root, "citation_blocks.yml"),
      {
        CITATION_KEY => {
          "version" => 1,
          "status" => "filled",
          "cfr_sections" => [ "42 CFR 136.TEST" ],
          "retrieved_on" => "2026-12-01",
          "text" => "SYNTHETIC CITATION TEXT FOR TESTS",
          "note" => "Filled for render tests."
        }
      }.to_yaml(line_width: -1)
    )
    root
  end

  def valid_fields
    {
      notice_date: Date.new(2026, 3, 1),
      recipient_name: "Test Patient Alpha",
      authorization_number: "AUTH-0001",
      expiration_date: Date.new(2026, 2, 15),
      program_contact: "PRC Unit (555) 010-0000"
    }
  end

  # -- fail closed: tenant ---------------------------------------------------

  test "render raises MissingTenantContextError for nil tenant even with ambient tenant" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: nil, fields: valid_fields)
    end
  end

  test "render raises MissingTenantContextError for blank tenant" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: "", fields: valid_fields)
    end
  end

  test "render raises MissingTenantContextError for whitespace-only tenant" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: "  \t", fields: valid_fields)
    end
  end

  # -- fail closed: template / placeholder -----------------------------------

  test "unknown template key raises UnknownTemplateError" do
    assert_raises(Corvid::PolicyTemplates::UnknownTemplateError) do
      Corvid::PolicyTemplates.render("unknown_key", tenant: TENANT, fields: valid_fields)
    end
  end

  test "default library placeholder citation refuses render with UnfilledPlaceholderError" do
    error = assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT, fields: valid_fields)
    end
    assert_includes error.message, TEMPLATE_KEY
    assert_includes error.message, CITATION_KEY
    assert_match(/fill/i, error.message)
  end

  # -- fields ----------------------------------------------------------------

  test "missing required field raises MissingFieldError naming the field" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    fields = valid_fields.merge(recipient_name: nil)
    error = assert_raises(Corvid::PolicyTemplates::MissingFieldError) do
      Corvid::PolicyTemplates.render(
        TEMPLATE_KEY, tenant: TENANT, fields: fields, library: library
      )
    end
    assert_includes error.message, "recipient_name"
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "blank required field raises MissingFieldError" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    fields = valid_fields.merge(authorization_number: "   ")
    assert_raises(Corvid::PolicyTemplates::MissingFieldError) do
      Corvid::PolicyTemplates.render(
        TEMPLATE_KEY, tenant: TENANT, fields: fields, library: library
      )
    end
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "unknown field in fields hash raises ArgumentError" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    assert_raises(ArgumentError) do
      Corvid::PolicyTemplates.render(
        TEMPLATE_KEY,
        tenant: TENANT,
        fields: valid_fields.merge(extra_token: "value"),
        library: library
      )
    end
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "non-string non-date field value raises ArgumentError" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    assert_raises(ArgumentError) do
      Corvid::PolicyTemplates.render(
        TEMPLATE_KEY,
        tenant: TENANT,
        fields: valid_fields.merge(program_contact: 12_345),
        library: library
      )
    end
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "dates are substituted as ISO dates" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    letter = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: TENANT, fields: valid_fields, library: library
    )
    assert_includes letter.text, "2026-03-01"
    assert_includes letter.text, "2026-02-15"
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "field keys may be strings or symbols" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    string_fields = valid_fields.transform_keys(&:to_s)
    letter = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: TENANT, fields: string_fields, library: library
    )
    assert_includes letter.text, "Test Patient Alpha"
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "substitution is single pass and does not expand nested template tokens in values" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    fields = valid_fields.merge(
      recipient_name: "Name with {{citation_block}} and {{notice_date}} literals"
    )
    letter = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY, tenant: TENANT, fields: fields, library: library
    )
    assert_includes letter.text, "{{citation_block}}"
    assert_includes letter.text, "{{notice_date}}"
    assert_includes letter.text, "42 CFR 136.TEST"
  ensure
    FileUtils.remove_entry(root) if root
  end

  # -- successful render -----------------------------------------------------

  test "filled library renders citation block sections text and retrieved_on line" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    rendered_at = Time.zone.parse("2026-04-01 15:30:00 UTC")
    letter = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY,
      tenant: TENANT,
      fields: valid_fields,
      library: library,
      rendered_at: rendered_at
    )
    assert_includes letter.text, "42 CFR 136.TEST"
    assert_includes letter.text, "SYNTHETIC CITATION TEXT FOR TESTS"
    assert_includes letter.text, "Source: eCFR, retrieved 2026-12-01"
    assert_includes letter.text, "AUTH-0001"
  ensure
    FileUtils.remove_entry(root) if root
  end

  # -- audit -----------------------------------------------------------------

  test "RenderedLetter audit is frozen with string keys and no field values" do
    root = filled_library_root
    library = Corvid::PolicyTemplates::Library.new(root: root)
    rendered_at = Time.zone.parse("2026-04-01 15:30:00 UTC")
    letter = Corvid::PolicyTemplates.render(
      TEMPLATE_KEY,
      tenant: TENANT,
      fields: valid_fields,
      library: library,
      rendered_at: rendered_at
    )
    audit = letter.audit
    assert audit.frozen?
    assert audit.keys.all? { |k| k.is_a?(String) }
    %w[
      tenant template_key template_version template_source template_digest
      citation_block_key citation_block_version citation_block_source citation_block_digest
      cfr_sections rendered_at
    ].each { |key| assert audit.key?(key), "expected audit key #{key}" }
    template = library.template(TEMPLATE_KEY)
    citation = library.citation_block(CITATION_KEY)
    assert_equal TENANT, audit["tenant"]
    assert_equal TEMPLATE_KEY, audit["template_key"]
    assert_equal 1, audit["template_version"]
    assert_equal "default", audit["template_source"]
    assert_equal template.digest, audit["template_digest"]
    assert_equal CITATION_KEY, audit["citation_block_key"]
    assert_equal 1, audit["citation_block_version"]
    assert_equal citation.digest, audit["citation_block_digest"]
    assert_equal [ "42 CFR 136.TEST" ], audit["cfr_sections"]
    assert_equal rendered_at.iso8601, audit["rendered_at"]
    refute_includes audit.values.compact.join(" "), "Test Patient Alpha"
    refute_includes audit.values.compact.join(" "), "AUTH-0001"
  ensure
    FileUtils.remove_entry(root) if root
  end
end
