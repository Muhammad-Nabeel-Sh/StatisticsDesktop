# Mishkah Stats

> **Public beta (0.9.0-beta.2).** Every analysis shows how well it is checked; please
> report any result that differs from another package or a textbook — see
> [CONTRIBUTING.md](CONTRIBUTING.md).

A cross-platform desktop statistics workbench — an SPSS-like workflow
(**Data → Analyze → Output**) built with **Tauri 2 + Svelte 5 + Python/FastAPI +
DuckDB**, with a bundled R runtime for canonical implementations. Designed for
medical and scientific researchers, with dedicated clinical, survival, quality and
evidence-synthesis modules alongside a full general-purpose statistics engine.

**The name.** *Mishkah* (مشكاة) is Arabic for a niche in a wall that holds a lamp
and sends its light into the room. The logo is that niche, with a bell curve
and the lamp at its peak. The app was called Statistics Desktop until December
2026; projects, data folders and settings from that version still work (see
[CHANGELOG.md](CHANGELOG.md)).

## Quick start

```sh
# One-time setup
cd engine && python -m venv .venv
.venv\Scripts\python -m pip install -r requirements.txt
cd ../frontend && npm install
cd ../desktop && npm install

# Desktop shell (recommended; spawns the engine itself)
cd desktop && npm run tauri dev

# Browser dev (needs no Rust; also starts the engine) → :1420
cd frontend && npm run dev
```

No system R install is needed: the bundled runtime is at
`engine/r/<platform>/` (override with `STATISTICS_R_HOME`). Windows paths are
shown; on macOS/Linux use `.venv/bin/python` and `python3`. Full instructions,
build steps and troubleshooting: [docs/RUNNING.md](docs/RUNNING.md).

## Tech stack

| Layer | Technology |
|---|---|
| Desktop shell | Tauri 2 (Rust), spawns the engine and the native window |
| Frontend | Svelte 5 (runes), TypeScript, Vite |
| Charts | Plotly.js; KaTeX for math |
| Grid / spreadsheet | Perspective (read-only view) + Univer (editing) |
| Engine | Python 3.14 (exact versions in `engine/requirements.lock`), FastAPI, uvicorn |
| Storage | DuckDB (embedded) |
| Science | NumPy, SciPy, pandas, PyArrow, statsmodels, scikit-learn |
| Files | CSV/Excel/SPSS/SAS/text import; CSV/Arrow export |
| R | subprocess bridge (`Rscript --vanilla`, JSON), 122 pinned CRAN packages |

## What's inside

Navigation mirrors the app sidebar.

### Workflow

- **Data** — import CSV/Excel/SPSS/text, browse bundled datasets, and view a
  dataset three ways: read-only **Data View** (paged, searchable, labelled grid,
  column profiles, CSV export), editable **Spreadsheet** (type-coerced auto-save,
  non-destructive structural edits, undo/redo), and **Variable View**
  (labels/measures). A floating viewer stays open across pages.
  See [docs/DATA_VIEW.md](docs/DATA_VIEW.md).
- **Analyze** — **347 analyses** plus 28 data-preparation steps, each labelled with its
  validation tier (see below) — grouped into Data
  Preparation, Explore & Describe,
  Assumptions & Diagnostics, Compare Groups (parametric/non-parametric/
  categorical), Association & Regression, Reliability & Agreement, Prediction &
  Accuracy, Mixed Models, Psychometrics, Causal Inference, Dimension Reduction,
  Advanced/Specialized, Bayesian, and Quality & SPC. Every analysis emits
  engine-authored tables, charts, interpretation and a **step-by-step derivation**.
- **Output** — scrollable log of results with typed blocks (tables, figures,
  callouts), validity cautions, step-by-step, PNG export, and a LaTeX zoom modal.
  The log is saved automatically and survives restarts; **Save/Open project**
  writes a `.mishkah` file with the datasets it uses and the full log.

### Calculators

- **Power & Sample Size** — 34 calculators, with power curves and per-calculator
  Validated / Approximate status badges.
- **Distributions** — 26 interactive distributions, CLT simulator, overlays,
  random/patterned data, distribution fitting.
- **Meta-Analysis** — R-backed evidence synthesis (`metafor`/`meta`/`netmeta`/
  `mada`): fixed/random models and estimators, forest/funnel, heterogeneity,
  subgroups, meta-regression, publication bias, sensitivity, NMA, bivariate DTA,
  dose-response, risk-of-bias, GRADE, RevMan import/export.

