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
  decide; and ADR 0009 defines the order date used below.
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
  process-global registry that is not tenant-scoped.

**Owner decision, 24 Nov 2026 (decided).** Corvid uses HAPI FHIR with the CQF clinical-reasoning
module, run as a service beside Corvid. It is the same product as the terminology server chosen in
lakeraven-ehr ADR 0018, but a separate deployment. The terminology server holds no patient data
and stays outside the BAA boundary (lakeraven-ehr ADR 0018, decision 3). CQL evaluation sees
patient data, so the clinical-reasoning service sits inside the BAA boundary. The service obtains
value sets that come from the terminology server. Corvid fetches them on its behalf and passes
them in (decision 5), so that no patient code leaves the boundary.

**Why this is a hard surface.** A wrong "no documentation needed" changes whether care is paid.
Prepopulated answers are PHI. The engine is a shared product that must not mix tenants. See
"Hard surfaces" below.

## Decision

### 1. Corvid's DTR role, and CQL behind a port

Corvid is the payer-side DTR server (ADR 0011). It serves `$questionnaire-package`: the
Questionnaire, its Libraries, its ValueSets, and optionally a QuestionnaireResponse that Corvid
has partly prepopulated. The DTR client (a SMART app or the EHR's native DTR) may run the CQL
itself, as DTR STU 2 expects.

**CQL is used only for prepopulation.** CQL never decides whether documentation is needed, or
which template version. Both come only from the #792 `lookup` result and the template record
(decisions 2 and 4). An engine failure, timeout, data failure or terminology failure therefore
never changes the documentation answer. It only means no prepopulation (below).

Corvid acting as a DTR client for another payer is out of scope.

Corvid defines a `Corvid::CqlEvaluator` port. It follows the adapter-injection pattern proposed in
ADR 0005. Services take it by the `cql_evaluator:` constructor argument. The default is resolved
per tenant, from a per-tenant registry, not one global instance. Tests inject a test double.

```ruby
class DocumentationPackageService
  def initialize(cql_evaluator: Corvid.cql_evaluator_for(Corvid.current_tenant_identifier))
    @cql_evaluator = cql_evaluator
  end
end
```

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
answer:

- Boolean items, choice items, and any item whose answer could assert absence are never
  prepopulated by Corvid. Only value items (a date, quantity, code, reference or string) that have
  a value present in the data are prepopulated.
- A published template may not use `initial[x]` static defaults on any item. It may not use an
  `initialExpression` that tests absence (`not exists`, `Count(...) = 0`, `IsNull`, negation).
  Publish refuses such a template (a lint at publish).
- An item the engine returns no answer for, or an error for, is left blank. An item missing from
  the engine output is treated as no answer, never as a default.
- Prepopulated answers carry the DTR information-origin extension (auto-filled), so a person can
  see which answers need review. A partial prepopulation never marks the response complete.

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
- Remote terminology validation is off. Value-set expansions are supplied with the call, so no
  patient code leaves for the terminology server. Corvid fetches expansions by pinned
  `url|version` from the terminology server (codes only, no patient data) and passes them to the
  engine. A paged or truncated expansion is `terminology_unavailable`.
- Templates and Libraries are sent inline with each call. If the engine must resolve Libraries
  from its own store, loading is allowed only with a content hash that Corvid checks. That is a
  weaker posture. The engine's compiled-library cache is keyed by `url|version`, which is why
  canonicals must be tenant-unique (below).

#### Tenant isolation

The requirements are decided. The deployment shape is the owner's choice (Open questions).

- Every Questionnaire, and every Library other than the shared allowlist below, has a tenant
  segment in its canonical URL. Two tenants never share a `url|version`.
- The engine authenticates Corvid. The tenant is bound to the credential or deployment, not
  asserted by the caller.
- Corvid refuses a call without tenant context (`Corvid.current_tenant_identifier`, ADR 0002, fail
  loud).
- A cross-tenant isolation test passes against the pinned HAPI version before any tenant's data is
  sent.
- A canonical that does not resolve for the requesting tenant is an error. There is no fallback to
  a shared copy, with one exception: an explicit, version-pinned allowlist of shared non-tenant
  Libraries (FHIRHelpers and the common DTR and CQF libraries, which have fixed canonicals). They
  are treated like value sets and hold no tenant or patient data.
- Per-tenant engine credentials are host-configured, like other adapters (ADR 0002 host hooks).
  Nothing more is decided about them.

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
- the template content (Questionnaire, Library, pinned shared library or pinned value set) cannot
  be resolved for serving.

Engine failure is not on this list. It only means no prepopulation (decision 1).

*Could not determine* is a different answer from *determined no documentation needed*. "Determined
no documentation needed" is produced only when `lookup` returns a single `not_required` row.

**What Corvid returns for `$questionnaire-package`.**

- A request covering several orders returns, for each order, a package or an OperationOutcome issue
  that names the order. No order is silently omitted.
- *Could not determine* is an OperationOutcome issue with code `could-not-determine` and one
  reason: `no-rule`, `rule-conflict`, `no-current-template`, `template-unavailable` or
  `no-order-date`. It is never a bare 404 and never an empty Bundle.
- *Determined no documentation needed* is an OperationOutcome information issue that names the
  order, with code `no-documentation-required`. It is distinct from every could-not-determine code
  and from an empty package. A client must never infer "no" from the absence of a package.
- `prepopulation-unavailable` is a warning (decision 1).
- No outward code reveals why patient data was missing.

**Requests without an order.** `$questionnaire-package` by questionnaire canonical only serves the
current version of that tenant's form. It is never prepopulated. It makes no documentation
decision, and says so in an OperationOutcome information issue. A `changedsince` query with
nothing newer returns the DTR-defined empty result for that query type only. That is not a
documentation answer.

**Checking a returned response.** A client may prepopulate with its own engine, so Corvid does not
trust a returned response's completeness. On receipt it checks, against the issuance record
(decision 4) and not a fresh lookup:

- the tenant, order token and patient token match;
- the questionnaire `url|version` matches what was issued;
- a required item is missing only if it is enabled given the response's answers. An unanswered
  gate item whose dependents include a required item makes the response incomplete. A legitimately
  disabled optional gate does not;
- the response status.

These checks are structural. Where an `enableWhenExpression` needs evaluation and the engine is
unavailable, the response is incomplete for adjudication.

**Client-filled answers.** An answer carrying the DTR information-origin extension marked as
automatically filled and not confirmed by a person is not accepted as documentation for
adjudication. The item counts as unanswered. So is a negative or absence answer (boolean false,
"No", none) with auto origin.

An incomplete or mismatched response is *could not determine* for adjudication. It is never
"documentation provided".

### 4. Versioning and issuance

**Content is immutable.** A published template's content (Questionnaire items, Libraries and
bindings) is immutable and hashed. A change is a new version.

