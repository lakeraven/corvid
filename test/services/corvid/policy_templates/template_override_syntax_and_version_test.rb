# frozen_string_literal: true

require "test_helper"
require "fileutils"
require_relative "../../../support/policy_template_fixtures"

class Corvid::PolicyTemplates::TemplateOverrideSyntaxAndVersionTest < ActiveSupport::TestCase
  include PolicyTemplateFixtures

  teardown do
    Corvid.reset_configuration!
  end

  def minimal_override_body(extra_content = "")
    <<~BODY.strip
      For {{recipient_name}} on {{notice_date}} auth {{authorization_number}} exp {{expiration_date}}.
      {{program_contact}}.
      #{extra_content}
      {{citation_block}}
    BODY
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
    write_policy_template_library(
      body: body,
      citation: filled_citation_override("note" => "Filled."),
      tmpdir_prefix: "policy_templates_syntax_version"
    )
  end
end
