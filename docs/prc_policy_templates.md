# PRC policy templates

This is the first slice of #330. It ships the machinery for a versioned,
per-tenant PRC letter. The legal wording, and which 42 CFR section a letter
cites, are a person's decision. This slice does not invent that text.

## What ships

One template, `authorization_expired_notice`, version 1, in
`lib/corvid/data/policy_templates/templates/authorization_expired_notice.yml`.

One citation block, `prc_authorization_expiry`, version 1, in
`lib/corvid/data/policy_templates/citation_blocks.yml`. Its status is
`placeholder`. `text` is null, `cfr_sections` is empty, and `retrieved_on` is
null. The note tells a site to quote the applicable section from the current
eCFR.

`Corvid::PolicyTemplates::Library.default` loads that directory.
`Library#template` returns the current version. Every shipped version stays
loadable with `template(key, version:)`.

## Placeholder rule

A letter renders only when its citation block is filled. Filled means all of
the following:

- `status` is `filled`
- `text` is present and not blank
- `cfr_sections` is a non-empty list of non-blank strings
- `retrieved_on` is a real `YYYY-MM-DD` calendar date

Anything else is still a placeholder. `Corvid::PolicyTemplates.render` then
raises `Corvid::PolicyTemplates::UnfilledPlaceholderError` and returns no
letter text. The message names the template key and the citation block key.

Quote the eCFR. Do not paraphrase it, and do not put a guessed section number
into the shipped library.

Checks run in this order: a blank tenant (`Corvid::MissingTenantContextError`,
never taken from `Corvid::TenantContext`), an unknown template key
(`UnknownTemplateError`), a placeholder or unknown citation block, then the
fields. A missing, nil, or blank required field raises `MissingFieldError`
and names every missing field. The message does not include the value.

## How a site fills a citation block

Set `policy_template_overrides` for that tenant. The example values below are
synthetic. `42 CFR 136.EXAMPLE` is not a section, and the quotation is not
eCFR text. A real site copies the current section text from the eCFR and
records the section number and the retrieval date.

```ruby
Corvid.configure do |c|
  c.policy_template_overrides = {
    "tenant-a" => {
      "citation_blocks" => {
        "prc_authorization_expiry" => {
          "version" => 1,
          "status" => "filled",
          "cfr_sections" => [ "42 CFR 136.EXAMPLE" ],
          "retrieved_on" => "2026-12-01",
          "text" => "SYNTHETIC QUOTATION. Copy the eCFR text verbatim."
        }
      }
    }
  }
end
```

Keys may be strings or symbols. The setter stringifies them and deep-freezes
the tree. It checks that the value is a Hash. It does not validate letter
text; that happens when a letter renders, so configuration can boot without
loading app classes.

Filling the citation block is enough. Tenant A then renders the shipped
template. The audit record shows `template_source` `default` and
`citation_block_source` `tenant_override`.

A template override replaces the body for that key. It supplies `version`
(an integer >= 1), `body`, `citation_block`, and `required_fields`, with the
same rules as a shipped template: `{{citation_block}}` exactly once, and the
other `{{tokens}}` matching `required_fields`. Its source is `tenant_override`.

## Override, not a fork

An override replaces only the keys it names, and only for that tenant. Every
other key falls through to the shipped library. Tenant A's override has no
effect on tenant B, who still has the placeholder and still cannot render.

A template key that is not in the shipped library cannot be added through
config. Rendering it raises `UnknownTemplateError`.

## Versioning

Add a new version. Do not edit a shipped version in place. Put the new body
under a new integer key in `versions`, and point `current_version` at it.
Older versions stay loadable so an audit can name the language that was
actually rendered. A tenant override carries its own version number.

## Audit record

`render` returns a frozen `Corvid::PolicyTemplates::RenderedLetter`. `text`
is the letter. `audit` is a frozen hash of string keys:

`tenant`, `template_key`, `template_version`, `template_source`,
`template_digest`, `citation_block_key`, `citation_block_version`,
`citation_block_source`, `citation_block_digest`, `cfr_sections`,
`rendered_at`.

Digests are SHA-256 hex of the template body and of the citation text.
`rendered_at` is the UTC time as an ISO 8601 string. Field values are not
in the audit; they can identify a patient.

The host is responsible for persisting the audit record with the letter.
This slice does not store it.

## Still left in #330

- a denial letter for each denial reason code
- the alternate-resource-required notice
- the 72-hour emergency-room notification reminder
- persistence of the audit record
- real citation text, once a person settles the wording
