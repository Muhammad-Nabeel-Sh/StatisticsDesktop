# Changelog

All notable changes are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[semantic versioning](https://semver.org/). Each release also locks the default of
every option of every analysis ([docs/RELEASE_DEFAULTS.md](docs/RELEASE_DEFAULTS.md));
a change to a locked default is always listed under **Changed defaults**.

## [0.9.0-beta.2] — 2026-12-05

### Changed

- The app is now called **Mishkah Stats** (it was Statistics Desktop), with a new logo and start-up screen.
  Nothing you made with 0.9.0-beta.1 is lost:
  - Projects are saved as `.mishkah` files; `.sdproj` files still open.
  - Datasets stay in `~/.statistics-desktop` if that folder holds them; new installs use `~/.mishkah-stats`.
  - The environment variables are now `MISHKAH_DATA_DIR`, `MISHKAH_LEGACY_DATASETS`, `MISHKAH_TOKEN` and
    `MISHKAH_ALLOWED_ORIGINS`; the old `STATSDESKTOP_*` names still work.
  - Exported R scripts set `options(mishkah.r_scripts = ...)`; scripts exported earlier still run.
  - The installer installs Mishkah Stats as a new program; uninstall Statistics Desktop afterwards.

### Added

- Build scripts and a GitHub workflow for macOS (Apple silicon and Intel) and Linux (Ubuntu 24.04 `.deb`)
  installers. The bundled R is made relocatable, and the `.deb` declares the system libraries R and
  Python need.

### Fixed

- Installers include only the R runtime for their own platform, not every folder under `engine/r`.

## [0.9.0-beta.1] — 2026-12-04

The first public beta.

### What it is

A desktop statistics workbench with an SPSS-like workflow (Data → Analyze → Output):
- **347 analyses** and 28 data-preparation steps, each with tables, charts, an
  interpretation and a step-by-step derivation;
- a model builder: linear, generalized linear, mixed, generalized mixed and survival
  models, GEE and MMRM;
- power and sample-size calculators, meta-analysis, trial design and design of
  experiments;
- publication tables (Word, PowerPoint, HTML), a graph builder and reproducible code
  export for every result;
- a bundled, version-pinned R runtime, so no separate R installation is needed;
- a frameless window with no title bar: small minimise, maximise and close icons
  in the top-right corner, and the app logo as the window, taskbar and installer
  icon.

### Validation

- Every analysis shows a **validation tier** in its dialog and on each result:
  - **33 validated:** published worked examples and all 58 NIST StRD datasets are
    reproduced to the printed digits;
  - **299 cross-checked:** an automated test compares the numbers with another
    calculation;
  - **15 experimental.**
- Cross-checking the analyses against R, scipy, statsmodels and the published formulas
  found and fixed **more than 100 wrong or misleading results** before this release.
  [docs/CRITICAL_REVIEW.md](docs/CRITICAL_REVIEW.md) §2.4 lists them. Among them:
  - Holm's adjustment returned the largest p for every comparison.
  - Dunnett, Games–Howell, Cucconi, Fligner–Policello, Klotz and Siegel–Tukey were
    computed wrongly.
  - Breslow–Day and Jonckheere–Terpstra reversed their direction.
  - Gwet's AC2 used the wrong chance agreement.
  - ARIMA was not the exact maximum-likelihood fit.
  - The response-surface optimum dropped half of each interaction.
  - k-means stopped at local optima.
  - Several data-preparation steps turned missing values into numbers.

### Changed defaults

- Repeated-measures post-hoc tests now default to paired t-tests with **Holm**
  adjustment; the unadjusted paired t-tests and Fisher's LSD are labelled
  "(unadjusted)".

### Known limitations

- The 15 experimental analyses are listed in
  [docs/VALIDATION_TIERS.md](docs/VALIDATION_TIERS.md): check important results from
  them against another package.
- Beta installers may not be code-signed yet; Windows SmartScreen and macOS Gatekeeper
  will warn. Check the published SHA-256 checksums.
- The interface and all results are in English only. The earlier partial
  translation (navigation and some buttons in four languages) was removed.
- A screen-reader audit of every dialog is still to do.
