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

A value is blank when it is nil, or a string made only of Unicode whitespace
or zero-width characters. That includes no-break spaces and U+200B, U+200C,
U+200D, U+2060, and U+FEFF. The same rule applies to each CFR section, to
each required field value, and to the tenant after `to_s`. `blank?` alone
misses the zero-width characters.

Anything else is still a placeholder. `Corvid::PolicyTemplates.render` then
raises `Corvid::PolicyTemplates::UnfilledPlaceholderError` and returns no
letter text. The message names the template key and the citation block key.

Quote the eCFR. Do not paraphrase it, and do not put a guessed section number
into the shipped library.

Checks run in this order. A blank tenant raises
`Corvid::MissingTenantContextError`. The tenant is never taken from
`Corvid::TenantContext`. An unknown template key raises
`UnknownTemplateError`. A tenant template override is validated there, and
an invalid override raises `InvalidTemplateError` before a letter is
rendered: a version that is not an integer >= 1, a `{{` or `}}` left after
every well-formed `{{word}}` token is removed, or required fields that do
not match the body. An unknown citation block raises
`UnknownCitationBlockError`. A citation override with an invalid version
raises `InvalidTemplateError`. A placeholder citation raises
`UnfilledPlaceholderError`. Then the fields. An unknown field, or a value
that is not a String or Date, raises `ArgumentError`. A missing, nil, or
blank required field raises `MissingFieldError` and names every missing
field. The message does not include the value. `rendered_at` must respond
to `utc` and `iso8601` (`Time`, `ActiveSupport::TimeWithZone`, or
`DateTime`). `nil`, or anything else, raises `ArgumentError` before the
letter text is built.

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
(an integer >= 1, or a digit string such as `"3"` with no spaces,
underscores, or decimal point), `body`, `citation_block`, and
`required_fields`, with the same rules as a shipped template:
`{{citation_block}}` exactly once, and the other well-formed `{{word}}`
tokens matching `required_fields`. After those tokens are removed, a
remaining `{{` or `}}` is rejected. Shipped templates fail that check at
load, and override templates fail it at render, both with
`InvalidTemplateError`. Its source is `tenant_override`.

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
actually rendered. A tenant override carries its own version number, chosen
by the site. The same number can name different text on another site, or on
the same site at another time. The digests identify the text that was
rendered. The host must keep its own history of override config.

## Audit record

`render` returns a frozen `Corvid::PolicyTemplates::RenderedLetter`. `text`
is the letter. `audit` is a frozen hash of string keys:

`tenant`, `template_key`, `template_version`, `template_source`,
`template_digest`, `citation_block_key`, `citation_block_version`,
`citation_block_source`, `citation_block_digest`,
`citation_block_retrieved_on`, `cfr_sections`, `rendered_at`.

Digests are SHA-256 hex of the template body and of the citation text. The
citation text is stored with leading and trailing Unicode whitespace and
zero-width characters removed, and the digest is over that stored text. The
letter renders that same stored text, with no second strip. Each CFR section
string is normalised the same way before the blank check and before
rendering. `citation_block_retrieved_on` is the citation's `retrieved_on`
string. `rendered_at` is the UTC time as an ISO 8601 string. Every string in
the audit is a new frozen copy, and `cfr_sections` is a frozen array of
frozen strings. Field values are not in the audit; they can identify a
patient. `RenderedLetter#inspect` and `#to_s` name the template key,
version, and citation block key, and do not include the letter text or any
field value.

The host is responsible for persisting the audit record with the letter.
This slice does not store it.

## Still left in #330

- a denial letter for each denial reason code
- the alternate-resource-required notice
- the 72-hour emergency-room notification reminder
- persistence of the audit record
- real citation text, once a person settles the wording
