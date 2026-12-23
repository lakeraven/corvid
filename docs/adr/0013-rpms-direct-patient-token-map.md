# ADR 0013: Patient token map for an RPMS-direct deployment

**Status:** Proposed
**Date:** 2026-12-19

## Context

[ADR 0003](0003-phi-tokenization.md) says Corvid stores no PHI at rest: every patient, and
every piece of clinical free text, is an opaque token, and the adapter is the vault that
resolves it. ADR 0003 names Lakeraven EHR as the reference vault, because it already holds
the clinical record.

[ADR 0006](0006-rpms-deployment-topology.md) keeps Mode 1, single-tenant direct, for pilots
and development: one Corvid host, one pinned adapter, a direct connection to one RPMS. The
first live demo runs that way, with Corvid beside RPMS and no Lakeraven EHR in between.

In that shape nothing holds the vault's two stores:

- **The patient token map.** RPMS identifies a patient by a DFN, the internal entry number of
  the patient file in one RPMS database. Corvid holds a patient token (`pt_…`). Something must
  map one to the other, in both directions.
- **Tokenized free text.** `store_text` must keep the text somewhere and hand back a token
  (`nt_…`, `rs_…`, `rn_…`, …) that `fetch_text` can resolve later.

RPMS has no token store, and ADR 0003 forbids keeping one in Corvid's tables. Where these two
stores live decides where the PHI boundary sits in an RPMS-direct deployment, so it is
recorded here before the RPMS adapter's vault slice (#910) is built.

Scope: Mode 1 (RPMS-direct). Mode 3 (customer-side connector) and deployments that use
Lakeraven EHR as the vault are not changed by this ADR.

## Decision

### 1. One home: a host-side store owned by the RPMS adapter

In an RPMS-direct deployment, **the patient token to DFN map and tokenized free text are both
stored in a host-side token store owned by the RPMS adapter.** That store is:

