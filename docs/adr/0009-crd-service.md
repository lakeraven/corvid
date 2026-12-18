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
  - There is no CDS client registry, no JWKS fetcher, no `jti` store and no coverage-assertion
    table. All four are new and are marked "to be built" below.
  - `lib/corvid/adapters/ports/vault.rb` offers `store_text(case_token:, kind:, text:)`,
    `fetch_text`, `dereference` and `dereference_many`. `FhirAdapter#store_text` raises. There is
    no operation that tokenizes an external reference.
  - `Corvid::PriorAuthorizationApiService#covered_services` returns placeholder data. CRD must not
    call it. `config/routes.rb` today holds only `namespace :api` / `namespace :v1`.

Sources are listed under References, by page and heading. Conformance ids (for example resp-44) are
quoted as the page prints them.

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
   each in-scope request resource (resp-29, hooks.md *Hook Categories*, hook-16), except where no
   Coverage instance is available (decision 3, item 6; open question 16).
5. The discovery document is built per registration (decision 2), because the services and
   prefetch templates offered can differ by tenant.

### 2. Who is calling, and which tenant

Every request, discovery included, carries `Authorization: Bearer <JWT>`. CDS Hooks 2.0 (*Trusting
CDS Clients*) requires the JWT on each call to a service "which requires authentication" and says
services SHOULD require it where there is risk. Requiring it on discovery as well is Corvid's choice,
because the discovery document is built per registration. CRD STU 2.2.1 (security.html, sec-2)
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
| `single_organisation_issuer` | Set explicitly by the host when the issuer signs for one organisation only. A flagged row must be the only row for its `iss`: a database constraint prevents any other row for that `iss`, and a flagged row cannot be added where another row for the `iss` exists. A token carrying any `tenant` claim is rejected for a flagged row. A row has either an expected claim or this flag |
| tenant | Exactly one Corvid tenant. This is the only source of tenant for the request. It is stored as data in the row |
| JWKS URL | Where the client's public keys are fetched, or a registered static key set |
| allowed `jku` URLs | An allow-list. May be empty |
| allowed FHIR base URLs | The `fhirServer` values the client may name |
| status | Active or revoked. Revoked is refused |

