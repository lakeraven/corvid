# CMS OPPS Data Ingestion

The PRC overpayment analyzer prices hospital outpatient obligations
against real CMS OPPS (Outpatient Prospective Payment System) Final
Rule rates loaded into `corvid_opps_apc_weights` and
`corvid_opps_conversion_factors`. This doc covers where the source
data comes from, how it's normalized into the canonical CSV shape,
and how to ingest a year.

## Coverage target

CY 2008 through current year (matches the OPPS payment system's
useful range for tribal PRC recovery — earlier years are pre-OPPS or
have alternate rate systems).

## Source

CMS publishes annual **OPPS Final Rule** tables. The relevant artifact
is **Addendum A — OPPS APCs for CY {year}**, distributed as part of
the quarterly Web Addendum drops. The January Web Addendum carries
the Final Rule values for that calendar year.

URL pattern (current scheme, CY 2020+):

```
https://www.cms.gov/medicare/payment/prospective-payment-systems/hospital-outpatient/regulations-notices/cms-NNNN-fc
```

Where `cms-NNNN-fc` is the rule number for that year's Final Rule.
Known rule numbers:

| CY | Rule number |
| --- | --- |
| 2026 | CMS-1834-FC |
| 2025 | CMS-1809-FC |
| 2024 | CMS-1786-FC |
| 2023 | CMS-1772-FC |
| 2022 | CMS-1753-FC |
| 2021 | CMS-1736-FC |
| 2020 | CMS-1717-FC |

Older years (CY 2008–2019) use the legacy URL scheme under
`/Medicare/Medicare-Fee-for-Service-Payment/HospitalOutpatientPPS/`.

CMS distributes the Addendum A as a `.zip` containing both an
`.xlsx` and a `.csv` (in the `508 Version` subdirectory). The CSV
is easier to parse and has the same content as the xlsx; we
normalize from the CSV.

## Canonical CSV shape

Two files per year, named:

```
opps_apc_weights_CY{year}.csv
opps_conversion_factors_CY{year}.csv
```

APC weights:

```csv
# release_label: cms_opps_cy2026_final_rule
apc_code,relative_weight
2616,194.3993
2632,4.3354
5071,25.4378
...
```

Conversion factors (NATIONAL only in Phase 1; per-CBSA wage index
is a Phase 2 add):

```csv
# release_label: cms_opps_cy2026_final_rule
locality,conversion_factor,wage_index
NATIONAL,91.4150,1.0000
```

The leading `#`-comment line is the `release_label` marker — read by
`CmsOppsParser` and stripped before parsing.

### Mid-year conversion-factor periods (#352)

The conversion-factor file takes two optional columns,
`effective_date` and `end_date` (ISO `YYYY-MM-DD`), for a year in which
CMS changed the factor part-way through:

```csv
# release_label: synthetic_example
locality,conversion_factor,wage_index,effective_date,end_date
NATIONAL,50.0000,1.0000,2026-01-01,2026-06-30
NATIONAL,40.0000,1.0000,2026-07-01,2026-12-31
```

(Synthetic figures.) A blank or absent `effective_date` means January 1
of the calendar year; a blank or absent `end_date` means December 31.
A row with both blank is a whole-year row, which is what every file
without the columns produces, and those files load and price exactly
as before. `CmsOppsParser` raises `MalformedFileError` on a date that
is not `YYYY-MM-DD`, a date outside the calendar year, or an `end_date`
before its `effective_date`. Headers are checked strictly: after
stripping surrounding whitespace, every column must be one of
`locality`, `conversion_factor`, `wage_index`, `effective_date`,
`end_date` (case-sensitive, none repeated), and every data row must
have exactly as many cells as the header row. Only a fully blank row is
skipped; a row with a date but no locality, conversion factor or wage
index fails the file. A misspelt date column such as
`Effective_Date` or `start_date` fails the file rather than silently
loading a whole-year row. The database rejects two rows with the
same `(calendar_year, locality, effective_date)`, two whole-year rows
included, so an import that repeats a period fails instead of keeping
one of them.

Resolution (`OppsConversionFactor.resolve(calendar_year:, locality:, on:)`):

1. Pick the locality. The requested locality is used when it has any
   row for the year; NATIONAL only when it has none.
2. Pick the period. Exactly one of that locality's rows must cover the
   service date.
3. No row for the year at the locality or NATIONAL is `:not_loaded`;
   `OppsRateProvider` returns nil and the analyzer uses the stub
   estimate, as before (also when the APC weight row is missing).
