# ADR 0012: DTR runs CQL in a clinical-reasoning service beside Corvid; Corvid owns versioned templates and treats QuestionnaireResponses as PHI

**Status:** Proposed
**Date:** 2026-12-17
**Issue:** #887
**Part of:** #762
**Depends on:** ADR 0002 (tenancy, decision 1), ADR 0003 (PHI tokenization), ADR 0005 (proposed, adapter injection), ADR 0007 (chart read), ADR 0009 (proposed, #880), #792 (payer authorization rules, open)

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
  on main. This ADR relies on two things from it only: CRD answers come from the same rule
  rows PAS uses (#792), and CRD answers `indeterminate` when it cannot decide. ADR 0009
  (proposed, #880) also defines the order date used below.
- #792 (open, not built; `Corvid::PayerAuthorizationRequirement.lookup`) creates the
  tenant-maintained table `corvid_payer_authorization_rules`. A row holds `tenant_identifier`,
  `payer_identifier`, a service code or code range, `place_of_service`, `plan_identifier`, a
  requirement (`required`, `not_required` or `documentation_only`), `effective_on` and
  `expires_on`. `lookup` returns *unknown* when no rule matches and *conflict* when equally
  specific rules disagree.
- #881 (open) maps `documentation_only` to "no authorization needed, clinical documentation
  needed". #881 decides the CRD codes.
- ADR 0011 says Corvid serves payers and programs. ADR 0007 defines the chart read and its
  three empty states (decisions 5 and 6).

**Owner decision, 24 Nov 2026 (decided).** Corvid uses HAPI FHIR with the CQF clinical-reasoning
module, run as a service beside Corvid. It is the same product as the terminology server chosen in
lakeraven-ehr ADR 0018, but a separate deployment. The terminology server holds no patient data
and stays outside the BAA boundary (lakeraven-ehr ADR 0018, decision 3). CQL evaluation sees
patient data, so the clinical-reasoning service sits inside the BAA boundary. It reads value sets
from the terminology server over FHIR.

**Why this is a hard surface.** A wrong "no documentation needed" changes whether care is paid.
Prepopulated answers are PHI. The engine is a shared product that must not mix tenants. See
"Hard surfaces" below.

## Decision

### 1. Corvid's DTR role, and CQL behind a port

Corvid is the payer-side DTR server (ADR 0011). It serves `$questionnaire-package`: the
Questionnaire, its Libraries, its ValueSets, and optionally a QuestionnaireResponse that Corvid
has partly prepopulated. The DTR client (a SMART app or the EHR's native DTR) may run the CQL
itself, as DTR STU 2 expects. Corvid's engine is used for two things only:

- (a) payer-side prepopulation, when Corvid has the tenant's chart read (ADR 0007);
- (b) checking returned responses (decision 3).

Corvid acting as a DTR client for another payer is out of scope.

Corvid defines a `Corvid::CqlEvaluator` port. It follows the adapter-injection pattern proposed in
ADR 0005. Services take it by the `cql_evaluator:` constructor argument. The default is resolved
per tenant, from a per-tenant registry, not one global instance. This matches one deployment per
tenant (below). Tests inject a test double.

```ruby
class DocumentationPackageService
  def initialize(cql_evaluator: Corvid.cql_evaluator_for(tenant))
    @cql_evaluator = cql_evaluator
  end
end
```

The production adapter calls the HAPI FHIR clinical-reasoning service over FHIR REST, for example
Questionnaire `$populate` or Library `$evaluate`.

**Corvid is the source of truth for templates.** Questionnaires, CQL Libraries and the rules they
encode are authored, stored and versioned in Corvid, with the rule set. The engine is commodity
and replaceable. It is never the source of truth for a template.

**Corvid sends the logic with each call.** The Questionnaire and Libraries go with each
evaluation call (stateless). Corvid does not keep pre-loaded, mutable copies in the engine. So the
logic that ran is the logic Corvid pinned. If HAPI cannot evaluate inline content for an
operation, loading is allowed only with a content hash that Corvid checks before and after
loading. A hash mismatch is `version_mismatch`.

**Two deployments.**

| Deployment | Holds patient data | BAA boundary |
|---|---|---|
| Terminology server (lakeraven-ehr ADR 0018) | No | Outside |
| Clinical-reasoning service (this ADR) | Sees it during evaluation | Inside |

The clinical-reasoning service reads value sets from the terminology server. It never sends
patient data to it. Value sets come from the shared terminology server by design. They hold no
tenant or patient data, so this is not a template fallback.

**Tenant isolation in the clinical-reasoning service.** This ADR does not assert guarantees the
engine may not give. HAPI may keep conformance resources in its default partition, and it caches
compiled libraries and expansions by `url|version`. So:

- **One clinical-reasoning deployment per tenant** until a cross-tenant isolation test passes
  against the pinned HAPI version. Partitioning in one deployment is the alternative (Open
  questions). It would need the default partition disabled, requests with no partition rejected,
  tenant-unique canonical URLs, engine caches keyed by partition, and that test.
- In both cases canonical URLs carry a tenant segment, so two tenants never share a `url|version`.
- The engine authenticates Corvid (mutual TLS or a service credential). The tenant is bound to the
  credential and deployment, not asserted by the caller.
- A request without tenant context is refused by Corvid before any call (ADR 0002, fail loud).
- A canonical that does not resolve for the requesting tenant is an error. There is no fallback to
  any shared copy.
- Patient data is passed per call, as inline parameters or a data bundle. The service is
  configured not to persist patient-data resources. Nothing POSTs or PUTs a patient resource into
  its store.
- Corvid sets a timeout on every call.

**Failure contract.** There is one channel. `CqlEvaluator#evaluate` always returns a result
object. It never raises for an engine, timeout or data failure. The adapter maps HTTP errors,
timeouts and per-expression OperationOutcomes inside a 200 response, and returns:

- `could_not_determine` for the whole call, with a reason: `engine_unavailable`, `timeout`,
  `engine_error`, `library_not_found`, `version_mismatch`, `data_unavailable`, `data_withheld`,
  `terminology_unavailable`;
- or `evaluated`, with one state per expression: `value`, `no_value` or `error`.

`no_value` is a CQL null (never `false`). `error` is a failure to compute, and is not the same as
`no_value`. An `error` on an expression the decision needs makes the whole decision *could not
determine*. Errors are sanitized (ADR 0003, decisions 10 and 11). Corvid does not retry a
could-not-determine evaluation into an answer within the same request. A later retry is a new
evaluation with its own record.

**Data the engine reads.** Corvid assembles the per-call patient data. For each data requirement
of the Library, the data read reports one state, using the ADR 0007 decision 6 vocabulary:

- *complete*: read cleanly (an empty result is a real "none");
- *unavailable*: the read failed or could not be resolved;
- *withheld*: records were held back under Part 2 (ADR 0007, decision 5). Withheld records are
  never sent to the engine, and their absence never reads as none.

CQL `exists`, `Count` and value-set membership return a real `false` or `0` over missing data.
So the rule is this. If ANY data requirement an expression depends on is not complete, that
expression's result is treated as no value, even if the engine returned `false` or `0`. If that
requirement is needed for the documentation decision itself, the answer is *could not determine*
(`data_unavailable` or `data_withheld`).

### 2. One rule source

A documentation template is attached to the same payer rule row that #792 creates. Only
`documentation_only` rows carry documentation (consistent with #881: `documentation_only` means
no authorization needed, clinical documentation needed). There is no separate DTR rule store and
there are no DTR-only effective dates.

DTR does not read a row by id. It calls the same #792 `lookup` that CRD and PAS call, with the same
inputs and date, and takes the template of the row `lookup` returns. CRD, DTR and PAS read the same
lookup result. A `documentation_only` row with no current template means *could not determine*,
not "no documentation".

Whether a `required` (authorization needed) row can also carry a template is an open question.

### 3. Fail closed

Corvid answers *could not determine* when any of these hold:

- the order date is missing (it is never replaced by today's date);
- `lookup` returns `unknown`;
- `lookup` returns `conflict`;
- a `documentation_only` row has no current template;
- more than one template version is current (overlap);
- the template's Library or value-set version cannot be resolved;
- a data requirement the decision needs is not complete (decision 1);
- the engine fails or times out.

*Could not determine* is a different answer from *determined no documentation needed*. "Determined
no documentation needed" is produced only when `lookup` returns a single `not_required` row. This
is a statement about documentation for this ADR's purpose. #881 decides the CRD codes.

**What Corvid returns for `$questionnaire-package`.**

- A request covering several orders returns, for each order, either a package or an
  OperationOutcome issue that names the order and carries a coded could-not-determine reason. No
  order is silently omitted.
- Could not determine is never a bare 404 and never an empty Bundle. It is an OperationOutcome
  with a Corvid code that tells it apart from not-found coverage. An empty package never reads as
  "nothing needed".
- When the engine fails but the template is known, Corvid still returns the package, with a blank
  QuestionnaireResponse marked as not prepopulated, so a person can complete it by hand. The
  documentation requirement itself is still stated.

**Prepopulation.**

- Corvid never prepopulates a negative answer ("No", false, 0, "none") from chart data. It fills
  positive findings and values only. A negative or boolean-false result is left blank for the
  person. An item whose expression is `no_value`, `error` or depends on data that is not complete is
  also left blank. Nothing is defaulted.
- Prepopulated answers carry the DTR information-origin extension, so a person can see which
  answers came from the chart and must review them.
- A partial prepopulation never marks the response complete.

**Checking a returned response.** A client may prepopulate with its own engine, so Corvid does not
trust a returned response's completeness. On receipt it checks:

- the version pin (decision 4);
- that required items are present;
- enableWhen-gated required items: an unanswered gate never hides required evidence, so a
  response whose gate items are unanswered is incomplete;
- the response status.

An incomplete or mismatched response is *could not determine* for adjudication. It is never
"documentation provided".

### 4. Versioning

A published template is immutable. It is a Questionnaire, its CQL Libraries and its value-set
bindings pinned by version. A change is a new version.

- **Date.** The date is the one CRD and PAS use for that lookup: the order's date as ADR 0009
  (proposed, #880) defines it. A missing date is *could not determine*, never today.
- **Row decides whether, template decides which.** The rule row's `effective_on` and `expires_on`
  decide WHETHER documentation is needed. The template's `effectivePeriod` only selects WHICH
  version of the form, and it must fall inside the row's period. A template version effective on
  the date but attached to a row not effective on it is not current.
- **No overlap.** Publishing a version is one guarded transaction that refuses overlap with another
  current version for the same row (see Hard surfaces). If overlap is found anyway, the answer is
  *could not determine*.
- A QuestionnaireResponse records the exact Questionnaire canonical with version
  (`Questionnaire.url|version`).
- Corvid also records the exact CQL Library canonical and version(s) used for prepopulation, the
  value-set versions, and the terminology server's expansion identifier or timestamp (decision 5).
  A response can be re-read against the recorded Questionnaire, Library and value-set versions.
- A response against a version Corvid did not issue for that context is rejected for adjudication.
  It is kept for the person to redo. It is never silently re-mapped.
- Retired versions are kept, not deleted, while any response or PA request references them.
- **Adaptive forms.** Adaptive responses reference a contained Questionnaire built by
  `$next-question`. Pinning then means recording the adaptive Questionnaire's base
  `canonical|version` and the Library version for each step. Whether HAPI's clinical-reasoning
  module supports `$next-question` is not established. Adaptive design is not decided here. The
  same fail-closed outcomes are required of any adaptive design.

### 5. Value sets

Templates pin each value set by `canonical|version`. Membership is tested locally against an
expansion that Corvid fetches by value-set `url|version`. The engine never sends patient codes to
the terminology server (no per-patient `$validate-code`).

Corvid records, beside the response, the value-set versions and the expansion identifier or
timestamp used. These are *could not determine* (`terminology_unavailable`):

- a pinned value set that cannot be resolved;
- an empty expansion of a pinned value set that is not empty;
- the terminology server being down.

### 6. PHI

Prepopulated and returned QuestionnaireResponses are PHI.

- **Storage.** Corvid stores them only through the vault, as tokens (ADR 0003, decisions 1 to 3).
  Each response is one blob token with a new `qr_` prefix.
- **Metadata at rest.** Beside the `qr_` token Corvid keeps: an opaque internal template id and
  version (not a descriptive canonical URL), tenant, status, timestamps, and the PA request
  reference. The descriptive canonical and Library versions go inside the vault blob, or are
  looked up from the template record, which holds no patient link. This keeps to ADR 0003
  decision 1: a database dump without vault access reveals no PHI.
- **Vault port.** `store_text(case_token:, kind:, text:)` needs an owning case token, and a PA
  request may have no case. The PA request token is the owning token. This, and a `qr_` kind, are
  additions to the vault port. lakeraven-ehr implements the vault (ADR 0003, decision 2) and the
  vault generates tokens (decision 4). This is a cross-repo dependency.
- **Where they never appear.** Logs, metrics, exception messages, job arguments, caches (the Rails
  cache, Redis, the engine), and the clinical-reasoning service's own store. Patient-level
  evaluation results and responses are never cached anywhere. Only template, Library and expansion
  artifacts may be cached, keyed by tenant and exact version.
- **The engine.** Request and access logging of bodies is off, error output is sanitized, and the
  engine logs no PHI. This is a deployment requirement that Corvid's runbook checks.
- **Errors.** ADR 0003 decisions 10 and 11 apply to `CqlEvaluator` errors too, because engine
  errors can echo patient data.
- **Minimum necessary.** Corvid sends the engine only the data the Library's declared data
  requirements need. Prepopulated answers for items that are disabled for this patient are stripped
  before storage or transmission. `enableWhen` is not a minimisation control.
- **Part 2** (ADR 0007, decision 5). Withheld records are never sent to the engine, and never put in
  a response disclosed to a payer without the consent the referral carries.
- **Retention (owner decision, as written in the issue).** A response is kept only as long as the
  PA request it supports. The mechanism stays with ADR 0003 decision 12 (retention is a host
  responsibility). Corvid runs no purge timeline of its own. It exposes which response tokens
  belong to a closed PA request, and the host or vault deletes them. The vault port has no delete
  operation today (`lib/corvid/adapters/ports/vault.rb`), so one must be added. How "as long as the
  PA request" interacts with appeals, audits and records-retention law is an open question for the
  owner and counsel.

### 7. Tenancy

Templates and rule rows are tenant-scoped (ADR 0002, decision 1): `tenant_identifier` NOT NULL
and the fail-loud default scope. A template from tenant A never answers tenant B's request. That
holds in the engine (decision 1) and in every cache. A cache key includes the tenant and the exact
version.

Shared or base templates, if ever wanted, are adopted into a tenant as that tenant's own versioned
template, with the tenant's own canonical URL. They are never referenced across tenants. Whether
to offer them is an open question.

## Hard surfaces

CLAUDE.md lists these hard surfaces. This ADR touches four of them, so each change that implements
it needs a second, independent review by a different reviewer than the author, and a stricter
reading of failure paths.

- **Eligibility and coverage determinations.** Whether documentation is needed or not
  (decisions 2 and 3). A wrong "no documentation needed" changes whether care is paid.
- **Payment, repricing and remittance arithmetic.** Responses feed PAS adjudication (decision 3).
- **Handling and export of patient-identifying data.** QuestionnaireResponses and the data sent to
  the engine (decision 6).
- **Locking and concurrency around any of the above.** Publishing a template version is a guarded
  single transaction that refuses overlap with another current version for the same row.
  Immutability is enforced (decision 4).

**Also reviewed as strictly** (not CLAUDE.md items):

- tenant isolation in the clinical-reasoning engine (decisions 1 and 7);
- the new network hop that carries PHI to the engine (decision 1).

## Consequences

### Positive
- Payer DTR packages written in CQL can run, because a real CQL engine runs them.
- CRD, DTR and PAS read the same lookup result, so they work from one rule source.
- A response can be re-read against the recorded Questionnaire, Library and value-set versions.
- The engine can be replaced without losing templates, because Corvid owns them.
- Missing data is never read as a negative answer. Negative results are left for a person.
- No PHI at rest in `corvid_*` tables or in the engine's store (ADR 0003 acceptance criterion holds).

### Negative
- A new service to deploy, secure and monitor inside the BAA boundary, per tenant, and a new
  network hop that carries PHI.
- Corvid must build template authoring, versioning, publish locking and per-call template sending.
- One deployment per tenant costs more to run and onboard than a partitioned one.
- Every call has latency and can fail. When the engine is down, Corvid still returns the template
  with a blank form, and a person completes it by hand. The documentation requirement is still
  stated.
- Leaving negative results blank means people answer more items by hand.
- A new vault token type (`qr_`), a vault delete operation and a host retention hook, all in
  lakeraven-ehr.

### Alternatives considered
- **FHIRPath-only prepopulation with no CQL.** Rejected. It is cheaper, but DTR requires its logic
  in CQL, so payer packages would not run.
- **A CQL engine written in Ruby.** Rejected. It is fully in-house, but it is months of work and
  a high correctness risk on a hard surface.
- **Running CQL inside the terminology server deployment.** Rejected. It would bring patient data
  into a deployment outside the BAA boundary (lakeraven-ehr ADR 0018, decision 3).
- **A separate DTR rule store.** Rejected by decision 2. CRD, DTR and PAS could diverge.
- **Letting the engine own templates (authoring in HAPI).** Rejected. The engine is replaceable and
  must not be the source of truth.

## What this ADR does not decide

- The template authoring UI.
- Adaptive `$next-question` design, and whether HAPI supports it (decision 4).
- Corvid acting as a DTR client for another payer.
- SMART Backend Services client auth for DTR (shares #758).
- The PAS hand-off details (#754, #53).
- The CRD surface and codes (ADR 0009 (proposed, #880), #881).
- The HAPI version and hosting.
- Specific retention durations.
- Whether a `required` row can carry a documentation template (Open questions).

Once DTR templates exist, the static Questionnaire in
`Corvid::PriorAuthorizationApiService.documentation_requirements_for` is retired. It is never a
fallback.

## Open questions

1. **Partitioned deployment instead of one per tenant.** Decided here: one deployment per tenant
   until a cross-tenant isolation test passes against the pinned HAPI version.
   - Partitioned: one deployment to run, cheaper, faster onboarding. It needs the default partition
     disabled, requests with no partition rejected, tenant-unique canonical URLs, engine caches
     keyed by partition, and the isolation test. Isolation then depends on configuration.
   - Per tenant (decided): a configuration bug cannot cross tenants. Higher run cost and slower
     onboarding.
2. **Retention after PA closure.** The owner decided: kept only as long as the PA request. How does
   that interact with appeals, audits and records-retention law?
   - Delete at closure: least PHI held, but a response is gone if an appeal or audit needs it.
   - Keep for a fixed window after closure: covers appeals and audits, holds PHI longer, and
     departs from the owner's decision as written.
   - Owner and counsel decide.
3. **Documentation on a `required` row.** Can an authorization-needed row also need a template?
   - Keep `documentation_only` only (decided here): least change, but a payer that wants forms with
     an authorization cannot be expressed.
   - Add a `documentation_required` flag in #792: expresses it, but changes the #792 schema and
     the #881 mapping.
4. **Prepopulating negative answers.** Decided here: negative and boolean-false results are left
   blank.
   - Blank (decided): simplest, fails closed, more manual answers.
   - Fill a negative only when the expression is authored as a negative finding over a complete
     read: fewer manual answers, but needs authoring rules and review of each template.
5. **Shared base templates.** Should Corvid offer base templates adopted into tenants?
   - Adopt with the tenant's own canonical URL: keeps tenants isolated and versions independent,
     but copies drift.
   - Never: simplest, but every tenant authors its own.

## References

**Repository**
- ADR 0002 (architectural foundations; tenancy, decision 1)
- ADR 0003 (PHI tokenization; decisions 1 to 4, 10, 11, 12)
- ADR 0005 (proposed, adapter injection)
- ADR 0007 (engine owns the referral loop; decisions 5 and 6)
- ADR 0011 (product scope: referrals and payments)
- ADR 0009 (proposed, #880), the CRD companion
- `app/services/corvid/prior_authorization_api_service.rb`, `documentation_requirements_for`
- `lib/corvid/adapters/ports/vault.rb`, `lib/corvid/adapter_error.rb`
- Issues #762, #880, #881, #792, #754, #53, #758, #887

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