### Design

- **Trial Design** — group-sequential boundaries, prediction-model sample size,
  cluster/stepped-wedge/mixed-model simulation power, SEM/mediation power.
- **Design of Experiments** — factorial, fractional, Plackett–Burman,
  Box–Behnken and CCD run sheets, with CSV export and dataset creation.

### Reference

- **Test Finder** — objective-driven decision wizard returning registry test ids.
- **Test Catalog** — 297 detail pages with assumptions, formulae, decision rules
  and interpretation.
- **Glossary** — ~200 terms, KaTeX formulas, cross-references, search/favourites.
- **Study Designs** — design recommendation, bias matrix/checklist, and a 28-function
  epidemiology calculator.

### Reporting

- **Graph Builder** — 57 chart types (incl. Kaplan-Meier, forest, ROC, Bland-Altman, SPC control charts) with axes, palettes, overlays, annotations
  and PNG/SVG/JPEG/HTML/CSV export.
- **Graph Explorer** — 76 interactive teaching graphs in 10 categories.
- **Publication Tables** — compose Table 1, cross-tab, regression and survival
  tables from curated R tables, any analysis, Tabulation or the Output log; export
  to Word/PowerPoint/HTML/CSV.
- **Tabulation** — frequencies, crosstabs, descriptives, correlation matrices,
  pivot tables, conditional probability.

### Automation

- **Script editor** — Python or R against the active dataset, with **166 examples**
  (84 Python + 82 R). Python's `statsdesk` SDK and R's `sd_*` SDK expose the data,
  tables/figures, SQL, `analyze()` (any registered test), `r_call()` and dataset
  saving. Code runs in an **isolated child process** with timeout/cancel.
- **Pipelines** — saved prep/analysis/script workflows (12 presets); destructive
  prep runs on a clone.
- **Run history** — every analysis and script run is logged; replay, export
  reproducible code, or export a recipe.
- **Scheduler** — interval pipelines/recipes with stored last output.
- **Batch & CLI** — `python main.py --run-script|--run-recipe|--run-batch` with
  HTML/JSON output and a 0/1 exit code.

### Analysis quality

- **Validity guardrails** — every result carries a panel derived from the actual
  data and fit (unequal variances → Welch; small expected counts → Fisher;
  separation → penalised logistic; overdispersion → negative binomial; etc.),
  with one-click "Run recommended test".
- **Check data** — a readiness scan for missingness, collinearity, constant
  columns, tiny groups and extreme skew *before* analysis.
- **Smart role defaults** — dialogs pre-select likely variables from metadata.

See [docs/VALIDITY_GUARDRAILS.md](docs/VALIDITY_GUARDRAILS.md).

## Coverage at a glance

| Area | Count |
|---|---|
| Registered analyses | 347 analyses and 28 data-preparation steps |
| Validation tiers | 33 validated, 299 cross-checked, 15 experimental ([docs/VALIDATION_TIERS.md](docs/VALIDATION_TIERS.md)) |
| R-standardized migrations | 95 (same ids/specs/contracts, Python fallback) |
| Catalog detail pages | 297 |
| Teaching graphs / chart types | 76 / 36 |
| Power calculators | 34 |
| Distributions | 26 |
| Epidemiology functions | 28 |
| Script examples | 166 (84 Python + 82 R) |
| Preset pipelines | 12 |
| Bundled R packages | 122 (pinned in `engine/r/manifest.json`) |

## Architecture

```
Tauri shell ──► Svelte frontend ──HTTP/JSON──► FastAPI engine ──► DuckDB
                                                  ├─ TEST_REGISTRY → analyze()
                                                  ├─ R bridge (Rscript + JSON)
                                                  └─ script/pipeline/scheduler
```

- Engine functions are pure; the frontend renders the typed result contract
  (`shared/result.schema.json`).
- Every analysis emits `steps` from the same locals as its tables, so the
  derivation cannot drift.
- 95 Python analyses are transparently executed by R; 108 more are native R-backed
  tests. If R is unavailable or a call fails, the original Python implementation
  runs.
- Data Preparation includes long↔wide reshaping via **tidyr**.

Full detail: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md); the R inventory and
tolerances: [docs/R_MIGRATION.md](docs/R_MIGRATION.md); preparation/explore
operations: [docs/DATA_PREP_AND_EXPLORE.md](docs/DATA_PREP_AND_EXPLORE.md).

## Project layout