4. A gap (no row covers the date) or an overlap (two rows cover it) is
   `:unresolved`, which means *could not price*. It never borrows
   NATIONAL, the year's other value, or the stub. The period is
   resolved before the APC code and weight row are checked, so this
   holds even when either is missing. A row whose own dates leave its
   calendar year (possible only through a bulk insert) covers no date. A `Time` service date is taken as its
   calendar date. `OppsRateProvider`
   returns a `Lookup` with a nil `rate` and `unpriced_reason`
   `:conversion_factor_period_unresolved`, and the analyzer reports the
   claim at `:no_rate_for_year` with no Medicare-equivalent amount and
   a note that the conversion factor could not be determined for that
   date.

## Per-year normalization recipe

```bash
# 1. Find the year's Final Rule home page (rule number from table above)
open "https://www.cms.gov/medicare/payment/prospective-payment-systems/hospital-outpatient/regulations-notices/cms-NNNN-fc"

# 2. Download the "January YYYY Web Addendum A" zip from the rule's
#    Downloads section (or click each Addendum A line). The zip
#    contains both .xlsx and a 508 Version .csv.

# 3. Extract to a local path
unzip january_${YEAR}_web_addendum_a.MM.DD.YY.zip -d /tmp/opps_${YEAR}/

# 4. Run the normalizer (corvid)
bundle exec rails "cms:opps:normalize_addendum_a[${YEAR},/tmp/opps_${YEAR}/508 Version January ${YEAR} Web Addendum A/January ${YEAR} Web Addendum A.MM.DD.YY.csv,/tmp/opps_apc_weights_CY${YEAR}.csv,cms_opps_cy${YEAR}_final_rule]"

# 5. Hand-write the conversion factor CSV (single line per year, NATIONAL only)
cat > /tmp/opps_conversion_factors_CY${YEAR}.csv <<CSV
# release_label: cms_opps_cy${YEAR}_final_rule
locality,conversion_factor,wage_index
NATIONAL,${OPPS_CF},1.0000
CSV

# 6. Upload both to the cms-fee-schedules-v1 release
gh release upload cms-fee-schedules-v1 \
  /tmp/opps_apc_weights_CY${YEAR}.csv \
  /tmp/opps_conversion_factors_CY${YEAR}.csv \
  --repo lakeraven/corvid --clobber

# 7. Fetch + import in the host app
rake cms:opps:fetch_release[${YEAR}]
```

## Known conversion factors

The OPPS national conversion factor (full-update, OQR-compliant
hospitals) is published in each year's Final Rule preamble:

| CY | Conversion factor | Source |
| --- | ---: | --- |
| 2026 | $91.4150 | CMS-1834-FC |
| 2025 | $89.1690 | CMS-1809-FC |
| 2024 | $87.3820 | CMS-1786-FC |
| 2023 | — | CMS-1772-FC (TBD) |
| 2022 | — | CMS-1753-FC (TBD) |
| 2021 | — | CMS-1736-FC (TBD) |
| 2020 | — | CMS-1717-FC (TBD) |

