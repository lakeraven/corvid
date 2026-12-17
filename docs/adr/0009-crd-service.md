# ADR 0009: CRD service: CDS Hooks surface, caller authentication, tenant from registered client, fail-closed coverage answers, PHI in hook data

**Status:** Proposed
**Date:** 2026-12-17
**Issue:** #880 (part of #761)
**Depends on:** ADR 0002 (tenancy), ADR 0003 (PHI tokenization), ADR 0008 (keyed fingerprints, itself Proposed), ADR 0011 (program-neutral scope); #792 (payer authorization requirement lookup)

## Context

Corvid is meant to answer a payer-side question at the moment a provider's EHR asks it: does this
service for this patient need prior authorization, is it covered, and is more documentation
needed? The Da Vinci Coverage Requirements Discovery (CRD) implementation guide does this over
CDS Hooks. The EHR (the CDS client) calls Corvid (the CDS service) when an order is signed, an
order is dispatched or an appointment is booked. Corvid answers with a Coverage Information
system action. #761 is the parent feature. #880 asks for the service surface, caller
authentication, tenancy, fail-closed answers and PHI handling to be decided before code is
written. This ADR is documentation only. No application code changes with it.

Constraints from the repository and the specifications:

- **Tenancy is a hard boundary (ADR 0002 §1).** Tenant context comes from
  `Corvid::TenantContext.current_tenant_identifier`, and tenant-scoped queries fail loudly when
  it is unset. Today the only HTTP surface, `Corvid::Api::V1::BaseController`, takes the tenant from
  the `X-Tenant-Identifier` request header. That is acceptable for a host-authenticated API. It
  is not acceptable for a call from an outside EHR, where the caller must not be able to name its
  own tenant.
- **No PHI at rest (ADR 0003 §1).** The vault is an adapter (§2) and the engine never generates
  tokens (§4). The PHI sanitizer redacts everything by default (§10). Retention (§12) and read
  audit (§14) are host responsibilities.
- **Absence of data is never verification.** A missing record, a failed lookup or an unset flag
  must not confer eligibility, coverage or a higher rate. The system must say whether it could
  not determine or determined no. A wrong "covered" or "no authorization needed" is a
  hard-surface error: care is scheduled on the strength of it.
