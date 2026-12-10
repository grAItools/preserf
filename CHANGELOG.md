# Changelog

All notable changes to `preserf` are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased] — post-v0.1.0 main

### Added

- `ppser_initialize` (src/preserf/fortran/utils_preserf.f90) gained a
  `dedup` keyword (resolved from the `PRESERF_DEDUP` env var when omitted,
  else off) enabling opt-in cross-savepoint content deduplication: with it
  on, identical `!$SER DATA` field payloads are stored once under a new
  `/_dict` group and referenced by every savepoint that writes them
  (`_preserf_dict_ref`), restoring the Serialbox dedup ratio (issue #47).
  Default stores stay byte-identical; both the Python reference reader and
  the Fortran `fs_read_field` path resolve the reference. Layout in
  `dev/references/storage_mapping.md` §10; decision in
  [ADR 0014](dev/adr/0014-cross-savepoint-dedup.md).
- Wheel install-chain verification: a new `consumer`-marked integration test
  installs the built wheel into a throwaway virtual environment (borrowing
  the dev environment's runtime deps, offline) and drives the consumer CMake
  recipe against that install.
- Packaging metadata assertion: `test_packaging_distribution.py` asserts the
  wheel's `METADATA` `Version:` equals `preserf.__version__`, and
  `_EXPECTED_RUNTIME_FILES` now covers `preserf/py.typed` and
  `preserf/fortran/README.md`.
- `twine` (>=6) is a dev dependency, so `twine check` executes on both
  distribution artifacts instead of skipping.
- Documentation: the root README states the POSIX-only Fortran runtime
  prerequisite; the shipped runtime README's repo-relative links are absolute
  repository URLs so they resolve from `site-packages`.

- `preserf_apply_perturb.inc`: read-perturb now draws its uniforms in
  bounded 8192-element chunks (one `random_number(chunk)` call per chunk,
  along the fastest dim) instead of one call per element, while preserving
  the documented `1 + scale*(2u - 1)` formula and the multiplicative bounds
  for every element; a native ctest scenario (`perturb-batched`) asserts the
  bounds across chunk boundaries and a short final chunk for both floating
  kinds. Perf-smoke fixtures
  (`tests/fortran/unit/m_preserf/test_perf_smoke.f90`, driven by
  `tests/integration_tests/test_perf_smoke.py`) measure the default-off
  store size and read wall time through both backends, the netcdf4
  compressed "after" store, and batched-versus-per-element perturb timing.
- Opt-in store-wide compression: `ppser_initialize` accepts a `compression=`
  keyword (an integer zlib deflate level 1..9, or `on` for
  `PPSER_DEFAULT_DEFLATE_LEVEL` / `off`; `!$SER INIT compression=on` maps onto
  that parameter), and the `PRESERF_COMPRESSION` environment variable supplies
  the same value when the keyword is omitted. The request defaults **off**, so
  existing stores stay contiguous and uncompressed. With it on, the `netcdf4`
  backend creates field **and** tracer data variables chunked and deflated at
  that level, with a chunk shape derived from the registered dims: the
  fastest-varying dims in full up to a 4 MiB uncompressed target, never the
  whole multi-element variable, and never above the 4 GiB HDF5 per-chunk
  limit. Rank-0 (scalar) fields keep the backend's default layout (netCDF
  cannot chunk a scalar), `nczarr-v2` with compression is rejected at
  initialization until the codec work in #111, and an out-of-range level or
  unknown `PRESERF_COMPRESSION` value aborts at the same boundary. The chunk
  derivation is unit-tested against synthetic >4 GiB dims, and the layout is
  asserted by native ctest scenarios plus the Python wire-compat test.
  Documented in `dev/references/storage_mapping.md` §6/§9 and ADR 0013.
- `fs_add_savepoint_metainfo` / `fs_add_serializer_metainfo`
  (src/preserf/fortran/m_preserf.F90) now accept 1D string-array metainfo:
  the values round-trip through the store and the Python reader as lists
  of strings, including one-element arrays.
- String-array metainfo elements containing an embedded NUL character are
  rejected with a clear abort naming the offending element instead of
  being silently truncated at the C string boundary.

- Custom slash-command framework on the opencode GitHub integration: a reusable
  engine (`.github/workflows/opencode-cmd-engine.yml`, `workflow_call`)
  centralizes comment parsing, the `^shortcut` model map, the 👀/😕
  acknowledgement, and the opencode invocation (one matrix job per selected
  model). Defining a command is a tiny caller declaring a trigger word and a
  prompt template with a `{{request}}` placeholder
  (`.github/workflows/cmd-review.yml` is the example `/review` command and the
  copy-me template). Users select model(s) with `^shortcut` tokens
  (e.g. `/review ^large focus here`), resolved via the engine's single
  `MODEL_MAP` whose tiers read the `OPENCODE_MODEL_*` repository variables and
  fall back to the repo's opencode providers. Parsing is stdlib-only Python
  (`.github/scripts/parse_opencode_cmd.py`) with unit tests
  (`tests/unit_tests/test_parse_opencode_cmd.py`); untrusted comment text flows
  through `env:` only and step outputs use random-delimiter heredocs so content
  cannot forge outputs. Documented in `docs/opencode-commands.md`; the decision
  is recorded in
  [ADR 0009](dev/adr/0009-slash-commands-over-opencode-integration.md).
- `.gemini/settings.json` now points Gemini CLI's `context.fileName` at `AGENTS.md`
  (and `GEMINI.md`), wiring Gemini CLI to the single-source-of-truth instructions
  by reference — the file the `.agents/README.md` "adding an agent" recipe
  describes.
- `.opencode/opencode.jsonc` now configures OpenCode's native `formatter` to
  auto-format edited files on write — Python via `fmt-py-src` (ruff) and
  Fortran via `fmt-f-src` (fprettify), pinned to the repo's pixi tasks through
  the `$FILE` placeholder, with the built-in `ruff` formatter disabled to avoid
  double-formatting. This brings OpenCode to parity with Claude Code's
  `PostToolUse` format hook; `docs/harness-usage.md` is updated to match.
- Comment-hygiene policy and enforcement: comments and docstrings must describe
  the code, not the review/release process. A new guard test
  (`tests/unit_tests/test_comment_hygiene.py`) plus ruff `ERA`/`FIX` rules fail
  `pixi run verify` on review/release-process prose (`Slice X` / `Phase N`
  labels, `v0.x` scope notes, "out of scope for this PR"), commented-out code,
  and `TODO`/`FIXME` markers — inspecting comments and docstrings only, never
  string literals. The guard scans `src/preserf`, `tests`, `tests/fortran`, and
  `examples`, covering Python, Fortran sources, and `.f90.in` build-time
  templates. Documented in `dev/conventions.md` ("Comments") and ADR 0007.
- Differential test pinning preserf's `!$SER` expansion against the upstream
  Serialbox `pp_ser` preprocessor it ports. `tests/unit_tests/`
  `test_pp_ser_differential.py` runs both preserf and the upstream `pp_ser` over
  a directive corpus and compares the normalized sequence of generated runtime
  calls (`fs_*` / `ppser_*`), giving the preprocessor external ground truth
  instead of only hand-written expectations. It asserts exact agreement for the
  core directives and explicitly **pins the intentional divergence** where
  preserf reads back indexed values with arithmetic in the subscript (`arr(i+1)`)
  that upstream drops — anchoring the subscript-arithmetic fix against the
  reference implementation. The upstream `pp_ser` is loaded from the
  `serialbox4py` distribution, added as a **test-only** dependency (dev feature
  in `pixi.toml`) so the test tracks the published release rather than a
  hand-maintained vendored copy — see
  `dev/adr/0006-ppser-differential-dependency.md`.
- Golden Serialbox fixture + decode test (issue #68): a small dump produced
  by upstream Serialbox (`serialbox4py` 2.6.3) is committed under
  `tests/_support/fixtures/serialbox_golden/` (with the `generate_golden.py`
  that produced it and a `README.md` documenting provenance / the Serialbox
  version). `tests/unit_tests/test_serialbox_golden.py` asserts the reference
  reader in `tests/_support/serialbox.py` decodes it to the exact values real
  Serialbox reads back — giving the reimplementation external ground truth
  instead of only a self-round-trip. The fixture covers two same-named
  savepoints, mixed dtypes/ranks, a multi-snapshot field, and an
  `ArrayOfString` metainfo entry; it is what surfaced the column-major
  storage-order bug fixed above.
- PyPI distribution metadata: `[project]` in `pyproject.toml` now declares
  `authors`/`maintainers`, `keywords`, trove `classifiers` (supported
  Python versions, topics, development status), and `[project.urls]`
  (Homepage, Repository, Changelog, Issues), so the rendered package page and
  `pip`/`uv` resolvers see complete metadata. The packaging test
  (`tests/integration_tests/test_packaging_distribution.py`) now also builds
  the **sdist** (`python -m build --sdist`) and asserts it ships the Fortran
  runtime sources plus the CMake helper — mirroring the wheel assertions so a
  source-tarball install path can no longer drop the runtime unnoticed — and
  runs `twine check` on both artifacts when `twine` is available.
- Reverse-direction wire-compat test (issue #68): Python now writes a preserf
  store via `tests/_support/storage.py` `write_dump` and the Fortran binary
  reads it back with `fs_read_field`
  (`test_fortran_reads_python_written_store`, covering both the `netcdf4` and
  `nczarr-v2` backends). Until now every cross-language test was "Fortran
  writes -> Python reads", so the Fortran read path was only ever exercised
  against stores Fortran itself produced — a symmetric encoding quirk shared by
  the Fortran writer and reader (an axis-order or registry convention both got
  consistently wrong) could not be caught. The new test drives the Fortran read
  path against an independent producer: a fresh `read-python-store` scenario in
  `test_minimal.f90` opens the Python-written store read-only, REGISTERs the
  fields (validating the Python-written `/_fields` registry against the Fortran
  reader's expectation), and asserts every value / axis-order round-trips.
  Gated on the same `PRESERF_REQUIRE_FORTRAN` Fortran-binary fixture as the rest
  of the wire-compat suite. The golden-Serialbox-dump half of #68 remains open
  (it needs a dump produced by real Serialbox/`pp_ser`, which is not
  reproducible in this environment without fabricating the very artifact the
  test is meant to validate against).
- Fortran distribution (`specs/2026-06-fortran-distribution`): the Fortran
  runtime now ships inside the wheel as package data. The runtime tree moved
  from `src/preserf-fortran/` to `src/preserf/fortran/`, so a `pip install
  preserf` user can compile preserf-generated Fortran without cloning the
  repo. `preserf.get_fortran_dir()` / `get_cmake_helper()` and the matching
  `preserf --fortran-dir` / `--cmake-helper` CLI flags expose the bundled
  location (numpy `get_include()` pattern). A shipped CMake helper
  (`preserf/fortran/cmake/PreserfFortran.cmake`) provides
  `preserf_add_fortran_target()` — one call that expands `!$SER` sources,
  compiles and links them against the runtime, and applies `SERIALIZE` and the
  required flags. The laplacian example and the Fortran e2e test consume that
  same shipped helper so the integration recipe cannot drift. A packaging test
  asserts the wheel carries the runtime + helper and that discovery resolves
  (fast `verify` gate); a `consumer`-marked external-consumer test builds a
  throwaway project against the bundled runtime via the discovery CLI, runs it,
  and validates the store round-trips (`pixi run test-all`). Distribution is
  source-only and CMake-only; `netcdf-fortran` remains a user-supplied
  pkg-config dependency. See the README "Using preserf in your build" section.
- Standalone install target for the Fortran runtime: the bundled
  `preserf/fortran/CMakeLists.txt` is now an installable CMake project, so
  `cmake -S "$(preserf --fortran-dir)" -B build` followed by
  `cmake --build build --target install` lays down the `preserf_fortran`
  library, its compiled `.mod` interface files, and a namespaced CMake package
  config (`preserf::preserf_fortran`). Downstream projects consume the install
  with `find_package(preserf_fortran)` instead of rebuilding the runtime from
  source via `add_subdirectory()`. The generated config re-discovers
  `netcdf-fortran` through pkg-config. Install rules are emitted only for the
  top-level (standalone) build, so the existing helper / example / native-test
  `add_subdirectory` consumers are unchanged (override with
  `-DPRESERF_FORTRAN_INSTALL=ON/OFF`). A new `consumer`-marked test installs the
  runtime and builds a throwaway project against it through `find_package`.
- Plain-`make` example (`examples/laplacian/make/`): runs the same Laplacian
  program as the CMake variant (`examples/laplacian/cmake/`), reusing the
  parent `examples/laplacian/` shared `laplacian.f90` source and `verify.py`,
  but installs the runtime with CMake and then drives the preprocessing,
  compilation and linking from a hand-written `Makefile` against the install
  prefix — demonstrating that the install target makes the runtime consumable
  from a non-CMake build system, and documenting the expand → compile → link
  recipe (the `SERIALIZE` / `-cpp` / `-ffree-line-length-none` / F2008 flags and
  the explicit `netcdf-fortran` link) the CMake helper otherwise applies.
- `PRESERF_BACKEND` environment variable: when `ppser_initialize` is
  called without an explicit `backend=` argument (as pp_ser / Serialbox
  `!$SER INIT` call sites do), the storage backend is resolved from the
  `PRESERF_BACKEND` env var, else the `netcdf4` default. Precedence,
  most → least specific: explicit `backend=` argument → `PRESERF_BACKEND`
  → `netcdf4`. An unknown value — from either source — aborts at the
  init boundary with the same clear "unknown backend" message
  (`netcdf4` / `nczarr-v2`). This makes the on-disk format a runtime
  choice for callers that never surface the `backend` keyword. The
  resolved backend is also logged in the "SERIALIZATION IS ON" init
  line so the format is self-evident from the run log. A blank or
  whitespace-only `PRESERF_BACKEND` is treated as unset and falls back to
  the default; a value too long for the read buffer (truncation) aborts
  with a clear message rather than acting on a partial value. An explicit
  `backend=` argument is normalised with `trim`/`adjustl`, so a value passed
  in a fixed-length character variable (with leading/trailing blanks) is
  accepted rather than rejected as "unknown backend", matching the env-var
  path. Covered by the `backend-env` / `backend-env-bad` /
  `backend-env-blank` / `backend-arg-padded` ctest scenarios (#48).
- Tracers (Slice C, Phase 1 — `!$SER REGISTERTRACERS` / `!$SER TRACER`):
  the Fortran helper gains `fs_RegisterAllTracers`,
  `ppser_write_tracer_by_name` / `_by_idx` / `_all`, and a host-side
  `ppser_register_tracer` that binds tracer data to a small built-in
  registry (the directive surface carries only a name/index + stype +
  integer timelevel, never the data — see
  [ADR 0003](dev/adr/0003-tracer-storage.md)). `fs_RegisterAllTracers`
  writes one `/_tracers/<name>` descriptor per registered tracer
  (`type_id`, C-order `dims`, `stype`, `tracer_index`), mirroring
  `/_fields`; the write entry points emit each tracer as an ordinary
  savepoint variable (byte-identical to a `!$SER DATA` field) with the
  integer timelevel as an optional `timelevel` attribute. One snapshot per
  `(savepoint, tracer)`, last-wins (`storage_mapping.md` §4a). The registry
  keeps a pointer to the host's `TARGET` array (not a copy), so a read-mode
  `!$SER TRACER` reads the stored field back into the same array; read mode
  also resolves-and-validates the `/_tracers` descriptors. v1.0 binds
  `real(real64)` tracers (ranks 1–4). A native `tracers` / `tracers-roundtrip`
  (write + Fortran read-back) ctest plus a
  `test_fortran_wire_compat.py` scenario assert the descriptors, per-entry-
  point data placement, the timelevel attribute, and axis-order through the
  Python reference reader.
- k-buffer serialization (Slice C, Phase 2 — `!$SER DATA_KBUFF`):
  `fs_write_kbuff(serializer, savepoint, name, data, k, k_size, mode)` is
  called once per vertical level with the horizontal slice at that level;
  the helper buffers each slice and, on the last level (`k == k_size`),
  assembles the full `(slice_shape…, k_size)` field and writes it through
  the field path, so the on-disk variable is byte-identical to a `!$SER
  DATA` write (`storage_mapping.md` §6, ADR 0003 §5). Read mode is the
  mirror: the stored field is loaded once and each level is copied back into
  the caller's slice (`data` is `intent(inout)`). v1.0 buffers
  `real(real64)` slices of rank 1–3 (fields rank 2–4). A native `kbuff` ctest
  (write + read-back) plus a `test_fortran_wire_compat.py` scenario assert
  the assembled fields against the per-level accumulation.
- Runtime options (Slice C, Phase 3 — `!$SER OPTION`): `fs_Option` exposes
  a single fixed keyword, `verbosity` (ADR 0003 §4) — Fortran cannot accept
  an arbitrary `key=value` dummy, so the preprocessor now rejects any other
  OPTION key with a clear directive error (was: passed through verbatim).
  `fs_Option(verbosity=N)` sets a module-level verbosity knob and records
  the value as the reserved `_preserf_option_verbosity` root attribute so it
  round-trips (`storage_mapping.md` §4b); the `on`/`off` → `1`/`0` mapping is
  unchanged. With this, Slice C (tracers + k-buffer + OPTION) and its
  predecessor ADR (C-0) are complete.
- Full numeric type-coverage matrix (Slice B): the Fortran helper's
  `fs_write_field` / `fs_read_field` overloads now cover every
  `{logical, int32, int64, real32, real64}` × `{0D, 1D, 2D, 3D, 4D}`
  combination (was `real64` 1D/2D/3D only), and read-perturb (the 5-arg
  `fs_read_field`) extends to `real32` alongside `real64`. Logical fields
  land as `NF90_BYTE` 0/1; 0-D (scalar) fields register with a zero-length
  `dims` attribute and a netCDF scalar variable. New 1D-array overloads of
  `fs_add_savepoint_metainfo` / `fs_add_serializer_metainfo` cover
  `logical / int32 / int64 / real32 / real64` (Serialbox
  `MetainfoValue::Array`), stored as native vector attributes whose
  `__preserf_type_id` shadow carries the array TypeID (`TID_ARRAY .or.
  base`). The 50 field overloads, 10 read-perturb overloads, and 10
  `apply_perturb` helpers are generated from `#include` templates:
  `m_preserf.f90` becomes `m_preserf.F90`, compiled with `-cpp` (the
  array-metainfo overloads and their write/validate helpers are
  hand-written, since they do not vary over rank) (see
  [ADR 0004](dev/adr/0004-fortran-cpp-templates.md)). A native
  `type-matrix` ctest scenario round-trips each dtype, a 0-D scalar, a 4-D
  field, real32 perturb, and array metainfo; a `wire-matrix` scenario plus
  a parametrised `test_fortran_wire_compat.py` matrix assert the on-disk
  netCDF type and registry `type_id` for all 25 `(rank, dtype)`
  combinations against `storage_mapping.md` §1. Array **string** metainfo
  (`NC_STRING`) is deferred to Slice B′ with string data fields.
- Backend selector + NCZarr URL targets (Slice E): `ppser_initialize` now
  accepts a `backend` keyword selecting `'netcdf4'` (default, the v0.1
  `.nc` file behaviour) or `'nczarr-v2'`. `preserf_open_serializer`
  constructs the on-disk target per backend — a plain `<dir>/<prefix>.nc`
  path for NetCDF4, or a `file://<dir>/<prefix>.zarr#mode=nczarr,zarr2`
  URL onto a `.zarr` directory store for NCZarr V2 — matching
  `open_url_for` in `tests/_support/storage.py` so a Fortran-written store
  and the Python reader agree on the URL. The same group-per-savepoint
  schema serves both (ADR 0002); the `#mode=` query drives netcdf-c's
  backend dispatch, so the `nf90_create` / `nf90_open` flags are unchanged.
  An unknown `backend` aborts at the `ppser_initialize` boundary. The
  `nczarr-v2` backend builds its store URL by raw concatenation, so it
  requires an absolute `directory` (its `file://` URL has no portable
  relative form) and a `directory` / `prefix` free of URI-significant
  characters (space, `#`, `?`, `%`); a relative directory or an
  un-encodable path aborts with a clear message instead of building a
  malformed `file://…` target that would point at the wrong store. A new
  `backend-nczarr` `tests-fortran/unit/m_preserf` ctest scenario
  round-trips a `real64` field through an NCZarr V2 store; `backend-bad`,
  `backend-nczarr-relpath`, and `backend-nczarr-badchar` negative
  scenarios cover the aborts; and a new `test_fortran_wire_compat.py` case
  decodes a Fortran-written `.zarr` store through the Python reference
  reader. Zarr V3 remains deferred until netcdf-c's NCZarr V3 PR lands.
- Read-perturb implementation (Slice A-2): the 5-arg
  `fs_read_field(..., perturb)` overloads (`real64` 1D/2D/3D) now read the
  stored field and apply symmetric multiplicative noise
  `data*(1 + perturb*(2*r - 1))` (`r ~ U[0,1)` via Fortran intrinsic
  `RANDOM_NUMBER`), matching the original COSMO `serialize` read-perturb
  (`mode=2`) semantics that pp_ser emits as `ppser_zrperturb`. The 5th arg
  carries the scale, so a zero scale is the identity. The previous
  compile-only `error stop` stub (`read_perturb_not_implemented`) is gone.
  A new `perturb-roundtrip` `tests-fortran/unit/m_preserf` ctest scenario
  writes a `real64` field, reads it back with scale `0.1` asserting every
  element stays within `[orig*0.9, orig*1.1]` with non-zero overall
  deviation, and confirms scale `0.0` reads back unperturbed.
- Read-mode create-or-resolve-and-validate: `fs_register_field`,
  `fs_create_savepoint`, and the scalar `fs_add_savepoint_metainfo` /
  `fs_add_serializer_metainfo` overloads now resolve and validate the
  existing store entry when `ppser_get_mode()` is read (1) or read-perturb
  (2) instead of unconditionally creating netCDF objects, so a
  pp_ser-generated read run against a read-only store no longer aborts at
  the first create call. Each directive aborts with a specific message on a
  mismatch (field type_id / dims / per-direction halo; savepoint `name`;
  metainfo value or `__preserf_type_id`). `fs_read_field` re-resolves the
  savepoint group under its own serializer, so an explicit
  `directory_ref` / `prefix_ref` store reads from the reference file rather
  than the primary. New `tests-fortran/unit/m_preserf` ctest scenarios
  cover the read round-trip (including the `sp_000000` → `sp_000001`
  index advance), the explicit-reference read, and negative cases for each
  validation (including read-side `require_variable_xtype` rejection).
- `ppser_initialize` accepts the Serialbox-compatible keywords pp_ser
  passes through from `!$SER INIT`: `singlefile`, `mpi_rank`,
  `rprecision`, `rperturb`, `realtype`, `archive`, `unique_id`.
  `mpi_rank` suffixes the on-disk store name with `_rank<n>`
  (one store per rank); `realtype`/`rprecision` override
  `ppser_realtype`/`ppser_reallength`; `rperturb` threads to
  `ppser_zrperturb` (consumed by read-perturb, Slice A-2). The
  metadata-only `singlefile`/`archive`/`unique_id` keywords are recorded
  on the writable store as the `_preserf_singlefile` / `_preserf_archive`
  / `_preserf_unique_id` root attributes for round-trip fidelity
  (`dev/references/storage_mapping.md` §3.1); `tests/_support/storage.py`
  reads them back onto `SerialboxDump`. Completes Slice D Phase 3.
- End-to-end pipeline test (Slice D Phase 4): `tests-fortran/e2e/`
  carries a `!$SER`-annotated fixture that CMake expands through the
  `preserf` CLI, compiles against the helper, and runs;
  `tests/integration_tests/test_preprocessor_e2e.py` reads the resulting
  store back and asserts the field, savepoint, metainfo, data, and the
  Phase 3 init attrs all round-trip. Runs natively under
  `pixi run test-fortran` and is gated by `PRESERF_REQUIRE_FORTRAN=1`.
- `src/preserf/preprocessor.py`: typed, two-pass reimplementation of
  `pp_ser.py` expanding every `!$SER` directive ([#6](https://github.com/grAItools/preserf/pull/6)).
- `src/preserf/cli.py`: `preserf` CLI with single-file, output-dir, and
  recursive modes ([#6](https://github.com/grAItools/preserf/pull/6)).
- `src/preserf/errors.py`: `DirectiveError` carries file/line context
  ([#6](https://github.com/grAItools/preserf/pull/6)).
- `.github/workflows/ci.yml`: Fortran CI gate — builds the helper,
  runs ctest, then runs `pixi run verify` with
  `PRESERF_REQUIRE_FORTRAN=1` so a broken Fortran build cannot pass by
  silently skipping the wire-compat test. Closes roadmap Slice F
  ([#14](https://github.com/grAItools/preserf/pull/14), [#15](https://github.com/grAItools/preserf/pull/15)).
- `.devcontainer/`: pixi-based dev container ([#10](https://github.com/grAItools/preserf/pull/10), [#12](https://github.com/grAItools/preserf/pull/12)).
- `tests/unit_tests/test_storage_read_validation.py`: a
  `test_read_dump_rejects_*` family pinning every validation branch in the
  test-support reader `tests/_support/storage.py` `read_dump()` — the trusted
  oracle the round-trip and wire-compat tests ride on. Each test builds a valid
  store with the shared `_make_dump`/`write_dump` helpers, corrupts one
  invariant (bad/missing schema version, missing `/_fields` or `/savepoints`
  group, odd-length/duplicate/inconsistent/non-dense field ids, savepoint
  variable absent from both registries), and asserts the branch-specific
  failure. Runs in the fast pytest selection ([#77](https://github.com/grAItools/preserf/issues/77)).

- Issue-driven change lifecycle (`dev/conventions.md`, `docs/README.md`,
  ADR 0012): GitHub issues are the user entry point for bug reports and
  feature requests; a human acceptance gate (`triage/accepted`) links
  each accepted issue to a named OpenSpec change (bidirectional comment
  on the issue thread), and the issue closes automatically when the
  implementing change merges (`Closes #N`). Accepted issues blocked on
  an external enabler carry `blocked/deferred` instead of living as
  open ADR-carrying PRs. The section lives in the conventions guide
  (`dev/style.md` renamed to `dev/conventions.md`); bug and feature
  issue templates are added under `.github/ISSUE_TEMPLATE/`.

### Changed

- `preserf` CLI (intentional break): more than one input file with neither
  `--output` nor `--output-dir` now fails with a usage error before
  preprocessing anything instead of silently concatenating to stdout — the
  concatenation duplicated each file's `#define ACC_PREFIX` header; pass an
  explicit destination.

- Documentation is now split by audience: the former `docs/` tree (style, testing, `adr/`, `references/`) moved to `dev/` for contributor/agent-facing
  development documentation, and `docs/` is reserved for user documentation
  (currently a `README.md` stating the folder's purpose); every reference
  across `AGENTS.md`, `README.md`, `openspec/`, source docstrings, tests, and
  the changelog was updated to the new paths. The stale
  `.github/copilot-instructions.md` (Copilot harness config, superseded by
  the OpenSpec migration) is removed.
- The per-harness OpenSpec skill copies are deduplicated: `.agents/skills/`
  is now the single canonical copy and `.claude/skills/`, `.opencode/skills/`,
  and `.omp/skills/` hold symlinks into it (`pixi run agent-config` restores
  the layout after `openspec init`/`openspec update`; `verify` checks it),
  per-harness command files remain generated `openspec` output, and `CLAUDE.md`
  returns as an `@AGENTS.md` pointer (ADR 0011).
- Replaced the in-repo coding harness (`.agents/` four-phase loop, per-tool
  wiring, comment-driven agent workflows, grumpy-reviewer, legacy
  `specs/` planning tree) with the lightweight OpenSpec spec-driven
  framework: living capability specs under `openspec/specs/`, project
  context and workflow rules in `openspec/config.yaml`, and propose → apply
  → archive as the change loop, installed for Claude Code, OpenCode, Codex,
  and OMP (ADR 0010). `docs/architecture.md` and `docs/tool-bootstrap.md`
  were distilled into the OpenSpec layer and `AGENTS.md`; CI gained an
  `openspec validate --all --strict` job.
- The native Fortran ctest tree moved from the repo-root `tests-fortran/`
  directory into `tests/fortran/`, so all tests now live under a single
  top-level `tests/` home while staying cleanly separated from the Python
  (pytest) suite by language subfolder. The CMake entry point is now
  `cmake -S tests/fortran` (build output unchanged at `build/preserf-fortran`,
  so `pixi run build-fortran` / `test-fortran` / `verify` are unaffected).
- Stripped review/release-process prose from code comments and docstrings
  across the Fortran helper (`src/preserf/fortran/`) and the test suite:
  internal `Slice X` / `Phase N` slice labels and `v0.x` / `v1.0` release-scope
  notes are removed, keeping the durable references they sat beside (e.g.
  `(Slice C / ADR 0003 §4a)` -> `(ADR 0003 §4a)`) and restating version-bound
  behaviour as current fact. No runtime or wire-format change.
- The installed Fortran-runtime CMake package-version file
  (`preserf_fortranConfigVersion.cmake`) now declares
  `COMPATIBILITY SameMinorVersion` instead of `SameMajorVersion`. The helper
  is pre-1.0 (major `0`), where a SemVer minor bump (`0.2` -> `0.3`) may carry
  breaking changes, so the previous major-only match wrongly advertised every
  `0.x` install as compatible with any other. `SameMinorVersion` requires both
  major and minor to agree, so `find_package(preserf_fortran 0.2)` resolves a
  `0.2.x` install but not a `0.3.x` one (and, as always, the requested version
  must not exceed the install); the choice is documented inline to be
  revisited at `1.0` ([#85](https://github.com/grAItools/preserf/issues/85)).
- Test-suite polish (no behaviour change): the subprocess-driving wire-compat
  integration tests now share a single `run_scenario()` helper (run + assert
  exit 0 + OK marker) instead of repeating the same `subprocess.run` /
  returncode / marker block; the `m_preserf` ctest scenarios each get their own
  isolated `test-output/<scenario>` subdirectory (registered through a
  `preserf_scenario_test()` CMake helper) so `ctest -j` is race-free regardless
  of per-scenario store prefixes; and `tests/unit_tests/test_cli.py` now
  exercises every CLI flag end-to-end through the typer plumbing (`--module` /
  `--no-prefix` / `--acc-if` / `--sp-as-var` / `--ifdef` / `--real`, asserting
  the effect in the generated output) plus a directory-without-`--recursive`
  error path and a non-Fortran-extension `_collect` case
  ([#84](https://github.com/grAItools/preserf/issues/84)).
- Fortran runtime maintainability cleanup (no behaviour change on the
  happy path): all `error stop` diagnostics now write to `error_unit`
  (`iso_fortran_env`) instead of stdout, so batch/HPC runs no longer lose
  or misorder them against buffered model output; the unused public
  `preserf_check_nf` (superseded by `preserf_check_nf_with_msg`) was
  removed; the three different unused-argument suppression idioms were
  unified on `if (.false.) <discard> = <var>`; and the backend-resolution
  rationale was consolidated to `ppser_resolve_backend` /
  `resolve_abs_dir` with the duplicated blocks reduced to references. The
  README gained a "Platform assumptions" note (POSIX `mkdir -p`, libc
  `getcwd`) ([#82](https://github.com/grAItools/preserf/issues/82)).
- Single source of truth for the project version
  ([#79](https://github.com/grAItools/preserf/issues/79)): `pyproject.toml`
  now declares `dynamic = ["version"]` and a `[tool.hatch.version]` source that
  reads `__version__` from `src/preserf/__init__.py`, so the wheel metadata and
  `importlib.metadata.version("preserf")` derive from that one literal. The CLI
  `--version` flag and `preserf.__version__` already shared it; `test_cli.py`
  now asserts `preserf.__version__ == metadata.version("preserf")` and uses
  `__version__` for the `--version` check instead of a hard-coded literal.
  `__version__` is bumped to `0.2.0.dev0` (PEP 440 form of the `0.2.0-dev`
  post-v0.1.0 main tracks), so `preserf --version` no longer understates the
  shipped surface as `0.1.0`. The Fortran runtime version
  (`src/preserf/fortran/CMakeLists.txt` `project(... VERSION ...)`) is bumped
  to `0.2.0` and stays tracked separately, with a note explaining why: that
  tree is a standalone CMake project built with no Python in scope, so it
  cannot read the Python version at configure time; bump the two in lockstep
  on release.
- CI now runs the `consumer`-marked external-consumer / `find_package`
  tests as a dedicated step with `PRESERF_REQUIRE_FORTRAN=1`, and the
  `test-consumer` pixi task sets the same env var, so the install /
  discovery integration tests can no longer pass by silently skipping
  (they previously ran in no automated gate).
- The Fortran helper sources moved from `src/preserf-fortran/` to
  `src/preserf/fortran/` (no API or behaviour change; updated CMake
  `add_subdirectory` paths, `pixi` fprettify paths, and docs).
- The `/_fields/<name>` registry-entry layout (`def_var` NF90_INT carrier
  → `type_id` att → `dims` att → non-zero halos → scalar `put_var`,
  storage_mapping.md §1) now lives in a single private helper
  `write_field_registry_entry`. Both explicit registration
  (`fs_register_field`) and first-write auto-registration
  (`autoregister_field`) emit through it, so the shared registry-entry
  layout cannot drift between the two paths. Auto-registration records
  zero halos (omitted on disk), so its bytes match an explicit zero-halo
  registration. Pure refactor; on-disk bytes unchanged
  (verified by the existing `test_fortran_wire_compat.py` suite)
  ([#57](https://github.com/grAItools/preserf/issues/57)).
- `ppser_initialize` now validates the `realtype` keyword at the init
  boundary, mirroring the existing `backend` allowlist check. An
  unrecognised name (e.g. the typo `'flaot'`) aborts in `ppser_initialize`
  with a clear, `!$SER INIT`-attributable message naming the bad value and
  listing the recognised names (`float` / `single` / `double` / `real`,
  case-insensitive) — before any field is registered — rather than being
  stored verbatim and blowing up much later inside `type_id_from_datatype`
  when `fs_register_field` runs. The four recognised names continue to set
  `ppser_realtype` / `ppser_reallength` consistently. Covered by the
  `realtype-bad` / `realtype-valid` ctest scenarios (#56).
- Test layout reorganized into `tests/unit_tests/`,
  `tests/integration_tests/`, and `tests-fortran/unit/m_preserf/`
  ([#17](https://github.com/grAItools/preserf/pull/17)).
- Build harness consolidated onto pixi tasks; legacy
  Makefile/scripts removed ([#13](https://github.com/grAItools/preserf/pull/13)).
- Agent harness scaffolded via the
  `grAItools/harness-copier-template` ([#8](https://github.com/grAItools/preserf/pull/8), [#9](https://github.com/grAItools/preserf/pull/9)).
- Agent harness synced to template `ea70ca1` → `42e06b6`: adds the
  role-based subagents (`product-owner`, `architect`, `developer`,
  `reviewer`), the `/build` command, and `docs/tool-bootstrap.md`;
  adopts Conventional Commits (`commit_convention`) with squash-merge
  PR titles, documented in [`dev/conventions.md`](dev/conventions.md#commit-messages).
- `pyproject.toml` deselects the `packaging`-marked wheel/sdist
  construction tests from the default pytest run
  (`-m 'not consumer and not packaging'`, mirroring `consumer`);
  `pixi run test-packaging` re-selects them and is wired into `verify`
  and `test-all` so the artifact builds stay gated end to end.
- `preserf` CLI: non-UTF-8 input bytes — and an undecodable
  `--ignore-identical` comparison target — now fail with a one-line
  `preserf:` diagnostic naming the offending file instead of an
  unhandled traceback.
- `tests/unit_tests/test_cli.py`: parametrized boundary tests pin the
  defined outcomes for empty, CRLF-terminated, and non-UTF-8 input
  files (line-structure preservation included).
- `dev/testing.md` and the wire-compat docstring: stale sub-second
  fast-loop claims corrected to the measured numbers.
- Documented the Fortran runtime's serial-only (not thread-safe)
  constraint: the `save`d module-level serializer / savepoint / registry
  state and the shared `RANDOM_NUMBER` perturb state are mutated without
  synchronization, so `!$SER` directives must run from serial regions only
  (or be guarded with `!$omp critical` / `!$omp master`). Stated in
  `src/preserf/fortran/README.md` and the `m_preserf` / `utils_preserf`
  module headers, with the OpenMP-scope decision recorded in
  [ADR 0005](dev/adr/0005-serialization-runtime-is-serial-only.md)
  ([#73](https://github.com/grAItools/preserf/issues/73)).
- Reconciled the docs with the shipped surface after a code review found
  several froze at the v0.1 feature set: `docs/architecture.md` (both
  storage backends described as wired up, `PRESERF_BACKEND` noted,
  `fortran_dist.py` + CMake helper added to the module map), the Fortran
  `README.md` (full type matrix / k-buffer / tracer / `fs_Option` surface
  instead of "v0.1 subset / out of scope"), the `m_preserf` and
  `utils_ppser` module headers, `specs/README.md` (distribution feature
  marked shipped), and `dev/testing.md` (corrected file counts and
  task list). Added `vendor/README.md` noting `pp_ser.py` is GPL
  reference-only and excluded from the distribution. Collapsed the
  duplicate `[Unreleased]` / `[0.2.0-dev]` changelog headers and fixed
  the broken compare link ([#69](https://github.com/grAItools/preserf/issues/69),
  [#85](https://github.com/grAItools/preserf/issues/85)).

### Removed

- The `@repo-agent` mention-triggered GitHub-App agent infrastructure
  (`.github/actions/agent-runtime/`, `.github/workflows/repo-agent*.yml`,
  `docs/agent-workflows.md`) — superseded by the opencode-backed slash-command
  framework above. See
  [ADR 0009](dev/adr/0009-slash-commands-over-opencode-integration.md).

### Fixed

- `examples/laplacian/make/Makefile`: `make PREFIX=…` links again under GNU
  make 4.4 and later in a conda/pixi environment; `PREFIX` no longer reaches
  `pkg-config`, which had left the netcdf link flags empty.
- `src/preserf/fortran` (runtime): both private `require_fits_int32`
  guards now check both bounds, so a below-the-lower-bound value (for
  example a `fs_Option` verbosity of −2⁴⁰ under a 64-bit default-integer
  build) aborts with the shared guard's message instead of silently
  wrapping onto the wire attribute; the k-buffer read path consults the
  `/_fields` registry before loading (mirroring the field read path), so
  a store whose registry and variable disagree is rejected loudly on
  both read paths; and `fs_write_field` on a read-only serializer aborts
  with the friendly lifecycle message instead of a raw netCDF permission
  error.

- `preserf` CLI: operating-system errors raised while collecting input
  files (an unreadable directory during a `--recursive` walk) now surface as
  the one-line `preserf:` diagnostic with exit 1 instead of an unhandled
  traceback, and an explicitly named file argument with a non-Fortran
  suffix warns on stderr while still preprocessing.

- `!$SER TRACER` expansions now import the `ppser_write_tracer_*` routines
  from the serialization module (`m_serialize`) instead of `utils_ppser`,
  which only re-exports `utils_preserf` — the generated Fortran previously
  did not compile against the bundled runtime.
- `src/preserf/preprocessor.py`: the standalone-subprogram lookahead now
  consumes only `&`-prefixed lines and lands the injected `USE` block after
  the completed header, so comments or blank lines between the continuation
  lines no longer drop the continuation or displace the `USE` block into the
  middle of the signature (or past `implicit none`).
- `src/preserf/preprocessor.py`: `INTENT(IN)` stripping is attribute-order
  independent and quote/depth-aware — `integer, intent(in), dimension(:) ::`
  and `dimension(lbound(a,1):)` colons strip exactly as the reverse order,
  and a quoted `!` (e.g. `len("!")`) no longer breaks the gate.
- `src/preserf/preprocessor.py`: directive recognition precedes intent
  scanning, so a trailing comment mentioning `intent(in) :: <field>` no
  longer wraps a `!$SER DATA` directive in a spurious `#ifdef`/`#else`
  block, and computed (write-only) `DATA` values are exempt from
  intent-removal recording so their declarations are left untouched.
- `INTENT(IN)` stripping for read-mode fields now matches declarations
  case-insensitively (a directive value `x` and a declaration of `X` name
  the same Fortran entity) and tolerates whitespace inside the qualifier
  (`intent ( in )`).
- A directive body that tokenizes to nothing (e.g. `!$SER '` with an
  unterminated quote) now raises a contextual `DirectiveError` instead of
  crashing with an `IndexError`.
- `.agents/scripts/link-agent-skills.sh` now prunes and reports dangling
  symlinks (the trailing-slash glob previously skipped exactly those), does
  not create target directories in check mode, and safely converts
  regenerated skill directories back to symlinks when they differ from the
  canonical copy only in the generator-controlled per-harness invocation
  spellings (Claude `/opsx:<cmd>`, Codex `$openspec-<skill> (Codex) or
  /openspec-<skill> (other agents)`, OpenCode/OMP `/opsx-<cmd>`) or not at
  all — refusing, never deleting, copies with genuine edits — so the
  documented `openspec update` → `pixi run agent-config` workflow works when
  new workflows are enabled; behavioral coverage added in
  `tests/unit_tests/test_agent_config_script.py`, including fixtures
  generated by driving the real openspec CLI per harness for the
  `verify` and `onboard` workflows.
- The Fortran runtime README's relative links now resolve from
  `src/preserf/fortran/` (they were one or two levels short), and stale
  `docs/` paths in Fortran/CMake source comments now point at `dev/`.
- `.github/workflows/cmd-agent.yml` no longer requires PR context: `/agent`
  now also runs on plain-issue comments (the caller kept the PR-scoped guard
  from the template it was copied from, so every `/agent` on an issue was
  silently skipped). `docs/opencode-commands.md` now documents both commands
  (`/agent`, `/review`) with their scopes and is synced with the engine's
  current `MODEL_MAP` (`^kimi`/`^glm`/`^glm4` literals plus variable-driven
  tiers).
- The opencode command workflows were hardened after review:
  `.github/workflows/opencode.yml` now gates its privileged run behind trusted
  author associations and a `/oc`/`/opencode` trigger that fires only when the
  token is followed by a space or ends the comment (previously a bare
  `contains()` let any commenter start a secrets-bearing run via a substring
  like `/ocaml`), grants `contents: read` so `actions/checkout` can read the
  repo, pins `actions/checkout` to `v6.0.3` (matching the other workflows), uses
  a consistent step indentation, and resolves its model via a valid `vars.*`
  reference with a fallback instead of the non-existent `variables` context. `.github/workflows/opencode-cmd-engine.yml` restores
  `|| 'model'` fallbacks (to providers declared in `opencode.json`) so a
  tokenless comment still resolves a `default` model when the repository
  variables are unset, and `.github/workflows/cmd-agent.yml` drops to
  `contents: read` (matching what the engine needs) and fixes a copy-paste
  comment that still described `/agent` as `/review`.
- `.opencode/opencode.jsonc` allow-listed `make *` despite this project using
  `pixi` as its build tool (and the adjacent comment claiming parity with
  `.claude/settings.json`, which allows `pixi:*`); the allow-list now grants
  `pixi *` so OpenCode can run build/verify tasks without a permission prompt.
- The Serialbox reference reader/writer (`tests/_support/serialbox.py`)
  decoded multi-dimensional fields in the wrong element order: Serialbox's
  `BinaryArchive` lays array payloads out in **column-major (Fortran) order**
  while `MetaData`'s `dims` lists extents in declaration order, so reshaping
  the raw `.dat` blob in C-order transposed rank >= 2 fields. Rank 0/1
  coincide, so the symmetric self-round-trip never noticed. Both the read
  reshape and the write `tobytes` now use `order="F"`, verified both ways
  against a real `serialbox4py` dump ([#68](https://github.com/grAItools/preserf/issues/68)).
- `!$SER DATA` values with arithmetic _inside subscripts_ (e.g.
  `x=arr(i-1)`, `arr(i+1)`, `arr(2*i)`, `a(i)%b(j-1)`) are no longer
  misclassified as computed (write-only) and silently dropped on read.
  The "computed" detection now strips balanced `(...)` spans before
  scanning, so only top-level arithmetic or a top-level `merge` intrinsic
  marks a value as write-only; genuine expressions (`a*b`, `a+1`,
  `merge(a,b,c)`) remain write-only as before
  ([#76](https://github.com/grAItools/preserf/issues/76)).
- Wire / validation correctness nits in the Fortran helper
  ([#81](https://github.com/grAItools/preserf/issues/81)):
  - The three remaining unguarded `int(...)→int32` casts at the netCDF wire
    (`unique_id` in `utils_preserf`, `verbosity` in `fs_Option`, tracer
    `timelevel` in `preserf_tracer_io.inc`) now route through a
    `require_fits_int32` guard that `error stop`s with the offending value
    named, instead of silently wrapping under `-fdefault-integer-8` (the
    `dev/conventions.md` anti-pattern; matches the existing guard on dim / halo
    sizes). `utils_preserf` grows its own `require_fits_int32` (mirroring the
    `m_preserf` one) since the cast there lives in a different module.
  - Read-mode metainfo validation no longer aborts a perfect round-trip of a
    NaN float value. Plain `/=` flagged a mismatch because `NaN /= NaN` by
    IEEE rules; scalar and array `real32` / `real64` comparisons now treat
    two NaNs as equal (`ieee_is_nan`), honouring the documented
    "an unmodified round-trip always matches" contract. Covered by the
    `nan-metainfo-roundtrip` Fortran scenario.
  - Read-mode string validation (savepoint `name`, string metainfo) now
    compares length-then-bytes so trailing blanks are significant, matching
    the storage contract rather than blank-padding via Fortran `/=`. Note:
    the netCDF `NC_CHAR` attribute encoding the writer uses stores
    `nelems = len_trim`, so it physically cannot carry a trailing blank — the
    distinction never arises through the normal write path and the change is a
    defensive hardening (and protection against non-conforming external
    stores); it is therefore not exercised by a dedicated test.
  - TRACER and KBUFF reads now resolve against the reference serializer
    (`ppser_serializer_ref`) in read / read-perturb mode, matching the DATA
    read path. Previously, with an explicit `directory_ref` / `prefix_ref`,
    DATA reads came from the reference store while TRACER / KBUFF reads came
    from the primary — an inconsistency. A new `explicit-ref-tracer-kbuff`
    scenario covers DATA, TRACER, and KBUFF reads consistently against an
    explicit reference store (the primary holds deliberately wrong values).
    Consistent with the read path added in
    [#70](https://github.com/grAItools/preserf/issues/70).
- Preprocessor / CLI robustness nits ([#83](https://github.com/grAItools/preserf/issues/83)):
  - `_declared_names` now splits a declaration fragment on top-level commas
    via a bracket-depth scanner, so a nested dimension expression
    (`a(b(1,2)), c`) is no longer split at its inner commas when stripping
    `INTENT(IN)` from a field read back by `!$SER DATA`.
  - `_track_intentin` records a DATA value's base name by dropping only from
    the first subscript (`a(i)%b(j)` → `a`); the previous greedy `(.+)`
    removal mangled derived-type component references.
  - The CLI now rejects `--output` together with `--output-dir` with a clear
    "mutually exclusive" error instead of silently letting `--output` win.
  - `.f95`, `.f08`, `.f77`, and `.for` are now recognised as Fortran source
    during recursive directory expansion (was: `.f90 .f .f03 .inc .incf`
    only), so those files are no longer skipped.
  - `!$SER MODE` resolves its argument case-insensitively, so `WRITE`,
    `Read`, `cpu`, and `GPU` all map to their numeric mode consistently.
- Tracer and k-buffer reads now apply the same on-disk variable validation
  the field read path already enforced: before `nf90_get_var`, the stored
  variable's `xtype`, rank, and per-axis lengths are checked against what the
  reader expects, so a store mutated by a third-party tool aborts with a clear
  `Registry / variable mismatch` message instead of letting netCDF silently
  coerce a wrong dtype or sub-sample a larger on-disk extent. The three read
  paths (field, tracer, k-buffer) now share one `require_variable_layout`
  helper so they cannot drift again; `require_variable_xtype` delegates to it
  after reversing its C-order registry dims. Negative ctests
  (`preserf_fortran_tracer_read_bad_xtype`, `preserf_fortran_kbuff_read_bad_xtype`)
  hand each read path a store whose savepoint variable is `FLOAT32` while its
  descriptor/registry records `FLOAT64` and assert the abort; a further
  `preserf_fortran_kbuff_read_bad_extent` test keeps the dtype correct but
  makes the on-disk variable strictly larger than the registry shape, covering
  the second failure mode (silent sub-sampling of a larger extent) named in
  the issue ([#70](https://github.com/grAItools/preserf/issues/70)).
- `fs_RegisterAllTracers` (the `!$SER REGISTERTRACERS` directive) is now
  idempotent in write mode, matching `fs_register_field`. A second
  registration — e.g. the directive re-run each iteration of a timestep loop
  — no longer aborts with a raw netCDF error (`NC_ENAMEINUSE`) on a duplicate
  `def_var`: each existing `/_tracers/<name>` descriptor is validated against
  the registered tracer (type_id, C-order dims, stype, tracer_index) and the
  redefinition is skipped, while a conflicting descriptor aborts with a clear
  `re-registered tracer` message
  ([#71](https://github.com/grAItools/preserf/issues/71)).
- Non-GNU Fortran compilers no longer silently get **no** required build
  flags. The preprocessing (`-cpp`) and F2008 standards flags were gated
  behind `if(CMAKE_Fortran_COMPILER_ID STREQUAL "GNU")` in the runtime
  library build (`src/preserf/fortran/CMakeLists.txt`) and the shipped
  consumer helper (`cmake/PreserfFortran.cmake`), so under Intel
  (`ifort`/`ifx`) or NVHPC (`nvfortran`) the C preprocessor was never enabled
  — `m_preserf.F90`'s `#include` overload templates and the generated
  `#ifdef SERIALIZE` guards went unexpanded, producing a silently
  misconfigured build. A new single-source-of-truth CMake module
  (`cmake/PreserfFortranFlags.cmake`, shipped in the wheel) resolves the
  per-compiler preprocessing / standards / warning flags for GNU,
  Intel/IntelLLVM and NVHPC/PGI, and `FATAL_ERROR`s on any other compiler so
  there is no longer a no-flag path; the library build, the consumer helper,
  and the native test target all route through it
  ([#78](https://github.com/grAItools/preserf/issues/78)). A non-GNU CI
  runner lane (Intel oneAPI / NVIDIA HPC SDK) is deferred — the available CI
  cannot provide or validate those toolchains.
- K-buffer size and offset arithmetic no longer overflows default-kind
  integers for ICON-scale fields (issue #72). The whole-field buffer count
  (`slice_size * k_size`) and the per-level offsets (`(k-1) * slice_size`) in
  `fs_write_kbuff` / `kbuff_accumulate` were evaluated in default (32-bit)
  integer, so a field with more than ~2^31 elements (e.g. a 17 GB `real64`
  field, ~2.1e9 elements) would silently wrap and under-allocate or
  mis-index the buffer. The operands are now promoted to `integer(int64)`
  before multiplying, the buffer is allocated and indexed with `int64`
  bounds, and a guard `error stop`s naming the field if even the `int64`
  product would overflow — the wire-boundary integer pattern from
  `dev/conventions.md`. A `kbuff-offset` Fortran regression test pins the
  column-major layout the int64 offsets must preserve across many levels.
- Subprogram-header detection no longer fires on identifiers that merely begin
  with `function`/`subroutine` (e.g. `functional_x = 1`), and now recognises
  typed and attribute-prefixed function headers (`pure function`,
  `elemental function`, `integer function`, `real(real64) function`, ...). The
  detection regex gained a trailing word boundary and accepts attribute
  (`pure`/`elemental`/`recursive`/`impure`/`non_recursive`) and type-spec
  prefixes before the keyword, so the injected `USE` block lands on the right
  lines and the contained serialization calls compile; `end function`/`end
  subroutine` and `module procedure` are still excluded
  ([#75](https://github.com/grAItools/preserf/issues/75)).
- The preprocessor no longer hard-errors at EOF when a `MODULE`/`PROGRAM`
  unit is closed with a bare `END` (legal Fortran) instead of `END MODULE`
  / `END PROGRAM`. The scope tracker now recognises `END` as closing the
  current open unit, so such a file preprocesses successfully rather than
  raising "Unterminated module or program unit encountered". A bare `END`
  outside an open unit (e.g. closing a subroutine) is still ignored
  ([#74](https://github.com/grAItools/preserf/issues/74)).
- `ppser_initialize` called twice in one process without an intervening
  `ppser_finalize` (e.g. ICON-style multi-domain runs that re-init per
  domain) now auto-closes the previous session instead of leaking its open
  netCDF handle and abandoning its store. Auto-close flushes the previous
  store's `_preserf_savepoint_count` (so the store no longer silently
  advertises `0` savepoints to the reader contract) and releases the file
  handle. The module-level `ppser_savepoint` is also reset to its empty
  sentinel on every init, matching `ppser_finalize`, so a stale savepoint
  carrying the previous serializer's `owner_ncid` can no longer defeat
  `require_savepoint_owner` and pass a dangling group id into
  `nf90_put_var` ([#67](https://github.com/grAItools/preserf/issues/67)).
- `fs_register_field` no longer aborts with a raw netCDF error when a field
  is registered more than once or on a read-only handle. Re-registering a
  field (a `!$SER REGISTER` in a per-timestep loop, or a field already
  auto-registered by a first `!$SER DATA` write) is now idempotent: the
  existing `/_fields/<name>` entry is validated against the new arguments
  and skipped, matching Serialbox, and a mismatch (including a halo a
  REGISTER skipped while serialization was OFF failed to record) aborts
  with a clear `re-registered field` message instead of crashing on a
  duplicate `def_var` (`NC_ENAMEINUSE`). A REGISTER that reaches the create
  path on a read-only handle (global write mode but a read-opened
  serializer) now aborts with a clear `opened read-only` message rather
  than a low-level `def_var` failure — the explicit-registration
  counterpart of the auto-register gate added in
  [#59](https://github.com/grAItools/preserf/pull/59)
  ([#57](https://github.com/grAItools/preserf/issues/57)).
- Auto-registration of a zero-size array (a `0` runtime extent) now aborts
  with a clear message instead of writing a malformed `/_fields/<name>`
  entry: the explicit REGISTER tuple cannot express such a shape, and a `0`
  extent reaching `nf90_def_dim` is read by netCDF as `NF90_UNLIMITED`,
  silently creating an unlimited dimension
  ([#57](https://github.com/grAItools/preserf/issues/57)).
- `resolve_abs_dir` (the relative-directory → absolute-path helper used by
  the `nczarr-v2` backend) no longer corrupts the resolved CWD under
  **nvfortran**. The `getcwd` copy loop appended the `char()` _function
  result_ straight onto a deferred-length allocatable string
  (`cwd = cwd//char(...)`); nvfortran (nvhpc — the production ICON compiler
  on CSCS) miscompiles this, treating the function result as having a bogus
  length and padding each character with ~98 spaces, so the resolved CWD
  became garbage and `nczarr-v2` with a relative `directory` failed. No
  nvfortran flag fixes it; staging the converted character through an
  explicit `character(len=1)` temporary before concatenation sidesteps the
  codegen bug. gfortran was unaffected. A new `resolve-relpath` ctest
  scenario locks in the byte-exact `<CWD>/<reldir>` resolution so a future
  regression (corrupted length / stray padding) fails the gate
  ([#63](https://github.com/grAItools/preserf/issues/63)).
- Line-continuation detection for `!$SER` directives is now comment-aware: a
  `&` that appears inside a **trailing inline comment** (e.g.
  `!$SER DATA vn=vn ! foo &`) is no longer mistaken for a line continuation,
  so the comment is dropped and the following source line is not swallowed
  into the directive. Genuine continuations (a `&` outside any comment) are
  unaffected. This reuses the quote-aware comment stripper to drop the
  trailing comment before checking for the `&` marker
  ([#55](https://github.com/grAItools/preserf/issues/55)).
- The `nczarr-v2` backend now resolves a **relative** `directory` (e.g.
  `./ser_data`) to an absolute path against the process CWD (via POSIX
  `getcwd`) before building its `file://...#mode=nczarr,zarr2` URL, instead
  of aborting. NetCDF4 (and Serialbox) already accept relative directories,
  so this makes `nczarr-v2` a drop-in for the same inputs; an absolute
  `directory` is unchanged, and a genuinely un-resolvable path still aborts
  with a clear message. The `backend-nczarr-relpath` ctest now round-trips a
  field through a relative directory
  ([#49](https://github.com/grAItools/preserf/issues/49)).
- `fs_write_field` now **auto-registers** a field on its first write when it
  is not already present under `/_fields/`, inferring the `type_id` from the
  Fortran overload and the C-order `dims` from the runtime array shape (no
  halos). This matches Serialbox, whose `fs_write_field` registers a field on
  first write, so pp_ser `!$SER DATA` / `!$SER ACCDATA` call sites — which
  never emit `!$SER REGISTER` — write without an explicit registration
  instead of aborting with "write on unregistered field". A read of an
  unregistered field still aborts (there is nothing to read). A new
  `autoregister` ctest scenario writes representative dtypes / ranks with no
  prior `fs_register_field` and round-trips them back, and a
  `test_fortran_wire_compat.py` scenario asserts the inferred registry
  entries decode through the Python reference reader
  ([#43](https://github.com/grAItools/preserf/issues/43)).
- First-write auto-registration (above) is now gated on the serializer
  handle's own **writability** (`s%writable`), not merely on the
  `op == 'write'` code path. A direct `fs_write_field` against a serializer
  opened in **read** mode on a field that was never registered now aborts
  with the clear
  `write on unregistered field "..."; call fs_register_field first` message
  again, instead of a raw low-level netCDF `def_var` error from
  auto-registration attempting an `nf90_def_var` on the read-only handle.
  `s%writable` is the authoritative per-handle test of whether
  `nf90_def_var` can succeed; the global `ppser_get_mode()` is DATA-mode
  state, not this handle's writability, so it is deliberately _not_ part of
  the gate — a writable handle still auto-registers a first write
  regardless of the global mode (issue #43 parity). Generated code never
  reaches the read-mode case (pp_ser's mode `SELECT` gates DATA blocks); it
  is reachable only via direct API use. New `write-readmode-unregistered`,
  `write-readhandle-mode0-unregistered`, and
  `write-writable-mode1-autoregister` ctest scenarios cover it
  ([#58](https://github.com/grAItools/preserf/issues/58)).
- `ppser_initialize` now creates the output `directory` (`mkdir -p`
  semantics) before `nf90_create` on the write path, restoring drop-in
  compatibility with Serialbox: its serializer creation made the output
  directory, so real `!$SER INIT directory='...'` call sites (e.g. ICON)
  and the runscripts that drive them never `mkdir` it. Previously a fresh
  run aborted inside `nf90_create` with netCDF's generic "Permission
  denied" (the real cause being the missing parent directory). The mkdir
  is portable (`EXECUTE_COMMAND_LINE` with `mkdir -p`), idempotent over an
  existing store, and shell-injection-safe; read-mode opens are unaffected
  (the store must already exist). A new `init-mkdir` ctest scenario writes
  into a fresh nested subdirectory and asserts the store is created
  ([#42](https://github.com/grAItools/preserf/issues/42)).
- `ppser_initialize`'s `mode` argument is now **optional**, restoring
  drop-in compatibility with pp_ser / Serialbox `!$SER INIT` call sites,
  which never pass `mode` (Serialbox selects it separately via `!$SER MODE`
  → `ppser_set_mode`). When `mode` is omitted, the open mode is derived
  from the current runtime mode state: `1` (read) / `2` (read-perturb) open
  read-only, `0` (write, the default when no mode was set) creates the
  store; the omitted-mode path no longer overwrites the runtime mode, so a
  prior read-perturb (`2`) survives. A new `init-default-mode` ctest
  scenario covers all three paths
  ([#32](https://github.com/grAItools/preserf/issues/32)).
- `require_fits_int32` guard in `active_dims_c_order` / `put_halo_attr`
  closes a latent truncation on very large dim sizes / halo extents
  ([#16](https://github.com/grAItools/preserf/pull/16)).

## [0.1.0] — 2026-05

Initial usable preview: storage mapping decision + minimal Fortran helper
that pp_ser-generated source can link against in write mode for the most
common shapes.

### Added

- Storage mapping ADR and reference: Serialbox data model mapped onto
  NetCDF4 and Zarr V2 via NCZarr, with `tests/_support/storage.py` and
  `tests/_support/serialbox.py` reference readers and a Python
  round-trip test ([#3](https://github.com/grAItools/preserf/pull/3)).
- Minimal Fortran helper (`src/preserf-fortran/`):
  - `utils_preserf.f90` — lifecycle (`ppser_initialize`,
    `ppser_finalize`, `ppser_set_mode`, `ppser_get_mode`) plus the
    module-level state pp_ser-emitted code uses (`ppser_serializer`,
    `ppser_serializer_ref`, `ppser_savepoint`, `ppser_intlength`,
    `ppser_reallength`, `ppser_realtype`, `ppser_zrperturb`).
  - `m_preserf.f90` — `fs_register_field`, `fs_create_savepoint`,
    scalar `fs_add_savepoint_metainfo` / `fs_add_serializer_metainfo`
    (`logical` / `int32` / `int64` / `real32` / `real64` /
    `character`), `fs_write_field` / `fs_read_field` for `real64` 1D/2D/3D
    (4-arg and compile-only 5-arg perturb form),
    `fs_enable_serialization` / `fs_disable_serialization` /
    `fs_serialization_status`.
  - `m_serialize` / `utils_ppser` alias modules so pp_ser-generated
    source using the historical Serialbox module names compiles
    unchanged.
  - CMake 3.20+ build (`src/preserf-fortran/CMakeLists.txt`,
    `tests-fortran/CMakeLists.txt`); pkg-config discovery of
    `netcdf-fortran`; gfortran `-std=f2008`.
  - Native Fortran test (`tests-fortran/unit/m_preserf/test_minimal.f90`)
    plus cross-language wire-compat test
    (`tests/integration_tests/test_fortran_wire_compat.py`) that skips
    when the Fortran binary is absent ([#4](https://github.com/grAItools/preserf/pull/4)).
- Directive specification extracted from `pp_ser.py` as a reference
  document; initial project scaffolding (Python ≥3.12, pixi, MIT
  license) ([#1](https://github.com/grAItools/preserf/pull/1), [#2](https://github.com/grAItools/preserf/pull/2), [#5](https://github.com/grAItools/preserf/pull/5)).

<!-- Compare/release links intentionally omitted until the `v0.1.0` tag is published. -->
