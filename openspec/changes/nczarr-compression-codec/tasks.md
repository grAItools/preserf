# Tasks

Unblocked: the NCZarr codec plugins resolve in the pixi environment. Recipe
(task 1.1): conda-forge `libnetcdf >= 4.10.1` ships netcdf-c's codec plugins
(`lib__nch5deflate.so`, `lib__nczhdf5filters.so`, …) under
`$CONDA_PREFIX/lib/hdf5/plugin`; `pixi.toml` floors `libnetcdf >= 4.10.1` (with
`hdf5 >= 2` and `libgfortran5 < 15` to keep the solve coherent on the existing
HDF5-2.x / gfortran-14 stack) and exports `HDF5_PLUGIN_PATH =
$CONDA_PREFIX/lib/hdf5/plugin` from an `[activation]` script (`activation.sh`),
so the shell expands `$CONDA_PREFIX` at activation time. See ADR 0014.

## 1. Unblock verification

- [x] 1.1 Establish and document an environment where the NCZarr codec plugins resolve; record the recipe

## 2. Implementation

- [x] 2.1 Attach the Zarr codec on the field-write path (via `nf90_def_var_deflate`, which netcdf-c records as the `zlib` Zarr codec on nczarr-v2 — no separate `nf90_def_var_filter` call needed)
- [x] 2.2 Remove the `ppser_initialize` rejection; update the abort message
- [x] 2.3 Convert the `compression-nczarr*` negative ctest scenarios to positive round-trip scenarios

## 3. Documentation and verification

- [x] 3.1 Update `storage_mapping.md` §9 with the codec path
- [x] 3.2 Add the CHANGELOG bullet under `[Unreleased]`
- [x] 3.3 Run `pixi run verify` and confirm it is green
