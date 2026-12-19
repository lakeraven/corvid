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

A value is blank when it is nil, or when it is a string that, after
invisible characters are removed from both ends, contains no letter or
digit (`\p{L}` or `\p{N}`). Filler characters that Unicode classes as
letters do not count: U+3164, U+115F, U+1160, U+FFA0, U+16FE4, U+13441,
and U+13442. An empty string is blank. So is a string of only punctuation,
such as `---` or a section sign with no letter or digit. A section sign
followed by a digit, or any letter, is not blank.

Invisible characters, removed from both ends of citation text and of each
CFR section before the blank check, the digest, and rendering, are Unicode
separators (`\p{Z}`), other characters (`\p{C}`: control, format,
unassigned, private-use, and surrogate), POSIX whitespace (`[[:space:]]`),
default-ignorable code points, and the fillers U+2800 (braille blank),
U+3164, U+115F, U+1160, U+FFA0, U+16FE4, U+13441, and U+13442. The same
blank predicate applies to citation text, each CFR section, each required
field value, and the tenant. `blank?` is not used. A string that is not
valid in its encoding, or whose encoding is not UTF-8-compatible, raises
`ArgumentError` with the message `value is not valid UTF-8` and does not
include the string. An ASCII-only string in another encoding is converted
to UTF-8 first.

Anything else is still a placeholder. `Corvid::PolicyTemplates.render` then
raises `Corvid::PolicyTemplates::UnfilledPlaceholderError` and returns no
letter text. The message names the template key and the citation block key.

Quote the eCFR. Do not paraphrase it, and do not put a guessed section number
into the shipped library.

Checks run in this order. `tenant:` must be a String or a Symbol. Anything
else raises `Corvid::MissingTenantContextError` before any other check,
including before `to_s`. A String or Symbol is then checked with the blank
predicate on `to_s`. A blank tenant raises
`Corvid::MissingTenantContextError`. The tenant is never taken from
`Corvid::TenantContext`. A Symbol names the same tenant as its string
form. An unknown template key raises
`UnknownTemplateError` before the tenant's override keys are validated.
For the tenant being rendered, a present override entry is checked there.
It must be a Hash whose only keys are `templates` and `citation_blocks`.
A present bucket must be a Hash. Every key in the `templates` bucket must
be a shipped template key (`Library#template_keys`). Any other key raises
`InvalidTemplateError` and names that key, not the override body, and the
shipped body is not used. A template override for the requested key, when
present, must be a Hash. Otherwise render raises `InvalidTemplateError`
and names the bad key or bucket, not the value. A tenant with no entry is
unaffected. A template override that is a Hash is then validated, and an
invalid override raises `InvalidTemplateError` before a letter is rendered:
a version that is not an integer >= 1, a `{{` or `}}` left after every
well-formed `{{word}}` token is removed, or required fields that do not
match the body. An unknown citation block raises `UnknownCitationBlockError`.
A citation override that is present but not a Hash, or that has an invalid
version, raises `InvalidTemplateError`. A placeholder citation raises
`UnfilledPlaceholderError`. Then the fields. An unknown field raises
`ArgumentError`. A String value that contains a line break raises
`ArgumentError` before the blank check. The message is
`field <name> must be a single line` and does not include the value.
Line breaks are `\R` (LF, CR, U+2028, U+2029, and U+0085). A missing, nil,
or blank required field raises `MissingFieldError` and names every missing
field. The message does not include the value. A value that is not a
String or Date raises `ArgumentError`. `rendered_at` must be a `Time`, a
`DateTime`, or an `ActiveSupport::TimeWithZone`. A `Date`, a `String`,
`nil`, or an object that only responds to `utc` and `iso8601` raises
`ArgumentError`. The letter text is built only after those checks.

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
text or the override shape; that happens when a letter renders, so
configuration can boot without loading app classes. At render, only the
tenant being rendered is checked. A present entry must be a Hash, and the
only keys it may have are `templates` and `citation_blocks`. Each present
bucket must be a Hash, and a template override entry must be a Hash. A bad
shape raises
`InvalidTemplateError` and names the key or bucket, never the value. A
citation override entry that is not a Hash raises `InvalidTemplateError`
the same way. Every key in the `templates` bucket must already be a
shipped template. A key that is not raises `InvalidTemplateError` and
names that key, and render does not fall back to the shipped body.
Another tenant with no entry is left on the shipped library.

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

An override replaces only the shipped keys it names, and only for that
tenant. Every other shipped key falls through to the shipped library.
Tenant A's override has no effect on tenant B, who still has the
placeholder and still cannot render.

A template key that is not in the shipped library cannot be added through
config. Rendering that requested key raises `UnknownTemplateError` before
the bucket is checked. If the rendered tenant's `templates` bucket
contains any key that is not shipped, rendering any shipped template for
that tenant raises `InvalidTemplateError` and names the bad key. The
shipped body is not used.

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
citation text is stored with leading and trailing invisible characters
removed, and the digest is over that stored text. The letter renders that
same stored text, with no second strip. Each CFR section string is normalised the same way before
the blank check and before rendering. `citation_block_retrieved_on` is the
citation's `retrieved_on` string. `rendered_at` is that instant in UTC,
`YYYY-MM-DDTHH:MM:SSZ`. A `Time` or `ActiveSupport::TimeWithZone` is read
with `getutc`, and a `DateTime` with `new_offset(0)`. The caller's object
is not mutated, and `Time#utc` is not called. Every string in the audit is
a new frozen copy, and `cfr_sections` is a frozen array of frozen strings.
Field values are not in the audit; they can identify a patient.
`RenderedLetter#inspect` and `#to_s` name the template key, version, and
citation block key, and do not include the letter text or any field value.
`#as_json` returns `{ "audit" => audit }` and `#to_json` returns that JSON.
`#encode_with` writes only the audit, as a plain Hash (`coder["audit"] =
audit`), so `#to_yaml` does not include the letter text or any field
value. None of these forms includes the letter text or any field value.
The host reads `text` explicitly when it sends the letter.

The letter text is plain text for the host to deliver. Field values are
inserted verbatim, with no HTML escaping. A host that renders the letter
into HTML must escape it.

The host is responsible for persisting the audit record with the letter.
This slice does not store it.

## Still left in #330

- a denial letter for each denial reason code
- the alternate-resource-required notice
- the 72-hour emergency-room notification reminder
- persistence of the audit record
- real citation text, once a person settles the wording
