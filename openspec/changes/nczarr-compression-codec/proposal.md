# Proposal

Issue: #111

## Why

Compression on the `nczarr-v2` backend is rejected at the
`ppser_initialize` boundary (`compression>0` combined with
`backend=nczarr-v2` aborts with a clear message), because the
NetCDF-4/HDF5 deflate-filter path cannot resolve on an NCZarr
store. Zarr itself supports compression natively (per-array
codecs), so the limitation is preserf's mechanism, not the
format.

## What Changes

- Attach a Zarr codec on the field-write path so `compression>0`
  with `backend=nczarr-v2` writes a readable, compressed store.
  `nf90_def_var_deflate` (the same call the netcdf4 backend uses)
  is recorded by netcdf-c as the standard `zlib` Zarr codec in the
  array metadata, so no separate `nc_def_var_filter` call is needed
- Remove the up-front `ppser_initialize` rejection; update
  `storage_mapping.md` §9 and the abort-path comment
- Establish and document how the runtime codec plugins are provided
  (conda-forge `libnetcdf >= 4.10.1` + `HDF5_PLUGIN_PATH`, via the
  pixi environment)

## Out of Scope

- The netcdf4 backend path (unchanged)
- Default-on compression and wire-format changes

## Unblocked

Previously blocked on the NCZarr codec plugins, which did not
resolve under the conda-forge `libnetcdf 4.10.0` the lock pinned
(`NetCDF: Filter error: undefined filter encountered`, -136).
Resolved: conda-forge `libnetcdf >= 4.10.1` ships netcdf-c's codec
plugins under `$CONDA_PREFIX/lib/hdf5/plugin`. `pixi.toml` floors
`libnetcdf >= 4.10.1` (with `hdf5 >= 2` and `libgfortran5 < 15` to
keep the solve coherent on the existing HDF5-2.x / gfortran-14
stack) and exports `HDF5_PLUGIN_PATH` from an `[activation]` script
(`activation.sh`), so the shell expands `$CONDA_PREFIX` at
activation time. The deflate path (`nf90_def_var_deflate`) already
records the standard
`zlib` Zarr codec on nczarr-v2, so no separate filter-API call is
needed. See ADR 0014.

## Capabilities

### Modified Capabilities

- `storage`: the variable-storage-layout compression requirement
  gains an nczarr-v2 scenario

## Impact

`utils_preserf.f90` (the removed guard), `m_preserf.F90` (the
compression-path comments), `pixi.toml` (dependency floors +
`HDF5_PLUGIN_PATH`), `pixi.lock`, `dev/adr/0014-...` (new),
`dev/references/storage_mapping.md` §9, `CHANGELOG.md`, and the
`compression-nczarr*` ctest + Python scenarios (now positive
round-trips).