**Finding the registration.** Corvid reads the unverified `iss` and `tenant` claims only to pick the
registration whose key will verify the signature. It finds the rows for `iss`. If exactly one row
exists and it is flagged `single_organisation_issuer`, the token must carry no `tenant` claim at all.
A token with any `tenant` claim is rejected there, so an issuer that starts signing for a second
organisation fails closed. If a flagged row and any other row exist for the same `iss` (the
constraint above should make that impossible), the token is rejected. If the rows for `iss` are not flagged, the token must carry a `tenant` claim
that equals the expected value of exactly one row. No `tenant` claim, zero rows, or an ambiguous match
is a rejection. The claim only selects among the caller's own registrations. The tenant still comes
from the selected row, never from the claim. Under an issuer that signs for many organisations, the
signature proves only that the issuer vouches for the claim. Corvid trusts the issuer's mapping of
`tenant` values to organisations, and the host must confirm that mapping at registration, out of band
(open question 11).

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
only when that exact URL is on the registration's allow-list. A `jku` that is present but not on the
allow-list is rejected with 401. Corvid does not fall back silently to the registered JWKS URL. This follows CDS Hooks 2.0
(*Trusting CDS Clients*: services should limit trusted clients "by maintaining an allowlist of `iss`
and `jku` urls"). Corvid never fetches a `jku` that is not registered. Fetching it would let a
caller choose its own keys and make Corvid issue requests to a host the caller picks. The JWKS is
fetched over TLS with its own timeout of 1 s and a bounded response size, and redirects are not
followed. It is cached with a bounded lifetime. An unknown `kid` triggers a refetch at most once a
minute per registration. Corvid caches negatively only "this `kid` was absent from a successfully
fetched set", for the same time, so a stream of forged `kid` values cannot make Corvid hammer the
client's host. A failed fetch is not cached as absence. It gives 503. An unknown `kid` while a fetch has failed
within the refetch window also gives 503, because absence was not established. An accepted cost: 401
versus 503 reveals whether an `iss` is registered. An `iss` is not secret.

**Replay (check 8).** The replay store is a database table with a unique index on
(registration identifier, `jti`) and an expiry of `exp` plus the skew (to be built). It must be shared by
all processes, so process memory is not acceptable. Rows past expiry are deleted by a periodic job.

**Infrastructure failure is not a bad credential.** If Corvid cannot verify because the JWKS fetch
failed or the replay store is unreachable, it answers HTTP 503 with a generic OperationOutcome. There
is still no answer and no Coverage Information, so the path still fails closed, but an outage is not
reported to the client as a rejected credential. Forged, expired, replayed or wrongly addressed
tokens stay 401. The evaluation budget (decision 4) starts when the request is received, so
authentication time counts against it. A JWKS fetch that times out gives an early 503, not a late 500.

**Tenant context.** The tenant is the one named by the selected registration, and nothing else. The
JWT `tenant` claim (beyond selecting among registrations), any HTTP header (including
`X-Tenant-Identifier`), the hook body, `fhirServer` and the Coverage or Organization resources in
prefetch are never used to choose the tenant. Tenant context is reset at request entry with
`Corvid::TenantContext.reset!`, which clears the tenant and the facility (the thread-local
`current_facility_identifier` also exists). `Corvid::Api::V1::BaseController` sets the thread-local
and never clears it, so a reused thread could otherwise carry the previous request's tenant. Corvid then sets
`Corvid::TenantContext.current_tenant_identifier` from the registration, after check 8 and before
any tenant-scoped query, and calls `reset!` again when the request ends, including on error.
`with_tenant` is not used as the reset: it restores prior values and does not clear the facility. It
may appear only inside the `reset!` calls at entry and exit.

**Global tables and ADR 0002.** ADR 0002 §1 says the default scope fails loudly and there is no
`unscoped` escape hatch in v1. This ADR keeps that. The CDS client registry, the `jti` replay store
and any JWKS cache are global engine tables, like the engine's existing reference tables. They have no
tenant default scope, and the registry stores a tenant identifier as data in its rows. No `unscoped`
call is used. All three are read before tenant context is set, and they hold no tenant-scoped
data. Open question 12 asks the owner to confirm this reading of ADR 0002, or to treat it as an
amendment.

**The access token for the client's FHIR server.** `fhirAuthorization.access_token` is used only to
query the `fhirServer` named in the same request, and only if that URL matches one of the
registration's allowed FHIR base URLs (CDS Hooks 2.0, *FHIR Resource Access*). If `fhirServer` is
present and is not on the allow-list, Corvid rejects the request with 401 rather than answer from
prefetch. A caller naming a server it is not registered for is not a caller Corvid trusts. The token
is held in memory for the request and sent only on queries that follow no redirects. It is never logged, never stored and never forwarded to another
system (CRD STU 2.2.1, security.html, sec-5 and sec-6; CDS Hooks 2.0, *FHIR Resource Access*: the token
"MUST be treated as a transient value"). See also sec-9, which is a SHOULD NOT addressed to the client
organisation.

### 3. Decision source and fail-closed answers

1. **Who decides which element.** There are two sources, and neither is the client.
   - **Prior authorization** (`pa-needed`) and, where a rule says so, `doc-needed` come from the same
     rule lookup that prior authorization requests (PAS) use: `Corvid::PayerAuthorizationRequirement`
     (#792). CRD and PAS cannot give different answers for the same payer, service and date, because
     there is one lookup (the no-divergence rule of #453). #792 returns only `required`,
     `not_required`, `documentation_only`, `unknown` and `conflict`. Proposed mapping, to be confirmed
     by the owner (open question 3): `required` gives `auth-needed`. `not_required` gives `no-auth`.
     `documentation_only` gives `no-auth` with `doc-needed` set as the rule says. Any #792 result
     other than `required`, `not_required` and `documentation_only` gives `indeterminate`: that
     includes `unknown` (also when it is caused by missing data the rule needs, for example no
     diagnosis code) and `conflict`. `no-auth` is written only from a matching `not_required` or
     `documentation_only` rule. **`required` and `not_required` say nothing about documentation, so
     for them `doc-needed` is `indeterminate`.** "No documentation needed" (omitting `doc-needed`) is
     therefore never emitted until a rule source that decides documentation exists.
   - **Membership and benefit** (`covered`) come from a payer-side source of the tenant. #792 does
     not provide it: it answers only whether authorization is required. It is a new adapter port (to
     be built). Candidates: the tenant's own enrollment and benefit records through the adapter, or a
     270/271 call through the clearinghouse (it bears a cost and is usually too slow for the budget in
     decision 4). Which source is open question 4. The source answers within the tenant: it knows the
     tenant's payer programs (ADR 0011). Two questions are asked of it, and they are different:
     (i) is coverage active for this member on the date (membership), and (ii) is the ordered service
     a covered benefit under that coverage (benefit determination). Active membership says nothing
     about (ii). Neither #792 nor a membership or eligibility lookup is a benefit determination, and
     foundation.html *Performance*'s remark that a server "can return cards indicating the service is
     covered" is not permission to answer `covered` without one.
   - **The port returns three outcomes per question:** positively yes, positively no, could not
     determine. `FhirAdapter#check_eligibility_detailed` is a stub and cannot be that source. It
     returns `{ eligible: false, ... }` unconditionally (`lib/corvid/adapters/fhir_adapter.rb:605-607`)
     and has no "could not determine" result. A boolean `eligible: false` cannot be a source of
     `no-active-coverage` or `no-member-found`. The stub must not be used.
   - **Client data identifies, it does not verify.** The prefetch `Coverage`, and any other
     client-supplied data, is used only to identify the member to look up (subscriber or member id,
     payer). It is never evidence that coverage exists or is active, and never the basis of
     `not-covered`.
   - **Until a benefit source exists, `covered` is `indeterminate` in every row where membership is
     confirmed.** `pa-needed` may still be decided by #792 once membership is confirmed. If a
     benefit source positively says the service is not covered, `covered` is `not-covered`, class
     `determined_no`. `Corvid::PriorAuthorizationApiService#covered_services` is not used.
2. **Evaluation order and one invariant.** The outcome table is read top to bottom in this order:
   (1) authentication (401 or 503, no answer); (2) technical failure; (3) membership; (4) the rule
   (#792) and the benefit. There is no separate missing-data step: #792 `unknown` caused by missing
   data (for example no diagnosis code) is the `unknown` row of step 4. Row labels in the table never
   decrease from top to bottom, so "the first row that applies" is well defined. The first row that
   applies sets the answer. The
   invariant: **no element carries a positive value unless (a) the membership
   source positively confirmed active coverage for this request, and, for `covered` specifically,
   (b) a benefit determination positively says the ordered service is covered under that coverage.**
   The positive values are `covered`, `no-auth`, `satisfied` and an omitted `doc-needed`. So when
   membership is not confirmed (source not built, unreachable, member not identifiable, no match,
   inactive, ambiguous), `pa-needed` is never taken from the rule. It is `indeterminate` where
   `covered` is `indeterminate` (source not built, unreachable, member not identifiable). It is omitted
   under crd-ci-q2 (open question 18) where `covered` is `not-covered` (no match, inactive, ambiguous),
   with stored class `could_not_determine`. An omitted `pa-needed` is never a positive value, and it is
   allowed only when `covered` is `not-covered`. `doc-needed` is `indeterminate`, and `covered` follows
   the membership row.
   When membership is confirmed but no benefit determination exists, `covered` is `indeterminate`.
   `pa-needed` is emitted explicitly in every answer whose `covered` is not `not-covered`, because an
   absent element may be read as no requirement. When `covered` is `not-covered` (the `no-member-found`,
   `no-active-coverage` and `coverage-not-found` rows, and row 4 where C is `not-covered`), `pa-needed`
   is omitted on the wire, because the profile forbids it there (crd-ci-q2, as quoted in review; to be
   verified against the published 2.2.1 profile before code is written; open question 18). That
   omission is required by the profile and is not a determination that prior authorization is
   unnecessary. The stored `pa_needed_class` stays `could_not_determine` for the three membership rows, and the stored value
   records that the element was omitted for crd-ci-q2, never `no-auth`. In row 4 with C `not-covered`,
   the rule's decided value (if any) is kept on the assertion for audit but not sent. `doc-needed` is
   unaffected: it is still emitted as `indeterminate` whenever it cannot be determined. No row of the
   table produces `conditional` for any element.
3. **Fail closed.** Whenever Corvid cannot decide, the answer is never `covered`, never `no-auth`
   and never "no documentation needed". Where Corvid can say a value, it says it. Where it cannot,
   it says so on the wire. There is one exception: `pa-needed` is omitted when `covered` is
   `not-covered` (crd-ci-q2, open question 18). That is not a positive answer, because `not-covered`
   is on the wire.
4. **Two questions, not one.** Each answer carries Corvid's own record of whether the system
   *could not determine* or *determined no*. The wire codes follow CRD STU 2.2.1 (decision A below).
   The internal class is stored on the assertion (decision 5), once per element
   (`covered_class`, `pa_needed_class`, `doc_needed_class`). Each is `could_not_determine`,
   `determined_no` or `determined`.
5. **`doc-needed` is never silently absent.** `doc-needed` is 0..* in the extension. Clients read its
   absence as "no documentation needed". So whenever documentation cannot be determined, Corvid MUST
   emit `doc-needed` as `indeterminate`. It never omits it. Until a rule source that decides
   documentation exists, that is every answer except `documentation_only`.
6. **A Coverage reference is required to answer.** Corvid emits the coverage-information extension only
   when it holds a reference to a Coverage instance on the client's system, from the prefetch or from
   a successful fetch. It never fabricates, guesses or synthesises a Coverage reference. When no such
   Coverage is available, open question 16 applies, whatever row the evaluation reached. Fail-closed
   default until question 16 is answered: HTTP 200 with no Coverage Information system action for that
   request resource, so nothing positive is on the wire. An assertion row is still written, with all
   three elements `indeterminate`, class `could_not_determine`, and a null `coverage_reference_digest`, so there
   is a record that Corvid was asked. That assertion id is not sent and cannot be cited. It never
   suppresses and is never a suppression target.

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

Corvid follows the specification for a member that the membership source was queried for and did
not find. Open question 1 asks the owner to confirm that reading. An unidentifiable member is the
one case where Corvid does not answer `not-covered` (below, and open question 15). The `indeterminate`,
`technical` and `coverage-not-found` codes are taken from the 2.2.1 narrative (cards.html, resp-43
to resp-45). The value sets in the 2.2.0 ballot FHIR package do not contain them. The exact
CodeSystem and ValueSet bindings must be confirmed against the published 2.2.1 terminology before
code is written.

`not-covered` with `no-member-found` is "determined no" on the wire. Inside Corvid it is
`could_not_determine` when the cause is an absence of record, because absence of data is not
verification. Corvid says "no record was found" and does not say "this person is not insured". The
assertion stores `could_not_determine`, so a later reader does not mistake it for a payer's finding.
It is written only after the membership source was queried successfully and positively returned no
match. A query that failed or timed out is the technical row. A member who could not be identified,
so that the source was never asked, is the unidentifiable-member case below. `no-active-coverage` is written only when the
source returns a member record whose coverage is positively inactive on the date. That is
`determined_no`, because a record said so.

`coverage-not-found` is used only when the membership source resolved the member but could not resolve
exactly one coverage (resp-45). It is never produced from the shape of client data.

**An unidentifiable member is `indeterminate`, not `no-member-found`.** This is the case where the
prefetch does not identify a member and Corvid has no means to query (no `fhirAuthorization`), or where
a query to the client's FHIR server succeeded but yields no member identifier. The membership source
was never asked, so Corvid says it could not determine. It does not say it determined no. The answer
is `indeterminate` for all three elements, class `could_not_determine` for all three, with a reason per
open question 2 (not `technical`). Whether resp-44 requires `not-covered` with `no-member-found` here
is open question 15. Until it is answered the answer is `indeterminate`. `not-covered` with
`no-member-found` stays as written above for a source that was queried successfully and positively
returned no match (open question 1). When a query was attempted and failed, that is the technical row.

**The outcome table.** Columns are the three values on the wire, the reason code, and the per-element
internal class (stored as `covered_class`, `pa_needed_class`, `doc_needed_class`). `—` means the element is
not part of that answer. Rows are in evaluation order, the row labels never decrease from top to
bottom, and the first row that applies sets the answer.
"Rule" means the #792 result mapped as in open question 3, used only after membership is confirmed.
**C** means the benefit determination for `covered`: `covered` (class `determined`) if a benefit source
positively says the service is covered, `not-covered` (class `determined_no`) if it positively says
not, and otherwise `indeterminate` (class `could_not_determine`, reason per open question 2). Until a
benefit source exists, C is always `indeterminate`. **D** means `doc-needed` from the rule:
`documentation_only` decides it as the rule says (class `determined`). Every other rule result gives
`indeterminate` (class `could_not_determine`).

| Situation | `covered` | `pa-needed` | `doc-needed` | Reason code | Per-element class |
|-----------|-----------|-------------|--------------|-------------|-------------------|
| 1. Caller unknown, ambiguous, revoked, token invalid, replayed, or `fhirServer` not allowed | No answer. HTTP 401, no Coverage Information | — | — | — | Not recorded (nothing is decided) |
| 1. Verification infrastructure down (JWKS fetch, replay store) | No answer. HTTP 503, no Coverage Information | — | — | — | Not recorded |
| 2b. Technical failure: a query to the client's FHIR server was attempted and failed or timed out; the rule store, membership or benefit source is unreachable or timed out; the evaluation deadline was reached; or the vault or tokenizer is unavailable. Every technical failure is this row, whatever was decided before it | `indeterminate` | `indeterminate` | `indeterminate` | `technical`, details in `reason.text` | `could_not_determine` for all three |
| 2c. Assertion row cannot be written, or the write cannot finish inside the budget | No answer. HTTP 500, no Coverage Information | — | — | — | Not recorded |
| 3. Membership source not built, or it returned could-not-determine | `indeterminate` | `indeterminate` | `indeterminate` | Open question 2 (not `technical`) | `could_not_determine` for all three |
| 3. Prefetch does not identify a member and Corvid has no means to query, or a query to the client's FHIR server succeeded but yields no member identifier | `indeterminate` | `indeterminate` | `indeterminate` | Open question 2 (not `technical`) | `could_not_determine` for all three |
| 3. Membership source queried successfully, positively returned no such member | `not-covered` | Absent (crd-ci-q2) | `indeterminate` | `no-member-found` | `could_not_determine` for all three |
| 3. Member found, coverage positively inactive on the date | `not-covered` | Absent (crd-ci-q2) | `indeterminate` | `no-active-coverage` | `determined_no` for `covered`, `could_not_determine` for the others |
| 3. Member found, cannot resolve to exactly one coverage | `not-covered` | Absent (crd-ci-q2) | `indeterminate` | `coverage-not-found` | `could_not_determine` for all three |
| 4. Membership confirmed, #792 `unknown` (no rule for the payer and service, or data the rule needs is missing, for example no diagnosis code or free text only), or any result other than `required`, `not_required`, `documentation_only` and `conflict` | C | `indeterminate`, or absent (crd-ci-q2) when C is `not-covered` | `indeterminate` | Open question 2 | C's class for `covered`, `could_not_determine` for the others |
| 4. Membership confirmed, conflicting rules (`conflict`) | C | `indeterminate`, or absent (crd-ci-q2) when C is `not-covered` | `indeterminate` | Open question 2 | Same as the row above |
| 4. Membership confirmed and #792 returns `required`, `not_required` or `documentation_only` | C | The decided value, or absent (crd-ci-q2) when C is `not-covered` | D | The rule's own reason, if any | C's class for `covered`. `determined` (or `determined_no` where the answer is a denial) for `pa-needed`, stored with the decided value but not sent when C is `not-covered`. D's class for `doc-needed` |

Outside row 2b, where C is `indeterminate` the reason is open question 2's (a non-`technical` code).

Notes on the table:

- A request is a technical failure only when something broke. Data that the client simply did not
  send is not a failure when Corvid can query for it. Incomplete data is never an error: CRD says the
  invocation is not in error and a coverage-information system action is still needed (cards.html).
  Missing data the rule needs gives `pa-needed` `indeterminate`, class `could_not_determine`, reason
  per open question 2 (not `technical`), the same as #792 `unknown`. Corvid does not answer
  `conditional` with `info-needed`, because #792 has no "insufficient data" outcome to source it
  from (open question 3).
- **Corvid does not return HTTP 412** (permitted by CDS Hooks 2.0, restricted by CRD found-32).
  Whenever prefetch is missing and Corvid cannot query, it answers 200 and records the assertion:
  `indeterminate` with a non-`technical` reason when no member can be identified (row 3, open
  question 15), or `indeterminate` with `technical` when a query was attempted and failed (resp-43).
  That leaves a record. It returns a Coverage Information system action only when a Coverage
  reference is available (decision 3, item 6). Where none is, no system action is returned, the
  assertion is still recorded, and open question 16 applies.
- `pa-needed` is absent, not `indeterminate`, whenever `covered` is `not-covered` (crd-ci-q2, as quoted
  in review; to be verified; see open question 18). This is the profile's rule and not a finding that
  authorization is unnecessary. The invariant must be checked against the published 2.2.1 profile
  before code is written.
- `no-auth` is only ever written by a rule that matched. "No documentation needed" (omitting
  `doc-needed`) is never emitted until a rule source that decides documentation exists. Neither is a
  default. A test must show that no code path writes `covered` or `no-auth` when the rule lookup
  returns nothing, raises or times out, that a prefetch Coverage alone never yields `covered`, and
  that confirmed membership alone, with no benefit determination, never yields `covered`.
- When a request carries several request resources, each one gets its own system action and its own
  answer. A failure for one does not hide a decided answer for another, and a decided answer for one
  is never copied to another.
- Qualifiers on when an assertion holds (for example in-network, billed as a given code) are
  included in the annotation, as resp-30 requires.

### 4. Performance budget

CRD STU 2.2.1 (foundation.html, *Performance*, found-2) sets 5 seconds for most hooks and 10 seconds
for some cases, and says servers SHALL meet the time 90% of the time. found-2 can be read as putting
the 10 s allowance, which depends on the order hooks being "sent at least 24 hours after the last hook
invocation for the same patient and ordering organization", on Appointment Book as well. The issue
asks for 5 s for `order-sign` and 10 s for `order-dispatch` and `appointment-book`. Corvid keeps no
per-patient invocation history, so it cannot show the 24-hour condition. It takes the stricter
reading: the budget is **5 s for all three primary hooks**, `order-sign`, `order-dispatch` and
`appointment-book`. That is conformant under either reading, because it is stricter. The issue's 10 s
for `order-dispatch` and `appointment-book` is narrowed (open question 8).

The budget starts when the request is received, so authentication time counts. Corvid stops evaluating
and answers at the budget minus 1 second. That margin also has to cover tokenization and the assertion
write (decision 5). When the deadline is reached, row 2b of the outcome table applies: all three
elements are `indeterminate`, with reason `technical` and a `reason.text` that says the time limit was
reached. The response is still HTTP 200 with the Coverage Information system action (hooks.md, hook-16),
and an assertion is written for it. Where no Coverage reference is available, decision 3 item 6 applies
instead: no system action, and the assertion is still written. Silence is not an answer: a client that gets nothing may abandon the call (foundation.html,
found-3) and then has no record that Corvid was asked. If the assertion write cannot complete before the
budget, the response is the HTTP 500 path in decision 5.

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
- Corvid's internal outcome class per element (`covered_class`, `pa_needed_class`, `doc_needed_class`),
  each `could_not_determine`, `determined_no` or `determined`.
- the rule version or rule identifier used, so the answer can be explained later.
- the id of the assertion that supersedes this one, if any (see "Repeat invocations").
- a keyed digest of the canonical hook request body, with the key version. It is an HMAC-SHA256 under
  a host-supplied, versioned key as in ADR 0008 (Proposed; its keys are host-supplied and versioned,
  not per-tenant). If no usable key exists, the digest and version are null and the assertion is
  still written, mirroring ADR 0008: the digest is audit evidence, not a precondition. A plain
  SHA-256 of a body that contains PHI would let anyone with a database copy confirm a guess. The
  digest proves which request was answered. It does not contain the request.
- `request_lookup_digest`: an HMAC-SHA256 under the same versioned key over (registration identifier,
  FHIR-server identity, request resource type, request resource FHIR id, hook context patient FHIR
  id), with the key version. The **FHIR-server identity** is the registered allowed FHIR base URL that
  the request's `fhirServer` matched (the registered value, not the raw request string). FHIR ids are
  unique only within one server, and a registration may allow several. When `fhirServer` is absent,
  the identity is the registration's single allowed FHIR base URL if it has exactly one. Otherwise the
  identity is unknown, and no lookup digest is computed (see "Repeat invocations"). It is not
  PHI-revealing. It lets Corvid find its own live row and hold the lock. It never
  selects the answer that is sent (see "Repeat invocations"). A partial unique
  index on it, where the assertion is not superseded, enforces one live assertion per (registration,
  FHIR server, order, patient) (to be built).
- `coverage_reference_digest`: an HMAC-SHA256 under the same versioned key, with its key version, over
  (registration identifier, FHIR-server identity, the Coverage reference the extension carries). It is
  keyed, so not PHI-revealing, and is used only for suppression comparison. It is null when there is
  no usable key or no Coverage reference.
- the qualifiers included in the annotation (resp-30), for example in-network or billing-code
  qualifiers, as the coded values sent. They are codes, not PHI.
- timestamps: when the answer was made, and the deadline outcome if one applied.

Corvid stores nothing else from the hook. Whether this meets found-37 is open question 7. Open
question 14 lists the records beyond the issue's list.

**Tokenizing references (to be built).** The vault port today has no operation that tokenizes an
external reference. A new vault operation must take a client registration, the FHIR-server identity (or
an explicit "unknown" marker), a FHIR resource type and an id, and return an opaque token. A token is
never resolved against a server other than the one it was issued for. Tokens are not deterministic, because Corvid finds its own assertion by
`request_lookup_digest` and not by token (see "Repeat invocations"). The engine never generates the
token (ADR 0003 §4).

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
cannot be honoured is worse than a failed call. This and the 503 above depart from the issue (open
question 13). A deadline still gives 200 `indeterminate`. The 500 occurs only when Corvid cannot record
an answer at all. The client may retry. A retry is a new request with a
new `jti` and a new assertion.

**Repeat invocations.** CRD says a server SHALL NOT send a `systemAction` to update the order unless
something is new or changed (cards.html, resp-35), and that a system action is returned unless the
resource already has a coverage-information extension and the server has no new information (resp-29,
hooks.md hook-16). Corvid evaluates every call afresh. Every system action carries values decided in
that call and the id of an assertion written in that call. Suppression is allowed only when the client
already holds the live assertion and the fresh, non-technical answer is identical to it. Corvid cannot
know what the client holds from its own table, so it checks the incoming resource.

- On each call, for each request resource, Corvid computes `request_lookup_digest` and finds its live
  assertion by it (registration, FHIR-server identity, request resource type, request resource id,
  hook context patient id). It finds the row and holds the lock. It never selects the answer that is
  sent.
- **Identical answer** means the three values, the reason codes, the per-element classes, the Coverage
  reference (compared by `coverage_reference_digest` under the live row's key version) and the
  qualifiers are all equal. If any of them cannot be computed (no key, no Coverage reference), the
  answer is not identical.
- **Found, the new evaluation is not technical, the answer is identical, and the incoming resource's
  coverage-information extension itself matches the fresh answer:** no system action and no new row
  (resp-35). The extension matches only when its `coverage-assertion-id` equals the live one AND its
  `covered`, `pa-needed`, `doc-needed`, reason codes, `coverage` reference and qualifiers equal what
  Corvid would send now. The incoming extension's contents are client data: they are compared, never
  trusted or reused as an answer. The earlier id stays the binding one.
- **Found, the new evaluation is not technical, and the answer differs, or the incoming resource lacks
  the extension, or the extension does not match as above:** Corvid writes a new assertion with a new
  id and returns it. The old assertion is marked superseded by the new one. A changed Coverage is
  such a case (resp-32 requires distinct assertion ids for differing insurance, as quoted in review;
  to be verified).
- **Technical evaluation (outage, deadline, vault down):** the answer is row 2b, always. Corvid writes a
  new all-`indeterminate` assertion with reason `technical`, returns it, and marks the old live
  assertion superseded. A technical evaluation never suppresses. Whether a superseded assertion is
  still honoured for claims and PAS presented later is open question 6.
- **Not found:** Corvid writes a new assertion.
- The incoming `coverage-assertion-id` is a condition for suppression only. It is never a lookup key
  and never used for supersession, because the client supplies it and it is never trusted.
- **With no usable key, or an unknown FHIR-server identity**, there is no lookup digest. No live row is
  found and nothing is suppressed. Every evaluation writes a new assertion. That is safe, but it may
  duplicate.

**Concurrency (hard surface).** Lookup, supersede and insert run in ONE database transaction that
holds locks keyed on the lookup digest: transaction-scoped advisory locks on the digest under each
configured key version (below), then a row lock on any live row found. A unique-index violation re-runs the lookup once inside
a new transaction. Only a second failure takes the HTTP 500 path above.

Key rotation needs a protocol, because a worker whose current key is the old version and a worker
whose current key is the new version could otherwise each find no live row, lock different digests
and insert different digests. The partial unique index would accept both.

- Corvid requires the ADR 0008 add-and-switch rollout. A new key version is configured on every worker
  as a previous (non-current) version before any worker makes it current. Corvid does not support a
  rollout that switches before every worker holds the new key.
- Key retirement follows ADR 0008 decision 6. A key version is retired only after no live (not
  superseded) assertion row carries it. Until then it stays configured as a previous version. It is
  used to read and verify: computing lookup digests under it, and comparing `coverage_reference_digest`
  under a live row's version. It is never used for new writes. Every new digest and every new assertion
  is written under the current version.
- The lookup computes the digest under EVERY configured key version. It takes the transaction-scoped
  advisory lock on each of those digests in ascending key-version order, and only then looks up live
  rows under all those digests and inserts. Workers in an add-and-switch rollout therefore share at
  least one lock. The ascending key-version order rules out deadlock among the locks of one request
  resource. Lock ordering across several request resources in one request is open question 17.
- Fail-closed backstop: if the lookup ever finds more than one live row for the same request resource
  (for example after a rollout that did not follow add-and-switch), Corvid suppresses nothing, writes a
  new assertion and marks every live row it found superseded by it.

### 6. Program neutrality

CRD answers for any payer program. PRC is one program profile (ADR 0011). Nothing in the surface, the
registry, the outcome table or the assertion is specific to PRC. If a program needs its own rules,
they come in through `Corvid::PayerAuthorizationRequirement` and the program's rule set, not through
the service.

## What this ADR does not decide

- Non-primary hooks (`order-select`, `encounter-start`, `encounter-discharge`). If served, they follow
  the same authentication, tenancy and fail-closed rules (hooks.md, hook-19 limits what they may say
  about documentation). Card types other than Coverage Information.
- DTR itself (companion ADR corvid#887), PAS and its use of the `coverage-assertion-id` (#754),
  endpoint discovery, CRD configuration options and what-if invocation.
- Rule content: what a payer requires for which service. That is #792.
- Who may see assertions, and how long they are kept. See open question 6.

## Consequences

### Positive
- A caller cannot choose its tenant. The tenant is a property of a registration, so a stolen
  `X-Tenant-Identifier` does nothing, and an unsigned or wrongly signed `tenant` claim does nothing. A
  `tenant` claim that the issuer signs is trusted as the issuer's statement about which organisation is
  calling (open question 11). A claim only selects among the caller's own registrations.
- CRD and PAS read one rule lookup for prior authorization. They cannot drift (#453).
- A wrong "covered" or "no authorization needed" cannot come from a missing record, a failed lookup,
  client-supplied coverage, a timeout, or an earlier stored answer. Every uncertain path
  ends in `indeterminate`, or in `not-covered` where a source positively says no. `covered` needs both
  confirmed membership and a positive benefit determination. The assertion records which of "could not determine"
  and "determined no" it was, per element.
- Hook data is not kept. A database dump holds tokens, codes, ids and keyed digests, not clinical
  content (ADR 0003). The wire follows CRD STU 2.2.1.

### Negative
- A new registry, a JWKS fetcher, a replay store, an assertion table, a membership and coverage
  adapter port and a vault tokenizing operation must be built, and the host must run a way to
  register clients.
- Corvid cannot go live until #792 lands, a membership and benefit source exists, and the CodeSystem
  questions in decision A are settled. Until a membership source is built, every answer is
  all-`indeterminate`. Until a benefit source is built, `covered` is `indeterminate` even for a confirmed
  member, so CRD gives no positive `covered` answer until open question 4 is answered and the source is
  built.
- Until open question 7 is answered the design stores only what Option A stores. If Option B is chosen,
  the vault copy is added. Production use is blocked until then.
- Rejecting every bad call with no detail makes onboarding harder to debug. Corvid's own logs carry
  the reason for support.
- The answer for an unknown member (membership source queried, no match) is `not-covered` on the wire. A client or a provider may read
  that as "uninsured". The assertion's internal class and the reason code are the guard, and open
  question 1 asks whether the spec reading is right.
- An assertion write failure becomes an HTTP 500, visible to the clinician. The budget for
  `order-dispatch` and `appointment-book` is 5 s, tighter than the issue's 10 s, so some answers will be
  `indeterminate`.
- Registry and replay rows are global tables outside the tenant default scope. That needs the owner's
  confirmation (open question 12).

### Alternatives considered
- **Tenant from a header or a JWT claim.** Rejected. A caller that names its own tenant can read or
  write another tenant's data if one check is wrong. The claim is at most a selector.
- **One registration per `iss`, or inheriting `Api::V1::BaseController`.** The first is open question
  11 option (b). The second is rejected: it trusts `X-Tenant-Identifier`, a host-authenticated contract.
- **Accept any `jku`, or a process-memory replay cache.** Rejected. The first lets a caller pick its own
  keys. With the second, two processes would each accept the same `jti` once.
- **Return nothing on timeout, or HTTP 412 for missing prefetch.** Rejected. A 200 leaves a record.
- **Take `covered` from the prefetch Coverage, from `covered_services`, or from membership alone.**
  Rejected. Client data identifies the member and does not verify coverage, `covered_services` returns
  placeholder data, and active membership is not a benefit determination.
- **Mutual TLS instead of JWT; store the whole request in the vault.** Not decided. See open
  questions 9 and 7.
- **`indeterminate` for an unknown member, as the issue's example shows.** Not adopted (resp-44, open
  question 1).

## Open questions

These need an owner answer. Each is recorded on #880 with the answer when it is given.

1. **Unknown member: wire code.** The issue's example gives `indeterminate` with `no-member-found`.
   CRD STU 2.2.1 resp-44 gives `not-covered` with `no-member-found`, and resp-45 and resp-43 split
   the other cases as in decision A. This ADR follows the specification and records the internal
   class `could_not_determine`. The owner must confirm the reading, and the codes must be checked
   against the published 2.2.1 terminology before code is written. This question is about a member
   the membership source was queried for and did not find. A member that cannot be identified is open
   question 15.
2. **Reason code where nothing is technically wrong but Corvid cannot decide.** This covers no rule,
   conflicting rules, missing data the rule needs, no membership source, an unidentifiable member, and
   no benefit determination. `technical` misstates the cause, and the CRD reason value set has no "no
   rule" code. Options: (a) `technical` with an explanation in `reason.text`. (b) A Corvid-local code
   in a Corvid CodeSystem, if the binding allows extension. Recommendation: (b) if the binding is
   extensible, otherwise (a). Whatever is chosen, the answer is never `no-auth` and never `covered`.
   The same code question applies to a `not-covered` that a benefit source returns.
3. **Mapping from #792 to the wire.** Proposed: `required` to `auth-needed`, `not_required` to
   `no-auth`, `documentation_only` to `no-auth` with `doc-needed` set as the rule says, and every
   other result (`unknown`, including `unknown` caused by missing data the rule needs, and `conflict`)
   to `indeterminate`. `required` and `not_required` say nothing about documentation, so
   `doc-needed` is `indeterminate` for them, and "no documentation needed" is never emitted until a
   rule source that decides documentation exists. Confirm, or give the mapping to use.
   Also open: #792 has no "insufficient data" outcome. Should it gain one, which would let Corvid
   answer `conditional` with `info-needed` for `pa-needed` when the rule lacks data? The fail-closed
   default until that is answered and built: missing data gives `indeterminate`, class
   `could_not_determine`.
4. **Membership and benefit source.** #792 says only whether authorization is required. It does not say
   whether a person is a member, whether coverage is active, or whether the ordered service is a
   covered benefit. Options: extend the #792 rule table with a coverage and benefit outcome; the
   tenant's own enrollment and benefit records through a new adapter port; a membership source that
   answers per service; or a 270/271 clearinghouse call, which bears a cost and is usually too slow
   for a 5 s budget. Whatever is chosen, the port returns three outcomes per question (positively yes,
   positively no, could not determine), for membership and for benefit. `FhirAdapter#check_eligibility_detailed`
   is a stub that returns `eligible: false` unconditionally, so it cannot be used as is. Which source,
   and who builds the port? Until a membership source exists, every answer is all-`indeterminate`.
   Until a benefit source exists, `covered` is `indeterminate` in every row.
5. **PRC as a payer: how many CDS endpoints.** Options: one CDS service id per tenant, one discovery
   endpoint per tenant, or one shared endpoint for the deployment. CRD STU 2.2.1 (foundation.html,
   *CRD Servers*, found-15) says that a server without endpoint discovery exposes only one CRD
   endpoint capable of handling all coverages. Recommendation: one shared CDS endpoint per Corvid
   deployment. The tenant comes from the registration. `aud` is the exact discovery URL or the exact
   `/cds-services/{id}` URL under the one deployment base, never a match on the base URL alone. The
   URL path never carries the tenant.
6. **Retention and access.** How long assertions and `jti` records are kept, and who may see
   assertions. ADR 0003 §12 and §14 make retention and read audit host responsibilities. CRD found-11
   says guidance may bind the payer while the assertion is valid. `jti` rows need only `exp` plus the skew. Also: whether a
   superseded assertion is still honoured for claims and PAS presented later. Recommendation: honoured
   for services rendered before the supersession time, and the live assertion thereafter. Owner decision.
7. **Invocation log (found-37).** CRD STU 2.2.1 (foundation.html, *Additional Considerations*, found-37)
   says servers SHALL retain logs of all hook invocations and responses so that both sides can confirm
   "what information was in the hook invocation that led to that response". security.html (sec-6) says
   servers SHALL NOT retain received data except for audit or DTR context. Option A: keep only the
   assertion with its keyed digest. It holds the least data and cannot reproduce the request, so it
   may not meet found-37. Option B: also store a tokenized copy of the request in the vault (ADR 0003 §2,
   `store_text` or a blob token), with access restricted and logged. It meets found-37 but keeps PHI in
   the vault for as long as the logs are kept. This is a regulated-data posture choice reserved for the
   owner. This ADR does not choose. Until it is answered the design stores only what Option A
   stores. If Option B is chosen, the vault copy is added. Production use is blocked until then.
8. **Hook budget.** The issue asks for 10 s for `order-dispatch` and `appointment-book`. Corvid cannot
   show the spec's 24-hour condition, and found-2 can be read as applying it to Appointment Book too,
   so it uses 5 s for all three primary hooks. Confirm.
9. **Mutual TLS.** Whether Corvid offers it in addition to JWT (CDS Hooks 2.0 and sec-2 permit it).
   This ADR requires only TLS and JWT.
10. **Who registers clients.** A host admin screen, or seed or configuration. The engine owns the table.
11. **Tenant-claim selection: a departure, and the trust it states.** The issue says the registry is
    keyed by `iss`. This ADR keys it by (`iss`, expected `tenant` claim), for issuers that sign for many
    organisations. Under such an issuer a signature proves only that the issuer vouches for the claim,
    so Corvid trusts the issuer's mapping of `tenant` values to organisations, and the host must
    confirm that mapping at registration, out of band. Options: (a) as written. (b) Refuse
    multi-organisation issuers (one `iss` per tenant, the issue's text), which forbids shared
    vendor-hosted EHRs. (c) Require per-registration keys (a `kid` set per organisation) where the
    issuer supports it. Recommendation: (a), plus (c) where available.
12. **ADR 0002 reading.** This ADR treats the registry, the `jti` store and the JWKS cache as global
    engine tables with no tenant default scope, and uses no `unscoped` call. Confirm that this fits ADR
    0002 §1, or treat it as an amendment to ADR 0002.
13. **Departures from the issue.**
    - An assertion-write failure gives HTTP 500 and a verification outage gives 503, where the issue
      says a timeout returns `indeterminate` and not nothing. The deadline still gives 200
      `indeterminate`. A 500 occurs only when Corvid cannot record an answer at all.
    - `indeterminate` with a non-`technical` reason (no rule, missing data the rule needs, conflict, no
      membership source, no benefit determination, an unidentifiable member). resp-43 ties
      `indeterminate` to technical issues. This use is Corvid's fail-closed extension, pending open
      questions 2 and 15. Missing data answering `indeterminate` is what the issue asks.
    Confirm both.
14. **Records beyond the issue's list.** The design persists, beyond the issue's assertion: registry
    rows, `jti` rows, the JWKS cache (if a table), and the assertion's extra fields: registration id,
    hook name and instance id, rule identifier, superseded-by, per-element classes, the request digest
    and the request lookup digest, each with its key version, the `coverage_reference_digest` with its
    key version, and the stored qualifiers (coded values). None holds PHI. Confirm.
15. **Unidentifiable member: wire code.** When the prefetch does not identify a member and Corvid has no
    means to query, or a query to the client's FHIR server succeeded but yields no member identifier,
    the membership source is never asked. Does resp-44 require `not-covered` with `no-member-found`
    for that case? Default until answered: `indeterminate` for all three elements, class
    `could_not_determine`, reason per open question 2 (not `technical`). `not-covered` with
    `no-member-found` stays for a source that was queried successfully and positively returned no match
    (open question 1).
16. **No Coverage instance to reference.** The extension's `coverage` element is 1..1 and references a
    Coverage on the client's system, and the extension cannot be returned when no Coverage instance is
    available (CRD 2.2.1 Coverage Information profile, as quoted in review; to be verified against the
    published 2.2.1 profile before code is written). That conflicts with the requirement to return a
    Coverage Information system action (hook-16, resp-29) when no Coverage was prefetched and none could
    be fetched (the unidentifiable-member row, and row 2b when the Coverage fetch itself failed).
    Options: (a) the default in decision 3, item 6: no system action, and the assertion is still
    recorded with a null coverage reference. (b) (a) plus an informational card stating that coverage
    could not be determined because no coverage was available (card types other than Coverage
    Information are otherwise out of scope). (c) Another path the published specification defines for
    this case. Recommendation: (a) until the published profile is checked. Whatever is chosen, Corvid
    never fabricates a Coverage reference and never answers positively.
17. **Lock ordering across request resources.** The ascending key-version order in decision 5 rules
    out deadlock among the locks of one request resource only. If one transaction locks several
    request resources, two calls can take them in opposite orders and deadlock. An abort then has no
    defined retry. Default until answered: take every advisory lock for a request in one fixed, sorted
    order (sorted by lock key) before any lookup. A transaction that still aborts cannot write its
    assertion row, which is row 2c (HTTP 500), as the table already says. Recommendation: the default.
18. **crd-ci-q2: `pa-needed` when `covered` is `not-covered`.** The constraint was quoted in review and
    could not be checked against the published CRD STU 2.2.1 Coverage Information profile (to be
    verified). Default: omit `pa-needed` whenever `covered` is `not-covered`, as decision 3 item 2 and
    the table say. The stored class is `could_not_determine` in the three membership rows. In row 4 the
    rule's decided value and its class are stored for audit only. If the published profile does not carry the constraint, the alternative is to emit
    `pa-needed` `indeterminate` explicitly in those rows. Either way absence is never `no-auth`.

## References

- ADR 0002 (§1), ADR 0003 (§1, §2, §4, §10, §12, §14), ADR 0008, ADR 0011; #880, #761, #792, #453, #754,
  corvid#887
- CDS Hooks 2.0, https://cds-hooks.hl7.org/2.0/ : *Discovery*; *FHIR Resource Access*; *CDS Service
  Response*; *Security and Safety → Trusting CDS Clients*; *JWT Signing Algorithm*
- CRD STU 2.2.1, https://hl7.org/fhir/us/davinci-crd/STU2.2.1/ : foundation.html (found-2, found-3,
  found-11, found-15, found-32, found-37, found-38); cards.html, *Coverage Information Response Type*
  (resp-25 to resp-31, resp-35, resp-42 to resp-45); hooks.html (hook-16, hook-19); security.html
  (sec-2, sec-5, sec-6, sec-7, sec-9); deviations.html (dev-29: the prefetch carries the one primary
  coverage)