- **outside every `corvid_*` table and outside the Corvid database.** It is a separate store
  with its own credentials. The database role Corvid's engine uses cannot read it, a dump of
  the Corvid database does not include it, and it is not backed up with the Corvid database
  under the standard storage ADR 0003 allows for Corvid's own backups. Its credentials follow
  the rule ADR 0006 Decision 3 sets for Mode 1 broker credentials, extended here to this
  store: secret-manager references resolved through `SecretReader` (defined by #390), never
  literals in `corvid_*` tables or in Corvid's configuration.
- **owned by the RPMS adapter.** Only the adapter reads and writes it. The engine never queries
  it directly. Every adapter operation that takes a patient or text token resolves it through
  this store before it reaches RPMS, and the RPMS adapter implements each of them itself
  rather than inheriting a port default (such as `get_coverages`' `[]`) that would answer
  without the store: the patient and text operations (`find_patient`, `dereference`,
  `dereference_many`, `store_text`, `fetch_text`) and every other operation that takes a
  `patient_identifier` (eligibility, coverage, enrollment, referral, care-team, clinical and
  claim reads and writes). The operations that go from RPMS data to a token, and so may mint
  one, are those that return patients found in RPMS, such as `search_patients`. Any other
  entry point that mints (a referral ingest, for example) follows the same rules as these.
- **scoped per tenant and facility.** Every entry is keyed by (tenant, facility), taken from
  `Corvid::TenantContext` (ADR 0002). A lookup never answers from another tenant's entries.
  A lookup by DFN, and every patient-token mint, needs both tenant and facility; when either
  is missing it is could not determine and nothing is minted. A lookup by token needs the
  tenant; it takes the facility from the entry, and when the context names a different
  facility it is could not determine. Text is stored under the tenant and, when the context
  names one, the facility; reading it checks the same scope. A missing or mismatched scope is
  a scope failure (Decision 5), not lost data.
- **bound to one RPMS instance.** Every patient entry records the RPMS instance its DFN was
  read from. A DFN means a patient only within that instance, so when the adapter is
  connected to a different instance, or cannot confirm which instance it is connected to (a
  demo pointed at a training system and then at the live one, or an RPMS restored or
  renumbered), every entry for that (tenant, facility) is could not determine: no token
  resolves to a DFN, and nothing is minted, until a person re-binds or rebuilds the map. How
  an instance is identified is open (Open question 1).

This is the vault of ADR 0003 for this topology. The map holds only the token and the
(tenant, facility, DFN) it stands for. It holds no names, dates of birth or other
demographics: `dereference` reads those live from RPMS by DFN, in memory, for the request,
as ADR 0003 already describes.

The store itself is PHI-bearing: a DFN is a patient identifier, and the text is clinical free
text. It sits on the host side of the PHI boundary at rest, with the RPMS adapter and RPMS,
not in Corvid's database. That is a data-at-rest boundary, not a process boundary: in Mode 1
the RPMS adapter runs in the Corvid host process (ADR 0006), so a compromise of that process
can reach the store's credentials, exactly as it can reach RPMS's.

### 2. Corvid's tables stay token-only

**No `corvid_*` table holds a DFN, a patient name, a date of birth or free text.** A
`corvid_*` column that refers to a patient holds the patient token; a column that refers to
free text holds a text token. This is ADR 0003 Decision 1 applied to RPMS-direct: the DFN is
an RPMS identifier and is treated like an MRN.

### 3. Today's token semantics do not change

This ADR does not change ADR 0003's opaque, stable tokens.

- **Patient tokens are random and opaque. They are not derived from the DFN:** not a hash, an
  encoding, an encryption or any other function of the DFN, so a token cannot be turned back
  into a DFN without the store, and knowing a DFN does not let anyone compute its token.
  They keep ADR 0003's prefixed-ULID format. A ULID's leading part is its mint time and its
  remainder is random; neither part is a function of the DFN. To keep token order from
  tracking DFN order, the adapter never mints in a bulk pass in DFN order, and when one call
  (a search, say) mints several tokens it mints them in random order.
- **A patient token is stable per (tenant, facility, DFN).** The first time the adapter needs
  a token for a (tenant, facility, DFN) that has none, it mints one and records it; every
  later lookup of that triple returns the same token. One (tenant, facility, DFN) has exactly
  one token, and one token stands for exactly one (tenant, facility, DFN).
- **Minting is atomic and durable before it is used.** The store enforces uniqueness of
  (tenant, facility, DFN) and of the token. A minted token is returned to Corvid only after
  the store has acknowledged the write. If the write fails or its outcome is unknown, no
  token is returned (Decision 5). When two first lookups of the same patient race, the one
  that loses the uniqueness check re-reads the entry and returns the winner's token; it
  neither returns its own unrecorded token nor mints again. Both end with one token.
- **Minting needs a store that can vouch for itself.** Mints, and the "no token exists"
  answer they depend on, come from the authoritative copy of the store, never a replica.
  Vouching is affirmative: the store can vouch only while it carries a marker, written by
  the store itself and not restorable from a backup, that says it holds every token it has
  issued for that (tenant, facility). An absent, unreadable or mismatched marker means it
  cannot vouch, and so does any restore, re-initialisation or re-pointing. While it cannot
  vouch, minting stops and a DFN-keyed miss is could not determine. Reconciling against
  Corvid can only find the gaps (patient tokens Corvid holds that the store does not know);
  Corvid holds no DFNs, so it cannot fill them. Minting stays stopped while any patient
  token Corvid holds for that (tenant, facility) has no entry; filling a gap needs a source
  outside Corvid (a newer backup of the store, or a person re-binding the token). The marker's
  form and who reconciles are open (Open question 2).
- **Text tokens** are random and opaque in the same way, scoped to the (tenant, facility) that
  stored them. `store_text` returns a token only after the store has acknowledged both the
  text and its token.

### 4. Pairwise and transaction-scoped references are a separate decision

Pairwise references (a different token for the same patient per relying party) and
transaction-scoped references (a token that is valid for one exchange) are **out of scope
here. They are a separate decision that needs its own ADR and migration plan**, because they
change what a stable token means for every stored row.

### 5. When the token store cannot be read: could not determine

Absence of data is never verification. The RPMS adapter keeps "could not determine" and
"determined no" apart, and the store failing to answer is never "determined no".

**Unavailable.** When the token store is unavailable (down, unreachable, timed out, or
answering with an error), the RPMS adapter **answers could not determine**. It raises a
sanitized adapter error (ADR 0003 Decision 11): `Corvid::AdapterError::Transient` for an
outage that a retry may clear (a token-keyed miss read from a lagging replica is this kind,
not an integrity failure). The integrity and scope failures below raise a distinct
could-not-determine error that is not retried automatically and is not
`Corvid::AdapterError::Permanent` (which means a rejected write). That class is added to
public corvid's `Corvid::AdapterError` hierarchy, and engine code that retries every other
error (for example `Corvid::ReferralStatusSyncJob`) treats it as terminal; both changes are
#1123. Raising
is the answer even where a port lets `nil` mean "unknown" (for example `search_patients`): it
is the stricter form of the same answer, and it cannot be mistaken for a result. The adapter
never answers an outage with a `PatientReference`, an empty list, `false`, a default value, or a freshly minted token.

**Answers, but does not know a token Corvid holds.** A patient or text token comes from the
store, so a token that Corvid presents and the store has no entry for means the store has
lost data (restored from an older backup, re-initialised, or pointed at the wrong
(tenant, facility)), or that the token was never issued (mistyped or forged). Both are
**could not determine**: the adapter raises; it does not answer "no such patient" or "no such
text". Only a lookup keyed by DFN, answered by a store that can vouch for itself
(Decision 3), can find that no token exists yet.

**Scope failures.** A lookup or mint without the tenant, a DFN lookup or patient mint without
the facility, a token whose entry belongs to another facility than the one the context
names, and an entry bound to an RPMS instance other than the connected one (Decision 1) are
scope failures. They are could not determine and raise the same non-retried error, reported
as a scope failure so that a context or connection mistake is not mistaken for lost data.

**Partial answers.** A batch or search fails as a whole when any token or DFN in it could not
be resolved: `dereference_many` does not drop an unresolved token from its result, and a
search does not return the rows that did resolve as if they were all the rows. The
`dereference_many` contract has no per-token "could not determine" form, so the whole call
fails; a per-entry form is a later contract change (Open question 7).

While the store cannot be read, or cannot vouch for its entries:

- **Neither the adapter nor Corvid creates a new token for an existing patient.** The adapter
  mints a token only after a store that can vouch for itself has answered that no token
  exists for that (tenant, facility, DFN), and records it before returning it (Decision 3).
  An unanswered lookup, a failed write, a replica, or a restored store that has not been
  reconciled is not that answer, so none of them leads to a second token for a patient who
  already has one.
- **Corvid does not report a patient as found.** No lookup, dereference or search succeeds on
  a token the store has not resolved, and nothing a caller decides from a patient (identity,
  eligibility, coverage) treats the failed lookup as a match or as a no.
- **Free text is neither stored nor read.** `store_text` raises instead of returning a token,
  so no row records a token for text that was never kept (`Corvid::VaultTextGateway` already
  raises on a failed store or an unusable token; that the adapter returns a token only for
  text it kept is the adapter's duty under Decision 3). `fetch_text` raises instead of
  returning `nil`.

The same holds past the store. A token that resolves to a DFN whose RPMS read fails (an
error or no answer) is could not determine. RPMS answering that the DFN does not exist (for
example after a patient merge) is not a "not found" for a patient Corvid holds either: it is
an integrity failure, reported as could not determine until the entry is repaired (who
repairs it, and how, is Open question 4).

**Engine callers.** The answer reaches a person only if callers keep it. Some engine readers
today rescue any vault error to an empty value or zero, for example `Corvid::FeeSchedule`
tiers (which then price with no discount), `Corvid::CommitteeReview`'s attendees, documents
and conditions, and `Corvid::CommitteeReviewSyncService`'s item counts. Under this ADR every
rescue around an adapter call that turns could not determine into "none" must surface it
instead. #1123 audits all of them, and is needed before an RPMS-direct deployment relies on
them.

### 6. A standalone Vault service is a later option

A standalone Vault service is not required for an RPMS-direct deployment. It remains a later
option, as ADR 0003 already allows. If one is introduced, it takes over this store with the
same token semantics; moving the entries is a migration that keeps every existing token.

## Consequences

### Positive

- An RPMS-direct deployment keeps ADR 0003's acceptance criterion: a Corvid database dump,
  viewed without the token store, reveals no PHI.
- One named home for both stores means one place to secure, back up under PHI controls, and
  audit, instead of PHI spread between Corvid and an adapter's ad hoc tables.
- Corvid's tables do not change and the adapter contract gains no new operation: the RPMS
  adapter satisfies the same vault and patient operations as any other adapter, so the
  engine stays vault-blind. The engine changes in two places, both #1123: one new
  could-not-determine error class that callers treat as terminal, and readers that turn a
  vault failure into "none".
- Tokens carry nothing derived from the DFN (only a mint time and random bits), and stable
  tokens keep today's rows valid.
- The fail-closed rules in Decisions 3 and 5 stop a store outage, a failed mint, a race, a
  replica or an unreconciled restore from forking a patient into two tokens or reading as
  "patient not found".

### Negative

- The host now runs a PHI-bearing store beside Corvid, with its own credentials, backups,
  encryption and access controls. That is operational surface Corvid itself avoided.
- The token store becomes a hard dependency for every patient lookup and free-text read in an
  RPMS-direct deployment. A store outage stops those operations (by design, Decision 5).
- One unresolvable entry (a merged DFN, a lost token) fails every batch and search that
  includes it until the entry is repaired, so a single bad entry can take down a worklist.
- After a restore, no new patient can be tokenized until the store vouches for itself again,
  and a token the restore lost stays could not determine until it is re-bound from outside
  Corvid.
- Re-pointing the adapter at another RPMS instance makes the existing map unusable until a
  person re-binds or rebuilds it.
- The same person at two facilities has two tokens, because the key is per facility. Linking
  them is not solved here.
- Moving a deployment from RPMS-direct to another vault (Lakeraven EHR, Mode 3, a standalone
  Vault service) requires carrying the map across so tokens survive. That move is itself an
  export of patient-identifying data.

### Alternatives considered

- **Keep the map in a `corvid_*` table.** Rejected. It puts DFNs, a patient identifier, in
  Corvid's database and breaks ADR 0003 Decision 1.
- **Derive the token from the DFN** (hash, HMAC or encryption of tenant, facility and DFN).
  Rejected. Removes the store for patients but makes the token a function of an identifier:
  a DFN space is small enough to enumerate, a key leak exposes every mapping at once, and
  free text still needs a store.
- **Store the map in RPMS** (a new file or field). Rejected. RPMS has no token store, writing
  one means changing the customer's system of record, and it moves Corvid-specific state into
  a database Corvid does not own.
- **Require a standalone Vault service now.** Rejected for v1, as in ADR 0003: an extra service
  to deploy before the first demo, for no change in the boundary. Kept as a later option.
- **Pairwise or transaction-scoped tokens now.** Deferred to its own ADR (Decision 4).

## Open questions for the owner

These are points to settle before the ADR is Accepted or before #910 depends on them. Most
fill in a detail the decision leaves open. Some would amend a Decision if answered a certain
way; each such question names the Decision it would amend.

1. **Physical form of the store.** This ADR fixes the boundary (outside the Corvid database,
   separate credentials, adapter-owned), not the technology. Is a separate database server
   instance on the host, readable only by the adapter's role and not covered by the Corvid
   cluster's backups or superusers, the expected default? How is the RPMS instance an entry
   is bound to identified (Decision 1)?
2. **Backup, encryption, restore and retention.** The store is PHI-bearing. Which backup
   class, encryption at rest and retention rules apply? What form does the vouching marker
   take (Decision 3), and who reconciles the store against Corvid's tokens and re-binds a lost
   token? Does the purge on request that ADR 0003 Decision 12 describes need a matching purge
   of the case's text tokens in the store, and how is text that was stored but never
   referenced by a Corvid row (a rolled-back transaction) found and removed?
3. **Mode 3.** Should the connector-side equivalent of this store live inside the customer
   network with the connector (consistent with ADR 0006 Decisions 3 and 5)? This ADR covers
   Mode 1 only.
4. **Cross-facility identity and merges.** Is one token per (tenant, facility, DFN)
   acceptable for the pilot, with linking the same person across facilities left to a later
   decision? DFNs are numbered per RPMS database: where two facilities share one database,
   should the key follow the database instead (would amend Decisions 1 and 3)? When RPMS
   merges two patients, who repairs the retired DFN's entry, and may the surviving DFN then
   carry two tokens (would amend Decision 3's one token per triple)? May a user in one
   facility of a tenant resolve a token minted at another (Decision 1 says no for now)?
5. **Migration path.** When an RPMS-direct deployment moves to another vault, who owns
   exporting the map, and under what controls?
6. **Other vault-minted tokens.** ADR 0003 has the vault mint practitioner, referral, policy
   and payer tokens too. Do they live in this store under the same rules? Until settled,
   Decision 1 covers patient and text tokens only.
7. **Per-entry answers in batches.** Should `dereference_many` gain a per-token
   could-not-determine form, so one bad entry does not fail a whole list (would amend
   Decision 5's whole-call failure)?

## References

- [ADR 0003](0003-phi-tokenization.md) PHI tokenization (the vault contract and token format
  this ADR keeps)
- [ADR 0006](0006-rpms-deployment-topology.md) RPMS deployment topology (Mode 1, the
  deployment this ADR covers)
- #1117 the issue this ADR answers
- #910 the RPMS adapter's vault slice this ADR unblocks
- `lib/corvid/adapters/ports/vault.rb` and `lib/corvid/adapters/ports/ehr.rb` (the vault and
  patient operations the RPMS adapter implements)
- `app/services/corvid/vault_text_gateway.rb` (raises rather than returning a token on a
  failed store)
- #1123 engine readers that turn a vault failure into an empty value
