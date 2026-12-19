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
  with its own credentials. The database role Corvid's engine uses cannot read it, and a dump
  of the Corvid database does not include it.
- **owned by the RPMS adapter.** Only the adapter reads and writes it, through the existing
  vault and patient operations of the adapter contract (`find_patient`, `dereference`,
  `dereference_many`, `store_text`, `fetch_text`). The engine never queries it directly.
- **scoped per tenant and facility.** Every entry is keyed by (tenant, facility). A lookup
  for one tenant or facility never answers from another's entries.

This is the vault of ADR 0003 for this topology. The map holds only the token and the
(tenant, facility, DFN) it stands for. It holds no names, dates of birth or other
demographics: `dereference` reads those live from RPMS by DFN, in memory, for the request,
as ADR 0003 already describes.

The store itself is PHI-bearing: a DFN is a patient identifier, and the text is clinical free
text. It sits on the host side of the PHI boundary, with the RPMS adapter and RPMS, not on
Corvid's side.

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
  They keep ADR 0003's prefixed-ULID format.
- **A patient token is stable per (tenant, facility, DFN).** The first time the adapter needs
  a token for a (tenant, facility, DFN) that has none, it mints one and records it; every
  later lookup of that triple returns the same token. One (tenant, facility, DFN) has exactly
  one token, and one token stands for exactly one (tenant, facility, DFN).
- **Minting is atomic.** The store enforces uniqueness of (tenant, facility, DFN), so two
  concurrent first lookups of the same patient end with one token, not two.
- **Text tokens** are random and opaque in the same way, scoped to the (tenant, facility) that
  stored them.

### 4. Pairwise and transaction-scoped references are a separate decision

Pairwise references (a different token for the same patient per relying party) and
transaction-scoped references (a token that is valid for one exchange) are **out of scope
here. They are a separate decision that needs its own ADR and migration plan**, because they
change what a stable token means for every stored row.

### 5. When the token store cannot be read: could not determine

Absence of data is never verification. When the token store is unavailable (down,
unreachable, timed out, or answering with an error), the RPMS adapter **answers could not
determine**: it raises a sanitized adapter error (ADR 0003 Decision 11). It does not return
`nil`, an empty result or a default, because `nil` from `find_patient` means "no such
patient" and an empty list from a search means "the source answered none". The adapter keeps
"could not determine" and "determined no" apart.

While the store cannot be read:

- **Neither the adapter nor Corvid creates a new token for an existing patient.** The adapter
  mints a token only after the store has answered that no token exists for that
  (tenant, facility, DFN). An unanswered lookup is not that answer, so it never leads to a
  second token for a patient who already has one.
- **Corvid does not report a patient as found.** No lookup, dereference or search succeeds on
  a token the store has not resolved, and nothing a caller decides from a patient (identity,
  eligibility, coverage) treats the failed lookup as a match.
- **Free text is neither stored nor read.** `store_text` raises instead of returning a token,
  so no row records a token for text that was never kept (the behaviour
  `Corvid::VaultTextGateway` already enforces). `fetch_text` raises instead of returning
  `nil`.

The same holds when the store answers but RPMS does not: a token that resolves to a DFN whose
RPMS lookup fails is "could not determine", not "not found".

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
- Corvid's engine and tables do not change: the RPMS adapter satisfies the same vault and
  patient contract as any other adapter, so the engine stays vault-blind.
- Random tokens leak nothing about DFNs, and stable tokens keep today's rows valid.
- The fail-closed rule in Decision 5 stops a store outage from forking a patient into two
  tokens or reading as "patient not found".

### Negative

- The host now runs a PHI-bearing store beside Corvid, with its own credentials, backups,
  encryption and access controls. That is operational surface Corvid itself avoided.
- The token store becomes a hard dependency for every patient lookup and free-text read in an
  RPMS-direct deployment. A store outage stops those operations (by design, Decision 5).
- The same person at two facilities has two tokens, because DFNs are per RPMS database.
  Linking them is not solved here.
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

These do not change the Proposed decision above; they are points to settle before it is
Accepted or before #910 depends on them.

1. **Physical form of the store.** This ADR fixes the boundary (outside the Corvid database,
   separate credentials, adapter-owned), not the technology. Is a separate Postgres database
   on the host, readable only by the adapter's role, the expected default?
2. **Backup, encryption and retention.** The store is PHI-bearing. Which backup class,
   encryption at rest and retention rules apply, and does `Corvid::Case#purge` (ADR 0003
   Decision 12) need a matching purge of the case's text tokens in the store?
3. **Mode 3.** Should the connector-side equivalent of this store live inside the customer
   network with the connector (consistent with ADR 0006 Decisions 3 and 5)? This ADR covers
   Mode 1 only.
4. **Cross-facility identity.** Is one token per (tenant, facility, DFN) acceptable for the
   pilot, with linking the same person across facilities left to a later decision?
5. **Migration path.** When an RPMS-direct deployment moves to another vault, who owns
   exporting the map, and under what controls?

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
