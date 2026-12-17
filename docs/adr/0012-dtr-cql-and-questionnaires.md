# ADR 0012: DTR runs CQL in a clinical-reasoning service beside Corvid; Corvid owns versioned templates and treats QuestionnaireResponses as PHI

**Status:** Proposed
**Date:** 2026-12-17
**Issue:** #887
**Part of:** #762
**Depends on:** ADR 0002 (tenancy, decision 1), ADR 0003 (PHI tokenization), ADR 0005 (adapter injection), ADR 0009 (proposed, #880), #792 (payer authorization rules, open)

## Context

#762 asks Corvid to support Da Vinci Documentation Templates and Rules (DTR): the
`$questionnaire-package` operation, CQL prepopulation of forms, adaptive forms, template
versioning, and one rule source shared with Coverage Requirements Discovery (CRD) and Prior
Authorization Support (PAS).

Corvid has no CQL capability in code today. `Corvid::PriorAuthorizationApiService#documentation_requirements_for`
returns the same static three-item Questionnaire for every service. It has no CQL, no
prepopulation and no version. It cannot say which documentation a payer wants for which service.

**Related work.**

- ADR 0009 (proposed, #880) is the CRD companion. It is being written in parallel and is not
  on main. This ADR relies on two things from it only: CRD answers come from the same rule
  rows PAS uses (#792, `Corvid::PayerAuthorizationRequirement`), and CRD answers
  `indeterminate` when it cannot decide.
- #792 (open, not built) creates the tenant-maintained table `corvid_payer_authorization_rules`.
  A row holds `tenant_identifier`, `payer_identifier`, a service code or code range,
  `place_of_service`, `plan_identifier`, a requirement (`required`, `not_required` or
  `documentation_only`), `effective_on` and `expires_on`. `lookup` returns *unknown* when no rule
  matches and *conflict* when equally specific rules disagree.
- #881 (open) maps `documentation_only` to "clinical documentation needed".

**Owner decision, 24 Nov 2026 (decided).** Corvid uses HAPI FHIR with the CQF clinical-reasoning
module, run as a service beside Corvid. It is the same product as the terminology server chosen in
lakeraven-ehr ADR 0018, but a separate deployment. The terminology server holds no patient data
and stays outside the BAA boundary (lakeraven-ehr ADR 0018, decision 3). CQL evaluation sees
patient data, so the clinical-reasoning service sits inside the BAA boundary. It reads value sets
from the terminology server over FHIR.

**Why this is a hard surface.** A wrong "no documentation needed" changes whether care is paid.
Prepopulated answers are PHI. The engine is a shared service that must not mix tenants. See
"Hard surfaces" below.

## Decision

### 1. CQL evaluation sits behind a port

Corvid defines a `Corvid::CqlEvaluator` port. It is an adapter in the ADR 0005 sense. Services
take it by the `cql_evaluator:` constructor argument, defaulting to a configured instance. Tests
inject a test double.

```ruby
class DocumentationPackageService
  def initialize(cql_evaluator: Corvid.cql_evaluator)
    @cql_evaluator = cql_evaluator
  end
end
```

The production adapter calls the HAPI FHIR clinical-reasoning service over FHIR REST, for example
Questionnaire `$populate` or Library `$evaluate`.

**Corvid is the source of truth for templates.** Questionnaires, CQL Libraries and the rules they
encode are authored, stored and versioned in Corvid, with the rule set. Corvid sends them to the
engine, or loads them into it. The engine is commodity and replaceable. It is never the source of
truth for a template.

**Two deployments.**

| Deployment | Holds patient data | BAA boundary |
|---|---|---|
| Terminology server (lakeraven-ehr ADR 0018) | No | Outside |
| Clinical-reasoning service (this ADR) | Sees it during evaluation | Inside |

The clinical-reasoning service reads value sets from the terminology server. It never sends
patient data to it. Value-set expansion and code-membership requests carry codes, not patients.

**Tenant isolation in the clinical-reasoning service.**

- Patient data is passed per call, as inline parameters or a data bundle. The service is
  configured not to persist patient-data resources. Nothing POSTs or PUTs a patient resource into
  its store. Evaluation is stateless for patient data.
- Templates loaded into it are keyed by tenant. This ADR proposes one HAPI partition per tenant
  inside one deployment. It fails closed (a request names one partition) and changes least (one
  deployment to run). One deployment per tenant is listed as an open question.
- Every request carries the tenant. A template from another tenant can never be resolved.
- A canonical that does not resolve inside the requesting tenant's partition is an error. There is
  no fallback to any shared copy.
- Corvid sets a timeout on every call.

**Result type.** `CqlEvaluator#evaluate` returns one of two results.

- `evaluated`: carries a value per expression and, per expression, whether it produced a value
  (`has_value: true` or `false`). A null result is "no value", never `false` (CQL null semantics).
- `could_not_determine`: carries a reason. Reasons are `engine_unavailable`, `timeout`,
  `engine_error`, `library_not_found` and `version_mismatch`.

The adapter never raises an engine error past the port as a plain exception. It returns
`could_not_determine`, or raises `Corvid::AdapterError` with a sanitized message (decision 5).

### 2. One rule source

A documentation template is attached to the same payer rule row that #792 creates: the row whose
requirement is `documentation_only` or `required` and which needs documentation. There is no
separate DTR rule store and there are no DTR-only effective dates.

CRD (#881), DTR and PAS adjudication read the same row, so they cannot disagree about whether
documentation is needed. A template references the rule row. A rule row with no current template
means *could not determine*, not "no documentation".

### 3. Fail closed

Corvid answers *could not determine* when any of these hold:

- there is no current template for the rule row on the order date;
- more than one template is current;
- the template's Library version cannot be resolved;
- the engine fails or times out.

*Could not determine* is a different answer from *determined no documentation needed*. Only an
explicit rule row saying documentation is not needed (`not_required`) can produce the second.

**What Corvid returns.**

- `$questionnaire-package` returns an OperationOutcome. It is a 4xx when the coverage, context or
  template cannot be found, and a 5xx-class or other clear error when the engine fails. It never
  returns an empty package that reads as "nothing needed".
- For prepopulation, an item whose expression the engine could not compute, or computed as
  null or empty, is left unanswered for a person to answer. It is never defaulted: no default
  `false`, no zero, no "no".
- Prepopulated answers carry the DTR/SDC "information origin", so a person can see which answers
  came from the chart and must review them.
- A partial prepopulation never marks the response complete.

### 4. Versioning

A published template is immutable. It is a Questionnaire, its CQL Libraries and its value-set
bindings pinned by version. A change is a new version.

- Each version has an `effectivePeriod`. The version used is the one effective on the **order
  date**, not today's date. If none is effective, the answer is *could not determine*.
- A QuestionnaireResponse records the exact Questionnaire canonical with version
  (`Questionnaire.url|version`).
- Beside the response token, Corvid also records the exact CQL Library canonical and version(s)
  used for prepopulation. A response can always be re-read against what it answered.
- A response submitted against a version that is not the one Corvid issued for that context is
  rejected or flagged. It is never silently re-mapped.
- Retired versions are kept, not deleted, while any response or PA request references them.

### 5. PHI

Prepopulated and returned QuestionnaireResponses are PHI.

- **Storage.** Corvid stores them only through the vault, as tokens (ADR 0003, decisions 1 to 3).
  Each response is one blob token. This ADR proposes a new `qr_` prefix for the vault. Beside the
  token Corvid keeps non-PHI metadata only: tenant, Questionnaire canonical and version, Library
  versions, status, timestamps and the PA request it supports.
- **Where they never appear.** Logs, metrics, exception messages, job arguments, and the
  clinical-reasoning service's own store.
- **Errors.** ADR 0003 decisions 10 and 11 apply to `CqlEvaluator` errors too. The sanitizer and
  adapter error wrapping are required, because engine errors can echo patient data.
- **Minimum necessary.** Only the items a form needs are populated (`enableWhen` or
  `enableWhenExpression`). The prefetch and patient data sent to the engine is limited to what the
  Library's data requirements declare.
- **Retention.** A response is kept only as long as the PA request it supports. Corvid purges the
  vault token when that PA request is closed and its record-keeping window ends. This is in
  tension with ADR 0003 decision 12 (retention is a host responsibility), and with
  records-retention obligations for documentation that supported a payment decision. This ADR does
  not set "how long after closure". It is an open question for the owner and counsel.

### 6. Tenancy

Templates and rule rows are tenant-scoped (ADR 0002, decision 1): `tenant_identifier` NOT NULL
and the fail-loud default scope. A template from tenant A never answers tenant B's request. That
holds in the engine (decision 1) and in every cache. A cache key includes the tenant.

Shared or base templates, if ever wanted, are copied into a tenant as that tenant's own
versioned template. They are not referenced across tenants. Whether to offer them is an open
question, not decided here.

## Hard surfaces

CLAUDE.md names these. This ADR touches four of them, so each change that implements it needs a
second, independent review by a different reviewer than the author, and a stricter reading of
failure paths.

- **Coverage and documentation determinations.** A wrong "no documentation needed" changes whether
  care is paid (decisions 2 and 3).
- **PHI handling and export.** QuestionnaireResponses and the data sent to the engine (decision 5).
- **Tenancy isolation in the shared engine** (decisions 1 and 6).
- **Transmission to an external service.** The clinical-reasoning service holds no credentials for
  a payer, but it is a new network hop that carries PHI (decision 1).

## Consequences

### Positive
- Payer DTR packages written in CQL can run, because a real CQL engine runs them.
- CRD, DTR and PAS share one rule row, so they cannot disagree about whether documentation is needed.
- A response can always be read against the exact Questionnaire and Library versions it answered.
- The engine can be replaced without losing templates, because Corvid owns them.
- No PHI at rest in `corvid_*` tables or in the engine's store (ADR 0003 acceptance criterion holds).

### Negative
- A new service to deploy, secure and monitor inside the BAA boundary, and a new network hop that carries PHI.
- Corvid must build template authoring, versioning and loading into the engine.
- Per-tenant partitions in a shared engine are a new isolation surface to test. A bug there crosses tenants.
- Every call has latency and can fail. Failing closed means a person completes the form by hand
  when the engine is down.
- A new vault token type (`qr_`) and a purge job.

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
- Adaptive `$next-question` design, beyond this: the same port and the same fail-closed rules apply.
- SMART Backend Services client auth for DTR (shares #758).
- The PAS hand-off details (#754, #53).
- The CRD surface (ADR 0009, proposed, #880).
- The HAPI version and hosting.
- Specific retention durations.
- Whether the clinical-reasoning service runs one deployment per tenant or a partitioned one. This
  ADR proposes partitions in decision 1; the question stays open below.

## Open questions

1. **Per-tenant deployment or one partitioned deployment.**
   - Partitioned (proposed): one deployment to run, cheaper. Isolation depends on partition
     configuration and on every request naming its partition.
   - One deployment per tenant: stronger isolation, so a configuration bug cannot cross tenants.
     Higher run cost and slower onboarding.
2. **Retention after PA closure.** How long after a PA request closes may Corvid keep the
   response token?
   - A short window limits PHI held.
   - A longer window may be needed for records-retention law on documentation that supported a
     payment decision.
   - Owner and counsel decide the number.
3. **A response against a superseded version.** Is a response accepted when its version was
   superseded but is still effective on the order date?
   - Accept: fewer rejected forms for clinicians.
   - Reject or flag: stricter, but forces rework when a payer publishes a new version.
4. **Shared base templates.** Should Corvid offer base templates copied into tenants?
   - Copy-on-adopt: keeps tenants isolated and versions independent, but copies drift.
   - Never: simplest, but every tenant authors its own.

## References

**Repository**
- ADR 0002 (architectural foundations; tenancy, decision 1)
- ADR 0003 (PHI tokenization; decisions 1 to 3, 10, 11, 12)
- ADR 0005 (adapter injection)
- ADR 0007 (engine owns the referral loop)
- ADR 0011 (product scope: referrals and payments)
- ADR 0009 (proposed, #880), the CRD companion
- `app/services/corvid/prior_authorization_api_service.rb`, `documentation_requirements_for`
- Issues #762, #880, #881, #792, #754, #53, #758, #887

**External specifications** (page-level citations; the live pages were not fetched for this draft)
- Da Vinci DTR IG STU 2, https://hl7.org/fhir/us/davinci-dtr/STU2/ : the Specification page
  (specification.html), the `$questionnaire-package` OperationDefinition, the DTR Standard and
  Adaptive Questionnaire profiles, the DTR QuestionnaireResponse profile, and the Privacy, Safety
  and Security page.
- HL7 SDC IG, https://hl7.org/fhir/uv/sdc/ : Form Population (populate.html, `$populate`,
  `initialExpression`), Adaptive Forms (adaptive.html), Expressions (expressions.html).
- CQL specification, https://cql.hl7.org/ : Library versioning (library declaration with version)
  and null semantics (a null result is "unknown", not false).
- FHIR R4 references, https://hl7.org/fhir/R4/references.html : canonical references with version
  (`canonical|version`).
- Da Vinci CRD STU 2.2.1 is cited only through ADR 0009 (proposed, #880).
- lakeraven-ehr ADR 0018 (terminology server; decision 3).
