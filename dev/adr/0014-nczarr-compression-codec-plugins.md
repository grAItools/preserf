# 14. NCZarr compression uses the deflate (zlib) codec, resolved from netcdf-c's plugins

## Status

Accepted

## Context

[ADR 0013](0013-opt-in-store-compression.md) added opt-in, store-wide
compression and deferred the `nczarr-v2` backend: `compression>0` combined with
`backend=nczarr-v2` was rejected at the `ppser_initialize` boundary (issue
#111). The reason was mechanical, not a format limit — Zarr compresses natively
through per-array codecs — but a compressed NCZarr store written in one
environment could not be read back in another, because netcdf-c resolves an
NCZarr codec only when the matching HDF5 filter is available as a loadable
plugin on `HDF5_PLUGIN_PATH`, and the conda-forge `libnetcdf 4.10.0` build the
lock pinned shipped none of those plugins:

```
NetCDF: Filter error: undefined filter encountered (-136)
```

Two mechanisms were considered for attaching the codec:

- `nf90_def_var_deflate`, the same call the `netcdf4` backend already uses. On
  the `nczarr-v2` backend netcdf-c maps the deflate request to the standard
  `zlib` Zarr v2 codec and records it in the array metadata
  (`{"id": "zlib", "level": N}`), interoperable with any Zarr reader.
- `nf90_def_var_filter` with an explicit HDF5 filter id, the lower-level API the
  proposal assumed would be required.

Investigation showed the deflate path already produces a genuine, portable Zarr
codec and reads back losslessly once the plugins resolve, so the lower-level
filter API buys nothing here. What was actually missing was the runtime codec
plugins and a pointer to them.

conda-forge ships netcdf-c's codec plugins (`lib__nch5deflate.so`,
`lib__nczhdf5filters.so`, and the other standard-filter plugins) in `libnetcdf`
from **4.10.1** onward, under `$CONDA_PREFIX/lib/hdf5/plugin`. Earlier builds
(including the `4.10.0` build the lock pinned) ship none. netcdf-c finds them
through `HDF5_PLUGIN_PATH`. The same `libnetcdf` underlies the Fortran runtime,
the `nccopy`/`ncdump` tools, and the `netCDF4`-python reference reader, so one
pointer serves writer and reader alike.

## Decision

- NCZarr compression reuses `nf90_def_var_deflate`: the same store-wide
  `compression=` level deflates field- and tracer-data variables on both
  backends, recorded as the `zlib` Zarr codec in the array metadata on
  `nczarr-v2`. No separate `nf90_def_var_filter` call and no codec divergence
  between backends.
- The up-front `ppser_initialize` rejection of `compression>0 +
  backend=nczarr-v2` is replaced by a **capability-based** rejection: the
  blanket "not supported" guard is gone, but on a write-mode init with
  `compression>0` on `nczarr-v2`, `ppser_initialize` probes whether the deflate
  codec actually takes effect (`preserf_probe_nczarr_deflate`: write a tiny
  deflated store, reopen, check the filter applied) _before any store is
  opened_, and aborts with a clear, context-carrying message if it does not.
  This narrows the rejection to the genuinely unsupported case — a runtime
  whose netcdf-c cannot apply the codec — and protects standalone consumers
  (the `src/preserf/fortran` CMake build floors no netcdf-c version), where a
  recent plugin-less netcdf-c would otherwise error only mid-write and an older
  one would silently drop the compression request entirely. The probe runs
  before the real open so a broken runtime never truncates an existing store.
  Several properties keep the probe safe: (1) its store goes in a unique,
  caller-owned directory created with POSIX `mkdtemp(3)`, so concurrent
  per-rank writers (the `mpi_rank` `_rank<n>` store suffix) cannot collide on
  or delete each other's in-flight probe, and the probe removes only the
  directory it created — never a pre-existing user path; (2) that directory is
  placed in a short system-temp base (`$TMPDIR`, else `/tmp`), falling back to
  the output directory only if the temp base is unusable, so the probe path
  never scales with the output directory's length (a deeply nested but legal
  output path cannot push the probe path past `PATH_MAX` and spuriously fail)
  and the caller runs the probe for every such init whose directory is
  non-empty (a blank-padded directory still probes, since the real open
  resolves it to the CWD and writes there; a zero-length directory is excluded
  so it reaches the real open's specific "requires a non-empty directory"
  error, and the real open still emits its own error for any other bad output
  directory); (3) the probe
  classifies its outcome (works / codec-unavailable / other-error), so only a
  genuine filter-class failure (netcdf-c's `NC_ENOFILTER` / `NC_EFILTER`, kept
  as local parameters so the runtime still builds against the netcdf-fortran
  4.5.x wrapper that predates the `NF90_*` symbols, or the deflate silently not
  applied) yields the "install plugins" diagnostic — an unrelated error such as
  an unwritable output directory is surfaced as its real netCDF/filesystem
  error instead.