For hospitals subject to the 340B recoupment adjustment, the
conversion factor is slightly lower (CY 2026: $90.97 vs $91.415). We
ship the standard full-update CF in the canonical CSV. Per-hospital
340B-recouped pricing is a future enhancement (covered by deferred
adjudication-adjustments issue #321).

## Layout drift across years

CMS occasionally renames Addendum A columns. The normalizer resolves
columns by header label (APC, SI, Relative Weight) rather than fixed
position, so column-order shifts don't silently misread the weight.
A missing required column raises `MalformedFileError`.

Watch for in older years:

- Pre-CY 2008: APC system existed but the relative-weight column
  was sometimes named "Weight" rather than "Relative Weight". May
  require normalizer adjustment.
- ISO-8859-1 encoding throughout. The normalizer re-encodes to
  UTF-8 on read; if a year ships UTF-8 directly we'd be unaffected.

## Production ingest priority

By dollar volume in tribal PRC obligations:

1. CY 2026 — most recent claims; loaded today.
2. CY 2025–CY 2023 — recent recoverable years.
3. CY 2022–CY 2018 — older recoverable; statute of limitations varies.
4. CY 2017–CY 2008 — long-tail; stub fallback acceptable.

## Coverage status

**All 20 calendar years (CY 2007–CY 2026) on real CMS Final Rule data.**

| CY | Status | release_label | CF | APCs |
| --- | --- | --- | ---: | ---: |
| 2026 | Real CMS data | `cms_opps_cy2026_final_rule` | $91.4150 | 250 |
| 2025 | Real CMS data | `cms_opps_cy2025_final_rule` | $89.1690 | 258 |
| 2024 | Real CMS data | `cms_opps_cy2024_final_rule` | $87.3820 | 257 |
| 2023 | Real CMS data | `cms_opps_cy2023_final_rule` | $85.5850 | 258 |
| 2022 | Real CMS data | `cms_opps_cy2022_final_rule` | $84.1770 | 248 |
| 2021 | Real CMS data | `cms_opps_cy2021_final_rule` | $82.7970 | 228 |
| 2020 | Real CMS data | `cms_opps_cy2020_final_rule` | $80.7930 | 241 |
| 2019 | Real CMS data | `cms_opps_cy2019_final_rule` | $79.4900 | 224 |
| 2018 | Real CMS data | `cms_opps_cy2018_final_rule` | $78.6360 | 225 |
| 2017 | Real CMS data | `cms_opps_cy2017_final_rule` | $75.0010 | 225 |
| 2016 | Real CMS data | `cms_opps_cy2016_final_rule` | $74.9090 | 250 |
| 2015 | Real CMS data | `cms_opps_cy2015_final_rule` | $74.1440 | 358 |
| 2014 | Real CMS data | `cms_opps_cy2014_final_rule` | $72.6720 | 381 |
| 2013 | Real CMS data | `cms_opps_cy2013_final_rule` | $71.3130 | 387 |
| 2012 | Real CMS data | `cms_opps_cy2012_final_rule` | $70.0160 | 385 |
| 2011 | Real CMS data | `cms_opps_cy2011_final_rule` | $68.8760 | 384 |
| 2010 | Real CMS data | `cms_opps_cy2010_final_rule` | $67.4060 | 381 |
| 2009 | Real CMS data | `cms_opps_cy2009_final_rule` | $66.0590 | 365 |
| 2008 | Real CMS data | `cms_opps_cy2008_final_rule` | $63.6940 | 330 |
| 2007 | Real CMS data | `cms_opps_cy2007_final_rule` | $61.4680 | 368 |

Notes on CFs:
- All CFs are the full-update / OQR-compliant figure published in each year's Final Rule preamble.
- CY 2010: the loaded row is a single whole-year row at $67.4060. The effective-period mechanism (#352) now lets a year carry more than one factor, but the CY 2010 row has not been split. Published sources (Federal Register, Aug 3, 2010; CMS Transmittals 711 and 728) describe the revised $67.241 factor as effective January 1, 2010, not as a second-half value, so how to split or replace the CY 2010 row is pending a human decision on #352.
- 340B-recouped CF variant is not stored; covered by deferred adjudication-adjustments issue #321.

Notes on APC counts:
- Pre-CY 2016 (~330–387 weighted APCs) vs CY 2016+ (~225–258): CMS consolidated APCs in 2016 (the comprehensive-APC restructuring), dropping ~150 codes from the weighted list. Lower count is expected.

## Phase 2: per-CBSA wage index (#369, parent #351)

`OppsRateProvider` no longer reads `wage_index` off
`corvid_opps_conversion_factors` at all — as of #369, the wage index
factor in `apc_weight × conversion_factor × wage_index` is sourced
from `Corvid::IppsHospitalRate` (CBSA-or-NATIONAL-or-1.0 fallback
chain), the same wage-area table IPPS uses. See
[cms_ipps_data.md](cms_ipps_data.md#per-cbsa-wage-index-369-parent-351)
for how to load real per-CBSA wage index data — it's the same table,
so loading it once benefits IPPS, OPPS, and ASC pricing together.

The `wage_index` column on `corvid_opps_conversion_factors` is now
dead weight (unread by the rate provider) but still present in the
schema; dropping it is #370, sequenced after #369 proves out.

`PrcOverpaymentAnalyzer` resolves the facility ZIP's CBSA
(`PrcFacilityDictionary.cbsa_for`) and records it on OPPS and ASC
results (#372). It does not pass that CBSA into `OppsRateProvider` or
`AscRateProvider`, and it does not pass the PFS locality, because PFS
and wage-area codes overlap ("02" is Seattle in PFS and rural Alaska
as a wage area). Pricing stays at the NATIONAL wage row. Applying a
CBSA wage index waits on a decision about the labor-related share.
The providers currently multiply the whole payment by the wage index.
IPPS is unchanged and stays on NATIONAL.

For tribal PRC recovery in rural/non-metro areas, that decision can
be material — e.g. Billings, MT's real FY2026 wage index (0.8961)
would move an OPPS APC screening rate ~10% below the NATIONAL figure
if the providers applied it to the whole payment. The analyzer does
not ask them to. OPPS and ASC price at NATIONAL.

## ASC parity

Ambulatory Surgical Centers use the same APC codes but a separate
conversion factor (~60% of OPPS). When ASC backfill begins, the
sourcing pattern mirrors this doc — Addendum AA (ASC payment rates)
from each CMS-NNNN-FC. The same `Corvid::CmsOppsAddendumANormalizer`
won't work directly; ASC has its own column layout. Tracked in #278.
