# ADR 0011: Corvid's scope is referrals and payments for any provider and any payer; PRC is one program profile

**Status:** Accepted
**Date:** 2026-12-07

## Context

Corvid grew out of IHS Purchased/Referred Care (PRC), and much of the engine and backlog still reads that way: the referral aggregate is `Corvid::PrcReferral`, the prior-authorization API creates PRC referrals (#570), alternate-resource and eligibility checks are reachable only through PRC (ADR 0010, #866), and many open issues name PRC in their titles even when the capability they describe is general (cross-facility visibility, pended requests, amendments and appeals, authorized units, budgets, coverage confirmation, provider records).

The problems Corvid solves are not specific to tribal health. Any referring provider needs a referral to reach the receiving provider, be scheduled, be delivered and come back with its results and orders. Any payer, program or plan needs to decide whether it will pay, encumber a budget, price the claim, pay it and reconcile it. Health plans, Medicaid programs, self-funded employer plans, capitated physician groups, public health departments and social-care programs all have the same shape. PRC is one of them, with its own eligibility law, medical priorities, payer-of-last-resort order and rates.

Framing the engine around PRC limits who can use it and pushes PRC assumptions into code that should be program-neutral.

## Decision

1. **Corvid's product scope is referrals and payments, broadly.**
   - *Referrals:* the whole loop between any referring and any receiving provider: creation, delivery, acceptance, scheduling, fulfilment, and what comes back (consult notes, results, orders to carry out locally, recommendations for further care), until the loop is closed.
   - *Payments:* coverage and eligibility, authorization, budgets and obligations, pricing and repricing, claims, coordination of benefits and payer order, payment, remittance and reconciliation, for any payer: health plans, Medicaid, self-funded employer plans, capitated groups, government programs such as PRC, or the patient.
2. **Program-specific rules live in program profiles.** A profile supplies its own eligibility checks, state machine extensions, priorities, payer order, rates and notices. PRC is the first and most complete profile, not the frame. Core models, APIs, features and issue titles are program-neutral; PRC-only behaviour must not be reachable from another profile (as ADR 0010 already requires for tribal eligibility).
3. **New work is specified program-neutrally.** An issue names the general capability in its title and puts PRC (or any other program's) rules in a `## Program profiles` section. Feature files for general behaviour go under `features/referrals/` or `features/payments/`; `features/prc/` holds only PRC-profile behaviour.
4. **Existing PRC-framed work is rescoped as it is touched.** The backlog is curated against this ADR: issues that describe a general capability are retitled and rewritten; issues that are genuinely PRC policy (for example 42 CFR 136 eligibility classes, PRC delivery areas, medical priority, Medicare-Like Rates) stay and are labelled as PRC profile work. Existing code is not renamed for its own sake; the generic aggregates arrive through #570 (authorization) and ADR 0010 (#866, program referral checks).
5. **What does not change.** Hard surfaces stay hard surfaces (eligibility and coverage decisions, payment arithmetic, payer transmission and credentials, patient-identifying data, locking). Absence of data still never confers eligibility, coverage or a higher rate. PHI handling (ADR 0003) and tenancy (ADR 0002) are unchanged.

## Consequences

### Positive
- Non-tribal buyers (health plans, employer plans and TPAs, Medicaid programs, capitated groups, public health departments) can use the engine without inheriting PRC policy.
- Referral-loop work, such as tracking orders and documents sent back by the receiving provider, is built once for every payer.
- PRC rules become easier to audit because they sit in one profile instead of being spread through core code.

### Negative
- A large share of the backlog has to be retitled and some issues rewritten; that is curation time.
- Until #570 lands, new program-neutral features may have to key to `PrcReferral` through a polymorphic or program-neutral association, which adds a small amount of indirection.

### Alternatives considered
- **Stay PRC-first and fork for other markets.** Rejected: two engines for the same referral and payment problems, and the PRC assumptions would still leak.
- **Rename everything now.** Rejected: churn with no behaviour gain; renaming follows the #570 aggregate work instead.

## References
- ADR 0002 (tenancy), ADR 0003 (PHI tokenization)
- ADR 0007 (engine owns the referral loop, #605) and ADR 0010 (program-neutral referral checks, #867, issue #866)
- #570 authorization as a program-agnostic domain
- #247 `ProgramTemplateService` beyond the PRC shape
- #1003 referral loop: orders and documents sent back by the receiving provider