- **Versioned canonicals.** A published Questionnaire's library references (`cqf-library`) and
  every value-set reference (`answerValueSet`, CQL `valueset` declarations) must be versioned
  canonicals (`url|version`). Publish refuses an unversioned one. So a returned response's
  `Questionnaire.url|version` fixes the Library and value-set versions, including when the client
  ran the CQL.
- **Lifecycle metadata.** Status and the end of `effectivePeriod` are held by Corvid outside the
  content hash. They may only be narrowed: an end set or moved earlier, never extended, never
  reopened. This happens in the same guarded publish transaction that refuses overlap. Publishing
  v2 sets v1's end. The served Questionnaire's `effectivePeriod` is rendered from that metadata.
- **Date.** The date is the one CRD and PAS use for that lookup: the order's date as ADR 0009
  (proposed, #880) defines it. A missing date is *could not determine*, never today.
- **Row decides whether, template decides which.** The rule row's `effective_on` and `expires_on`
  decide whether documentation is needed. The template's `effectivePeriod` only selects which
  version of the form, and it must fall inside the row's period.
- **No overlap.** Publishing is one guarded transaction that refuses overlap with another current
  version for the same row. If overlap is found anyway, the answer is *could not determine*.
- Retired versions are kept while any response or PA request references them.

**Issuance record.** When Corvid serves a package for an order, it records (non-PHI, tenant
scoped): the context id, the order reference token, the rule row id and the row's version or
updated-at, the template id and version, the shared-library and value-set versions, the expansion
identifiers, and whether Corvid prepopulated. When the client ran the CQL, the recorded library
versions are those Corvid served, and the record says the client prepopulated. A row edited after
issue does not change what was issued. A response for a version Corvid did not issue for that
context is rejected for adjudication. It is kept for the person to redo, never silently re-mapped.

**Adaptive forms.** Adaptive design is not decided. As the DTR server, Corvid would serve
`$next-question`. Whether HAPI's module can back it is not established. The same fail-closed
outcomes are required of any adaptive design.

### 5. Value sets

Templates pin each value set by versioned canonical. Membership is tested locally against an
expansion. Corvid expands the pinned value sets, either through its own terminology layer (backed
by the ADR 0018 terminology server) or directly from that server. The implementing slice picks one
and records which. The recorded expansion identifier names its source.

Value sets hold no tenant or patient data, so the layer's global registry is acceptable for them.
Nothing tenant-specific or patient-specific goes through it.

A pinned value set that cannot be resolved, an empty expansion of a pinned value set that is not
empty, or the terminology server being down, means template content cannot be resolved for serving
(*could not determine*, `template-unavailable`) when Corvid must serve the expansion, and means
`terminology_unavailable` (no prepopulation) when only prepopulation needs it.

### 6. PHI

QuestionnaireResponses and the data sent to the engine are PHI.

- **Prepopulated responses are not stored.** A response Corvid prepopulates at package time is
  returned and dropped, in memory only.
- **Stored responses.** Corvid stores a QuestionnaireResponse only when it arrives as part of a PA
  request (PAS `supportingInfo`, #754, or an answer to a pended request, #53). The owning token is
  always that PA request. Storage is through the vault, as one blob token with a new `qr_` prefix
  (ADR 0003, decisions 1 to 3).
- **Metadata at rest.** Beside the `qr_` token Corvid keeps an opaque internal template id and
  version (not a descriptive canonical URL), tenant, status, timestamps, and the PA request
  reference. The descriptive canonical is looked up from the template record.
- **Vault port.** `store_text(case_token:, kind:, text:)` needs an owning case token. The PA
  request token is that owner. A `qr_` kind is an addition to the vault port. lakeraven-ehr
  implements the vault (ADR 0003, decision 2). This is a cross-repo dependency.
- **Where they never appear.** Logs, metrics, exception messages, job arguments, caches (the Rails
  cache, Redis, the engine), and the engine's own store. Patient-level results and responses are
  never cached. Only template, Library and expansion artifacts may be cached, keyed by tenant and
  exact version.
- **Minimum necessary.** Corvid sends the engine only the data the Library's declared data
  requirements need. `enableWhen` is not a minimisation control.
- **Retention (owner decision, as written in the issue).** A response is kept only as long as the
  PA request it supports. The mechanism stays with ADR 0003 decision 12: the host or vault deletes.
  Corvid runs no purge timeline of its own. It exposes which response tokens belong to a closed PA
  request. The vault port has no delete operation today (`lib/corvid/adapters/ports/vault.rb`), so
  one must be added, in lakeraven-ehr. How this interacts with appeals, audits and records-retention
  law is an open question.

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
  and 3). Responses feed PAS adjudication (decision 3). A wrong "no documentation needed" changes
  whether care is paid.
- **Handling and export of patient-identifying data.** QuestionnaireResponses and the data sent to
  the engine (decision 6).
- **Locking and concurrency around any of the above.** Publishing a template version is a guarded
  single transaction that refuses overlap and narrows lifecycle metadata (decision 4).

**Also reviewed as strictly** (not CLAUDE.md items):

- tenant isolation in the clinical-reasoning engine (decision 1);
- the new network hop that carries PHI to the engine (decision 1).

## Consequences

### Positive
- Payer DTR packages written in CQL can run, because a real CQL engine runs them.
- CRD, DTR and PAS read the same lookup result, so they work from one rule source.
- The documentation answer never depends on the engine, so an engine outage cannot change it.
- A returned response is checked against what Corvid issued, and `Questionnaire.url|version` fixes
  the Library and value-set versions.
- The engine can be replaced without losing templates, because Corvid owns them.
- Within Corvid's own prepopulation and Corvid's own adjudication, missing data is never read as a
  negative answer. This claim goes no wider. A client may prepopulate on its own, and Corvid then
  only checks what it receives.
- No PHI at rest in `corvid_*` tables or in the engine's store (ADR 0003 acceptance criterion holds).

### Negative
- A new service to deploy, secure and monitor inside the BAA boundary, and a new network hop that
  carries PHI.
- Corvid must build template authoring, versioning, publish locking, a publish lint, an issuance
  record and per-call template sending.
- The engine configuration requirements may not all be achievable in the pinned HAPI version. Until
  shown, prepopulation is unavailable.
- Boolean and choice items are never prepopulated, so people answer more items by hand.
- Corvid does not use the chart read, so prepopulation has less data than a client with chart
  access.
- A new vault token type (`qr_`), a vault delete operation and a host retention hook, all in
  lakeraven-ehr.
- The template record is in the same database as PA requests. A dump can join a PA request to its
  template and so to the kind of service. ADR 0003 already treats service codes on PA requests this
  way, so this adds no new class of exposure, but forms for sensitive services carry that residual
  risk.

### Alternatives considered
- **FHIRPath-only prepopulation with no CQL.** Rejected. DTR clients run the CQL Libraries in the
  package, so a package without CQL gives them nothing to prepopulate with.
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
- Specific retention durations.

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

## References

**Repository**
- ADR 0002 (architectural foundations; tenancy, decision 1; host hooks)
- ADR 0003 (PHI tokenization; decisions 1 to 4, 10, 11, 12)
- ADR 0005 (proposed, adapter injection)
- ADR 0007 (engine owns the referral loop; chart read, cited only as out of scope)
- ADR 0011 (product scope: referrals and payments)
- ADR 0009 (proposed, #880), the CRD companion
- `app/services/corvid/prior_authorization_api_service.rb`, `documentation_requirements_for`
- `lib/corvid/adapters/ports/vault.rb`, `lib/corvid/adapter_error.rb`, `lib/corvid/terminology`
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
