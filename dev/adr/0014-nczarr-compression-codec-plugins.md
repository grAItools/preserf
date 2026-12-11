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
  backend=nczarr-v2` is removed. If the codec plugins are absent at runtime,
  netCDF fails at the field-write/read boundary and surfaces as a checked,
  context-carrying abort through `preserf_check_nf_with_msg` rather than silent
  corruption.
- The pixi environment floors `libnetcdf >= 4.10.1` (the first build shipping
  the codec plugins), floors `hdf5 >= 2` (to select the HDF5-2.x `libnetcdf`
  variant, matching the generation the lock already resolved), caps
  `libgfortran5 < 15` (to keep the whole stack on the gfortran-14 toolchain the
  lock uses, since `netcdf.mod` is not portable across gfortran majors), and
  sets `HDF5_PLUGIN_PATH = $CONDA_PREFIX/lib/hdf5/plugin` in `[activation.env]`.
  `libnetcdf` is otherwise a transitive dependency; `hdf5` and `libgfortran5`
  remain transitive and are floored/capped only to keep the solve coherent.

## Consequences

- Both storage backends now support opt-in compressed field writes with the
  same keyword, the same level semantics, and the same deflate mechanism; the
  spec's `nczarr-v2` compression scenario round-trips instead of aborting.
- Compressing on `nczarr-v2`, and reading a compressed `nczarr-v2` store, now
  requires netcdf-c's codec plugins on `HDF5_PLUGIN_PATH`. Inside the repo's
  pixi environment this is automatic. A consumer outside pixi must provide a
  `libnetcdf` with the plugins (>= 4.10.1 on conda-forge) and point
  `HDF5_PLUGIN_PATH` at them; the `netcdf4` backend is unaffected and remains
  the dependency-free option.
- The lock moves `libnetcdf` from 4.10.0 to 4.10.1 and pins `hdf5`/`libgfortran5`
  floors/caps. These keep the existing gfortran-14, HDF5-2.x stack coherent; a
  future move to the gfortran-15 toolchain would lift the `libgfortran5` cap.
- Tracer data on the `nczarr-v2` backend has a separate, pre-existing
  close-time failure unrelated to compression; it is out of scope for this
  decision and left as a follow-up. Tracer-data compression is still covered on
  the `netcdf4` backend.
