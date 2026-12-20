# frozen_string_literal: true

require "test_helper"
require_relative "../../../support/policy_template_fixtures"

class Corvid::PolicyTemplates::TenantOverrideShapeTest < ActiveSupport::TestCase
  TENANT_B = "tenant-b"
  BAD_TEMPLATE_OVERRIDE_KEY = "authorisation_expired_notice"

  include PolicyTemplateFixtures

  teardown do
    Corvid.reset_configuration!
  end

  def with_bad_template_override_key(extra_templates: {})
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "templates" => {
            BAD_TEMPLATE_OVERRIDE_KEY => shipped_key_template_override_payload(
              body: "OVERRIDE BODY MUST NOT APPEAR {{citation_block}}"
            )
          }.merge(extra_templates),
          "citation_blocks" => { CITATION_KEY => filled_citation_override }
        }
      }
    end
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

  def shipped_key_template_override_payload(body:)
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
