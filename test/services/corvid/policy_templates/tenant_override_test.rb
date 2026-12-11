# frozen_string_literal: true

require "test_helper"
require "fileutils"

class Corvid::PolicyTemplates::TenantOverrideTest < ActiveSupport::TestCase
  TENANT_A = "tenant-a"
  TENANT_B = "tenant-b"
  TEMPLATE_KEY = "authorization_expired_notice"
  CITATION_KEY = "prc_authorization_expiry"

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

  def filled_citation_override
    {
      "version" => 1,
      "status" => "filled",
      "cfr_sections" => [ "42 CFR 136.TEST" ],
      "retrieved_on" => "2026-12-01",
      "text" => "SYNTHETIC CITATION TEXT FOR TESTS"
    }
  end

  # -- configuration setter ----------------------------------------------------

  test "policy_template_overrides rejects non-Hash with ArgumentError" do
    assert_raises(ArgumentError) do
      Corvid.configure { |c| c.policy_template_overrides = "not-a-hash" }
    end
  end

  test "policy_template_overrides stringifies keys and deep-freezes" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        "tenant-a" => {
          "citation_blocks" => {
            "prc_authorization_expiry" => filled_citation_override
          }
        }
      }
    end
    overrides = Corvid.configuration.policy_template_overrides
    assert overrides.frozen?
    assert overrides.key?("tenant-a")
    assert overrides["tenant-a"].frozen?
    assert overrides["tenant-a"]["citation_blocks"].key?("prc_authorization_expiry")
  end

  test "reset_configuration! clears policy_template_overrides" do
    Corvid.configure do |c|
      c.policy_template_overrides = { "tenant-a" => { "citation_blocks" => {} } }
    end
    Corvid.reset_configuration!
    assert_equal({}, Corvid.configuration.policy_template_overrides)
  end

  # -- citation-only override ------------------------------------------------

  test "tenant A filled citation override renders default template with mixed audit sources" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => { "citation_blocks" => { CITATION_KEY => filled_citation_override } }
      }
    end
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    assert_includes letter.text, "42 CFR 136.TEST"
    assert_equal "default", letter.audit["template_source"]
    assert_equal "tenant_override", letter.audit["citation_block_source"]
  end

  test "tenant B without override still refuses render on placeholder citation" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => { "citation_blocks" => { CITATION_KEY => filled_citation_override } }
      }
    end
    assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_B, fields: valid_fields)
    end
  end

  test "incomplete citation override remains placeholder and refuses render" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "citation_blocks" => {
            CITATION_KEY => filled_citation_override.merge("text" => nil)
          }
        }
      }
    end
    assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "citation override omitting cfr_sections refuses render" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "citation_blocks" => {
            CITATION_KEY => filled_citation_override.merge("cfr_sections" => [])
          }
        }
      }
    end
    assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "citation override with retrieved_on nil refuses render" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "citation_blocks" => {
            CITATION_KEY => filled_citation_override.merge("retrieved_on" => nil)
          }
        }
      }
    end
    assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "citation override with whitespace-only text refuses render" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "citation_blocks" => {
            CITATION_KEY => filled_citation_override.merge("text" => "   \t\n")
          }
        }
      }
    end
    assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "citation override with status other than filled refuses render" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "citation_blocks" => {
            CITATION_KEY => filled_citation_override.merge("status" => "placeholder")
          }
        }
      }
    end
    assert_raises(Corvid::PolicyTemplates::UnfilledPlaceholderError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  # -- template override -----------------------------------------------------

  test "template override supplies tenant_override source on template audit" do
    body = <<~BODY.strip
      Notice for {{recipient_name}} auth {{authorization_number}} exp {{expiration_date}} on {{notice_date}}.
      Reach {{program_contact}}.
      {{citation_block}}
    BODY
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "templates" => {
            TEMPLATE_KEY => {
              "version" => 2,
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
    letter = Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    assert_includes letter.text, "Notice for Test Patient Alpha"
    assert_equal "tenant_override", letter.audit["template_source"]
    assert_equal 2, letter.audit["template_version"]
  end

  test "template override missing citation_block token raises InvalidTemplateError at render" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "templates" => {
            TEMPLATE_KEY => {
              "version" => 1,
              "body" => "No citation token for {{recipient_name}}.",
              "citation_block" => CITATION_KEY,
              "required_fields" => [ "recipient_name" ]
            }
          },
          "citation_blocks" => { CITATION_KEY => filled_citation_override }
        }
      }
    end
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates.render(
        TEMPLATE_KEY,
        tenant: TENANT_A,
        fields: { recipient_name: "Test Patient Alpha" }
      )
    end
  end

  test "template override naming unknown citation block raises UnknownCitationBlockError at render" do
    body = <<~BODY.strip
      For {{recipient_name}} on {{notice_date}} auth {{authorization_number}} exp {{expiration_date}}.
      {{program_contact}}.
      {{citation_block}}
    BODY
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "templates" => {
            TEMPLATE_KEY => {
              "version" => 1,
              "body" => body,
              "citation_block" => "no_such_citation_block",
              "required_fields" => %w[
                notice_date recipient_name authorization_number expiration_date program_contact
              ]
            }
          }
        }
      }
    end
    assert_raises(Corvid::PolicyTemplates::UnknownCitationBlockError) do
      Corvid::PolicyTemplates.render(TEMPLATE_KEY, tenant: TENANT_A, fields: valid_fields)
    end
  end

  test "override for unknown template key raises UnknownTemplateError at render" do
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT_A => {
          "templates" => {
            "not_in_library" => {
              "version" => 1,
              "body" => "x {{citation_block}}",
              "citation_block" => CITATION_KEY,
              "required_fields" => []
            }
          },
          "citation_blocks" => { CITATION_KEY => filled_citation_override }
        }
      }
    end
    assert_raises(Corvid::PolicyTemplates::UnknownTemplateError) do
      Corvid::PolicyTemplates.render(
        "not_in_library",
        tenant: TENANT_A,
        fields: {}
      )
    end
  end
end
