# frozen_string_literal: true

require "test_helper"
require "digest"
require "fileutils"

class Corvid::PolicyTemplates::LibraryTest < ActiveSupport::TestCase
  TEMPLATE_KEY = "authorization_expired_notice"
  CITATION_KEY = "prc_authorization_expiry"

  def build_library_root(filled_citation: false, template_body: nil, versions: nil)
    root = Dir.mktmpdir("policy_templates_lib")
    templates_dir = File.join(root, "templates")
    FileUtils.mkdir_p(templates_dir)

    body = template_body || default_template_body
    version_map = versions || {
      1 => {
        "citation_block" => CITATION_KEY,
        "required_fields" => %w[
          notice_date recipient_name authorization_number expiration_date program_contact
        ],
        "body" => body
      }
    }
    template_yaml = {
      "key" => TEMPLATE_KEY,
      "current_version" => version_map.keys.max,
      "versions" => version_map.transform_keys(&:to_s)
    }
    File.write(
      File.join(templates_dir, "#{TEMPLATE_KEY}.yml"),
      template_yaml.to_yaml(line_width: -1)
    )

    if filled_citation
      citation = {
        CITATION_KEY => {
          "version" => 1,
          "status" => "filled",
          "cfr_sections" => [ "42 CFR 136.TEST" ],
          "retrieved_on" => "2026-12-01",
          "text" => "SYNTHETIC CITATION TEXT FOR TESTS",
          "note" => "Test-only filled block."
        }
      }
    else
      citation = {
        CITATION_KEY => {
          "version" => 1,
          "status" => "placeholder",
          "cfr_sections" => [],
          "retrieved_on" => nil,
          "text" => nil,
          "note" => "Site must supply eCFR quotation for authorization expiry."
        }
      }
    end
    File.write(File.join(root, "citation_blocks.yml"), citation.to_yaml(line_width: -1))
    root
  end

  def default_template_body
    <<~BODY.strip
      Date: {{notice_date}}

      Dear {{recipient_name}},

      Authorization {{authorization_number}} expired on {{expiration_date}}.
      Contact {{program_contact}} with questions.

      {{citation_block}}
    BODY
  end

  # -- default library -------------------------------------------------------

  # The PRC letter templates ship with #929.
  test "default library template_keys lists exactly the shipped templates" do
    keys = Corvid::PolicyTemplates::Library.default.template_keys
    assert_equal [
      TEMPLATE_KEY,
      "prc_authorization_letter_member",
      "prc_authorization_letter_provider",
      "prc_denial_letter_member",
      "prc_denial_letter_provider"
    ], keys
  end

  test "default library loads current template version" do
    template = Corvid::PolicyTemplates::Library.default.template(TEMPLATE_KEY)
    assert_equal TEMPLATE_KEY, template.key
    assert_equal 1, template.version
    assert_equal "default", template.source
    assert_equal CITATION_KEY, template.citation_block_key
    assert_includes template.body, "{{citation_block}}"
    assert_equal Digest::SHA256.hexdigest(template.body), template.digest
  end

  test "default library loads template by explicit version" do
    template = Corvid::PolicyTemplates::Library.default.template(TEMPLATE_KEY, version: 1)
    assert_equal 1, template.version
  end

  test "default template required_fields match body tokens" do
    template = Corvid::PolicyTemplates::Library.default.template(TEMPLATE_KEY)
    expected = %w[notice_date recipient_name authorization_number expiration_date program_contact]
    assert_equal expected, template.required_fields
    expected.each { |field| assert_includes template.body, "{{#{field}}}" }
  end

  test "unknown template key raises UnknownTemplateError" do
    assert_raises(Corvid::PolicyTemplates::UnknownTemplateError) do
      Corvid::PolicyTemplates::Library.default.template("nonexistent_template")
    end
  end

  test "unknown template version raises UnknownTemplateError" do
    assert_raises(Corvid::PolicyTemplates::UnknownTemplateError) do
      Corvid::PolicyTemplates::Library.default.template(TEMPLATE_KEY, version: 99)
    end
  end

  test "default prc_authorization_expiry citation block is placeholder with note and nil text" do
    block = Corvid::PolicyTemplates::Library.default.citation_block(CITATION_KEY)
    assert_equal CITATION_KEY, block.key
    assert_equal 1, block.version
    assert_equal "default", block.source
    assert block.placeholder?
    assert_nil block.text
    assert block.note.present?
    assert_nil block.digest
  end

  test "default template body does not embed CFR section numbers or the CFR acronym" do
    body = Corvid::PolicyTemplates::Library.default.template(TEMPLATE_KEY).body
    refute_match(/CFR/i, body)
    refute_match(/\d+\s*CFR/i, body)
  end

  test "unknown citation block key raises UnknownCitationBlockError" do
    assert_raises(Corvid::PolicyTemplates::UnknownCitationBlockError) do
      Corvid::PolicyTemplates::Library.default.citation_block("missing_block")
    end
  end

  test "CitationBlock placeholder? is false only when fully filled" do
    root = build_library_root(filled_citation: true)
    block = Corvid::PolicyTemplates::Library.new(root: root).citation_block(CITATION_KEY)
    refute block.placeholder?
    assert_equal Digest::SHA256.hexdigest(block.text), block.digest
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "CitationBlock placeholder? is true when retrieved_on is not an ISO calendar date" do
    [ "soon", "2026-13-45" ].each do |bad_date|
      root = build_library_root(filled_citation: true)
      path = File.join(root, "citation_blocks.yml")
      data = YAML.safe_load_file(path, permitted_classes: [ Date ])
      data[CITATION_KEY]["retrieved_on"] = bad_date
      File.write(path, data.to_yaml(line_width: -1))
      block = Corvid::PolicyTemplates::Library.new(root: root).citation_block(CITATION_KEY)
      assert block.placeholder?, "expected placeholder for retrieved_on #{bad_date.inspect}"
      FileUtils.remove_entry(root)
    end
  end

  test "unquoted retrieved_on date in citation_blocks.yml loads as filled with string date" do
    root = build_library_root(filled_citation: false)
    raw_yaml = <<~YAML
      #{CITATION_KEY}:
        version: 1
        status: filled
        cfr_sections:
        - 42 CFR 136.TEST
        retrieved_on: 2026-12-01
        text: SYNTHETIC CITATION TEXT FOR TESTS
        note: Test-only unquoted date.
    YAML
    File.write(File.join(root, "citation_blocks.yml"), raw_yaml)
    block = Corvid::PolicyTemplates::Library.new(root: root).citation_block(CITATION_KEY)
    refute block.placeholder?
    assert_equal "2026-12-01", block.retrieved_on
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "historical template versions remain loadable from custom library" do
    body_v1 = default_template_body.gsub("expired", "expired (v1)")
    body_v2 = default_template_body.gsub("expired", "expired (v2)")
    root = build_library_root(
      versions: {
        1 => {
          "citation_block" => CITATION_KEY,
          "required_fields" => %w[
            notice_date recipient_name authorization_number expiration_date program_contact
          ],
          "body" => body_v1
        },
        2 => {
          "citation_block" => CITATION_KEY,
          "required_fields" => %w[
            notice_date recipient_name authorization_number expiration_date program_contact
          ],
          "body" => body_v2
        }
      }
    )
    library = Corvid::PolicyTemplates::Library.new(root: root)
    assert_equal 2, library.template(TEMPLATE_KEY).version
    assert_includes library.template(TEMPLATE_KEY, version: 1).body, "(v1)"
    assert_includes library.template(TEMPLATE_KEY, version: 2).body, "(v2)"
  ensure
    FileUtils.remove_entry(root) if root
  end

  # -- load validation -------------------------------------------------------

  test "InvalidTemplateError when body omits citation_block token" do
    body = default_template_body.sub("{{citation_block}}", "").rstrip
    refute_includes body, "{{citation_block}}"
    root = build_library_root(template_body: body)
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates::Library.new(root: root)
    end
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "InvalidTemplateError when body contains citation_block token twice" do
    body = "#{default_template_body}\n{{citation_block}}"
    root = build_library_root(template_body: body)
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates::Library.new(root: root)
    end
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "InvalidTemplateError when body token is not listed in required_fields" do
    body = default_template_body.sub("{{program_contact}}", "{{extra_field}}")
    root = build_library_root(template_body: body)
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates::Library.new(root: root)
    end
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "InvalidTemplateError when required_field never appears in body" do
    body = default_template_body.gsub("Contact {{program_contact}} with questions.\n\n", "")
    root = build_library_root(template_body: body)
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates::Library.new(root: root)
    end
  ensure
    FileUtils.remove_entry(root) if root
  end

  test "InvalidTemplateError when current_version is not among versions" do
    root = build_library_root
    path = File.join(root, "templates", "#{TEMPLATE_KEY}.yml")
    data = YAML.safe_load_file(path, permitted_classes: [ Date ])
    data["current_version"] = 2
    File.write(path, data.to_yaml(line_width: -1))
    assert_raises(Corvid::PolicyTemplates::InvalidTemplateError) do
      Corvid::PolicyTemplates::Library.new(root: root)
    end
  ensure
    FileUtils.remove_entry(root) if root
  end
end