- **What exists and what does not.**
  - `lib/corvid/auth/backend_services_client.rb` is outbound SMART Backend Services (RS384 and
    ES384 signing). The inbound JWT verifier is new. It may reuse the same algorithm allow-list.
  - `Corvid::PayerAuthorizationRequirement` does not exist. It is the subject of open issue #792
    (look up whether a payer requires prior authorization for a service, with no rule meaning
    unknown). CRD depends on it and is blocked on it.
  - `Corvid::PriorAuthorizationApiService#covered_services` returns placeholder data today. It is
    not a decision source and CRD must not call it.
  - There is no CDS client registry, no JWKS fetcher, no `jti` store and no coverage-assertion
    table. All four are new and are marked "to be built" below.
  - `Corvid::PayerAuthorizationRequirement` (#792) will return only `required`, `not_required`,
    `documentation_only`, `unknown` or `conflict`. It decides the prior-authorization requirement
    and documentation. It says nothing about membership or coverage.
  - `lib/corvid/adapters/ports/vault.rb` offers `store_text(case_token:, kind:, text:)`,
    `fetch_text`, `dereference` and `dereference_many`. `FhirAdapter#store_text` raises. There is
    no operation that tokenizes an external reference.
  - `Api::V1::BaseController` sets the tenant thread-local and never clears it.
  - `config/routes.rb` draws engine routes with `Corvid::Engine.routes.draw` and today holds only
    `namespace :api` / `namespace :v1`.

Sources used. Section names are given by page and heading so a reader can find them:

- CDS Hooks 2.0, https://cds-hooks.hl7.org/2.0/ : *Discovery*, *FHIR Resource Access*, *CDS Service
  Response*, *Security and Safety → Trusting CDS Clients*, *JWT Signing Algorithm*.
- CRD STU 2.2.1, https://hl7.org/fhir/us/davinci-crd/STU2.2.1/ : foundation.html, cards.html,
  hooks.html, security.html, deviations.html. Conformance ids (for example resp-44) are quoted as
  the page prints them.

## Decision

### 1. Surface

1. The engine mounts two routes, outside `Corvid::Api::V1::BaseController` and its
   `X-Tenant-Identifier` header handling (to be built):
   - `GET /cds-services` returns the discovery document (CDS Hooks 2.0, *Discovery*).
   - `POST /cds-services/{id}` runs one hook.
2. The CDS controllers inherit from a new base class that does not read any tenant header. They
   share no tenant-resolution code with `Api::V1::BaseController`. A test must show that
   `X-Tenant-Identifier` has no effect on these routes.
3. The engine serves the hooks the CRD guide calls primary: `order-sign`, `order-dispatch` and
   `appointment-book` (CRD STU 2.2.1, *Coverage Information Response Type*, resp-26). Other hooks are not
   decided here (see "What this ADR does not decide").
4. Every successful response is HTTP 200 with a `cards` array and a `systemActions` array (CDS
   Hooks 2.0, *CDS Service Response*). The Coverage Information response never uses a card
   (resp-25). It is a system action that adds or updates the `coverage-information` extension on
   each in-scope request resource (resp-29, hooks.md *Hook Categories*, hook-16).
5. The discovery document is built per registration (decision 2), because the services and
   prefetch templates offered can differ by tenant.

### 2. Who is calling, and which tenant

Every request, discovery included, carries `Authorization: Bearer <JWT>`. CDS Hooks 2.0 (*Trusting
CDS Clients*) requires the token on "every single CDS Service call, whether that be a Discovery call,
a single CDS Service invocation, or multiple exchanges", and CRD STU 2.2.1 (security.html, sec-2)
requires TLS. Corvid serves these routes over TLS only.

**The issuer may serve many organisations.** CDS Hooks 2.0 says the JWT "MAY be self-issued by the CDS
Client, or MAY be issued by a third-party identity provider", and the optional `tenant` claim is "an
opaque string identifying the healthcare organization that is invoking the CDS Hooks request". A
vendor-hosted EHR or an identity provider can sign for many organisations under one `iss`. So `iss`
alone does not identify the caller.

**The caller registry (to be built).** A new engine table holds one row per CDS client
registration, keyed by (`iss`, expected `tenant` claim). It is administered by the host (open
question 10). A row holds:

| Field | Meaning |
|-------|---------|
| registration identifier | Opaque id, used in logs and on assertions |
| `iss` | The exact issuer string the client puts in its JWT. Not unique on its own |
| expected `tenant` claim | The `tenant` claim value this registration requires. Unique together with `iss` |
| `single_organisation_issuer` | Set explicitly by the host when the issuer signs for one organisation only. Then the token must carry no `tenant` claim, or the registered one. A row has either an expected claim or this flag |
| tenant | Exactly one Corvid tenant. This is the only source of tenant for the request. It is stored as data in the row |
| JWKS URL | Where the client's public keys are fetched, or a registered static key set |
| allowed `jku` URLs | An allow-list. May be empty |
| allowed FHIR base URLs | The `fhirServer` values the client may name |
| status | Active or revoked. Revoked is refused |

**Finding the registration.** Corvid reads the unverified `iss` and `tenant` claims only to pick the
registration whose key will verify the signature. It finds the rows for `iss`. If exactly one row
exists and it is marked `single_organisation_issuer`, the token must carry no `tenant` claim or the
registered one. Otherwise the token's `tenant` claim must equal the expected value of exactly one
row. Zero rows, or an ambiguous match, is a rejection. The claim only selects among the caller's own
registrations. The tenant still comes from the selected row, never from the claim. The signature
check then proves the claim was signed by the holder of that registration's key.

**Checks, in this order.** A failed token check is HTTP 401 with a generic OperationOutcome that does
not say which check failed. Nothing in the body helps a caller probe. The reason is logged against the
registration identifier, or against "unknown issuer" when there is none, never with the token.

| # | Check | Rule |
|---|-------|------|
| 1 | Header | `Authorization: Bearer` with a JWT that parses. Header fields `alg`, `kid` and `typ` are present and `typ` is `JWT`. The algorithm is on the allow-list: ES384 and RS384, the algorithms CDS Hooks 2.0 recommends (*JWT Signing Algorithm*). `none` and every symmetric algorithm (HS256, HS384, HS512) are rejected, as the spec says SHALL NOT |
| 2 | Registration | Found as above. Unknown, ambiguous or revoked: reject. Corvid does not try any other way to find a tenant |
| 3 | Key | Resolved from the registration (below). No key for the `kid`: reject |
| 4 | Algorithm and key type | The algorithm must match the type of the resolved key (EC for ES384, RSA for RS384). It is never taken from the token alone |
| 5 | Signature | Verifies against that key |
| 6 | Audience | `aud` (string or array) contains the exact URL of the endpoint being called: the discovery URL, or the URL of the specific service. It is compared to the URL Corvid is configured to serve, not to the `Host` header |
| 7 | Time | `exp` present and in the future. `iat` present and not more than 60 seconds in the future. `exp − iat` is at most 5 minutes. A larger lifetime is rejected. The 60 s skew and the 5 min cap are Corvid's choices. The spec sets no maximum |
| 8 | Replay | `jti` present. The pair (registration identifier, `jti`) is inserted into the replay store. A second insert for the same pair is rejected |

**Key resolution (check 3).** Keys come from the registered JWKS URL. A `jku` header is honoured
only when that exact URL is on the registration's allow-list. This follows CDS Hooks 2.0
(*Trusting CDS Clients*: services should limit trusted clients "by maintaining an allowlist of `iss`
and `jku` urls"). Corvid never fetches a `jku` that is not registered. Fetching it would let a
caller choose its own keys and make Corvid issue requests to a host the caller picks. The JWKS is
fetched over TLS with a timeout and a bounded response size, and redirects are not followed. It is
cached with a bounded lifetime. An unknown `kid` triggers a refetch at most once a minute per
registration, and a failed lookup is cached negatively for the same time, so a stream of forged
`kid` values cannot make Corvid hammer the client's host.

**Replay (check 8).** The replay store is a database table with a unique index on
(registration identifier, `jti`) and an expiry of `exp` plus the skew (to be built). It must be shared by
all processes, so process memory is not acceptable. Rows past expiry are deleted by a periodic job.

**Infrastructure failure is not a bad credential.** If Corvid cannot verify because the JWKS fetch
failed or the replay store is unreachable, it answers HTTP 503 with a generic OperationOutcome. There
is still no answer and no Coverage Information, so the path still fails closed, but an outage is not
reported to the client as a rejected credential. Forged, expired, replayed or wrongly addressed
tokens stay 401.

**Tenant context.** The tenant is the one named by the selected registration, and nothing else. The
JWT `tenant` claim (beyond selecting among registrations), any HTTP header (including
`X-Tenant-Identifier`), the hook body, `fhirServer` and the Coverage or Organization resources in
prefetch are never used to choose the tenant. Tenant context is reset at request entry, because
`Corvid::Api::V1::BaseController` sets the thread-local and never clears it, so a reused thread
could otherwise carry the previous request's tenant. Corvid then sets
`Corvid::TenantContext.current_tenant_identifier` from the registration, after check 8 and before
any tenant-scoped query, and clears it when the request ends, including on error.

**Global tables and ADR 0002.** ADR 0002 §1 says the default scope fails loudly and there is no
`unscoped` escape hatch in v1. This ADR keeps that. The CDS client registry, the `jti` replay store
and any JWKS cache are global engine tables, like the engine's existing reference tables. They have no
tenant default scope, and the registry stores a tenant identifier as data in its rows. No `unscoped`
call is used. All three are read before tenant context is set, and they hold no tenant-scoped
data. Open question 11 asks the owner to confirm this reading of ADR 0002, or to treat it as an
amendment.

**The access token for the client's FHIR server.** `fhirAuthorization.access_token` is used only to
query the `fhirServer` named in the same request, and only if that URL matches one of the
registration's allowed FHIR base URLs (CDS Hooks 2.0, *FHIR Resource Access*). If `fhirServer` is
present and is not on the allow-list, Corvid rejects the request with 401 rather than answer from
prefetch. A caller naming a server it is not registered for is not a caller Corvid trusts. The token
is held in memory for the request. It is never logged, never stored and never forwarded to another
system (CRD STU 2.2.1, security.html, sec-9).

### 3. Decision source and fail-closed answers

1. **Who decides which element.** There are two sources, and neither is the client.
   - **Prior authorization and documentation** (`pa-needed`, `doc-needed`) come from the same rule
     lookup that prior authorization requests (PAS) use: `Corvid::PayerAuthorizationRequirement`
     (#792). CRD and PAS cannot give different answers for the same payer, service and date, because
     there is one lookup (the no-divergence rule of #453). #792 returns only `required`,
     `not_required`, `documentation_only`, `unknown` and `conflict`. Proposed mapping, to be confirmed
     by the owner (open question 3): `required` gives `auth-needed`. `not_required` gives `no-auth`.
     `documentation_only` gives `no-auth` with `doc-needed` set as the rule says. `unknown` and
     `conflict` give `indeterminate`. `no-auth` is written only from a matching `not_required` or
     `documentation_only` rule.
   - **Coverage and membership** (`covered`) come from a payer-side membership and coverage source of
     the tenant. #792 does not provide this. It is a new adapter port (to be built). Candidates: the
     tenant's own enrollment records through the adapter, or a 270/271 call through the clearinghouse
     (`check_eligibility_detailed` exists, but it bears a cost and is usually too slow for the budget
     in decision 4). Which source is open question 4.
   - **Client data identifies, it does not verify.** The prefetch `Coverage`, and any other
     client-supplied data, is used only to identify the member to look up (subscriber or member id,
     payer). It is never evidence that coverage exists or is active.
   - **Until a source positively confirms active coverage, `covered` is `indeterminate`**, with reason
     `technical` (the no-source case) or the code chosen in open question 2. It is never `covered`.
     `Corvid::PriorAuthorizationApiService#covered_services` is not used.
2. **Fail closed.** Whenever Corvid cannot decide, the answer is never `covered`, never `no-auth`
   and never "no documentation needed". Where Corvid can say a value, it says it. Where it cannot,
   it says so on the wire.
3. **Two questions, not one.** Each answer carries Corvid's own record of whether the system
   *could not determine* or *determined no*. The wire codes follow CRD STU 2.2.1 (decision A below).
   The internal class is stored on the assertion (decision 5). It is `could_not_determine`,
   `determined_no` or `determined`.
4. **`doc-needed` is never silently absent.** `doc-needed` is 0..* in the extension. Clients read its
   absence as "no documentation needed". So whenever documentation cannot be determined, Corvid MUST
   emit `doc-needed` as `indeterminate` (or `conditional`). It never omits it.

**Decision A: wire codes follow CRD STU 2.2.1.** The issue's example puts `no-member-found` under
`indeterminate`. CRD STU 2.2.1 (cards.html, *Coverage Information Response Type*) says otherwise:

- resp-43: for technical issues that prevent a determination (internal communication issues,
  authorization failure, temporary unavailability of the client's FHIR API), the server SHALL
  indicate `indeterminate` in the appropriate element with reason `technical` and details in
  `reason.text`.
- resp-44: if the server is unable to resolve the patient for a reason other than technology failure,
  the answer SHALL be `not-covered` with reason `no-member-found`. The spec text says "in 'coverage'".
  Corvid reads that as the extension's `covered` element.
- resp-45: if the patient resolves but has no active coverage or cannot resolve to a single
  coverage, the answer SHALL be `not-covered` with `coverage-not-found` or `no-active-coverage`.

Corvid follows the specification, so a conformant client reads the answer as intended. Open
question 1 asks the owner to confirm that reading against the issue text. The `indeterminate`,
`technical` and `coverage-not-found` codes are taken from the 2.2.1 narrative (cards.html, resp-43
to resp-45). The value sets in the 2.2.0 ballot FHIR package do not contain them. The exact
CodeSystem and ValueSet bindings must be confirmed against the published 2.2.1 terminology before
code is written.

`not-covered` with `no-member-found` is "determined no" on the wire. Inside Corvid it is
`could_not_determine` when the cause is an absence of record, because absence of data is not
verification. Corvid says "no record was found" and does not say "this person is not insured". The
assertion stores `could_not_determine`, so a later reader does not mistake it for a payer's finding.
It is written only after the membership source was queried successfully and returned no match. A
query that failed or timed out is the technical row. `no-active-coverage` is written only when the
source returns a member record whose coverage is positively inactive on the date. That is
`determined_no`, because a record said so.

**The outcome table.** Columns are the three values on the wire, the reason code, and the internal
class. `—` means the element is not part of that answer.

| Situation | `covered` | `pa-needed` | `doc-needed` | Reason code | Internal class |
|-----------|-----------|-------------|--------------|-------------|----------------|
| Caller unknown, ambiguous, revoked, token invalid, replayed, or `fhirServer` not allowed | No answer. HTTP 401, no Coverage Information | — | — | — | Not recorded (nothing is decided) |
| Verification infrastructure down (JWKS fetch, replay store) | No answer. HTTP 503, no Coverage Information | — | — | — | Not recorded |
| Technical failure: prefetch missing and Corvid cannot query (no `fhirAuthorization`, client FHIR API down or refused), rule store or membership source unreachable or timed out, vault or tokenizer unavailable, evaluation deadline reached | `indeterminate` | `indeterminate` | `indeterminate` | `technical`, details in `reason.text` | `could_not_determine` |
| Assertion row cannot be written, or the write cannot finish inside the budget | No answer. HTTP 500, no Coverage Information | — | — | — | Not recorded |
| Membership source not built, or it did not positively confirm active coverage | `indeterminate` | From the rule | From the rule, or `indeterminate` | `technical`, or open question 2 | `could_not_determine` for `covered` |
| No rule found for the payer and service (`unknown`) | From the membership source if it confirmed, else `indeterminate` | `indeterminate` | `indeterminate` | Open question 2 | `could_not_determine` |
| Conflicting rules for the payer and service (`conflict`) | From the membership source if it confirmed, else `indeterminate` | `indeterminate` | `indeterminate` | Open question 2 | `could_not_determine` |
| Membership source queried successfully, no match | `not-covered` | not set | `indeterminate` | `no-member-found` | `could_not_determine` |
| Member found, coverage positively inactive on the date | `not-covered` | not set | `indeterminate` | `no-active-coverage` | `determined_no` |
| Coverage in prefetch does not resolve to exactly one coverage of this tenant's registered payer | `not-covered` | not set | `indeterminate` | `coverage-not-found` | `could_not_determine` |
| Data the rules need is missing, but the request is otherwise answerable (for example, no diagnosis code or free text only) | `conditional` only for elements not otherwise decided. A value decided from present data stays as decided | `conditional` where the rule depends on the missing data | `conditional` | None. `info-needed` and `doc-needed` carry it | `could_not_determine` for the missing element |
| Rules and membership source decide | The decided value | The decided value | The decided value | The rule's own reason, if any | `determined` (or `determined_no` where the answer is a denial) |

Notes on the table:

- A request is a technical failure only when something broke. Data that the client simply did not
  send is not a failure when Corvid can query for it. Data that is present but incomplete is never an
  error: CRD says the invocation is not in error and a coverage-information system action is still
  needed (cards.html, the paragraph before resp-42). Corvid answers `conditional`. This follows
  resp-42, which says the server prompts for the information through DTR or returns not-covered with
  a reason. Open question 12 records that this departs from the issue, which lists "missing data"
  under `indeterminate`.
- **Corvid does not return HTTP 412.** CDS Hooks 2.0 (*CDS Service Response*) permits 412 when the
  prefetch was missing and Corvid could not query, and CRD found-32 restricts it. Corvid never uses
  it. Whenever prefetch is missing and Corvid cannot query, it answers 200 with `indeterminate` and
  `technical` (resp-43) and records the assertion. That leaves a record and satisfies hook-16.
- A "determined no" requires a positive finding: a payer rule or a coverage record said no. An
  empty result from a lookup that failed, timed out or found nothing is not a finding.
- `no-auth` and "no documentation needed" are only ever written by a rule that matched. They are not
  defaults. A test must show that no code path writes `covered` or `no-auth` when the rule lookup
  returns nothing, raises or times out, and that a prefetch Coverage alone never yields `covered`.
- When a request carries several request resources, each one gets its own system action and its own
  answer. A failure for one does not hide a decided answer for another, and a decided answer for one
  is never copied to another.
- Qualifiers on when an assertion holds (for example in-network, billed as a given code) are
  included in the annotation, as resp-30 requires.

### 4. Performance budget

CRD STU 2.2.1 (foundation.html, *Performance*, found-2) sets 5 seconds for most hooks, and 10 seconds
for Appointment Book and for Order Dispatch and Order Sign hooks "sent at least 24 hours after the
last hook invocation for the same patient and ordering organization", and says servers SHALL meet the
time 90% of the time. The issue asks for 5 s for `order-sign` and 10 s for `order-dispatch` and
`appointment-book`. Corvid keeps no per-patient invocation history, so it cannot show the 24-hour
condition. It therefore uses the 5 s budget for both order hooks always. That is conformant, because
it is stricter.

| Hook | Budget |
|------|--------|
| `order-sign` | 5 s |
| `order-dispatch` | 5 s |
| `appointment-book` | 10 s |

The 10 s for `order-dispatch` in the issue is narrowed. Open question 8 records this.

Corvid stops evaluating and answers at the budget minus 1 second. That margin also has to cover
tokenization and the assertion write (decision 5). When the deadline is reached, every element not
yet decided is `indeterminate` with reason `technical` and a `reason.text` that says the time limit
was reached. The response is still HTTP 200 with the Coverage Information system action (hooks.md,
hook-16), and an assertion is written for it. Silence is not an answer: a client that gets nothing
may abandon the call (foundation.html, found-3) and then has no record that Corvid was asked. If the
assertion write cannot complete before the budget, the response is the HTTP 500 path in decision 5.

### 5. What is stored, and what is not

**In memory only.** The hook context, the prefetch, the FHIR resources fetched with the access token,
and the token itself exist for the length of the request (ADR 0003 §1; CRD STU 2.2.1, security.html,
sec-5 and sec-6). Corvid does not log them. Log lines carry the hook name, the hook instance id, the
registration identifier, the assertion id, the outcome class and timings only. Exceptions pass through
`Corvid.sanitize_phi` (ADR 0003 §10) before they are logged or reported.

**The persisted coverage assertion (to be built).** One row per answer, per request resource,
holding:

- `coverage-assertion-id`: an opaque random identifier that Corvid generates. It is not derived from
  any patient, order or coverage data and is unique within the tenant.
- tenant, CDS client registration identifier, hook name and hook instance id.
- the patient reference and the order reference, as vault tokens (below). The FHIR ids the client sent
  are not stored raw. CRD says they have no determinable relationship to business identifiers
  (security.html, sec-7), but they still identify a record in the client's system.
- the three values (`covered`, `pa-needed`, `doc-needed`) and the reason codes.
- Corvid's internal outcome class (`could_not_determine`, `determined_no`, `determined`).
- the rule version or rule identifier used, so the answer can be explained later.
- the id of the assertion that supersedes this one, if any (see "Repeat invocations").
- a keyed digest of the canonical hook request body, with the key version. It is an HMAC-SHA256 under
  a host-supplied, versioned key as in ADR 0008 (Proposed; its keys are host-supplied and versioned,
  not per-tenant). If no usable key exists, the digest and version are null and the assertion is
  still written, mirroring ADR 0008: the digest is audit evidence, not a precondition. A plain
  SHA-256 of a body that contains PHI would let anyone with a database copy confirm a guess. The
  digest proves which request was answered. It does not contain the request.
- timestamps: when the answer was made, and the deadline outcome if one applied.

Corvid stores nothing else from the hook. Whether this meets the CRD logging rule (found-37) is open
question 7. Besides the assertion, the design persists two non-PHI records the issue did not mention:
the client registry and the `jti` replay rows. Open question 13 asks the owner to accept them.

**Tokenizing references (to be built).** The vault port today has no operation that tokenizes an
external reference. A new vault operation must take a client registration, a FHIR resource type and an
id, and return an opaque token. It does not need to be deterministic. Corvid does not need to find the
assertions of the same patient by token, because it looks assertions up by `coverage-assertion-id`
and by the superseding rule below. The engine never generates the token (ADR 0003 §4).

**Tokens are required for any decided answer.** An assertion row may have null patient and order
references only when every element of its answer is `indeterminate` for a technical reason. Such an
assertion commits Corvid to nothing, so its id can be honoured trivially. Any answer that contains a
decided value needs the tokens. If tokenization fails, the answer falls back to all-`indeterminate`
with `technical`, and a null-reference assertion is written. Corvid never returns a decided answer it
cannot later tie to a patient and an order.

**Write before reply.** The assertion is written before the response is returned. It is what PAS (#754),
DTR and claims send back to Corvid by `coverage-assertion-id` (resp-31). CRD STU 2.2.1 says servers
SHALL retain the coverage guidance they provided and take it into account when adjudicating claims
(foundation.html, *Accuracy*, found-11). Corvid reserves time inside the 1 s margin for tokenization
and the write. If the assertion row itself cannot be written (a database failure), or the write cannot
complete before the budget, Corvid cannot give an answer that carries an id it has not recorded. The
extension requires the id (it is 1..1), so an answer without one would not be valid either. Corvid
returns HTTP 500 with a generic OperationOutcome and no Coverage Information. CRD allows 4xx and 5xx
responses for an internal failure of the service (foundation.html, *Error Handling*), and an id that
cannot be honoured is worse than a failed call. The client may retry. A retry is a new request with a
new `jti` and a new assertion.

**Repeat invocations.** CRD says a server SHALL NOT send a `systemAction` to update the order unless
something is new or changed (cards.html, resp-35), and that a system action is returned unless the
resource already has a coverage-information extension and the server has no new information
(resp-29, hooks.md hook-16). So:

- If the request resource already carries a coverage-information extension whose `coverage-assertion-id`
  belongs to this tenant, and the new answer is identical to the stored assertion, Corvid sends no
  system action for that resource and writes no new assertion. The earlier id stays the binding one.
- If the answer differs, Corvid writes a new assertion with a new id and returns it. The earlier
  assertion is marked superseded by the new id, so only one is live per order.
- An assertion id from another tenant, or unknown to Corvid, is ignored. It is treated as no prior
  assertion and is never trusted.

### 6. Program neutrality

CRD answers for any payer program. PRC is one program profile (ADR 0011). Nothing in the surface, the
registry, the outcome table or the assertion is specific to PRC. If a program needs its own rules,
they come in through `Corvid::PayerAuthorizationRequirement` and the program's rule set, not through
the service.

## What this ADR does not decide

- Non-primary hooks (`order-select`, `encounter-start`, `encounter-discharge`). If they are served,
  they follow the same authentication, tenancy and fail-closed rules. This ADR does not say whether
  they are served. CRD limits what they may say about documentation (hooks.md, hook-19).
- Card types other than Coverage Information: alternate request, launch of DTR, and instructions.
- DTR itself. The companion DTR ADR (corvid#887, proposed separately) covers it. This ADR only fixes
  that `doc-needed` answers are recorded and carry a `coverage-assertion-id` that DTR can present.
- Prior authorization requests (PAS), and how they use the `coverage-assertion-id` (#754).
- Endpoint discovery, CRD configuration options and what-if invocation.
- Rule content: what a payer requires for which service. That is #792.
- Who may see assertions, and how long they are kept. See open question 6.

## Consequences

### Positive
- A caller cannot choose its tenant. The tenant is a property of a registration, so a stolen
  `X-Tenant-Identifier` or a forged `tenant` claim does nothing. A claim only selects among the
  caller's own registrations.
- CRD and PAS read one rule lookup for prior authorization. They cannot drift (#453).
- A wrong "covered" or "no authorization needed" cannot come from a missing record, a failed lookup,
  client-supplied coverage or a timeout. Every uncertain path ends in `indeterminate`, `not-covered`,
  or `conditional`, and the assertion records which of "could not determine" and "determined no" it was.
- Hook data is not kept. A Corvid database dump holds tokens, codes, ids and a keyed digest, not
  clinical content (ADR 0003).
- The wire follows CRD STU 2.2.1, so a conformant EHR reads the answers as the guide intends.

### Negative
- A new registry, a JWKS fetcher, a replay store, an assertion table, a membership and coverage
  adapter port and a vault tokenizing operation must be built, and the host must run a way to
  register clients.
- Corvid cannot go live until #792 lands, a membership source exists, and the CodeSystem questions in
  decision A are settled. Until a source confirms coverage, `covered` is always `indeterminate`.
- No CRD slice goes to production until open question 7 is answered, because the current design
  (Option A) may not meet a SHALL.
- Rejecting every unregistered or malformed call, with no detail, makes onboarding a client harder to
  debug. The cost is accepted because the detail would help an attacker as much as an integrator.
  Corvid's own logs carry the reason for support.
- The answer for an unknown member is `not-covered` on the wire. A client or a provider may read
  that as "uninsured". The assertion's internal class and the reason code are the guard, and open
  question 1 asks whether the spec reading is right.
- An assertion write failure becomes an HTTP 500, which is a visible failure for the clinician.
- The `order-dispatch` budget is always 5 s, tighter than the issue's 10 s, so some answers will be
  `indeterminate` that a 10 s budget could have decided.
- Registry and replay rows are global tables outside the tenant default scope. That needs the owner's
  confirmation (open question 11).

### Alternatives considered
- **Tenant from a header or a JWT claim.** Rejected. A caller that names its own tenant can read or
  write another tenant's data if one check is wrong. The claim is at most a selector among the
  caller's registrations.
- **One registration per `iss`.** Rejected. A third-party identity provider or a vendor-hosted EHR
  signs for many organisations under one `iss`.
- **Inherit from `Api::V1::BaseController`.** Rejected. It trusts `X-Tenant-Identifier`, which is a
  host-authenticated contract, not an outside caller's.
- **Accept any `jku`.** Rejected. It lets a caller supply its own keys and makes Corvid fetch URLs the
  caller picks.
- **Mutual TLS instead of JWT.** Not rejected, but not enough on its own. CDS Hooks says it is
  impractical for many organizations and may be used alongside JWT. See open question 9.
- **Process-memory replay cache.** Rejected. Two processes would each accept the same `jti` once.
- **Return nothing on timeout.** Rejected. The client may abandon the call and has no record that it
  was asked. `indeterminate` with `technical` is an answer.
- **Use HTTP 412 when prefetch is missing.** Rejected. A 200 with `indeterminate` leaves a record.
- **Take `covered` from the prefetch Coverage.** Rejected. Client data identifies the member. It does
  not verify coverage.
- **Call `PriorAuthorizationApiService#covered_services` now.** Rejected. It returns placeholder data.
- **Store the whole hook request in the vault for every call.** Not decided. See open question 7.
- **Use `indeterminate` for an unknown member, as the issue's example shows.** Not adopted. It
  conflicts with CRD STU 2.2.1 resp-44. See open question 1.

## Open questions

These need an owner answer. Each is recorded on #880 with the answer when it is given.

1. **Unknown member: wire code.** The issue's example gives `indeterminate` with `no-member-found`.
   CRD STU 2.2.1 resp-44 gives `not-covered` with `no-member-found`, and resp-45 and resp-43 split
   the other cases as in decision A. This ADR follows the specification and records the internal
   class `could_not_determine`. The owner must confirm the reading, and the codes must be checked
   against the published 2.2.1 terminology before code is written.
2. **No rule, conflicting rules, or no coverage source: reason code.** `technical` misstates the
   cause, and the CRD reason value set has no "no rule" code. Options: (a) `technical` with an
   explanation in `reason.text`. (b) A Corvid-local code in a Corvid CodeSystem, if the binding allows
   extension. (c) Answer `conditional` with `info-needed`. Recommendation: (b) if the binding is
   extensible, otherwise (a). Whatever is chosen, the answer is never `no-auth` and never `covered`.
3. **Mapping from #792 to the wire.** Proposed: `required` to `auth-needed`, `not_required` to
   `no-auth`, `documentation_only` to `no-auth` with `doc-needed` set as the rule says, `unknown`
   and `conflict` to `indeterminate`. Confirm, or give the mapping to use.
4. **Source of membership and coverage.** #792 does not say whether a person is a member or whether
   coverage is active. Options: the tenant's own enrollment records through a new adapter port, or a
   270/271 clearinghouse call (`check_eligibility_detailed`), which bears a cost and is usually too
   slow for a 5 s budget. Which source, and who builds the port? Until one exists, `covered` is
   `indeterminate`.
5. **PRC as a payer: how many CDS endpoints.** Options: one CDS service id per tenant, one discovery
   endpoint per tenant, or one shared endpoint for the deployment. CRD STU 2.2.1 (foundation.html,
   *CRD Servers*, found-15) says that a server without endpoint discovery exposes only one CRD
   endpoint capable of handling all coverages. Recommendation: one shared CDS endpoint per Corvid
   deployment. The tenant comes from the registration, and `aud` is checked against that one
   deployment URL. The URL path never carries the tenant.
6. **Retention and access.** How long coverage assertions are kept, how long `jti` records are kept,
   and who may see assertions. ADR 0003 §12 makes retention a host responsibility, and §14 does the
   same for read audit. CRD found-11 says guidance is retained and may bind the payer for the period
   the assertion is valid. `jti` records can be short: `exp` plus the skew.
7. **Invocation log (found-37).** CRD STU 2.2.1 (foundation.html, *Additional Considerations*, found-37)
   says servers SHALL retain logs of all hook invocations and responses so that both sides can confirm
   "what information was in the hook invocation that led to that response". security.html (sec-6) says
   servers SHALL NOT retain received data except for audit or DTR context. Option A: keep only the
   assertion with its keyed digest. It holds the least data and cannot reproduce the request, so it
   may not meet found-37. Option B: also store a tokenized copy of the request in the vault (ADR 0003 §2,
   `store_text` or a blob token), with access restricted and logged. It meets found-37 but keeps PHI in
   the vault for as long as the logs are kept. This is a regulated-data posture choice reserved for the
   owner. This ADR does not choose. No CRD slice goes to production until this is answered.
8. **Order dispatch budget.** The issue asks for 10 s for `order-dispatch`. Corvid cannot show the
   spec's 24-hour condition, so it uses 5 s for `order-sign` and `order-dispatch`, and 10 s for
   `appointment-book`. Confirm.
9. **Mutual TLS.** Whether Corvid offers mutual TLS in addition to JWT. CDS Hooks 2.0 and CRD
   security.html (sec-2) permit it. This ADR requires only TLS and JWT.
10. **Who registers clients.** Whether registrations are made by a host admin screen or by seed or
    configuration. The registry is host-administered. The engine owns the table.
11. **ADR 0002 reading.** This ADR treats the registry, the `jti` store and the JWKS cache as global
    engine tables with no tenant default scope, and uses no `unscoped` call. Confirm that this fits ADR
    0002 §1, or treat it as an amendment to ADR 0002.
12. **Missing data answers `conditional`.** The issue lists "missing data" among the `indeterminate`
    cases. This ADR answers `conditional` with `info-needed` or `doc-needed`, because the CRD guide
    says missing data is not an error and the server should prompt through DTR or answer not-covered
    with a reason (resp-42). This is a departure from the issue. Confirm.
13. **Records beyond the assertion.** The issue names the coverage assertion as the only persisted
    record. The design also persists the client registry and the `jti` replay rows. Neither holds PHI.
    Confirm.

## References

- ADR 0002 (§1 tenancy, fail-loud default scope), ADR 0003 (§1, §2, §4, §10, §12, §14), ADR 0008
  (keyed fingerprints), ADR 0011 (program-neutral scope)
- #880 (this decision), #761 (parent feature), #792 (`PayerAuthorizationRequirement`), #453 (PAS and
  CRD must not diverge), #754 (PAS round trip of `coverage-assertion-id`), corvid#887 (companion DTR ADR)
- CDS Hooks 2.0, https://cds-hooks.hl7.org/2.0/ : *Discovery*; *FHIR Resource Access*; *CDS Service
  Response*; *Security and Safety → Trusting CDS Clients*; *JWT Signing Algorithm*
- CRD STU 2.2.1, https://hl7.org/fhir/us/davinci-crd/STU2.2.1/ :
  - foundation.html: *Performance* (found-2, found-3), *Accuracy* (found-11), *CRD Servers*
    (found-15), *Error Handling* (found-32), *Additional Considerations* (found-37, found-38)
  - cards.html: *Coverage Information Response Type* (resp-25, resp-26, resp-29, resp-30, resp-31,
    resp-35, resp-42 to resp-45)
  - hooks.html: *Hook Categories* (hook-16, hook-19)
  - security.html (sec-2, sec-5, sec-6, sec-7, sec-9)
  - deviations.html: *Hook invocation for multi-coverage patients* (dev-29: the prefetch carries the
    one primary coverage)
