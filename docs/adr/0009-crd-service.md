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
5. The discovery document is built per registered client (decision 2), because the services and
   prefetch templates offered can differ by tenant.

### 2. Who is calling, and which tenant

Every request, discovery included, carries `Authorization: Bearer <JWT>`. CDS Hooks 2.0 (*Trusting
CDS Clients*) requires the token on "every single CDS Service call, whether that be a Discovery call,
a single CDS Service invocation, or multiple exchanges", and CRD STU 2.2.1 (security.html, sec-2)
requires TLS. Corvid serves these routes over TLS only.

**The caller registry (to be built).** A new engine table holds one row per CDS client
registration. It is administered by the host (open question 8). A row holds:

| Field | Meaning |
|-------|---------|
| registration identifier | Opaque id, used in logs and on assertions |
| `iss` | The exact issuer string the client puts in its JWT. Unique across the table |
| tenant | Exactly one tenant. This is the only source of tenant for the request |
| JWKS URL | Where the client's public keys are fetched, or a registered static key set |
| allowed `jku` URLs | An allow-list. May be empty |
| allowed FHIR base URLs | The `fhirServer` values the client may name |
| expected `tenant` claim | Optional. If set, the token's `tenant` claim must equal it |
| status | Active or revoked. Revoked is refused |

**Checks, in this order.** Any failure is HTTP 401 with a generic OperationOutcome that does not say
which check failed. Nothing in the body helps a caller probe. The reason is logged against the
registration identifier, or against "unknown issuer" when there is none, never with the token.

| # | Check | Rule |
|---|-------|------|
| 1 | Header present | `Authorization: Bearer` with a JWT that parses. Header fields `alg`, `kid` and `typ` are present and `typ` is `JWT` |
| 2 | Algorithm | Allow-list is ES384 and RS384, the algorithms CDS Hooks 2.0 recommends (*JWT Signing Algorithm*). `none` is rejected. Every symmetric algorithm (HS256, HS384, HS512) is rejected, as the spec says SHALL NOT. The algorithm must also match the type of the registered key (EC for ES384, RSA for RS384). It is never taken from the token alone |
| 3 | Issuer | `iss` is looked up in the registry. Unknown or revoked: reject. Corvid does not try any other way to find a tenant |
| 4 | Key | Resolved from the registration (decision below). No key for the `kid`: reject |
| 5 | Signature | Verifies against that key |
| 6 | Audience | `aud` (string or array) contains the exact URL of the endpoint being called: the discovery URL, or the URL of the specific service. It is compared to the URL Corvid is configured to serve, not to the `Host` header |
| 7 | Time | `exp` present and in the future. `iat` present and not more than 60 seconds in the future. `exp − iat` is at most 5 minutes. A larger lifetime is rejected. The 60 s skew and the 5 min cap are Corvid's choices. The spec sets no maximum |
| 8 | Replay | `jti` present. The pair (registration identifier, `jti`) is inserted into the replay store. A second insert for the same pair is rejected |
| 9 | Tenant claim | If the registration records an expected `tenant` claim, the token must carry the same value. A different or missing value is rejected |