- The pixi environment floors `libnetcdf >= 4.10.1` (the first build shipping
  the codec plugins), floors `hdf5 >= 2` (to select the HDF5-2.x `libnetcdf`
  variant, matching the generation the lock already resolved), caps
  `libgfortran5 < 15` (to keep the whole stack on the gfortran-14 toolchain the
  lock uses, since `netcdf.mod` is not portable across gfortran majors), and
  exports `HDF5_PLUGIN_PATH = $CONDA_PREFIX/lib/hdf5/plugin` from an
  `[activation]` script (so the shell expands `$CONDA_PREFIX` at activation
  time — a shell-less `pixi shell-hook --json` consumer still captures the
  resolved value, whereas an unexpanded `[activation.env]` literal could point
  netcdf-c at a nonexistent directory). `libnetcdf` is otherwise a transitive
  dependency; `hdf5` and `libgfortran5` remain transitive and are
  floored/capped only to keep the solve coherent.

## Consequences

- Both storage backends now support opt-in compressed field writes with the
  same keyword, the same level semantics, and the same deflate mechanism; the
  spec's `nczarr-v2` compression scenario round-trips instead of aborting.
- Compressing on `nczarr-v2`, and reading a compressed `nczarr-v2` store, now
  requires netcdf-c's codec plugins to be resolvable (on `HDF5_PLUGIN_PATH`, or
  on libnetcdf's compiled default plugin dir, which for conda-forge
  `libnetcdf >= 4.10.1` is `$CONDA_PREFIX/lib/hdf5/plugin`). Inside the repo's
  pixi environment this is automatic. A consumer outside pixi must provide a
  `libnetcdf` with the plugins (>= 4.10.1 on conda-forge); the `netcdf4` backend
  is unaffected and remains the dependency-free option.
- Failure mode when the codec is unavailable is now uniform: the
  `ppser_initialize` capability probe aborts with a clear message naming the
  missing NCZarr codec plugins and the `libnetcdf >= 4.10.1` / `HDF5_PLUGIN_PATH`
  requirement, regardless of netcdf-c version. This removes the only
  data-loss-of-intent path — an older netcdf-c (e.g. the distro-apt
  `libnetcdf 4.9.x`, which a standalone build still accepts) that would
  otherwise write a _silently uncompressed_ store with no error. (A recent
  plugin-less netcdf-c would instead error mid-write at `nf90_def_var_deflate`;
  the up-front probe makes both cases fail the same, before any store is
  opened.)
- Test gating uses the same probe. By default a `compression-nczarr` scenario
  **skips** where the codec is unavailable (so the optional distro-apt / ifx CI
  lane stays green). Where the codec is _expected_ — pixi `verify`, via
  `PRESERF_REQUIRE_NCZARR_CODEC=1` on the `test-fortran` and
  `test-py-with-fortran` tasks — a missing codec is instead a **failure**, so a
  broken plugin install or activation path cannot leave verification green
  without ever exercising compression. The Python wire-compat test honours the
  same variable.
- The lock moves `libnetcdf` from 4.10.0 to 4.10.1 and pins `hdf5`/`libgfortran5`
  floors/caps. These keep the existing gfortran-14, HDF5-2.x stack coherent; a
  future move to the gfortran-15 toolchain would lift the `libgfortran5` cap.
- Tracer data on the `nczarr-v2` backend has a separate, pre-existing
  close-time failure unrelated to compression; it is out of scope for this
  decision and left as a follow-up. Tracer-data compression is still covered on
  the `netcdf4` backend.
