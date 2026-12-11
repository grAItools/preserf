# Pixi activation script (see [activation] in pixi.toml, issue #111 / ADR 0014).
#
# Point netcdf-c at the conda-provided HDF5 filter plugins so the NCZarr deflate
# (zlib) codec resolves on both write and read. `$CONDA_PREFIX` is expanded by
# the shell at activation time, so shell-less consumers that capture this
# script's exports (e.g. `pixi shell-hook --json`) receive the resolved path
# rather than a literal `$CONDA_PREFIX/...`.
export HDF5_PLUGIN_PATH="$CONDA_PREFIX/lib/hdf5/plugin"