**Key resolution (check 4).** Keys come from the registered JWKS URL. A `jku` header is honoured
only when that exact URL is on the registration's allow-list. This follows CDS Hooks 2.0
(*Trusting CDS Clients*: services should limit trusted clients "by maintaining an allowlist of `iss`
and `jku` urls"). Corvid never fetches a `jku` that is not registered. Fetching it would let a
caller choose its own keys and make Corvid issue requests to a host the caller picks. The JWKS is
fetched over TLS and cached with a bounded lifetime. It is refetched at most once when the `kid`
is unknown. If the fetch fails, the request is 401. A key that cannot be fetched is never
accepted.

**Replay (check 8).** The replay store is a database table with a unique index on
(registration identifier, `jti`) and an expiry of `exp` plus the skew (to be built). It must be shared by
all processes, so process memory is not acceptable. Rows past expiry are deleted by a periodic
job. If the store cannot be reached, the request is rejected. Corvid does not accept a token it cannot
record.

**Tenant.** The tenant is the one named by the registration found by `iss`, and nothing else. The JWT
`tenant` claim, any HTTP header (including `X-Tenant-Identifier`), the hook body, `fhirServer`
and the Coverage or Organization resources in prefetch are never used to choose the tenant. Corvid
sets `Corvid::TenantContext.current_tenant_identifier` from the registration after check 9 and
before any tenant-scoped query, and clears it when the request ends, including on error. The
registry lookup itself is the one place that runs before tenant context exists. It reads only the
registry table and is written as the single explicit exception to the fail-loud default scope of
ADR 0002 §1. It is not a general escape hatch.

**The access token for the client's FHIR server.** `fhirAuthorization.access_token` is used only to
query the `fhirServer` named in the same request, and only if that URL matches one of the
registration's allowed FHIR base URLs (CDS Hooks 2.0, *FHIR Resource Access*). If it does not match,
Corvid makes no call and treats the data as unavailable, which gives the `technical` answer in
decision 3 where the data was needed. The token is held in memory for the request. It is never
logged, never stored and never forwarded to another system (CRD STU 2.2.1, security.html, sec-9).

### 3. Decision source and fail-closed answers

1. **One source of truth.** Coverage, prior-authorization and documentation answers come from the
   same rule lookup that prior authorization requests (PAS) use: `Corvid::PayerAuthorizationRequirement`
   (#792). CRD and PAS cannot give different answers for the same payer, service and date, because
   there is one lookup (the no-divergence rule of #453). CRD is blocked until #792 lands. Until then,
   the service must not ship. `PriorAuthorizationApiService#covered_services` is not used.
2. **Fail closed.** Whenever Corvid cannot decide, the answer is never `covered`, never `no-auth`
   and never "no documentation needed". Where Corvid can say a value, it says it. Where it cannot,
   it says so on the wire.
3. **Two questions, not one.** Each answer carries Corvid's own record of whether the system
   *could not determine* or *determined no*. The wire codes follow CRD STU 2.2.1 (decision A below).
   The internal class is stored on the assertion (decision 5). It is `could_not_determine`,
   `determined_no` or `determined`.

**Decision A: wire codes follow CRD STU 2.2.1.** The issue's example puts `no-member-found` under
`indeterminate`. CRD STU 2.2.1 (cards.html, *Coverage Information Response Type*) says otherwise:

- resp-43: for technical issues that prevent a determination (internal communication issues,
  authorization failure, temporary unavailability of the client's FHIR API), the server SHALL
  indicate `indeterminate` in the appropriate element with reason `technical` and details in
  `reason.text`.
- resp-44: if the server cannot resolve the patient for a reason other than technology failure,
  the answer SHALL be `not-covered` in `covered` with reason `no-member-found`.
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

**The outcome table.** Columns are the three values on the wire, the reason code, and the internal
class. `—` means the element is not part of that answer.

| Situation | `covered` | `pa-needed` | `doc-needed` | Reason code | Internal class |
|-----------|-----------|-------------|--------------|-------------|----------------|
| Caller unknown, revoked, token invalid, replayed, key unavailable or replay store down | No answer. HTTP 401, no Coverage Information | — | — | — | Not recorded (nothing is decided) |
| Technical failure: client FHIR API unavailable or refused, `fhirServer` not allowed, rule store unreachable, vault or tokenizer unavailable, evaluation deadline reached | `indeterminate` (for each element not yet decided) | `indeterminate` | `indeterminate` | `technical`, details in `reason.text` | `could_not_determine` |
| No rule found for the payer and service | `indeterminate` where the rules decide coverage | `indeterminate` | `indeterminate` | Open question 2 | `could_not_determine` |
| Conflicting rules for the payer and service | `indeterminate` where the rules decide coverage | `indeterminate` | `indeterminate` | Open question 2 | `could_not_determine` |
| Patient or member cannot be found, not a technology failure | `not-covered` | not set | not set | `no-member-found` | `could_not_determine` |
| Member found, no active coverage | `not-covered` | not set | not set | `no-active-coverage` | `determined_no` |
| Coverage in prefetch is not exactly one coverage of this tenant's registered payer | `not-covered` | not set | not set | `coverage-not-found` | `could_not_determine` |
| Data the rules need is missing, but the request is otherwise answerable (for example, no diagnosis code or free text only) | `conditional` | `conditional` where the rule depends on the missing data | `conditional` | `info-needed` and `doc-needed` as the rule says (DTR may collect it) | `could_not_determine` for the missing element |
| Rules decide | The decided value | The decided value | The decided value | The rule's own reason, if any | `determined` (or `determined_no` where the answer is a denial) |

Notes on the table:

- A request is a technical failure only when something broke. Data that the client simply did not
  send is not a failure: CRD says the invocation is not in error, and a coverage-information system
  action is still needed (cards.html, the paragraph before resp-42). HTTP 412 is used only when
  the prefetch was not provided and Corvid could not query for it (CDS Hooks 2.0, *CDS Service
  Response*; foundation.html *Error Handling*, found-32). It is not used when the data was supplied
  but incomplete.
- A "determined no" requires a positive finding: a payer rule or a coverage record said no. An
  empty result from a lookup that failed, timed out or found nothing is not a finding.
- `no-auth` and "no documentation needed" are only ever written by a rule that matched. They are not
  defaults. A test must show that no code path writes `covered` or `no-auth` when the rule lookup
  returns nothing, raises or times out.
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
`appointment-book`. Corvid takes the stricter reading of each:

| Hook | Budget |
|------|--------|
| `order-sign` | 5 s |
| `order-dispatch` | 5 s, or 10 s when the 24-hour condition above holds |
| `appointment-book` | 10 s |

The 10 s for `order-dispatch` in the issue is narrowed to the spec's condition. Open question 6 records
this.

Corvid stops evaluating and answers at the budget minus 1 second, so the response has time to be
written and delivered. When the deadline is reached, every element not yet decided is
`indeterminate` with reason `technical` and a `reason.text` that says the time limit was reached.
The response is still HTTP 200 with the Coverage Information system action (hooks.md, hook-16).
Silence is not an answer: a client that gets nothing may abandon the call (foundation.html, found-3)
and then has no record that Corvid was asked. The assertion is written for a deadline answer too.

### 5. What is stored, and what is not

**In memory only.** The hook context, the prefetch, the FHIR resources fetched with the access token,
and the token itself exist for the length of the request (ADR 0003 §1; CRD STU 2.2.1, security.html,
sec-5 and sec-6). Corvid does not log them. Log lines carry the hook name, the hook instance id, the
registration identifier, the assertion id, the outcome class and timings only. Exceptions pass through
`Corvid.sanitize_phi` (ADR 0003 §10) before they are logged or reported.

**The one persisted record is the coverage assertion (to be built).** One row per answer, per
request resource, holding:

- `coverage-assertion-id`: an opaque random identifier that Corvid generates. It is not derived from
  any patient, order or coverage data and is unique within the tenant.
- tenant, CDS client registration identifier, hook name and hook instance id.
- the patient reference and the order reference, as vault tokens. The adapter returns the tokens
  (ADR 0003 §4). The FHIR ids the client sent are not stored raw. CRD says they have no determinable
  relationship to business identifiers (security.html, sec-7), but they still identify a record in
  the client's system.
- the three values (`covered`, `pa-needed`, `doc-needed`) and the reason codes.
- Corvid's internal outcome class (`could_not_determine`, `determined_no`, `determined`).
- the rule version or rule identifier used, so the answer can be explained later.
- a keyed digest of the canonical hook request body. It is an HMAC-SHA256 under a per-tenant key held
  by the host, in the manner of ADR 0008 (Proposed; if it is not accepted, this digest needs its own key decision). A plain SHA-256 of a body that contains PHI would let anyone
  with a database copy confirm a guess. The digest proves which request was answered. It does not
  contain the request.
- timestamps: when the answer was made, and the deadline outcome if one applied.

Corvid stores nothing else from the hook. Whether this meets the CRD logging rule (found-37) is open
question 5.

**No tokenizer, no assertion, no commitment.** If the vault cannot tokenize the references, Corvid
cannot persist an assertion, so the answer is `indeterminate` with `technical` (decision 3). Corvid never
returns a positive answer that it cannot later honour.

**Write before reply.** The assertion is written before the response is returned. It is what PAS (#754),
DTR and claims send back to Corvid by `coverage-assertion-id` (resp-31). CRD STU 2.2.1 says servers
SHALL retain the coverage guidance they provided and take it into account when adjudicating claims
(foundation.html, *Accuracy*, found-11). If the write fails, Corvid cannot give an answer that carries an
id it has not recorded. The extension requires the id (it is 1..1), so a technical answer without an
id would not be valid either. Corvid returns HTTP 500 with a generic OperationOutcome and no
Coverage Information. CRD allows 4xx and 5xx responses for an internal failure of the service
(foundation.html, *Error Handling*), and an id that cannot be honoured is worse than a failed call.
The client may retry. A retry is a new request with a new `jti` and a new assertion.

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
- DTR itself. ADR 0012 covers it separately. This ADR only fixes that `doc-needed` answers are
  recorded and carry a `coverage-assertion-id` that DTR can present.
- Prior authorization requests (PAS), and how they use the `coverage-assertion-id` (#754).
- Endpoint discovery, CRD configuration options and what-if invocation.
- Rule content: what a payer requires for which service. That is #792.
- Who may see assertions, and how long they are kept. See open questions 4 and 5.

## Consequences

### Positive
- A caller cannot choose its tenant. The tenant is a property of a registered client, so a stolen
  `X-Tenant-Identifier` or a forged `tenant` claim does nothing.
- CRD and PAS read one rule lookup. They cannot drift (#453).
- A wrong "covered" or "no authorization needed" cannot come from a missing record, a failed lookup or a
  timeout. Every uncertain path ends in `indeterminate`, `not-covered`, or `conditional`, and the
  assertion records which of "could not determine" and "determined no" it was.
- Hook data is not kept. A corvid database dump holds tokens, codes, ids and a keyed digest, not
  clinical content (ADR 0003).
- The wire follows CRD STU 2.2.1, so a conformant EHR reads the answers as the guide intends.

### Negative
- A new registry, a JWKS fetcher, a replay store and an assertion table must be built, and the host
  must run a way to register clients.
- Corvid cannot go live until #792 lands, and until the CodeSystem questions in decision A are
  settled.
- Rejecting every unregistered or malformed call, with no detail, makes onboarding a client harder to
  debug. The cost is accepted because the detail would help an attacker as much as an integrator.
  Corvid's own logs carry the reason for support.
- The answer for an unknown member is `not-covered` on the wire. A client or a provider may read
  that as "uninsured". The assertion's internal class and the reason code are the guard, and open
  question 1 asks whether the spec reading is right.
- An assertion write failure becomes an HTTP 500, which is a visible failure for the clinician.
- The `order-dispatch` budget is 5 s whenever the spec's 24-hour condition does not hold, tighter than
  the issue's 10 s, so some answers will be `indeterminate` that a 10 s budget could have decided.

### Alternatives considered
- **Tenant from a header or a JWT claim.** Rejected. A caller that names its own tenant can read or
  write another tenant's data if one check is wrong. The claim is at most a cross-check against the
  registration.
- **Inherit from `Api::V1::BaseController`.** Rejected. It trusts `X-Tenant-Identifier`, which is a
  host-authenticated contract, not an outside caller's.
- **Accept any `jku`.** Rejected. It lets a caller supply its own keys and makes Corvid fetch URLs the
  caller picks.
- **Mutual TLS instead of JWT.** Not rejected, but not enough on its own. CDS Hooks says it is
  impractical for many organizations and may be used alongside JWT. See open question 7.
- **Process-memory replay cache.** Rejected. Two processes would each accept the same `jti` once.
- **Return nothing on timeout.** Rejected. The client may abandon the call and has no record that it
  was asked. `indeterminate` with `technical` is an answer.
- **Call `PriorAuthorizationApiService#covered_services` now.** Rejected. It returns placeholder data.
- **Store the whole hook request in the vault for every call.** Not decided. See open question 5.
- **Use `indeterminate` for an unknown member, as the issue's example shows.** Not adopted. It
  conflicts with CRD STU 2.2.1 resp-44. See open question 1.

## Open questions

These need an owner answer. Each is recorded on #880 with the answer when it is given.

1. **Unknown member: wire code.** The issue's example gives `indeterminate` with `no-member-found`.
   CRD STU 2.2.1 resp-44 gives `not-covered` with `no-member-found`, and resp-45 and resp-43 split
   the other cases as in decision A. This ADR follows the specification and records the internal
   class `could_not_determine`. The owner must confirm the reading, and the codes must be checked
   against the published 2.2.1 terminology before code is written.
2. **No rule, or conflicting rules: reason code.** `technical` misstates the cause, and the CRD
   reason value set has no "no rule" code. Options: (a) `technical` with an explanation in
   `reason.text`. (b) A Corvid-local code in a Corvid CodeSystem, if the binding allows extension.
   (c) Answer `conditional` with `info-needed`. Recommendation: (b) if the binding is extensible,
   otherwise (a). Whatever is chosen, the answer is never `no-auth` and never `covered`.
3. **PRC as a payer: how many CDS endpoints.** Options: one CDS service id per tenant, one discovery
   endpoint per tenant, or one shared service routed by registration. CRD STU 2.2.1 (foundation.html,
   *CRD Servers*) says that without endpoint discovery a server should expose one CRD endpoint that
   handles all coverages. Recommendation: one endpoint per tenant registration, so the registration
   fixes the tenant and a tenant does not need its own service id.
4. **Retention.** How long coverage assertions are kept, and how long `jti` records are kept. ADR 0003
   §12 makes retention a host responsibility. CRD found-11 says guidance is retained and may bind the
   payer for the period the assertion is valid. `jti` records can be short: `exp` plus the skew.
5. **Invocation log (found-37).** CRD STU 2.2.1 (foundation.html, *Additional Considerations*, found-37)
   says servers SHALL retain logs of all hook invocations and responses so that both sides can confirm
   "what information was in the hook invocation that led to that response". security.html (sec-6) says
   servers SHALL NOT retain received data except for audit or DTR context. Option A: keep only the
   assertion with its keyed digest. It holds the least data and cannot reproduce the request, so it
   may not meet found-37. Option B: also store a tokenized copy of the request in the vault (ADR 0003 §2,
   `store_text` or a blob token), with access restricted and logged. It meets found-37 but keeps PHI in
   the vault for as long as the logs are kept. This is a regulated-data posture choice reserved for the
   owner. This ADR does not choose.
6. **Order dispatch budget.** The issue asks for 10 s for `order-dispatch`. This ADR narrows it to 5 s,
   except where the spec's 24-hour condition gives 10 s. Confirm.
7. **Mutual TLS.** Whether Corvid offers mutual TLS in addition to JWT. CDS Hooks 2.0 and CRD
   security.html (sec-2) permit it. This ADR requires only TLS and JWT.
8. **Who registers clients.** Whether registrations are made by a host admin screen or by seed or
   configuration. The registry is host-administered. The engine owns the table.

## References

- ADR 0002 (§1 tenancy, fail-loud default scope), ADR 0003 (§1, §2, §4, §10, §12, §14), ADR 0008
  (keyed fingerprints), ADR 0011 (program-neutral scope)
- #880 (this decision), #761 (parent feature), #792 (`PayerAuthorizationRequirement`), #453 (PAS and
  CRD must not diverge), #754 (PAS round trip of `coverage-assertion-id`)
- CDS Hooks 2.0, https://cds-hooks.hl7.org/2.0/ : *Discovery*; *FHIR Resource Access*; *CDS Service
  Response*; *Security and Safety → Trusting CDS Clients*; *JWT Signing Algorithm*
- CRD STU 2.2.1, https://hl7.org/fhir/us/davinci-crd/STU2.2.1/ :
  - foundation.html: *Performance* (found-2, found-3), *Accuracy* (found-11), *Error Handling*
    (found-32), *Additional Considerations* (found-37, found-38)
  - cards.html: *Coverage Information Response Type* (resp-25, resp-26, resp-29, resp-30, resp-31,
    resp-42 to resp-45)
  - hooks.html: *Hook Categories* (hook-16, hook-19)
  - security.html (sec-2, sec-5, sec-6, sec-7, sec-9)
  - deviations.html: *Hook invocation for multi-coverage patients* (dev-29: the prefetch carries the
    one primary coverage)
