# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "yaml"

# Shared synthetic fixtures for the policy-template library tests.
module PolicyTemplateFixtures
  TEMPLATE_KEY = "authorization_expired_notice"
  CITATION_KEY = "prc_authorization_expiry"
  TENANT_A = "tenant-a"
  SYNTHETIC_CITATION_TEXT = "SYNTHETIC CITATION TEXT FOR TESTS"

  REQUIRED_FIELDS = %w[
    notice_date recipient_name authorization_number expiration_date program_contact
  ].freeze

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

  def render_filled_letter(**options)
    with_citation_override(filled_citation_override)
    Corvid::PolicyTemplates.render(
      TEMPLATE_KEY,
      tenant: TENANT_A,
      fields: valid_fields,
      **options
    )
  end

  # Writes a synthetic library (templates/<key>.yml and citation_blocks.yml)
  # into a new tmpdir and returns the root.
  def write_policy_template_library(body:, citation:, tmpdir_prefix:)
    root = Dir.mktmpdir(tmpdir_prefix)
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
            "required_fields" => REQUIRED_FIELDS,
            "body" => body
          }
        }
      }.to_yaml(line_width: -1)
    )
    File.write(
      File.join(root, "citation_blocks.yml"),
      { CITATION_KEY => citation }.to_yaml(line_width: -1)
    )
    root
  end
end
