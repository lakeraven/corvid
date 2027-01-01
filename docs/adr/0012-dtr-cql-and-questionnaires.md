# ADR 0012: DTR prepopulates with CQL in a clinical-reasoning service beside Corvid; Corvid owns versioned templates and treats QuestionnaireResponses as PHI

**Status:** Proposed
**Date:** 2026-12-17
**Issue:** #887
**Part of:** #762
**Depends on:** ADR 0002 (tenancy, decision 1), ADR 0003 (PHI tokenization), ADR 0005 (proposed, adapter injection), ADR 0009 (proposed, #880), #792 (payer authorization rules, open)

## Context

#762 asks Corvid to support Da Vinci Documentation Templates and Rules (DTR): the
`$questionnaire-package` operation, CQL prepopulation of forms, adaptive forms, template
versioning, and one rule source shared with Coverage Requirements Discovery (CRD) and Prior
Authorization Support (PAS).

Corvid has no CQL capability in code today. The class method
`Corvid::PriorAuthorizationApiService.documentation_requirements_for` returns the same static
three-item Questionnaire for every service. It has no CQL, no prepopulation and no version. It
cannot say which documentation a payer wants for which service.

**Related work.**

- ADR 0009 (proposed, #880) is the CRD companion. It is being written in parallel and is not
  on main. This ADR relies on three things from it only: CRD answers come from the same rule
  rows PAS uses (#792); CRD reads the same `lookup` and answers `indeterminate` when it cannot
  decide; and ADR 0009 (proposed, #880) defines the order date used below.
- #792 (open, not built; `Corvid::PayerAuthorizationRequirement.lookup`) creates the
  tenant-maintained table `corvid_payer_authorization_rules`. A row holds `tenant_identifier`,
  `payer_identifier`, a service code or code range, `place_of_service`, `plan_identifier`, a
  requirement (`required`, `not_required` or `documentation_only`), `effective_on` and
  `expires_on`. `lookup` returns *unknown* when no rule matches and *conflict* when equally
  specific rules disagree.
- #881 (open) maps `documentation_only` to "no authorization needed, clinical documentation
  needed". #881 decides the CRD codes.
- ADR 0011 says Corvid serves payers and programs.
- Corvid's own terminology layer (`lib/corvid/terminology`, `ValueSet/$expand`, #432) has a
  registry (`Corvid::Terminology::Registry`): an instance class holding code systems, not
  tenant-scoped. Nothing tenant-authored goes into it.

**Owner decision, 24 Nov 2026 (decided).** Corvid uses HAPI FHIR with the CQF clinical-reasoning
module, run as a service beside Corvid. It is the same product as the terminology server chosen in
lakeraven-ehr ADR 0018, but a separate deployment. The terminology server holds no patient data and
stays outside the BAA boundary (lakeraven-ehr ADR 0018, decision 3). CQL evaluation sees patient
data, so the clinical-reasoning service sits inside the BAA boundary. The clinical-reasoning service
reads value sets from the terminology server over FHIR. Decision 5 layers requirements on that so
that no patient code leaves the boundary.

**Why this is a hard surface.** A wrong "no documentation needed" changes whether care is paid.
Prepopulated answers are PHI. The engine is a shared product that must not mix tenants. See
"Hard surfaces" below.

## Decision

### 1. Corvid's DTR role, and CQL behind a port

Corvid is the payer-side DTR server (ADR 0011). It serves `$questionnaire-package`: the
Questionnaire, its Libraries, its ValueSets, and a QuestionnaireResponse that carries the issuance
id (decision 4), blank or partly prepopulated by Corvid. The DTR client (a SMART app or the EHR's
native DTR) may run the CQL itself, as DTR STU 2 expects.

**CQL is used only for prepopulation.** CQL never decides whether documentation is needed, or
which template version. Both come only from the #792 `lookup` result and the template record
(decisions 2 and 4). An engine failure, timeout, data failure or prepopulation-time terminology
failure therefore never changes the documentation answer. It only means no prepopulation (below).
Failing to build the package itself is different: if template content cannot be resolved (including
a needed public expansion), or an expansion is paged or truncated, the answer is *could not
determine* with reason `template-unavailable` (decision 3).

Corvid never runs CQL to check a returned response, and never evaluates `enableWhenExpression`.
CQL runs only for Corvid's own prepopulation.

Corvid acting as a DTR client for another payer is out of scope.

Corvid defines a `Corvid::CqlEvaluator` port. It follows the adapter-injection pattern proposed in
ADR 0005. Services take it by the `cql_evaluator:` constructor argument. The default is resolved
per tenant, from a per-tenant registry, not one global instance. Tests inject a test double.

```ruby
class DocumentationPackageService
  def initialize(cql_evaluator: nil)
    @cql_evaluator = cql_evaluator
  end

  private

  # Resolved per call, never once at construction. A nil tenant raises
  # Corvid::MissingTenantContextError.
  def cql_evaluator
    @cql_evaluator || Corvid.cql_evaluator_for(Corvid.require_tenant!)
  end
end
```

`Corvid.require_tenant!` is exposed in `lib/corvid.rb` and defined in
`lib/corvid/tenant_context.rb`. It raises when no tenant is set (ADR 0002, fail loud).

The production adapter calls the HAPI FHIR clinical-reasoning service over FHIR REST, for example
Questionnaire `$populate`.

**Corvid is the source of truth for templates.** Questionnaires, CQL Libraries and the rules they
encode are authored, stored and versioned in Corvid, with the rule set. The engine is commodity
and replaceable. It is never the source of truth for a template.

**Two deployments.**

| Deployment | Holds patient data | BAA boundary |
|---|---|---|
| Terminology server (lakeraven-ehr ADR 0018) | No | Outside |
| Clinical-reasoning service (this ADR) | Sees it during evaluation | Inside |

#### Prepopulation scope

Corvid's payer-side prepopulation uses only:

- data the request itself carries: the resources the DTR client sends with the
  `$questionnaire-package` call, such as the order and its referenced resources; and
- data Corvid holds as the payer: coverage, member, and prior PA requests for this tenant.

It does not use the ADR 0007 chart read. Reusing that read for payer-side prepopulation needs its
own decision (see "What this ADR does not decide").

Corvid cannot know that the data in a request is complete. So absence is never turned into an
answer. The controls are these, and only these:

- **Template review is the control.** Publishing a template is a hard-surface change. A second
  person, different from the author, reviews it. The checklist has an item: no define used for
  prepopulation or enablement derives a value from absence, including counts, defaults and
  `Coalesce`. A second item: every item that needs an absence classification has one, and each
  classification is correct (decision 4).
- **The publish lint is an aid, not a guarantee.** It checks Questionnaire expressions and the
  Library defines it can parse. It refuses `initial[x]` static defaults on any item, and an
  `initialExpression` or `enableWhenExpression` that tests absence (`not exists`, `Count(...) = 0`,
  `IsNull`, negation, `Coalesce`, `if exists ... else`). It cannot see absence logic hidden inside a
  Library define that an expression only names, so review is what the system relies on.
- **Item types.** Corvid prepopulates only these item types, and only as reviewed: `date`,
  `dateTime`, `decimal`, `quantity`, `reference`, and `string` filled from a retrieved value. It
  never prepopulates `boolean`, `choice`, `open-choice` or `integer` (counts). It also never
  prepopulates a gate item, whatever its type: an item that any `enableWhen` refers to (decision 3).
  A prepopulated `string` answer is automatic, so it does not count as documentation until a person
  enters it (decision 3, "Answer origin").
- **The adjudication rule is the backstop.** At adjudication a negative or absence answer is not
  accepted unless a person gave it, and an automatic answer on a free-text or unclassified item
  never counts as documentation (decision 3).
- An item the engine returns no answer for, or an error for, is left blank. An item missing from the
  engine output is treated as no answer, never as a default.
- Prepopulated answers carry the DTR information-origin extension with an automatic source, so a
  person can see which answers need review. A partial prepopulation never marks the response
  complete.

The DTR client may run the CQL itself. Corvid's guarantees for client prepopulation are only what
it checks on receipt (decision 3).

#### Failure contract

There is one channel. `CqlEvaluator#evaluate` always returns a result object. It never raises for
an engine, timeout or data failure. Each item has one state: `answer`, `no_answer` or `error`.
Reasons for a whole-call failure are `engine_unavailable`, `timeout`, `engine_error`,
`library_not_found`, `data_unavailable` and `terminology_unavailable`. Errors are sanitized (ADR
0003, decisions 10 and 11). Corvid sets a timeout on every call and does not retry within the
same request.

HAPI `$populate` returns a filled QuestionnaireResponse, not per-expression states. The adapter
derives the states from it: an item present with an answer is `answer`, an item absent is
`no_answer`. If a per-item `error` cannot be told from `no_answer`, the item is blank either way,
which is the fail-closed result. This is to be verified against the pinned HAPI version.

When the result is a whole-call failure, Corvid returns the package with a blank
QuestionnaireResponse and an OperationOutcome issue at warning severity with the code
`prepopulation-unavailable` for that order. The blank response has status `in-progress` and no
answers. The documentation answer is unchanged. PAS reads a response's own answers and their
origin to judge it, not this marker.

#### Engine configuration requirements

These are requirements the implementing slice must show against the pinned HAPI version before the
adapter is enabled for any tenant. Until shown, the adapter stays off and prepopulation is
unavailable.

- `$populate` runs without reading server-held patient data (HAPI's `useServerData`-style option
  off; name to verify).
- Writes of patient-compartment resources are refused (for example an interceptor).
- Request and response body logging is off, and errors are sanitized.
- Per-patient terminology calls are off: `$validate-code`, and `$lookup` with a patient's code, to
  the terminology server. Membership is tested against an expansion. The engine reads only
  expansions of allowlisted public value sets, by `url|version` (decision 5). The HAPI settings that
  do this are to verify against the pinned version. A paged or truncated expansion is
  `terminology_unavailable` for prepopulation.
- A CQL `valueset` declaration's `version` clause selects that exact version of the expansion. If
  the pinned engine rejects or ignores the clause, or resolves only another form, the adapter stays
  off (to verify).
- Templates, tenant Libraries and tenant value sets are sent inline with each call, from Corvid's
  store. If the engine must resolve Libraries from its own store, loading is allowed only with a
  content hash that Corvid checks. That is a weaker posture. CQL engines identify and cache
  libraries by CQL library name, version and namespace, not by the FHIR canonical URL, so tenant
  Libraries must also be unique by CQL namespace (below).

#### Tenant isolation

The requirements are decided. The deployment shape is the owner's choice (Open questions).

- Every Questionnaire, every tenant-authored ValueSet, and every Library other than the shared
  allowlist below, has a tenant segment in its canonical URL. Two tenants never share a
  `url|version`.
- A tenant Library also declares a tenant-unique CQL namespace (or library name prefix), because
  the engine keys libraries by CQL name, version and namespace, not by canonical URL. Every CQL
  `include` names a version. `codesystem` and `valueset` declarations carry a `version` clause. Every
  included tenant Library is part of the hashed template content.
- The engine authenticates Corvid. The tenant is bound to the credential or deployment, not
  asserted by the caller.
- Corvid refuses a call without tenant context (`Corvid.require_tenant!`, ADR 0002, fail loud).
- A cross-tenant isolation test passes against the pinned HAPI version before any tenant's data is
  sent. It includes two tenants with the same CQL library name and version and different content.
- A canonical that does not resolve for the requesting tenant is an error. There is no fallback to
  a shared copy, with one exception: an explicit, version-pinned allowlist of shared non-tenant
  Libraries (FHIRHelpers and the common DTR and CQF libraries, which have fixed canonicals). They
  are treated like value sets and hold no tenant or patient data.
- Per-tenant engine credentials follow the key custody of ADR 0007 decision 3 (each clinic's
  connection is configured by the host, which holds the keys), as the nearer precedent. Nothing more
  is decided about them.

Until the owner chooses a deployment shape and the isolation test passes, no patient data goes to
the engine, and prepopulation is unavailable.

### 2. One rule source

A documentation template is attached to the same payer rule row that #792 creates. A template may
be attached to a `required` row or a `documentation_only` row. There is no separate DTR rule store
and there are no DTR-only effective dates.

DTR does not read a row by id. It calls the same #792 `lookup` that CRD and PAS call, with the same
inputs and date, and takes the template of the row `lookup` returns. CRD, DTR and PAS read the same
lookup result.

How CRD signals documentation for a `required` row is #881's mapping (ADR 0009 (proposed, #880)).
Whether #881 should add a documentation code for `required` rows that carry a template is an open
question.

### 3. Fail closed

Corvid answers *could not determine* when any of these hold:

- the order date is missing (it is never replaced by today's date);
- `lookup` returns `unknown`;
- `lookup` returns `conflict`;
- the row returned has any requirement other than a single `not_required`, and no current template;
- more than one template version is current (overlap);
- the template's period is not inside the row's current period (checked at serve time and at
  receipt; a #792 row edited after the template was attached can cause this);
- the template content (Questionnaire, Library, tenant value set, pinned shared library or pinned
  public value set) cannot be resolved for serving, or a pinned public expansion is empty,
  truncated, paged, or differs from the hash recorded at publish (decision 5);
- a package would be served but issuance storage is not enabled (`issuance-unavailable`,
  decision 6).

Engine failure is not on this list. It only means no prepopulation (decision 1).

Until each `required` rule has a template, its PA requests are *could not determine* for
documentation. This is the intended fail-closed cost.

*Could not determine* is a different answer from *determined no documentation needed*. "Determined
no documentation needed" is produced only when `lookup` returns a single `not_required` row.

**What Corvid returns for `$questionnaire-package`.**

- A request covering several orders returns, for each order, a package or an OperationOutcome issue
  that names the order. No order is silently omitted.
- *Could not determine* is an OperationOutcome issue with code `could-not-determine` and one
  reason: `no-rule`, `rule-conflict`, `no-current-template`, `template-unavailable`,
  `no-order-date` or `issuance-unavailable`. It is never a bare 404 and never an empty Bundle.
- `issue.code` uses the FHIR IssueType binding (for example `incomplete` for could-not-determine,
  `informational` for the information issues, `not-found` where nothing exists). The Corvid codes
  (`could-not-determine` and its reasons, `no-documentation-required`, `version-unavailable`,
  `prepopulation-unavailable`) go in `issue.details.coding` with a Corvid code system.
- *Determined no documentation needed* is an OperationOutcome information issue that names the
  order, with the Corvid code `no-documentation-required`. It is distinct from every
  could-not-determine code and from an empty package. A client must never infer "no" from the
  absence of a package.
- `prepopulation-unavailable` is a warning (decision 1).
- No outward code reveals why patient data was missing.

**Requested versions.** A canonical may name an exact version (`url|version`). Corvid never
substitutes another version for it.

- **With orders.** The order date and `lookup` choose the version (decision 4). An unversioned
  canonical gets that version. A versioned one is served only if it is that version. An order whose
  selected Questionnaire has the named URL but another version gets no package. A named canonical
  that matches no order's selected Questionnaire gets no package either. Neither changes the
  documentation answer for an order.
- **Without an order.** There is no order date, so "current" means current on the date served. This
  is the one use of today's date, and it makes no documentation decision. An unversioned canonical
  gets the current version. A versioned one is served only if it is current.

A canonical that gets no package this way is answered by an OperationOutcome issue that names it,
with IssueType `not-found` and the Corvid code `version-unavailable`. Corvid answers the same way
for a canonical it does not know and for another tenant's canonical.

**Requests without an order.** `$questionnaire-package` by questionnaire canonical only serves that
tenant's form, by the version rule above. It is never prepopulated. It makes no documentation
decision, and says so in an OperationOutcome information issue. It still gets an issuance record
(decision 4), so no package is served while issuance storage is not enabled (decision 6). When
issuance storage is enabled (decision 6), a `changedSince` query with nothing newer returns the
DTR-defined empty result for that query type only. That is not a documentation answer. A response
from this flow has no order or patient token to match, so it is accepted for adjudication only under
the canonical-only rule in "Checking a returned response". Otherwise it is *could not determine* and
kept for the person to redo.

**Checking a returned response.** A client may prepopulate with its own engine, so Corvid does not
trust a returned response's completeness. On receipt it selects the issuance by the issuance id the
response carries and the tenant, never by searching for a likely one. It dereferences that issuance
blob (decision 4) and runs the PA request's own lookup now. Acceptance uses that lookup as it is
now, and requires it to agree with the issuance. The row version recorded at issue is kept for audit
only. With no issuance record (decision 6), or with no issuance id, the response is *could not
determine*. The checks are:

- the tenant matches, and the questionnaire `url|version` matches what was issued;
- Corvid runs the #792 `lookup` for the PA request the response arrives with: that PA request's own
  service, payer, plan, place of service, tenant and order date. The response is accepted only if
  (a) that lookup returns the same rule row id that the issuance recorded, and (b) the template
  version that lookup selects now is the version that was issued. Any difference, or a lookup that
  returns `unknown` or `conflict`, is *could not determine* for adjudication. The response is kept
  for the person to redo, never re-mapped;
- the response's subject matches the PA request's patient token;
- when the issuance was made for an order, its patient token matches the PA request's patient token,
  and its order token matches the PA request's order. An order-bound issuance that records no
  patient token or no order token gives *could not determine*, and is not bound. So an issuance made
  for one patient or order is never used for another. Only a canonical-only issuance has neither
  token. A response is accepted only for the one order its issuance names; other orders or service
  lines in the same PA request need their own;
- Corvid has persisted the PA request (decision 4);
- the issuance is not already bound to a different PA request (decision 4, "One PA request per
  issuance");
- a canonical-only issuance has no order or patient token. A response from that flow is accepted
  only when the PA request's own lookup selects that same rule row and template version, and its
  subject matches the PA request's patient. Otherwise it is *could not determine*. It documents at
  most one order or service line: where the PA request has more than one that needs that
  questionnaire, Corvid cannot tell which it was filled for, and each is *could not determine*;
- every answer conforms to the issued Questionnaire (below);
- every required item is answered, with the enablement rules below;
- the response status.

**Answer conformance.** Each answer must belong to a `linkId` in the issued Questionnaire and have a
type that item allows. A `display` or `group` item has no answer of its own. A non-repeating item
appears at most once within its parent item or group instance, with at most one answer. Where the
item lists `answerOption` or an `answerValueSet`, the answer must be one of those values, matching
system and code for a coding. The one exception is a free-text string on an `open-choice` item
("Free text", below). A coding that is not listed is refused on `choice` and `open-choice` alike.
Corvid tests membership itself, against the issued `answerOption`, the enumerated codes of a tenant
value set, or the pinned public expansion that matches the hash recorded at publish (decision 5). A
returned code is never sent to the terminology server or the engine for this check. Publish refuses
`answerExpression`, and a `choice` or `open-choice` item with neither `answerOption` nor a pinned
`answerValueSet`, because Corvid could not test those answers. If membership cannot be tested, or
any answer does not conform, the whole response is *could not determine* and kept for the person to
redo.

**Enablement and gates.** Corvid never evaluates `enableWhen` or `enableWhenExpression` against its
own partial data to decide that a required item is disabled. A required item gated by
`enableWhenExpression` always counts as required. For a required item gated by plain `enableWhen`
(owner decision on #887: fail closed, an answer the engine fills in from absent data never disables
a required item, so the item stays required until a person answers the gate question):

- A gate answer can make the item disabled only if that gate answer carries the DTR
  information-origin extension with a manual source. A gate answer that is automatic, or has no
  origin extension (treated as automatic, as in "Answer origin"), is treated as unanswered for this
  purpose. The gated required item then counts as enabled and required.
- Corvid cannot tell whether an automatic answer came from data or from absence, so every automatic
  gate answer is treated this way. The rule does not depend on detecting absence.
- A required item that is therefore still required and unanswered makes the response incomplete:
  *could not determine* for adjudication, kept for the person to complete.
- A legitimately disabled gate on an answered response therefore needs a person to have answered
  the gate (manual origin).
- Corvid's own prepopulation never fills a gate item (decision 1, "Item types").

Publish refuses absence tests in `enableWhenExpression` only as an aid (decision 1). The checks
above do not depend on it.

**Answer origin.** Corvid's adjudication cannot tell what a client engine actually ran. It relies on
the Library and value-set versions it served. At adjudication, an answer that asserts absence or a
negative is not accepted as documentation unless it carries the DTR information-origin extension
with a manual source. Which answers assert absence or a negative is read from the item's absence
classification (decision 4), not from the literal value. Examples are boolean false, or `true` on an
item phrased "No contraindication documented?"; a choice meaning none, not tried or not
documented; a count or decimal of zero. Whether a value is one of these is whatever the
classification says. An answer with no origin extension is treated as automatic. On a classified
item, an automatic answer whose value the classification marks as absence or a negative is not
accepted. Other positive and value answers on a classified item are accepted whatever their
origin, as DTR intends. This is the interim fail-closed rule (absence of data is never
verification). Whether automatic positive answers need a person's confirmation, and how a payer
reads a negative answer a person gave, is adjudication policy (Open questions). Free-text and
unclassified items are not part of that policy. They are decided:

- **Free text.** A `string` or `text` answer counts as documentation only when a person entered it
  (manual source). A value list cannot classify free text, so `string` and `text` items need no
  absence classification (decision 4) and are always treated as needing a person's answer. An
  `open-choice` answer given as free text (a string, not a listed coding) is treated the same way.
- **No classification.** An item that reaches adjudication with no absence classification, for any
  reason, is treated as needing a person's answer: only a manual answer is accepted for it. In a
  published template this means free text by design, or an authoring error.
- **Automatic answers.** On a free-text or unclassified item, an automatic answer never counts as
  documentation. An automatic "none found", "not documented" or similar answer on such an item is
  *could not determine* for adjudication, kept for the person to complete. It is never
  "documentation provided" and never "determined no".

An incomplete, mismatched, or unaccepted response is *could not determine* for adjudication. It is
never "documentation provided".

### 4. Versioning and issuance

**Content is immutable.** A published template's content (Questionnaire items, Libraries,
bindings, tenant value sets and absence classification) is immutable and hashed. A change is a new
version.

- **Absence classification.** Corvid holds per-item absence classification metadata with the
  template, inside the hashed content. The author sets it and the second reviewer checks it at
  publish. Every item that takes an answer, other than `string` and `text`, needs one: `boolean`,
  `choice`, `open-choice`, `integer`, `decimal`, `quantity`, `date`, `dateTime`, `time`,
  `reference`, `coding`, `url` and `attachment`. It states which answer values assert absence or a
  negative (for example `true` on an item phrased "No contraindication documented?", a choice code
  meaning "none", a numeric value of zero), or states explicitly that no value of that item asserts
  absence. For types such as `date` or `reference`, that statement is the usual one. Publish
  refuses a template in which any such item has no classification. `string` and `text` items need
  none, because a value list cannot classify free text. They are always treated as needing a
  person's answer. `display` and `group` items take no answer and need none. Adjudication keys on
  it (decision 3, "Answer origin").
- **Versioned references.** A published Questionnaire's library references (`cqf-library`) and
  value-set references (`answerValueSet`) are FHIR canonicals and must carry a version
  (`url|version`). For a CQL `valueset` declaration Corvid requires the CQL form: the identifier is
  the canonical URL without a suffix, and the version goes in the separate `version` clause
  (`valueset "Name": '<url>' version '<version>'`). Publish refuses a FHIR canonical with no version,
  a CQL `valueset` or `codesystem` declaration with no `version` clause or with `|` in its
  identifier, and a URL and version
  pair that does not match a public or tenant value set pinned by the template. So a returned response's
  `Questionnaire.url|version` fixes the Library and value-set versions Corvid served. It does not
  show what a client engine ran.
- **Lifecycle metadata.** Status and the end of `effectivePeriod` are held by Corvid outside the
  content hash. They may only be narrowed: an end set or moved earlier, never extended, never
  reopened. An end may be set or moved only to a date on or after the date of the publish
  transaction, never retroactively. A retroactive end is refused at publish. This check needs no
  issuance data. It happens in the same guarded publish transaction that refuses overlap. Publishing
  v2 sets v1's end. The served Questionnaire's `effectivePeriod` is rendered from that metadata.
  A response whose PA request order date then falls outside the narrowed period no longer matches at
  receipt (decision 3), so it is *could not determine* and kept for the person to redo. This is the
  accepted fail-closed cost.
- **Date.** The date is the one CRD and PAS use for that lookup: the order's date as ADR 0009
  (proposed, #880) defines it. A missing date is *could not determine*, never today.
- **Row decides whether, template decides which.** The rule row's `effective_on` and `expires_on`
  decide whether documentation is needed. The template's `effectivePeriod` only selects which
  version of the form, and it must fall inside the row's current period. Corvid checks this at serve
  time and at receipt.
  #792 edits rows in place, so a row edited so that the period no longer holds gives *could not
  determine* (`no-current-template`).
- **No overlap.** Publishing is one guarded transaction that refuses overlap with another current
  version for the same row. If overlap is found anyway, the answer is *could not determine*.
- **No deletion.** Published template versions (Questionnaire, Libraries, tenant value sets,
  absence classification, hashes) are never deleted. Template content holds no PHI, so keeping it
  needs no reference tracking. A version can be retired (not served) but never removed.

**Issuance record.** When Corvid serves a package, with or without an order, it records an issuance,
one for each Questionnaire served for each order (or for each canonical, without an order). Each has
its own opaque issuance id. The package always includes a QuestionnaireResponse, blank if nothing is
prepopulated, that carries the id. Which element carries it is to verify against DTR STU 2; a
response that comes back without it is *could not determine*. An order-bound issuance records both
the patient token and the order token. The blob also records which flow made the issuance, with an
order or canonical-only; a missing token never turns one into the other. What it keeps in clear
columns is in the table in decision 6 ("Linkage at rest"). Everything that ties a patient or PA
request to a template is stored as one vault blob token (`dti_`, decision 6), which Corvid
dereferences at receipt: the patient token and order token, the rule row id and the row's version or
updated-at as issued (audit only), the template id and version, the Library, value-set and expansion
versions, and who prepopulated (Corvid, or the client). For a canonical-only request the blob holds
the context and the template version served. When the client ran the CQL, the recorded versions are
those Corvid served, and the record says the client prepopulated. #792 edits rows in place, so
#792's edit history is a dependency for the audit record: without it Corvid cannot show which row
version was issued against. Acceptance does not rest on the recorded row version. Receipt uses the
PA request's own lookup as it is now and requires it to agree with the issuance (decision 3), so a
row edited after issue in a way that changes the lookup result gives *could not determine*. A
response for a version Corvid did not issue for that context is rejected for adjudication. It is
kept for the person to redo, never silently re-mapped.

**One PA request per issuance.** An issuance supports at most one PA request. A PA request here is
the authorization case: an update that replaces an earlier submission, and the answer to a pended
request, are the same PA request (#754 owns the PAS hand-off). A submission Corvid cannot tie to it
is a different one. Binding happens in this order:

1. The response passes the checks that tie it to a PA request (tenant, questionnaire version,
   lookup, patient, order), and Corvid has persisted that PA request. A response that fails them, or
   a PA request that is not persisted, binds nothing.
2. Corvid sets the PA request reference on the issuance only if it is empty, as one atomic update,
   so of two concurrent PA requests only one can win.
3. Corvid tells the vault that the blob is attached (decision 6). The notice is safe to repeat. The
   response is not accepted until the vault has acknowledged it; until then it is *could not
   determine*.

A failed notice does not undo the binding. Corvid sends it again when the same PA request presents
the response again. Any other PA request gets *could not determine*, and the person fetches a new
package.

**Adaptive forms.** Adaptive design is not decided. As the DTR server, Corvid would serve
`$next-question`. Whether HAPI's module can back it is not established. The same fail-closed
outcomes are required of any adaptive design.

### 5. Value sets

The clinical-reasoning service reads value sets from the terminology server over FHIR (owner
decision). Requirements layered on that:

- **Public value sets** are those built from published code systems with no tenant content. A
  template pins each by versioned canonical (`url|version`) from an allowlist. The engine reads
  their expansions by `url|version`. An expansion request carries no patient codes. Per-patient code
  validation calls to the terminology server are off. Membership is tested against the expansion.
  The HAPI settings for this are to verify against the pinned version.
- **Expected expansions.** At publish Corvid records each pinned public value set's expected
  expansion size and hash. At serve time Corvid requests the expansion by `url|version`. An
  expansion that is empty, truncated or paged, or whose hash differs, means *could not determine*
  with reason `template-unavailable`.
- **Tenant-authored value sets** (payer- or tenant-authored) are tenant template content. They list
  their codes explicitly, so Corvid can test membership without a terminology server; publish
  refuses one that does not. They carry a tenant segment in their canonical. They are stored and
  versioned in Corvid with the template and are included in the hashed template content. Corvid
  sends them to the engine with the call, and includes them in the package, from Corvid's store.
  They never go to the shared terminology server and never into Corvid's terminology registry, which
  is not tenant-scoped.
- If the terminology server is down or a pinned public value set cannot be resolved, then template
  content cannot be resolved for serving (*could not determine*, `template-unavailable`) when Corvid
  must serve or check the expansion. When only prepopulation needs it, the result is
  `terminology_unavailable` (no prepopulation).

### 6. PHI

QuestionnaireResponses and the data sent to the engine are PHI.

- **Prepopulated responses are not stored.** A response Corvid prepopulates at package time is
  returned and dropped, in memory only.
- **Stored responses.** Corvid stores a QuestionnaireResponse only when it arrives as part of a PA
  request (PAS `supportingInfo`, #754, or an answer to a pended request, #53). The owning token is
  always that PA request. Storage is through the vault, as one blob token with a new `qr_` prefix.
  `qr_` extends the prefix list of ADR 0003 decision 4.
- **Linkage at rest.** Anything that ties a patient token or a PA request to a template (template
  id or version, rule row id, value-set and library versions) is stored inside a vault blob, not in
  clear columns. This table is the only list of what is stored in clear columns:

  | Stored record | Clear columns |
  |---|---|
  | Issuance record (decision 4) | tenant, issuance id, context id, timestamps (including the date served), the `dti_` token, and the reference of the one PA request it is bound to (decision 4), empty until bound |
  | Stored QuestionnaireResponse | tenant, status, timestamps, the PA request reference, the `qr_` token |

  Everything else is inside the vault blob: the patient token, the order token, the rule row id, the
  row version, the template id and version, the Library, value-set and expansion versions, and who
  prepopulated. So ADR 0003 decision 1's acceptance criterion holds. A dump viewed without vault
  access cannot join a patient or PA request to a template: the PA request reference sits beside
  the token, but the link to a template is only inside the blob.
- **Vault port.** The port is Corvid's own (`lib/corvid/adapters/ports/vault.rb`).
  `store_text(case_token:, kind:, text:)` needs an owning case token, which is the PA request token.
  Adding a delete operation, a PA-request-owned store (`qr_`), a store that needs no PA request
  owner (`dti_`, below) and a notice to the vault that an issuance became part of a PA request
  (below) is a Corvid port change, implemented by the vault (lakeraven-ehr is the reference
  implementation, ADR 0003 decision 2). The port's `kind:` is not the token prefix. The vault
  implementation, including its retention sweep for `dti_` blobs (below), is a cross-repo
  dependency.
- **Where they never appear.** Logs, metrics, exception messages, job arguments, caches (the Rails
  cache, Redis, the engine), and the engine's own store. Patient-level results and responses are
  never cached. Only template, Library and expansion artifacts may be cached, keyed by tenant and
  exact version.
- **Minimum necessary.** Corvid sends the engine only the data the Library's declared data
  requirements need. `enableWhen` is not a minimisation control.
- **Retention (owner decision, as written in the issue).** A response is kept only as long as the PA
  request it supports. The mechanism stays with ADR 0003 decision 12: the host or vault deletes.
  Corvid runs no purge timeline of its own. It exposes which response tokens belong to a closed PA
  request. The vault port has no delete operation today, so one must be added to the port (above).
  **Storage of `qr_` blobs is not enabled until the delete operation exists.** Otherwise PHI would
  outlive the PA request, against the owner's retention decision. How this interacts with appeals,
  audits and records-retention law is an open question.
- **Issuance blobs.** Each issuance blob has its own owning token with a new `dti_` prefix. `dti_`
  extends the prefix list of ADR 0003 decision 4, as `qr_` does. It needs the same port change as
  `qr_`: a store that does not need a PA request owner (the issuance is written before any PA
  request exists), and a delete operation. It needs one more change. When Corvid binds an issuance
  to its one PA request (decision 4), Corvid tells the vault through the port, so the vault's
  retention sweep can tell an orphaned blob from an attached one (the clear PA request reference is
  in the table above). An attached blob has exactly that one PA request as owner and is deleted with
  that PA request's responses (Corvid exposes the bound `dti_` token with them, acknowledged or
  not), under the same retention as `qr_`. **The vault's retention sweep is the component that
  deletes a `dti_` blob that never becomes part of a PA request**, once the retention window has
  passed. The window is an owner decision (Open question 6). Corvid runs no purge timeline of its
  own. **Issuance storage is not enabled until the vault delete operation exists, the vault's
  retention sweep for `dti_` blobs exists, and the owner has set the window.** Without an issuance
  record Corvid cannot check a returned response. So until then every returned response is *could
  not determine* for adjudication, and Corvid serves no package, with or without an order, because
  each served package needs an issuance record that it could not delete. `$questionnaire-package`
  still answers with an OperationOutcome: `no-documentation-required` or *could not determine* as in
  decision 3, and *could not determine* (`issuance-unavailable`) for an order that would otherwise
  get a package. Every canonical-only request, including one with `changedSince`, gets IssueType
  `not-supported` with the code `issuance-unavailable`, whatever canonical it names.

### 7. Tenancy

Templates and rule rows are tenant-scoped (ADR 0002, decision 1): `tenant_identifier` NOT NULL
and the fail-loud default scope. A template from tenant A never answers tenant B's request. That
holds in the engine (decision 1) and in every cache, whose key includes the tenant and exact
version.

Shared or base templates, if ever wanted, are adopted into a tenant as that tenant's own versioned
template, with the tenant's own canonical URL. They are never referenced across tenants. Whether
to offer them is an open question.

## Hard surfaces

CLAUDE.md lists these hard surfaces. This ADR touches three of them, so each change that implements
it needs a second, independent review by a different reviewer than the author, and a stricter
reading of failure paths.

- **Eligibility and coverage determinations.** Whether documentation is needed or not (decisions 2
  and 3). Responses feed PAS adjudication (decision 3). Publishing a template is a change on this
  surface, because the template review is the absence control and the absence classification is
  checked there (decisions 1 and 4). The gate rule and the answer-origin rule are on this surface
  too, and so is the rule for free-text and unclassified items (decision 3). A wrong "no
  documentation needed" changes whether care is paid.
- **Handling and export of patient-identifying data.** QuestionnaireResponses, issuance blobs, the
  vault's retention sweep that deletes orphaned issuance blobs, and the data sent to the engine
  (decision 6).
- **Locking and concurrency around any of the above.** Publishing a template version is a guarded
  single transaction that refuses overlap, refuses a retroactive end, and narrows lifecycle
  metadata (decision 4). It needs no issuance data. Binding an issuance to one PA request is an
  atomic set-if-empty update (decision 4).

**Also reviewed as strictly** (not CLAUDE.md items):

- tenant isolation in the clinical-reasoning engine (decision 1);
- the new network hop that carries PHI to the engine (decision 1).

## Consequences

### Positive
- Payer DTR packages written in CQL can run, because a real CQL engine runs them.
- CRD, DTR and PAS read the same lookup result, so they work from one rule source.
- The documentation answer never depends on the engine, so an engine outage cannot change it.
- A returned response is checked against what Corvid issued and against the PA request's own
  lookup, and `Questionnaire.url|version` fixes the Library and value-set versions Corvid served.
- A gate answer filled in from absent data never disables a required item, and absence is read from
  a per-item classification checked at publish, not guessed from literal values.
- Published template versions are never deleted, and the publish guard needs no PHI.
- The engine can be replaced without losing templates, because Corvid owns them.
- Corvid's own prepopulation is limited to reviewed item types and a reviewed template. At
  adjudication a negative or absence answer needs a manual source, and an automatic answer on a
  free-text or unclassified item never counts as documentation. The publish lint is an aid and
  the control is template review. The claim goes no wider: Corvid cannot see what a client engine
  ran, and it only checks what it receives.
- No PHI at rest in `corvid_*` tables or in the engine's store, and no clear link from a patient or
  PA request to a template (ADR 0003 acceptance criterion holds).

### Negative
- A new service to deploy, secure and monitor inside the BAA boundary, and a new network hop that
  carries PHI.
- Corvid must build template authoring, versioning, publish locking, a publish lint, an issuance
  record and per-call template sending.
- The engine configuration requirements may not all be achievable in the pinned HAPI version. Until
  shown, prepopulation is unavailable.
- Boolean, choice, open-choice and integer items are never prepopulated, so people answer more items
  by hand. Negative answers need a person, and so do free-text answers.
- A required item gated by `enableWhenExpression` always counts as required, so a client cannot skip
  it by disabling the gate.
- Until each `required` rule has a template, its PA requests are *could not determine* for
  documentation.
- Every template publish needs a second reviewer.
- Corvid does not use the chart read, so prepopulation has less data than a client with chart
  access.
- A new vault token type (`qr_`) and an issuance blob with its own token type (`dti_`), a vault
  delete operation, and a notice to the vault when an issuance becomes part of a PA request: a change
  to Corvid's vault port, implemented in the vault (lakeraven-ehr is the reference). The vault also
  needs a retention sweep that deletes orphaned `dti_` blobs.
- Issuance storage is not enabled until the vault delete operation exists, the vault's retention
  sweep for `dti_` blobs exists, and the owner sets the retention window. Until then every returned
  response is *could not determine*, and no package is served, with or without an order.
- A form reused for a second PA request is *could not determine*; the person fetches a new package.
- A request that names a superseded version gets no package for it.
- One extra vault dereference at receipt, and one extra `lookup` for the PA request.
- A person must confirm every gate answer that disables a required item.
- Every answerable item other than `string` and `text` needs an absence classification, so authors
  and the second reviewer have more to write and check. An item with none, and every free-text
  item, is accepted only on a manual answer.
- Narrowing a version's period, or a row edit that changes the lookup, makes earlier responses
  *could not determine* for the person to redo.
- Published template versions accumulate, because none is deleted.

### Alternatives considered
- **FHIRPath-only prepopulation with no CQL.** Rejected. DTR STU 2 expects payer population logic in
  CQL, and FHIRPath cannot express the retrieval and terminology logic payer rules need.
- **A CQL engine written in Ruby.** Rejected. It is fully in-house, but it is months of work and
  a high correctness risk on a hard surface.
- **Running CQL inside the terminology server deployment.** Rejected. It would bring patient data
  into a deployment outside the BAA boundary (lakeraven-ehr ADR 0018, decision 3).
- **A separate DTR rule store.** Rejected by decision 2. CRD, DTR and PAS could diverge.
- **Letting the engine own templates (authoring in HAPI).** Rejected. The engine is replaceable and
  must not be the source of truth.

## What this ADR does not decide

- Reusing the ADR 0007 chart read for payer-side prepopulation. It would need its own decision on
  access basis, audit before content, and Part 2 consent for disclosure to a payer (consent to a
  receiving provider is not consent to a payer).
- The template authoring UI.
- Adaptive `$next-question` design, and whether HAPI supports it.
- Corvid acting as a DTR client for another payer.
- SMART Backend Services client auth for DTR (shares #758).
- The PAS hand-off details (#754, #53).
- The CRD surface and codes (ADR 0009 (proposed, #880), #881).
- The HAPI version and hosting shape.
- Specific retention durations. The retention window for issuance blobs that never become part of a
  PA request, which the vault's retention sweep applies, is Open question 6.
- Adjudication policy on automatic positive answers and on negative answers a person gave (Open
  question 5). Gate answers, free-text answers and unclassified items are decided (decision 3).

Once DTR templates exist, the static Questionnaire in
`Corvid::PriorAuthorizationApiService.documentation_requirements_for` is retired. It is never a
fallback.

## Open questions

1. **Engine deployment shape (hosting and spend).** The isolation requirements in decision 1 are
   fixed. Which shape meets them is the owner's choice.
   - One deployment per tenant: a configuration bug cannot cross tenants. Higher run cost, slower
     onboarding, more services to monitor, smallest blast radius.
   - One partitioned deployment: cheaper and faster onboarding. It needs the default partition
     disabled, requests with no partition rejected, engine caches keyed by partition, and the
     isolation test. Isolation depends on configuration, so the blast radius is larger.
   - Until the owner chooses and the test passes, prepopulation is unavailable.
2. **Retention after PA closure.** The owner decided: kept only as long as the PA request. How does
   that interact with appeals, audits and records-retention law?
   - Delete at closure: least PHI held, but a response is gone if an appeal or audit needs it.
   - Keep for a fixed window after closure: covers appeals and audits, holds PHI longer, and
     departs from the owner's decision as written.
   - Owner and counsel decide.
3. **Documentation signal for `required` rows.** Should #881 add a CRD documentation code for
   `required` rows that carry a template?
   - Yes: a payer that wants forms with an authorization can say so. Changes the #881 mapping.
   - No: no change to #881, but CRD cannot signal forms for a `required` row, while DTR still
     serves the template.
4. **Shared base templates.** Should Corvid offer base templates adopted into tenants?
   - Adopt with the tenant's own canonical URL: keeps tenants isolated and versions independent,
     but copies drift.
   - Never: simplest, but every tenant authors its own.
5. **Information origin at adjudication.** Interim behaviour, fail closed: a negative or absence
   answer needs a manual source, and an answer with no origin extension counts as automatic.
   Positive and value answers are accepted whatever their origin. Gate answers are already decided
   by the owner (decision 3: only a manual gate answer can disable a required item) and are not
   part of this open policy. Free-text and unclassified items are decided too (decision 3: only a
   person's answer counts, and an automatic answer there is *could not determine*), and are not part
   of it either. Two points are policy:
   - Should an automatic positive answer need a person's confirmation? Yes: more assurance that a
     person saw it, more burden on staff and clients. No: less burden, and the answer rests on the
     data and the reviewed template.
   - How does a payer read a negative answer a person gave? Accept it as documentation: least
     burden, but it is the person's word. Accept it and flag it for reviewer attention: more
     assurance, more work. Never accept it alone: strongest, but some forms then cannot be
     completed by a negative answer.
   - Until the owner decides, the interim behaviour above applies.
6. **Retention window for issuance blobs.** An issuance blob (`dti_`, decision 6) that never becomes
   part of a PA request is deleted by the vault's retention sweep once some window has passed. The
   length depends on records law and on spend, so it is the owner's decision.
   - A short window: least PHI-linked data held, but a person who returns to a form after the window
     must start again.
   - A longer window: more time to return to a form, more linked data held and more storage spend.
   - Fail-closed default until answered: issuance storage is not enabled until the vault delete
     operation exists, the vault's retention sweep for `dti_` blobs exists, and the owner has set
     the window. Until then every returned response is *could not determine* for adjudication, and
     Corvid serves no package, with or without an order.

## References

**Repository**
- ADR 0002 (architectural foundations; tenancy, decision 1)
- ADR 0003 (PHI tokenization; decisions 1, 2, 4 (token prefixes), 10, 11, 12)
- ADR 0005 (proposed, adapter injection)
- ADR 0007 (engine owns the referral loop; decision 3 key custody; chart read, cited only as out of
  scope)
- ADR 0011 (product scope: referrals and payments)
- ADR 0009 (proposed, #880), the CRD companion
- `app/services/corvid/prior_authorization_api_service.rb`, `documentation_requirements_for`
- `lib/corvid/adapters/ports/vault.rb`, `lib/corvid/adapter_error.rb`, `lib/corvid/terminology`,
  `lib/corvid/terminology/registry.rb`
- `lib/corvid.rb` and `lib/corvid/tenant_context.rb` (`Corvid.require_tenant!`)
- Issues #762, #880, #881, #792, #754, #53, #758, #432, #887

**External specifications** (page-level citations; the live pages were not fetched for this draft)
- Da Vinci DTR IG STU 2, https://hl7.org/fhir/us/davinci-dtr/STU2/ : the Specification page
  (specification.html), the `$questionnaire-package` OperationDefinition, the DTR Standard and
  Adaptive Questionnaire profiles, the DTR QuestionnaireResponse profile, the information-origin
  extension, and the Privacy, Safety and Security page.
- HL7 SDC IG, https://hl7.org/fhir/uv/sdc/ (the SDC release DTR STU 2 depends on): Form Population
  (populate.html, `$populate`, `initialExpression`), Adaptive Forms (adaptive.html), Expressions
  (expressions.html).
- CQL specification, https://cql.hl7.org/ : Library versioning (library declaration with version)
  and null semantics (a null result is "unknown", not false).
- FHIR R4 references, https://hl7.org/fhir/R4/references.html : canonical references with version
  (`canonical|version`).
- Da Vinci CRD STU 2.2.1 is cited only through ADR 0009 (proposed, #880).
- lakeraven-ehr ADR 0018 (terminology server; decision 3).
