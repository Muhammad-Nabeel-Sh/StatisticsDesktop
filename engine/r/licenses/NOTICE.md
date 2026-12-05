# Bundled R runtime — licensing notice

The portable R runtime under `engine/r/<platform>/` is built from the official
R distribution and CRAN packages. R and the bundled packages are free software
distributed primarily under **GPL-2 / GPL-3** (or compatible licences). When
redistributing Mishkah Stats with the bundled runtime, keep this notice and
make the corresponding source available as required by those licences.

- R: <https://www.r-project.org/> (GPL-2 | GPL-3)
- Package sources and licences: CRAN pages listed in `../manifest.json`
  (`metafor`, `meta`, `netmeta`, `mada`, `dosresmeta`, `robvis`, `clubSandwich`,
  `estmeansd`, `metadat`, `jsonlite`, `sessioninfo`, and their dependencies).

The exact versions shipped are pinned in `../manifest.json`; the `built` field
records when the current bundle was produced.

This directory is documentation only — it is not required at runtime.