```
StatisticsDesktop/
├── engine/                 FastAPI sidecar
│   ├── analyzer.py         TEST_REGISTRY (345) + analyze() dispatch
│   ├── results.py          Result/block/step contract
│   ├── tests/              statistical implementations (pure functions)
│   ├── r_scripts/          R handlers (dispatch.R + domain files)
│   ├── r_runner.py         R-backed test adapter
│   ├── datasets.py         DuckDB CRUD, import/export, transforms
│   ├── routers/            HTTP API
│   ├── tests_auto/         pytest suite (54 files)
│   ├── r/<platform>/       bundled R runtime + pinned library
│   └── data/               catalogs + bundled datasets
├── frontend/               Svelte 5 UI
│   └── src/lib/            components, API client, stores, markdown/KaTeX
├── desktop/                Tauri 2 shell (Rust)
├── shared/                 JSON schemas (result contract, summary tests)
├── scripts/                R bundle build, dataset fetch, doc generators
└── docs/                   see docs/README.md
```

## Tests

```sh
# Engine (R-backed tests run when the bundled runtime is present)
$env:STATISTICS_R_HOME="D:\Projects\StatisticsDesktop\engine\r\win-x64"
engine\.venv\Scripts\python.exe -m pytest engine\tests_auto -q

# Frontend
cd frontend && npx vitest run
cd frontend && npm run build
```

The suite covers the result contract, registry specs, step-source coverage, R
cross-validation per tier, preparation/reshape, scripting, pipelines, CLI and the
API. See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#9-verification).

**Accuracy:** [docs/VALIDATION.md](docs/VALIDATION.md) reports every certified
value of 58 NIST Statistical Reference Datasets (831 values) and 29 published worked examples (116 values)
as computed by the app's own analyses (regenerate with
`scripts/generate_validation_dossier.py`).

**Validation tiers.** Every analysis shows how well it is checked, in its dialog, on
each result and in the Test Catalog. The tier is derived from the evidence in this
repository (`engine/validation_tiers.py`), so it cannot claim more than the tests show:

| Tier | Analyses | Meaning |
|---|---|---|
| **Validated** | 33 | Reproduces values printed in a published reference. |
| **Cross-checked** | 299 | An automated test compares its numbers with another calculation (another library, a formula or an equivalent model). |
| **Experimental** | 15 | Not yet checked against an independent reference: check important results. |

[docs/VALIDATION_TIERS.md](docs/VALIDATION_TIERS.md) lists each analysis with its
evidence. Moving an analysis up a tier means adding a test, not changing a label.
Reports of wrong results are welcome and are treated as the most serious kind of bug.

## Licence & citation

Mishkah Stats is free software under the
[GNU Affero General Public License v3.0 or later](LICENSE) (the same licence
family as jamovi and JASP). Bundled components keep their own licences; see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) (regenerate with
`scripts/generate_third_party_notices.py`).

If you use it in research, cite it via [CITATION.cff](CITATION.cff) (GitHub's
"Cite this repository" button) and report the per-result provenance line
(engine and package versions) shown under each analysis.

## Contributing

Contributions are welcome, and reports of wrong results most of all: see
[CONTRIBUTING.md](CONTRIBUTING.md), the [Code of Conduct](CODE_OF_CONDUCT.md),
[GOVERNANCE.md](GOVERNANCE.md) and, for vulnerabilities, [SECURITY.md](SECURITY.md).
Changes by release: [CHANGELOG.md](CHANGELOG.md).

## Documentation

Start at [docs/README.md](docs/README.md):

- [RUNNING.md](docs/RUNNING.md) — install, run, build, troubleshoot
- [ARCHITECTURE.md](docs/ARCHITECTURE.md) — system design, result contract, R bridge, automation
- [R_MIGRATION.md](docs/R_MIGRATION.md) — what runs on R, fallback, tolerances
- [DATA_PREP_AND_EXPLORE.md](docs/DATA_PREP_AND_EXPLORE.md) — preparation/explore operations
- [DATA_VIEW.md](docs/DATA_VIEW.md) — data views and spreadsheet
- [VALIDITY_GUARDRAILS.md](docs/VALIDITY_GUARDRAILS.md) — cautions and readiness
- [COMPETITIVE_AUDIT.md](docs/COMPETITIVE_AUDIT.md) — positioning and remaining gaps
- [MISSING_TESTS.md](docs/MISSING_TESTS.md) — generated coverage status and backlog
