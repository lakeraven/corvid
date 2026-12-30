# frozen_string_literal: true

require "test_helper"
require "digest"
require "fileutils"
require "json"
require_relative "../../../support/policy_template_fixtures"

class Corvid::PolicyTemplates::AuditAndSerializationTest < ActiveSupport::TestCase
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
      tmpdir_prefix: "policy_templates_audit"
    )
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

  # -- 5. RenderedLetter#to_yaml omits letter and field values ---------------

  test "RenderedLetter to_yaml contains template_key not letter or field values" do
    letter = render_filled_letter
    yaml = letter.to_yaml

    refute_includes yaml, "Test Patient Alpha"
    refute_includes yaml, "AUTH-0001"
    refute_includes yaml, letter.text
    assert_includes yaml, "template_key"
  end
end
