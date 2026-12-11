!> preserf Fortran helper: serializer / savepoint state + lifecycle.
!>
!> This module owns the global state that `pp_ser`-expanded directives
!> rely on (`ppser_serializer`, `ppser_serializer_ref`, `ppser_savepoint`,
!> `ppser_realtype`, `ppser_zrperturb`, plus the mode getter/setter).
!>
!> NOT THREAD-SAFE: this state is `save`d, module-level, and mutated with
!> no synchronization (the serializer / savepoint structs, the
!> `serialisation_enabled` gate, and the tracer / k-buffer registries).
!> Concurrent `!$SER` from multiple OpenMP threads races on it. Run
!> `!$SER` directives from serial regions only; guard any in-region use
!> with `!$omp critical` / `!$omp master`. See ADR 0005 (dev/adr/).
!>
!> The actual netCDF operations live in m_preserf; this module only
!> handles dataset open/close and mode state. The `backend` keyword on
!> `ppser_initialize` selects between NetCDF4 (`.nc` files, the default)
!> and NCZarr V2 (`.zarr` directory stores via a `file://...#mode=`
!> URL); the same group-per-savepoint schema serves both (ADR 0002).
!> Zarr V3 stays deferred until netcdf-c's NCZarr V3 PR lands.
!>
!> Backed by the schema documented in
!> `dev/references/storage_mapping.md`.
module utils_preserf
   use, intrinsic :: iso_fortran_env, only: int8, int32, int64, real64, error_unit
   use, intrinsic :: iso_c_binding, only: c_char, c_size_t, c_ptr, &
                                                                             c_associated, c_null_char
   use netcdf
   implicit none
   private

   ! -------------------------------------------------------------------------
   ! Public type definitions
   ! -------------------------------------------------------------------------
   !
   ! t_serializer wraps a netCDF dataset plus the schema group IDs.
   ! ncid == -1 means "not initialised".
   !
   type, public :: t_serializer
      integer :: ncid = -1
      integer :: fields_grpid = -1
      integer :: tracers_grpid = -1
      integer :: savepoints_grpid = -1
      integer :: next_sp_index = 0
      logical :: writable = .true.
   end type t_serializer

   !
   ! t_savepoint refers to one /savepoints/sp_NNNNNN subgroup.
   !
   ! `owner_ncid` records the `ncid` of the serializer that created
   ! the group. fs_write_field validates the field registry through
   ! its serializer argument but writes the data variable under
   ! `grpid`; cross-checking `owner_ncid` rejects a savepoint that
   ! belongs to a different store, which would otherwise let the
   ! registry and the data variable diverge into different files.
   !
   type, public :: t_savepoint
      integer :: grpid = -1
      integer :: idx = -1
      integer :: owner_ncid = -1
   end type t_savepoint

   ! -------------------------------------------------------------------------
   ! Module-level state (mirrors Serialbox's utils_ppser surface)
   ! -------------------------------------------------------------------------
   type(t_serializer), public, save, target :: ppser_serializer
   type(t_serializer), public, save, target :: ppser_serializer_ref
   type(t_savepoint), public, save :: ppser_savepoint

   ! Byte-length constants for pp_ser-emitted `fs_register_field`
   ! calls. Declared in default `integer` kind (not int32) so they
   ! match the `bytes_per_element` dummy argument's kind on builds
   ! that compile with `-fdefault-integer-8` or similar — Fortran's
   ! explicit-interface kind checking would otherwise fail when
   ! generated code passes `ppser_reallength` to `fs_register_field`.
   integer, parameter, public :: ppser_intlength = 4

   ! Real-field type metadata for pp_ser-emitted `fs_register_field`
   ! calls. These are mutable `save` state (not `parameter`) so the
   ! `realtype` keyword on `!$SER INIT` can override them via
   ! `ppser_initialize`; the `PPSER_DEFAULT_*` parameters
   ! below are the Serialbox double-precision defaults, used both as
   ! the initial values here and as the reset target on every fresh
   ! `ppser_initialize` (so a prior override does not stick across a
   ! later init that omits the keyword). `ppser_realtype` is
   ! fixed-length (padded with blanks); `type_id_from_datatype` trims
   ! before matching, so the padding is harmless.
   integer, parameter, public :: PPSER_DEFAULT_REALLENGTH = 8
   character(len=*), parameter, public :: PPSER_DEFAULT_REALTYPE = 'double'
   real(real64), parameter, public :: PPSER_DEFAULT_RPERTURB = 0.0_real64
   integer, public, save :: ppser_reallength = PPSER_DEFAULT_REALLENGTH
   character(len=16), public, save :: ppser_realtype = PPSER_DEFAULT_REALTYPE
   real(real64), public, save :: ppser_zrperturb = PPSER_DEFAULT_RPERTURB

   ! Serialbox defaults for the metadata-only `!$SER INIT` keywords.
   ! These do not change runtime behaviour on the preserf side; they
   ! are recorded verbatim in `_preserf_*` root attributes so a store
   ! round-trips the values pp_ser passed through.
   ! The effective value written is the keyword when supplied, else the
   ! default below, so the reader always finds a complete set.
   logical, parameter, public :: PPSER_DEFAULT_SINGLEFILE = .false.
   character(len=*), parameter, public :: PPSER_DEFAULT_ARCHIVE = 'Binary'
   integer, parameter, public :: PPSER_DEFAULT_UNIQUE_ID = 0

   ! Storage backend selector. 'netcdf4' writes a `.nc` file
   ! (the default, for backward compatibility);
   ! 'nczarr-v2' writes a `.zarr` directory store via netcdf-c's NCZarr
   ! backend. The label matches the selector used by the Python reference
   ! path in tests/_support/storage.py so a Fortran-written store and the
   ! Python reader agree on the on-disk URL.
   character(len=*), parameter, public :: PPSER_DEFAULT_BACKEND = 'netcdf4'

   ! Store-wide compression. `ppser_deflate_level` is the zlib deflate
   ! level applied to every field- and tracer-data variable at definition
   ! time: 0 leaves the backend's default (uncompressed) layout, 1..9
   ! creates the variable chunked with a derived shape and deflated at that
   ! level. It is module SAVE state resolved by `ppser_resolve_compression`
   ! from the `compression` keyword, else the PRESERF_COMPRESSION
   ! environment variable, else off; every `ppser_initialize` re-resolves
   ! it and `ppser_finalize` resets it. `PPSER_DEFAULT_DEFLATE_LEVEL` is
   ! what `compression=on` (keyword or env var) selects, so the level lives
   ! in one place.
   integer, parameter, public :: PPSER_DEFAULT_DEFLATE_LEVEL = 4
   integer, save, public :: ppser_deflate_level = 0

   ! Uncompressed bytes a derived chunk aims for. Chunks this size keep one
   ! deflate pass over a contiguous block of each field while staying small
   ! enough that a partial read touches few chunks.
   integer(int64), parameter, public :: PPSER_CHUNK_TARGET_BYTES = 4194304_int64

   ! Largest uncompressed chunk `ppser_chunk_shape` may return. HDF5 — the
   ! storage layer under the netcdf4 backend — rejects a chunk whose
   ! uncompressed size exceeds 4 GiB, so the derivation never crosses it.
   integer(int64), parameter, public :: PPSER_MAX_CHUNK_BYTES = 4294967296_int64

   ! Outcome codes for `preserf_probe_nczarr_deflate` (issue #111 / ADR 0014):
   !   OK          — a deflated nczarr-v2 variable was written and read back
   !                 with the filter applied; compression works here.
   !   UNAVAILABLE — the NCZarr codec plugins are not resolvable (a filter-class
   !                 netCDF error, or the deflate silently not applied); this is
   !                 the only case that warrants the "install libnetcdf / set
   !                 HDF5_PLUGIN_PATH" diagnostic.
   !   PROBE_ERROR — some OTHER error prevented the probe (e.g. an unwritable
   !                 output directory failing nf90_create); the caller surfaces
   !                 the actual netCDF/filesystem error instead of blaming the
   !                 codec.
   integer, parameter, public :: PRESERF_CODEC_OK = 0
   integer, parameter, public :: PRESERF_CODEC_UNAVAILABLE = 1
   integer, parameter, public :: PRESERF_CODEC_PROBE_ERROR = 2

   ! netcdf-c filter-error status codes (NC_ENOFILTER / NC_EFILTER). Defined
   ! locally rather than imported as the module symbols NF90_ENOFILTER /
   ! NF90_EFILTER, which netcdf-fortran only added in 4.6.0 (2022): the
   ! standalone CMake build floors no netcdf-fortran version and the runtime
   ! README supports the 4.5.x wrapper, so importing those symbols would break
   ! the build against a 4.5.x `netcdf.mod`. The numeric values are part of
   ! netcdf-c's stable error-code ABI (netcdf.h: NC_ENOFILTER = -136,
   ! NC_EFILTER = -132); the classifier only tests membership in the pair.
   integer, parameter :: PRESERF_NC_ENOFILTER = -136
   integer, parameter :: PRESERF_NC_EFILTER = -132

   ! Mode: 0 = write, 1 = read, 2 = read-perturb.
   integer, save :: ppser_mode_state = 0

   ! ON / OFF gate for the fs_* I/O entry points in m_preserf.
   ! 1 = enabled (default), 0 = disabled. Owned here (rather than in
   ! m_preserf) so `ppser_initialize` can reset it on a fresh session;
   ! without that reset, a process that called `fs_disable_serialization`
   ! before a previous `ppser_finalize` would silently no-op every
   ! subsequent fs_* call in the same process.
   integer, save, public :: serialisation_enabled = 1

   ! Verbosity level set by `!$SER OPTION verbosity=` via fs_Option
   ! (ADR 0003 §4). A runtime knob with no on-disk effect beyond the
   ! `_preserf_option_verbosity` round-trip attribute the helper records;
   ! reset to 0 on every fresh ppser_initialize.
   integer, save, public :: ppser_verbosity = 0

   ! Schema version written into _preserf_schema_version. Must match
   ! tests/_support/storage.py SCHEMA_VERSION.
   integer(int32), parameter, public :: PRESERF_SCHEMA_VERSION = 1

   ! Cap matching storage_mapping.md §5 (sp_{idx:06d} naming).
   integer, parameter, public :: PRESERF_SAVEPOINT_INDEX_LIMIT = 1000000

   ! -------------------------------------------------------------------------
   ! Tracer registry (ADR 0003 §3, storage_mapping.md §4a)
   ! -------------------------------------------------------------------------
   !
   ! pp_ser's tracer directives carry only a name/index + stype + an
   ! integer timelevel — never the data array (real Serialbox resolves
   ! it from the host model's tracer module). preserf has no host model,
   ! so the helper owns a small built-in registry that host code / tests
   ! populate via `ppser_register_tracer` (m_preserf). `fs_RegisterAllTracers`
   ! then writes one `/_tracers/<name>` descriptor per entry, and the
   ! `ppser_write_tracer_*` entry points resolve the data from here.
   !
   ! Tracer data is real(real64). The registry holds a *pointer*
   ! to the host's array (rank-specific component, one set per rank) rather
   ! than a copy, so a read-mode `!$SER TRACER` can read the stored field
   ! back into the host's array. The host array MUST have the TARGET
   ! attribute and outlive the run (F2008 12.5.2.4: a pointer associated
   ! with a TARGET dummy stays associated with the TARGET actual after
   ! return). Extending to other dtypes is a template-stanza change.
   integer, parameter, public :: PPSER_MAX_TRACERS = 256
   integer, parameter, public :: PPSER_TRACER_NAME_LEN = 64
   integer, parameter, public :: PPSER_TRACER_STYPE_LEN = 16
   ! Serialbox TypeID for real(real64); mirrors TID_FLOAT64 in m_preserf.
   integer(int32), parameter, public :: PPSER_TRACER_TID_FLOAT64 = 5

   type, public :: t_tracer_entry
      character(len=PPSER_TRACER_NAME_LEN) :: name = ''
      character(len=PPSER_TRACER_STYPE_LEN) :: stype = ''
      integer(int32) :: type_id = PPSER_TRACER_TID_FLOAT64
      integer :: rank = 0
      integer :: fshape(4) = 0
      real(real64), pointer :: d1(:) => null()
      real(real64), pointer :: d2(:, :) => null()
      real(real64), pointer :: d3(:, :, :) => null()
      real(real64), pointer :: d4(:, :, :, :) => null()
   end type t_tracer_entry

   type(t_tracer_entry), public, save :: ppser_tracers(PPSER_MAX_TRACERS)
   integer, public, save :: ppser_tracer_count = 0

   ! -------------------------------------------------------------------------
   ! k-buffer table (DATA_KBUFF, ADR 0003 §5, storage_mapping.md §6)
   ! -------------------------------------------------------------------------
   !
   ! `fs_write_kbuff` is called once per vertical level `k` with the
   ! horizontal slice at that level; the helper buffers each slice and, on
   ! the last level (k == k_size), assembles the full field and writes it
   ! like a !$SER DATA field. One active buffer per (savepoint group, field
   ! name); a slot is freed on flush. Buffers real(real64) slices of
   ! rank 1-3 (full fields rank 2-4). `fshape` is the full field's Fortran
   ! shape: the slice shape followed by k_size.
   integer, parameter, public :: PPSER_MAX_KBUFF = 64

   type, public :: t_kbuff_entry
      integer :: grpid = -1
      character(len=PPSER_TRACER_NAME_LEN) :: name = ''
      integer :: full_rank = 0
      integer :: fshape(4) = 0
      integer :: slice_size = 0
      integer :: k_size = 0
      integer :: filled = 0
      ! `buffer` holds the whole field (slice_size * k_size real64 elements).
      ! For ICON-scale fields this product can exceed 2^31, so the size and
      ! offset arithmetic in m_preserf.F90 / preserf_write_kbuff.inc promotes
      ! its operands to int64 before multiplying (a default-integer product
      ! would silently wrap past ~2.1e9 elements and under-allocate / corrupt
      ! the buffer). Fortran allocates and subscripts the array with whatever
      ! integer kind the bound/index expression carries, so an int64 bound
      ! here lets the buffer exceed 2^31 elements.
      real(real64), allocatable :: buffer(:)
   end type t_kbuff_entry

   type(t_kbuff_entry), public, save :: ppser_kbuffers(PPSER_MAX_KBUFF)
   integer, public, save :: ppser_kbuff_count = 0

   ! -------------------------------------------------------------------------
   ! Public procedures
   ! -------------------------------------------------------------------------
   public :: ppser_initialize, ppser_finalize
   public :: ppser_get_mode, ppser_set_mode
   public :: ppser_reset_tracers, ppser_reset_kbuffers
   public :: preserf_check_nf_with_msg
   public :: preserf_writer_version
   public :: preserf_logical_to_byte
   public :: ppser_chunk_shape
   public :: preserf_probe_nczarr_deflate

   ! POSIX getcwd(3) via C interop. There is no F2008-standard intrinsic
   ! for the current working directory (gfortran's `getcwd` extension is
   ! rejected under `-std=f2008`), so resolve_abs_dir binds the libc
   ! `char *getcwd(char *buf, size_t size)` directly: it fills `buf` with
   ! the absolute CWD and returns a non-NULL pointer (== buf) on success,
   ! or NULL on failure. This tracks the process's real CWD, which is what
   ! netcdf-c resolves a relative store path against — unlike the PWD
   ! environment variable, which a launcher (e.g. ctest's WORKING_DIRECTORY)
   ! may leave pointing elsewhere.
   interface
      function c_getcwd(buf, size) bind(c, name='getcwd') result(res)
         import :: c_char, c_size_t, c_ptr
         character(kind=c_char), intent(out) :: buf(*)
         integer(c_size_t), value, intent(in) :: size
         type(c_ptr) :: res
      end function c_getcwd

      ! POSIX mkdtemp(3): create a uniquely-named directory from a template
      ! ending in 'XXXXXX', atomically and owned by the caller (mode 0700).
      ! The template is modified in place to the created name and the result is
      ! non-NULL on success, NULL on failure. Used by preserf_make_probe_dir to
      ! give the compression capability probe a private, collision-free
      ! directory even when concurrent per-rank writers share one output
      ! directory (the `mpi_rank` `_rank<n>` store suffix, utils_preserf §path).
      function c_mkdtemp(template) bind(c, name='mkdtemp') result(res)
         import :: c_char, c_ptr
         character(kind=c_char), intent(inout) :: template(*)
         type(c_ptr) :: res
      end function c_mkdtemp
   end interface

contains

   !> Check a netCDF return code; abort the program with a message naming
   !> `where` if it indicates an error.
   subroutine preserf_check_nf_with_msg(ncerr, where)
      integer, intent(in) :: ncerr
      character(len=*), intent(in) :: where
      if (ncerr /= NF90_NOERR) then
         write (error_unit, '(a,a,a,a)') 'preserf: netCDF error in ', trim(where), &
            ': ', trim(nf90_strerror(ncerr))
         error stop 1
      end if
   end subroutine preserf_check_nf_with_msg

   !> Abort if `value` cannot be represented as an int32. NetCDF stores the
   !> reserved housekeeping attributes (e.g. `_preserf_unique_id`) as int32,
   !> so under `-fdefault-integer-8` a user-supplied default-kind value must
   !> be range-checked before the implicit narrowing at the wire — otherwise
   !> it would silently wrap (dev/conventions.md anti-pattern). Mirrors the guard
   !> of the same name in m_preserf for the casts that live in this module.
   subroutine require_fits_int32(value, label)
      integer, intent(in) :: value
      character(len=*), intent(in) :: label
      if (int(value, int64) > int(huge(0_int32), int64) .or. &
          int(value, int64) < int(-huge(0_int32) - 1, int64)) then
         write (*, '(a,a,a,i0,a,i0)') &
            'preserf: ', trim(label), &
            ' exceeds int32 capacity; got ', value, &
            ', max is ', huge(0_int32)
         error stop 1
      end if
   end subroutine require_fits_int32

   function preserf_writer_version() result(s)
      use preserf_version_mod, only: PRESERF_VERSION
      character(len=:), allocatable :: s
      s = 'preserf '//PRESERF_VERSION
   end function preserf_writer_version

   !> Encode a logical as the NF90_BYTE 0/1 sentinel used for every
   !> boolean netCDF attribute in preserf (storage_mapping.md §1). Shared
   !> by the housekeeping writer here and the boolean metainfo overloads
   !> in m_preserf so the convention has a single source of truth.
   pure function preserf_logical_to_byte(value) result(b)
      logical, intent(in) :: value
      integer(int8) :: b
      b = merge(1_int8, 0_int8, value)
   end function preserf_logical_to_byte

   !> Return the 1-based index of the first character in `s` that needs
   !> URI percent-encoding to appear safely in a `file://...#mode=...`
   !> NCZarr URL, or 0 if every character is URL-safe. Only the
   !> structurally significant delimiters are treated as unsafe: a space,
   !> '#' (fragment), '?' (query) or '%' (percent-escape introducer).
   !> preserf builds the NCZarr URL by raw concatenation (unlike the
   !> Python reference path's `Path.as_uri()`), so `preserf_open_serializer`
   !> uses this to reject such inputs up front rather than emit a malformed
   !> URL that would target a different on-disk store than the NetCDF4
   !> backend does for the same inputs.
   pure function uri_unsafe_char(s) result(pos)
      character(len=*), intent(in) :: s
      integer :: pos, i
      pos = 0
      do i = 1, len(s)
         select case (s(i:i))
         case (' ', '#', '?', '%')
            pos = i
            return
         end select
      end do
   end function uri_unsafe_char

   !> Resolve the effective storage backend, applying the selection
   !> precedence (most → least specific):
   !>   1. the explicit `backend` argument (e.g. the `!$SER INIT` keyword),
   !>      when present — normalised with `trim`/`adjustl` so a value passed
   !>      in a fixed-length character variable (carrying leading/trailing
   !>      blanks) is accepted rather than rejected by the allowlist;
   !>   2. the `PRESERF_BACKEND` environment variable, when set to a
   !>      non-blank value — a runtime override for callers (such as
   !>      pp_ser / Serialbox `!$SER INIT`) that never surface the `backend`
   !>      keyword, so the on-disk format can be chosen without editing
   !>      source. A blank or whitespace-only value is treated as unset and
   !>      falls back to the default; a value too long for the read buffer
   !>      (truncation) aborts with a clear message rather than acting on a
   !>      partial value;
   !>   3. the `PPSER_DEFAULT_BACKEND` default ('netcdf4').
   !> The result is validated against the same allowlist as an explicit
   !> backend ('netcdf4' / 'nczarr-v2'); an unrecognised value — whether
   !> from the argument or the env var — aborts with a clear message rather
   !> than surfacing a deep netCDF URL error later. Resolved once at the
   !> `ppser_initialize` boundary so every store opened in a session shares
   !> one backend.
   function ppser_resolve_backend(backend) result(eff_backend)
      character(len=*), intent(in), optional :: backend
      character(len=:), allocatable :: eff_backend
      ! Generous buffer for the env-var value; backend labels are short.
      ! An over-long value triggers a negative env_stat (truncation) and is
      ! aborted early below rather than reaching the allowlist check.
      character(len=64) :: env_value
      integer :: env_stat

      if (present(backend)) then
         ! Normalise the explicit argument the same way as the env var: a
         ! fixed-length character actual (e.g. character(len=32) :: b='netcdf4')
         ! carries trailing blanks, and a caller may pad with leading ones, so
         ! strip both rather than reject a logically valid value as "unknown".
         eff_backend = trim(adjustl(backend))
      else
         call get_environment_variable('PRESERF_BACKEND', value=env_value, &
                                       status=env_stat)
         ! get_environment_variable status semantics (F2008 16.9.84):
         !   0  = variable set; its value was returned in env_value.
         !   1  = variable not set.
         !   2  = the processor does not support environment variables.
         !  < 0 = the value was too long for env_value (truncation).
         ! A negative status means the configured value would be silently
         ! truncated, which could change the selected backend — abort with a
         ! clear message rather than acting on a partial value. Status 1 or 2
         ! (unset / unsupported) fall through to the default. A set value that
         ! is blank or whitespace-only (empty after trim) is treated as unset
         ! so it falls back to the default rather than failing the allowlist
         ! on an empty string with an unhelpful "unknown backend:" message.
         if (env_stat < 0) then
            write (error_unit, '(a,i0,a)') 'preserf: PRESERF_BACKEND value too long ', &
               len(env_value), ' chars max (it was truncated)'
            error stop 1
         else if (env_stat == 0 .and. len_trim(env_value) > 0) then
            eff_backend = trim(adjustl(env_value))
         else
            eff_backend = PPSER_DEFAULT_BACKEND
         end if
      end if

      ! Validate the resolved backend at the user-facing boundary, before
      ! any store is opened, so a typo'd keyword OR a typo'd PRESERF_BACKEND
      ! aborts with a clear message rather than a deep netCDF URL error.
      if (eff_backend /= 'netcdf4' .and. eff_backend /= 'nczarr-v2') then
         write (error_unit, '(a,a)') 'preserf: unknown backend: ', eff_backend
         write (error_unit, '(a)') "preserf: backend must be 'netcdf4' or 'nczarr-v2'"
         error stop 1
      end if
   end function ppser_resolve_backend

   !> Resolve the effective store-wide compression level, applying the same
   !> precedence as `ppser_resolve_backend` (most → least specific):
   !>
   !>   1. the `compression` argument (`!$SER INIT compression=`, with
   !>      `on`/`off` mapped to the default level / 0 before this point), when
   !>      present;
   !>   2. the `PRESERF_COMPRESSION` environment variable, when set to a
   !>      non-blank value — a runtime override for callers that never surface
   !>      the keyword. Accepts `on` (→ PPSER_DEFAULT_DEFLATE_LEVEL), `off`,
   !>      or an integer 0..9; a blank / whitespace-only value is unset;
   !>   3. otherwise 0 (off — the backend's default layout).
   !>
   !> The resolved level is range-checked here so an out-of-range argument, or
   !> an unrecognised / out-of-range environment value, aborts with a message
   !> naming the knob instead of reaching `nf90_def_var_deflate`. A
   !> `PRESERF_COMPRESSION` value too long for the read buffer aborts rather
   !> than acting on the truncated prefix.
   function ppser_resolve_compression(compression) result(level)
      integer, intent(in), optional :: compression
      integer :: level
      ! Values are short ('off' / 'on' / '0'..'9'); the buffer only has to be
      ! long enough to detect a value that was truncated on the way in.
      character(len=64) :: env_value
      character(len=:), allocatable :: eff
      integer :: env_stat, ios

      if (present(compression)) then
         if (compression < 0 .or. compression > 9) then
            write (error_unit, '(a,i0,a)') &
               'preserf: compression level ', compression, &
               ' is out of range; expected 0 (off) or 1..9'
            error stop 1
         end if
         level = compression
         return
      end if

      call get_environment_variable('PRESERF_COMPRESSION', value=env_value, &
                                    status=env_stat)
      if (env_stat < 0) then
         write (error_unit, '(a,i0,a)') &
            'preserf: PRESERF_COMPRESSION value too long ', &
            len(env_value), ' chars max (it was truncated)'
         error stop 1
      else if (env_stat /= 0 .or. len_trim(env_value) == 0) then
         level = 0
         return
      end if

      ! The same `on` / `off` shorthand the directive accepts, plus a bare
      ! integer 0..9. Anything else yields a -1 sentinel that the range check
      ! below rejects with the offending value in the message.
      eff = preserf_to_lower(trim(adjustl(env_value)))
      if (eff == 'off') then
         level = 0
      else if (eff == 'on') then
         level = PPSER_DEFAULT_DEFLATE_LEVEL
      else
         read (eff, *, iostat=ios) level
         if (ios /= 0 .or. verify(eff, '0123456789') /= 0) level = -1
      end if
      if (level < 0 .or. level > 9) then
         write (error_unit, '(a,a)') &
            'preserf: unknown PRESERF_COMPRESSION value: ', eff
         write (error_unit, '(a)') &
            "preserf: PRESERF_COMPRESSION must be 'on', 'off', or an integer 0..9"
         error stop 1
      end if
   end function ppser_resolve_compression

   !> Derive the chunk shape for a variable of rank `size(dim_lengths)`.
   !>
   !> `dim_lengths` holds the variable's extents in Fortran order (fastest-
   !> varying first) and `elem_bytes` the size of one element, so
   !> `product(dim_lengths) * elem_bytes` is the variable's uncompressed size.
   !> The returned shape is derived from the dims alone:
   !>
   !>   * a rank-0 variable has no chunkable dimension and returns a
   !>     zero-sized shape, which the caller reads as "keep the backend's
   !>     default layout" (netCDF cannot chunk a scalar);
   !>   * a single-element variable returns the whole variable: a chunk may be
   !>     at most the extent in each dimension, so that is its only legal
   !>     chunk;
   !>   * any other variable returns the fastest-varying dimensions in full up
   !>     to the first one that would push the chunk past
   !>     PPSER_CHUNK_TARGET_BYTES (that dimension is truncated, the slower
   !>     ones stay at 1), so a chunk spans whole rows of the field. A shape
   !>     that would cover the whole variable is halved along its fastest-
   !>     varying dimension with an extent above 1, so no multi-element
   !>     variable is one chunk.
   !>
   !> Every result is at most PPSER_CHUNK_TARGET_BYTES of uncompressed data,
   !> which is below PPSER_MAX_CHUNK_BYTES. Pure, so the derivation can be
   !> checked against synthetic dims without writing a store.
   pure function ppser_chunk_shape(dim_lengths, elem_bytes) result(chunks)
      integer, intent(in) :: dim_lengths(:)
      integer, intent(in) :: elem_bytes
      integer, allocatable :: chunks(:)
      integer :: r, i, n
      integer(int64) :: bytes_per_elem, used, total
      logical :: overflow

      r = size(dim_lengths)
      allocate (chunks(r))
      chunks = 1
      if (r == 0) return
      bytes_per_elem = int(max(elem_bytes, 1), int64)

      ! Element count, saturated rather than wrapped when the product does not
      ! fit in int64: only its relation to the target matters.
      total = 1_int64
      overflow = .false.
      do i = 1, r
         n = dim_lengths(i)
         if (n <= 0) cycle
         if (total > huge(total)/int(n, int64)) then
            overflow = .true.
            exit
         end if
         total = total*int(n, int64)
      end do
      if (overflow) total = huge(total)

      if (total == 1) then
         ! Single element (or every extent non-positive): the whole variable.
         do i = 1, r
            chunks(i) = max(dim_lengths(i), 1)
         end do
         return
      end if

      ! `used * n` cannot overflow: `used` stays at or below the target and `n`
      ! is a default integer, so the product fits in int64.
      used = bytes_per_elem
      do i = 1, r
         n = max(dim_lengths(i), 1)
         if (used*int(n, int64) <= PPSER_CHUNK_TARGET_BYTES) then
            chunks(i) = n
            used = used*int(n, int64)
         else
            chunks(i) = max(1, int(PPSER_CHUNK_TARGET_BYTES/used))
            exit
         end if
      end do

      if (all(chunks == dim_lengths)) then
         do i = 1, r
            if (chunks(i) > 1) then
               chunks(i) = chunks(i)/2
               exit
            end if
         end do
      end if
   end function ppser_chunk_shape

   !> Resolve a (possibly relative) `directory` to an absolute path for the
   !> NCZarr V2 `file://` URL. NetCDF4 (and Serialbox) accept a relative
   !> directory like `./ser_data` because the OS resolves it against the
   !> process CWD; NCZarr's `file://` URL has no portable relative form
   !> (`file://relative/...` parses `relative` as an authority and targets
   !> the wrong store), so a relative `directory` is resolved here against
   !> the CWD instead of rejected — making nczarr-v2 a drop-in for the same
   !> relative directories the NetCDF4 backend accepts.
   !>
   !> The CWD comes from POSIX getcwd(3) (see the `c_getcwd` interface), so
   !> it tracks the process's real working directory — the same one netcdf-c
   !> resolves a relative store path against. An absolute `directory` is
   !> returned unchanged. A leading `./` on a relative path is dropped so the
   !> result is `<cwd>/rest` rather than `<cwd>/./rest`. Resolution is a purely
   !> lexical join: interior `.`/`..`/`//` segments are NOT collapsed (pp_ser
   !> directories are simple, and netcdf-c's `file://` URL parser does not
   !> guarantee `..` normalisation the way the OS would for the NetCDF4
   !> backend). `ok` is set
   !> `.false.` (and `abs_dir` left unallocated) when getcwd fails (e.g. the
   !> CWD is longer than the buffer or has been unlinked), so the caller can
   !> emit a clear error rather than build a malformed URL.
   subroutine resolve_abs_dir(directory, abs_dir, ok)
      character(len=*), intent(in) :: directory
      character(len=:), allocatable, intent(out) :: abs_dir
      logical, intent(out) :: ok
      ! 4096 == typical PATH_MAX; a CWD that does not fit is reported as a
      ! failure (NULL return) rather than silently truncated.
      integer, parameter :: cwd_cap = 4096
      character(kind=c_char) :: cbuf(cwd_cap)
      character(len=:), allocatable :: cwd, rel
      ! Length-1 staging temporary for the converted character; see the
      ! concat loop below for the nvfortran codegen bug it works around.
      character(len=1) :: ch
      integer :: i

      ok = .true.
      ! Absolute already: nothing to resolve.
      if (len(directory) > 0) then
         if (directory(1:1) == '/') then
            abs_dir = directory
            return
         end if
      end if

      ! Relative: query the process CWD via POSIX getcwd. A NULL return
      ! means failure (e.g. the path exceeds cwd_cap).
      if (.not. c_associated(c_getcwd(cbuf, int(cwd_cap, c_size_t)))) then
         ok = .false.
         return
      end if
      ! Copy the NUL-terminated C string into a Fortran deferred-length
      ! scalar, stopping at the terminator. Convert each C char to the
      ! default character kind explicitly (via its code point) so the
      ! concatenation does not rely on c_char equalling the default
      ! character kind, which is not guaranteed on every compiler.
      !
      ! The converted character is staged through the explicit
      ! `character(len=1) :: ch` temporary before concatenation. Issue #63:
      ! under nvfortran, appending the `char()` function result *directly*
      ! to the deferred-length allocatable (`cwd = cwd//char(...)`)
      ! miscompiles — the function result is treated as having a bogus
      ! length, padding each char with ~98 spaces and corrupting the
      ! resolved CWD (which then breaks nczarr-v2 with a relative
      ! directory). No nvfortran flag fixes it; assigning to a `len=1`
      ! scalar first sidesteps the codegen bug. gfortran is unaffected.
      cwd = ''
      do i = 1, cwd_cap
         if (cbuf(i) == c_null_char) exit
         ch = char(ichar(cbuf(i)))
         cwd = cwd//ch
      end do
      ! getcwd returns an absolute path; guard defensively all the same.
      if (len(cwd) == 0) then
         ok = .false.
         return
      end if
      if (cwd(1:1) /= '/') then
         ok = .false.
         return
      end if

      ! Drop a single leading './' so we get <cwd>/rest, not <cwd>/./rest.
      rel = directory
      if (len(rel) >= 2) then
         if (rel(1:2) == './') rel = rel(3:)
      end if
      ! '.' by itself (or './' stripped to empty) means CWD; avoid producing
      ! <cwd>/. or <cwd>/ in the URL.
      if (trim(rel) == '.' .or. len_trim(rel) == 0) then
         abs_dir = cwd
         return
      end if

      abs_dir = cwd//'/'//rel
   end subroutine resolve_abs_dir

   !> Initialise the global serializer (and optionally a read-reference
   !> serializer) by opening a dataset under `directory` with name
   !> `prefix`. The `backend` keyword selects the store format; when it is
   !> omitted the backend is resolved from the `PRESERF_BACKEND` environment
   !> variable, else the `'netcdf4'` default (see `ppser_resolve_backend`
   !> for the full precedence):
   !>   * `'netcdf4'` (default) — a plain NetCDF4 `.nc` file
   !>     (`directory/prefix.nc`).
   !>   * `'nczarr-v2'` — an NCZarr V2 `.zarr` directory store, opened via
   !>     a `file://directory/prefix.zarr#mode=nczarr,zarr2` URL. A relative
   !>     `directory` (e.g. `./ser_data`) is resolved to absolute against the
   !>     process CWD via POSIX `getcwd(3)` before the URL is built, so
   !>     nczarr-v2 accepts the same relative directories as the NetCDF4
   !>     backend; only a genuinely un-resolvable relative path (`getcwd(3)`
   !>     failed — e.g. the CWD was removed or is longer than the buffer)
   !>     aborts with a clear message. An
   !>     unrecognised `backend` aborts at this boundary. The same
   !>     group-per-savepoint schema serves both backends (see
   !>     dev/adr/0002-storage-model-mapping.md).
   !>
   !> **Output directory:** in write mode `directory` is created with
   !> `mkdir -p` semantics before `nf90_create` (issue #42), matching
   !> Serialbox — whose serializer creation made the output directory, so
   !> drop-in `!$SER INIT directory='...'` call sites (e.g. ICON) never
   !> mkdir it themselves. Without this a fresh run would abort inside
   !> `nf90_create` with netCDF's generic "Permission denied" (the real
   !> cause being the missing parent directory). The Python reference
   !> writer in `tests/_support/storage.py` likewise creates the directory
   !> with `mkdir(parents=True, exist_ok=True)`. Read mode does not create
   !> the directory: the store must already exist to be opened.
   !>
   !> `mode` is one of: 'w' (write, create or truncate), 'r' (read-only).
   !> Append mode ('a') is reserved but currently rejected — see
   !> src/preserf/fortran/README.md follow-ups.
   !>
   !> `mode` is **optional** for drop-in compatibility with pp_ser /
   !> Serialbox `!$SER INIT` call sites, which never pass it: Serialbox
   !> selects the mode separately via `!$SER MODE` → `ppser_set_mode`.
   !> When `mode` is omitted, the open mode is derived from the current
   !> runtime mode state a prior `ppser_set_mode` left behind — read /
   !> read-perturb (1 / 2) open read-only, write (0, the default when no
   !> mode was ever set) creates the store. When `mode` is given, it both
   !> drives the open and resets the runtime DATA mode to match (see
   !> below).
   !>
   !> When mode is 'r', the schema-version attribute on the root group is
   !> validated. In 'r' mode, `ppser_serializer_ref` is also populated:
   !>   * If `directory_ref` AND `prefix_ref` are both supplied, the
   !>     reference serializer opens that distinct store read-only.
   !>   * Otherwise it opens the same `directory/prefix` store read-only,
   !>     so pp_ser-generated DATA branches that use
   !>     `fs_read_field(ppser_serializer_ref, ...)` work without
   !>     further setup.
   !>
   !> When `directory_ref`/`prefix_ref` are supplied, the reference
   !> store is opened *before* the main store, so a wrong reference
   !> path aborts cleanly without truncating an existing target file
   !> in write mode.
   subroutine ppser_initialize(directory, prefix, mode, &
                               directory_ref, prefix_ref, &
                               singlefile, mpi_rank, rprecision, &
                               rperturb, realtype, archive, unique_id, &
                               backend, compression)
      character(len=*), intent(in) :: directory
      character(len=*), intent(in) :: prefix
      ! Optional for pp_ser / Serialbox `!$SER INIT` compatibility: those
      ! call sites never pass `mode` (it is set separately via `!$SER MODE`
      ! → ppser_set_mode). When absent, `eff_mode` below is derived from the
      ! current runtime mode state.
      character(len=*), intent(in), optional :: mode
      character(len=*), intent(in), optional :: directory_ref
      character(len=*), intent(in), optional :: prefix_ref
      ! Serialbox-compatible keywords pp_ser passes through from
      ! `!$SER INIT`. Defaults match Serialbox so existing call sites
      ! are unaffected when a keyword is absent.
      logical, intent(in), optional :: singlefile
      integer, intent(in), optional :: mpi_rank
      real(real64), intent(in), optional :: rprecision
      real(real64), intent(in), optional :: rperturb
      character(len=*), intent(in), optional :: realtype
      character(len=*), intent(in), optional :: archive
      integer, intent(in), optional :: unique_id
      ! Storage backend selector: 'netcdf4' (default) or
      ! 'nczarr-v2'. When omitted, resolved from the PRESERF_BACKEND env
      ! var, else the default. Threaded through to preserf_open_serializer,
      ! which turns it into the right on-disk URL / extension.
      character(len=*), intent(in), optional :: backend
      ! Store-wide compression request: 1..9 deflates each field-/tracer-data
      ! variable at that zlib level, 0 leaves the backend's default layout.
      ! When omitted, resolved from PRESERF_COMPRESSION, else off — see
      ! ppser_resolve_compression.
      integer, intent(in), optional :: compression

      ! Effective open mode passed to preserf_open_serializer. Deferred
      ! length so it mirrors `mode` exactly when present (preserving the
      ! existing unknown-mode validation), or holds the single-character
      ! mode derived from the runtime state when `mode` is omitted.
      character(len=:), allocatable :: eff_mode

      ! Effective storage backend, resolved (and validated) once here from
      ! the optional argument / PRESERF_BACKEND env var / default, then
      ! threaded through every open below so a session uses one backend.
      character(len=:), allocatable :: eff_backend

      ! Effective realtype: the `realtype` actual normalised with
      ! trim(adjustl(...)), mirroring `ppser_resolve_backend`. A
      ! fixed-length character actual can carry leading or trailing blanks;
      ! stripping both keeps the length guard, allowlist match, bad-value
      ! print, and the stored `ppser_realtype` consistent and tolerant of
      ! padding.
      character(len=:), allocatable :: eff_realtype

      ! Resolve the effective open mode. pp_ser's `!$SER INIT` never passes
      ! `mode`; Serialbox sets it earlier via `!$SER MODE` → ppser_set_mode,
      ! which lands in `ppser_mode_state`. Map that state to an open mode so
      ! an omitted `mode` keeps working: 1 (read) / 2 (read-perturb) open
      ! read-only, 0 (write, the default when nothing was set) creates the
      ! store.
      if (present(mode)) then
         eff_mode = mode
      else
         select case (ppser_mode_state)
         case (1, 2)
            eff_mode = 'r'
         case default
            eff_mode = 'w'
         end select
      end if

      ! Validate optional-argument coherence BEFORE creating/truncating
      ! the main store, so a partial-arg mistake doesn't trash an
      ! existing target file.
      if (present(directory_ref) .neqv. present(prefix_ref)) then
         write (error_unit, '(a)') 'preserf: ppser_initialize requires either both '// &
            'directory_ref and prefix_ref, or neither'
         error stop 1
      end if

      ! Resolve (and validate) the storage backend ONCE here, before any
      ! store is opened (selection precedence and validation live in
      ! `ppser_resolve_backend`). The resolved value is threaded into every
      ! open below, and logged in the INIT banner so the on-disk format is
      ! self-evident from the run log.
      eff_backend = ppser_resolve_backend(backend)
      write (*, '(a,a)') 'preserf: SERIALIZATION IS ON, backend=', eff_backend

      ! Resolve the store-wide compression level BEFORE any store is opened,
      ! so a bad level aborts without creating or truncating a file. Both
      ! backends support compression (issue #111): `nf90_def_var_deflate`
      ! creates a deflated variable on the netcdf4 backend and, on nczarr-v2,
      ! netcdf-c records the equivalent `zlib` Zarr codec in the array metadata,
      ! so the same mechanism serves both and no backend guard is needed here.
      !
      ! The nczarr-v2 path needs netcdf-c's NCZarr codec plugins to be
      ! resolvable at runtime (ADR 0014): they ship with conda-forge
      ! libnetcdf >= 4.10.1 and are found via HDF5_PLUGIN_PATH or the compiled
      ! default plugin dir, which the pixi environment provides. When they are
      ! absent the failure mode depends on the netcdf-c version: a recent build
      ! (>= 4.10.1) fails `nf90_def_var_deflate` with a filter error that the
      ! checked writes surface through `preserf_check_nf_with_msg`, but an
      ! OLDER build (e.g. the distro-apt libnetcdf 4.9.x, which the standalone
      ! CMake build still accepts — no version floor there) SILENTLY writes an
      ! uncompressed store with no error. A return-code check alone cannot catch
      ! that silent case, so for write + nczarr-v2 + compression the capability
      ! is probed up front below (preserf_probe_nczarr_deflate) and an
      ! unsupported runtime is rejected rather than silently dropping the
      ! caller's compression request. The probe runs BEFORE any store is opened
      ! so a broken runtime does not truncate an existing target store, and only
      ! a genuine missing-codec verdict (not an unrelated filesystem error)
      ! yields the "install plugins" diagnostic.
      !
      ! A zero-length `directory` is excluded from the probe so it gets
      ! `preserf_open_serializer`'s specific "nczarr-v2 backend requires a
      ! non-empty directory" error rather than a generic probe failure — the
      ! real open rejects it before writing, so there is no silent-uncompress
      ! risk in skipping the probe for it. A blank-padded directory (len > 0)
      ! still runs the probe, since the real open resolves it to the CWD and
      ! writes there.
      ppser_deflate_level = ppser_resolve_compression(compression)
      if (ppser_deflate_level > 0 .and. eff_backend == 'nczarr-v2' .and. &
          (eff_mode == 'w' .or. eff_mode == 'W') .and. len(directory) /= 0) then
         block
            integer :: probe_outcome, probe_ncerr
            character(len=:), allocatable :: probe_where
            call preserf_probe_nczarr_deflate(directory, probe_outcome, &
                                              probe_ncerr, probe_where)
            select case (probe_outcome)
            case (PRESERF_CODEC_UNAVAILABLE)
               write (error_unit, '(a)') &
                  'preserf: compression was requested on the nczarr-v2 '// &
                  'backend, but this netcdf-c runtime does not apply the '// &
                  'NCZarr deflate (zlib) codec — its codec plugins are not '// &
                  'resolvable.'
               write (error_unit, '(a)') &
                  'preserf: install a libnetcdf that ships the NCZarr codec '// &
                  'plugins (conda-forge libnetcdf >= 4.10.1) and make them '// &
                  'resolvable via HDF5_PLUGIN_PATH, or use backend=netcdf4 '// &
                  'for a compressed store.'
               error stop 1
            case (PRESERF_CODEC_PROBE_ERROR)
               ! An unrelated error (e.g. an unwritable output directory)
               ! prevented the probe: surface the actual cause rather than
               ! blaming the codec. A netCDF status routes through the standard
               ! checked-error path; a non-netCDF failure (e.g. mkdtemp) prints
               ! the operation directly.
               if (probe_ncerr /= NF90_NOERR) then
                  call preserf_check_nf_with_msg(probe_ncerr, probe_where)
               else
                  write (error_unit, '(a,a)') &
                     'preserf: could not verify nczarr-v2 compression support: ', &
                     trim(probe_where)
                  error stop 1
               end if
            end select
         end block
      end if

      ! Re-init lifecycle (issue #67). A second ppser_initialize in the
      ! same process without an intervening ppser_finalize must NOT just
      ! overwrite ppser_serializer%ncid: that would leak the previous
      ! file's open netCDF handle and abandon its store with the
      ! _preserf_savepoint_count attribute still at its creation-time 0
      ! (the count is only flushed by preserf_close_serializer), so the
      ! reader contract would see the previous store as empty.
      !
      ! Policy: AUTO-CLOSE, not hard-error. The open question in the issue
      ! is whether pp_ser-generated code legally re-inits in one process;
      ! ICON-style multi-domain runs do re-init per domain, so re-init is
      ! a supported flow and the friendly policy is to cleanly close the
      ! previous session first. preserf_close_serializer flushes
      ! _preserf_savepoint_count and releases the handle, and is a no-op
      ! when ncid == -1 (the first init, or after an explicit finalize),
      ! so this is safe to call unconditionally. Both the main and the
      ! reference serializer are closed, mirroring ppser_finalize.
      call preserf_close_serializer(ppser_serializer)
      call preserf_close_serializer(ppser_serializer_ref)

      ! Reset the module-level savepoint to its empty sentinel, matching
      ! ppser_finalize. ppser_savepoint carries an owner_ncid from the
      ! serializer that created it; left stale across a re-init it could
      ! match a recycled ncid on the fresh open and defeat
      ! require_savepoint_owner, letting a dangling grpid from the closed
      ! store reach nf90_put_var. No savepoint may outlive its serializer.
      ppser_savepoint%grpid = -1
      ppser_savepoint%idx = -1
      ppser_savepoint%owner_ncid = -1

      ! Behaviour-changing keywords: update the module state that
      ! pp_ser-generated REGISTER / DATA calls consume. `rprecision`
      ! is a Serialbox-compatible real tolerance value (e.g. the ICON
      ! caller passes `10.0**(-PRECISION(1.0))`, ~1e-6); it is accepted
      ! here for interface compatibility but not currently used — the
      ! real byte length is determined by `realtype` / the real kind.
      ! `realtype` is the type string passed to `fs_register_field`;
      ! `rperturb` feeds the read-perturb path via
      ! `ppser_zrperturb`.
      !
      ! Reset to the Serialbox defaults FIRST. All three of
      ! `ppser_reallength`, `ppser_realtype`, and `ppser_zrperturb` are
      ! module SAVE state, so without a reset an override from a prior
      ! init in the same process would stick across a later init that
      ! omits the keyword — the omitting init must see the documented
      ! default, not the stale override. (`ppser_reallength` is reset
      ! alongside `ppser_realtype` because it is re-derived from
      ! `realtype` below, so a stale length must not survive either.)
      ppser_reallength = PPSER_DEFAULT_REALLENGTH
      ppser_realtype = PPSER_DEFAULT_REALTYPE
      ppser_zrperturb = PPSER_DEFAULT_RPERTURB
      if (present(realtype)) then
         ! Normalise the same way as `backend` (see `ppser_resolve_backend`):
         ! a fixed-length character actual may carry leading/trailing blanks,
         ! so strip both before validating and storing. Using the normalised
         ! `eff_realtype` everywhere below keeps the length guard, allowlist
         ! match, bad-value message, and the stored `ppser_realtype` aligned
         ! and tolerant of padding (and keeps `ppser_realtype` in the form
         ! that `type_id_from_datatype`'s `trim(...)` matching expects).
         eff_realtype = trim(adjustl(realtype))
         ! `realtype` comes from a user-authored `!$SER INIT` directive,
         ! so reject an over-long value loudly rather than silently
         ! truncating it into the fixed-length `ppser_realtype` (which
         ! would then mis-register every real field).
         if (len(eff_realtype) > len(ppser_realtype)) then
            write (error_unit, '(a,i0,a)') &
               'preserf: realtype string exceeds ', len(ppser_realtype), &
               ' characters'
            error stop 1
         end if
         ! Derive the byte length from the type name so `ppser_reallength`
         ! is always consistent with `ppser_realtype`. Serialbox convention:
         ! 'float'/'single' → 4 bytes; 'double' → 8 bytes; 'real' → 8 bytes
         ! (the Serialbox default). Match case-insensitively (mirroring
         ! `type_id_from_datatype`'s `to_lower` on the datatype) so e.g.
         ! `realtype='FLOAT'` derives a length of 4 instead of keeping the
         ! default 8.
         !
         ! Validate at this user-facing boundary the same way `backend` is
         ! (see `ppser_resolve_backend`): an unrecognised name — e.g. a typo
         ! like 'flaot' — aborts here with a clear, INIT-attributable message
         ! that names the bad value, rather than being stored verbatim and
         ! blowing up much later inside `type_id_from_datatype` when
         ! `fs_register_field` runs (detached from the `!$SER INIT` that set
         ! it). Only after the name is accepted is `ppser_realtype` stored.
         select case (preserf_to_lower(eff_realtype))
         case ('float', 'single')
            ppser_reallength = 4
         case ('double', 'real')
            ppser_reallength = 8
         case default
            write (error_unit, '(a,a)') 'preserf: unknown realtype: ', eff_realtype
            write (error_unit, '(a)') &
               "preserf: realtype must be 'float', 'single', 'double' "// &
               "or 'real' (case-insensitive)"
            error stop 1
         end select
         ppser_realtype = eff_realtype
      end if
      if (present(rperturb)) ppser_zrperturb = rperturb

      ! Open the read-only reference store FIRST when an explicit
      ! `directory_ref`/`prefix_ref` pair is supplied. In write or
      ! append mode the main `nf90_create` truncates the target file
      ! on success, so a wrong reference path discovered after the
      ! main open would have already destroyed the user's data. By
      ! opening the reference first, a bad reference path aborts
      ! cleanly without touching the writable target.
      if (present(directory_ref) .and. present(prefix_ref)) then
         call preserf_open_serializer(ppser_serializer_ref, &
                                      directory_ref, prefix_ref, 'r', &
                                      rank=mpi_rank, backend=eff_backend)
      end if

      ! Thread the metadata-only keywords into the open so they are
      ! recorded in `_preserf_*` root attributes at store-creation time,
      ! alongside the other housekeeping attrs (single-sourced in
      ! preserf_write_root_housekeeping). They are written only on the
      ! 'w' path; read-mode opens ignore them, so the read-only reference
      ! store below is left untouched.
      call preserf_open_serializer(ppser_serializer, directory, prefix, &
                                   eff_mode, &
                                   rank=mpi_rank, singlefile=singlefile, &
                                   archive=archive, unique_id=unique_id, &
                                   backend=eff_backend)

      if (.not. (present(directory_ref) .and. present(prefix_ref))) then
         if (eff_mode == 'r' .or. eff_mode == 'R') then
            ! pp_ser-generated read/read-perturb DATA branches call
            ! `fs_read_field(ppser_serializer_ref, ...)`. In a plain
            ! read-mode init without explicit reference args, point
            ! the ref serializer at the same store so those branches
            ! just work. Both serializers open their own netCDF
            ! handle to the same on-disk file (HDF5 allows multiple
            ! read-only opens).
            call preserf_open_serializer(ppser_serializer_ref, &
                                         directory, prefix, 'r', &
                                         rank=mpi_rank, backend=eff_backend)
         end if
      end if

      ! When `mode` is given explicitly, default the runtime DATA mode to
      ! match the open mode, so pp_ser-generated `SELECT CASE
      ! (ppser_get_mode())` blocks take the matching branch out of the box:
      ! 'w' → 0 (write), 'r' → 1 (read). Callers that want read-perturb
      ! (mode 2) or some other override still need to call
      ! `ppser_set_mode(...)` explicitly. Without this default, a read-only
      ! init would leave the mode at 0 and a generated DATA block would
      ! attempt to write into the read-only store.
      !
      ! When `mode` is omitted, the runtime mode state set earlier by
      ! `ppser_set_mode` (`!$SER MODE`) is authoritative and left untouched
      ! — `eff_mode` was derived from it above, so the open already matches.
      ! In particular read-perturb (2) is preserved here; a blind 'r' → 1
      ! sync would otherwise clobber it back to plain read.
      if (present(mode)) then
         select case (mode)
         case ('w', 'W')
            ppser_mode_state = 0
         case ('r', 'R')
            ppser_mode_state = 1
         end select
      end if

      ! Re-enable the ON/OFF gate. The flag is module SAVE state and
      ! survives a previous ppser_finalize, so a caller that ran
      ! fs_disable_serialization() before its last finalize would
      ! otherwise leave every subsequent fs_* call in this process a
      ! silent no-op even after a fresh INIT.
      serialisation_enabled = 1

      ! Start the tracer registry empty (ADR 0003 §3). It is module SAVE
      ! state, so a tracer registered before a prior finalize would
      ! otherwise carry into this session and get re-emitted.
      call ppser_reset_tracers()
      call ppser_reset_kbuffers()

      ! Verbosity is a runtime knob; start each session at the default so
      ! a prior `!$SER OPTION verbosity=` does not stick across a re-init.
      ppser_verbosity = 0
   end subroutine ppser_initialize

   !> Close the dataset(s) opened by ppser_initialize.
   subroutine ppser_finalize()
      call preserf_close_serializer(ppser_serializer)
      call preserf_close_serializer(ppser_serializer_ref)
      ppser_savepoint%grpid = -1
      ppser_savepoint%idx = -1
      ppser_savepoint%owner_ncid = -1
      ppser_mode_state = 0
      call ppser_reset_tracers()
      call ppser_reset_kbuffers()
      ! Also restore the ON/OFF gate to its default. ppser_initialize
      ! re-sets this on every fresh session as belt-and-braces, but
      ! resetting here too means an explicit finalize + later code
      ! that touches fs_* without a fresh init at least starts from
      ! a clean state.
      serialisation_enabled = 1
      ! The compression level is module SAVE state resolved by each
      ! `ppser_initialize`; clearing it here keeps an fs_* call after a
      ! finalize from deflating against a level whose session has ended.
      ppser_deflate_level = 0
   end subroutine ppser_finalize

   function ppser_get_mode() result(m)
      integer :: m
      m = ppser_mode_state
   end function ppser_get_mode

   !> Empty the built-in tracer registry (ADR 0003 §3). Called on every
   !> fresh `ppser_initialize` and on `ppser_finalize` so a tracer
   !> registered in a previous session does not leak into the next one.
   !> Only nullifies the data pointers and clears metadata — the registry
   !> holds pointers to caller-owned TARGET arrays and owns no storage to
   !> release.
   subroutine ppser_reset_tracers()
      integer :: i
      ! Only nullify — the registry does not own the pointed-to host arrays.
      do i = 1, ppser_tracer_count
         ppser_tracers(i)%name = ''
         ppser_tracers(i)%stype = ''
         ppser_tracers(i)%rank = 0
         ppser_tracers(i)%fshape = 0
         nullify (ppser_tracers(i)%d1)
         nullify (ppser_tracers(i)%d2)
         nullify (ppser_tracers(i)%d3)
         nullify (ppser_tracers(i)%d4)
      end do
      ppser_tracer_count = 0
   end subroutine ppser_reset_tracers

   !> Drop every active k-buffer (DATA_KBUFF, ADR 0003 §5). Called on a
   !> fresh `ppser_initialize` and on `ppser_finalize`; a buffer still
   !> active here means a k-loop was left incomplete, so releasing it
   !> avoids leaking the partial accumulation into the next session.
   subroutine ppser_reset_kbuffers()
      integer :: i
      do i = 1, ppser_kbuff_count
         if (allocated(ppser_kbuffers(i)%buffer)) &
            deallocate (ppser_kbuffers(i)%buffer)
         ppser_kbuffers(i)%grpid = -1
         ppser_kbuffers(i)%name = ''
         ppser_kbuffers(i)%full_rank = 0
         ppser_kbuffers(i)%fshape = 0
         ppser_kbuffers(i)%slice_size = 0
         ppser_kbuffers(i)%k_size = 0
         ppser_kbuffers(i)%filled = 0
      end do
      ppser_kbuff_count = 0
   end subroutine ppser_reset_kbuffers

   !> Set the runtime DATA mode. Only 0 (write), 1 (read), and 2
   !> (read-perturb) are accepted; pp_ser-generated SELECT CASE blocks
   !> only branch on these three values, so silently storing an
   !> out-of-range mode would make subsequent DATA directives behave
   !> as no-ops without explanation.
   subroutine ppser_set_mode(m)
      integer, intent(in) :: m
      if (m < 0 .or. m > 2) then
         write (error_unit, '(a,i0,a)') &
            'preserf: ppser_set_mode(', m, &
            ') is out of range; expected 0 (write), 1 (read), '// &
            'or 2 (read-perturb)'
         error stop 1
      end if
      ppser_mode_state = m
   end subroutine ppser_set_mode

   ! -------------------------------------------------------------------------
   ! Internal helpers
   ! -------------------------------------------------------------------------

   subroutine preserf_open_serializer(s, directory, prefix, mode, rank, &
                                      singlefile, archive, unique_id, &
                                      backend)
      type(t_serializer), intent(inout) :: s
      character(len=*), intent(in) :: directory
      character(len=*), intent(in) :: prefix
      character(len=*), intent(in) :: mode
      integer, intent(in), optional :: rank
      ! Metadata-only `!$SER INIT` keywords, recorded as root attributes
      ! on the 'w' path only (ignored when opening read-only).
      logical, intent(in), optional :: singlefile
      character(len=*), intent(in), optional :: archive
      integer, intent(in), optional :: unique_id
      ! Storage backend; defaults to PPSER_DEFAULT_BACKEND.
      character(len=*), intent(in), optional :: backend

      character(len=:), allocatable :: path, base, eff_backend
      character(len=32) :: rank_suffix
      integer :: ncerr, version, unused_version

      eff_backend = PPSER_DEFAULT_BACKEND
      if (present(backend)) eff_backend = backend

      ! `mpi_rank` maps to a `_rank<n>` suffix on the on-disk store
      ! name (storage_mapping.md §9) so parallel runs write one store
      ! per rank instead of clobbering a shared file. The suffix is
      ! applied here, the single point where the path is built, and
      ! only to the store name — the logical `prefix` recorded in the
      ! `_preserf_serialbox_prefix` root attribute stays unsuffixed.
      ! `base` is the suffixed store name shared by both backends; the
      ! backend only decides the extension / URL wrapper below.
      if (present(rank)) then
         write (rank_suffix, '(a,i0)') '_rank', rank
         base = trim(prefix)//trim(rank_suffix)
      else
         base = trim(prefix)
      end if

      ! Build the on-disk target per backend. NetCDF4 is a plain `.nc`
      ! file path; NCZarr V2 is a `file://...#mode=nczarr,zarr2` URL onto
      ! a `.zarr` directory store, matching open_url_for() in
      ! tests/_support/storage.py so writer and reader agree. The mode
      ! query is what makes netcdf-c dispatch to the NCZarr backend, so
      ! the nf90_create / nf90_open flags below stay NF90_NETCDF4 /
      ! NF90_NOWRITE for both backends.
      select case (eff_backend)
      case ('netcdf4')
         path = trim(directory)//'/'//base//'.nc'
      case ('nczarr-v2')
         ! NCZarr's file:// URL needs an absolute directory: 'file://'
         ! prepended to an absolute '/dir' yields the well-formed
         ! file:///dir, but a relative directory would be parsed as
         ! file://<authority>/... and silently target the wrong store. So
         ! resolve a relative `directory` to absolute via resolve_abs_dir()
         ! (see its header for why this matches the NetCDF4 backend, and how
         ! an un-resolvable path is handled) before building the URL.
         block
            character(len=:), allocatable :: abs_dir
            logical :: resolved

            if (len(directory) == 0) then
               write (error_unit, '(a)') &
                  'preserf: nczarr-v2 backend requires a non-empty directory'
               error stop 1
            end if
            call resolve_abs_dir(trim(directory), abs_dir, resolved)
            if (.not. resolved) then
               write (error_unit, '(a,a,a)') &
                  "preserf: nczarr-v2 backend could not resolve the relative "// &
                  "directory '", trim(directory), &
                  "' to an absolute path (getcwd(3) failed: the current "// &
                  "working directory may have been removed or be longer "// &
                  "than the buffer)"
               error stop 1
            end if
            ! The URL is built by raw concatenation, not URI-encoded like
            ! open_url_for()'s Path.as_uri() on the Python side. Characters
            ! that carry syntactic meaning in a `file://...#mode=...` URL
            ! (space, '#', '?', '%') would either break the URL or be decoded
            ! to a different on-disk path than the NetCDF4 backend uses for
            ! the same inputs, so reject them with a clear message rather than
            ! silently targeting the wrong store. The check runs on the
            ! resolved absolute directory so an unsafe character introduced
            ! by the CWD is caught too. pp_ser-generated paths are simple, so
            ! this is a precondition, not a functional limit.
            if (uri_unsafe_char(abs_dir) /= 0) then
               write (error_unit, '(a,a,a)') &
                  "preserf: nczarr-v2 directory contains a character that "// &
                  "needs URI-encoding (space, #, ? or %): '", abs_dir, "'"
               error stop 1
            end if
            if (uri_unsafe_char(base) /= 0) then
               write (error_unit, '(a,a,a)') &
                  "preserf: nczarr-v2 store name contains a character that "// &
                  "needs URI-encoding (space, #, ? or %): '", base, "'"
               error stop 1
            end if
            path = 'file://'//abs_dir//'/'//base//'.zarr#mode=nczarr,zarr2'
         end block
      case default
         ! ppser_initialize validates the backend up front, so this is a
         ! defensive guard for any other internal caller.
         write (error_unit, '(a,a)') 'preserf: unknown backend: ', eff_backend
         error stop 1
      end select

      select case (mode)
      case ('w', 'W')
         ! Create `directory` (mkdir -p semantics) before nf90_create,
         ! matching Serialbox: its serializer creation made the output
         ! directory, so real `!$SER INIT directory='...'` call sites (and
         ! the runscripts that drive them) never mkdir it. Without this a
         ! fresh run aborts inside nf90_create with netCDF's generic
         ! "Permission denied" (the real cause is the missing parent dir).
         ! Only the 'w' path needs it — a read open requires the store to
         ! already exist. For nczarr-v2 the `.zarr` store is itself a
         ! directory under `directory`, so creating `directory` (its parent)
         ! is the right target there too.
         call preserf_ensure_directory(directory)
         ncerr = nf90_create(path, NF90_NETCDF4, s%ncid)
         call preserf_check_nf_with_msg(ncerr, 'nf90_create '//path)
         s%writable = .true.
         call preserf_write_root_housekeeping(s, prefix, singlefile, &
                                              archive, unique_id)
         call preserf_create_skeleton_groups(s)

      case ('r', 'R')
         ncerr = nf90_open(path, NF90_NOWRITE, s%ncid)
         call preserf_check_nf_with_msg(ncerr, 'nf90_open '//path)
         s%writable = .false.
         call preserf_validate_schema_version(s, version)
         call preserf_resolve_skeleton_groups(s)

      case ('a', 'A')
         ! Append mode requires resuming next_sp_index by scanning the
         ! existing /savepoints/sp_NNNNNN groups, which needs an
         ! nf90_inq_grps call shape that the netcdf-fortran 4.5.x
         ! wrapper makes awkward (see src/preserf/fortran/README.md
         ! follow-ups). Until that is implemented, 'a' is rejected
         ! rather than silently corrupting _preserf_savepoint_count
         ! (which would be rewritten to 0 on close).
         write (error_unit, '(a)') &
            'preserf: append mode (a) is not yet supported; '// &
            'use w (create) or r (read)'
         error stop 1

      case default
         write (error_unit, '(a,a)') 'preserf: unknown open mode: ', mode
         error stop 1
      end select
      ! `version` is only set on the read path; silence the unused-variable
      ! warning on write-path opens via the project's standard unused-symbol
      ! idiom: an unreachable read into a discard local (`if (.false.) ...`).
      if (.false.) unused_version = version
   end subroutine preserf_open_serializer

   !> Create `directory` with `mkdir -p` semantics before a write-mode
   !> open, so a fresh run does not abort inside `nf90_create` on a missing
   !> parent directory (issue #42). Serialbox's serializer creation made
   !> the directory, so drop-in `!$SER INIT directory='...'` call sites
   !> never do; preserf must match that behaviour.
   !>
   !> Fortran has no intrinsic mkdir, so the portable approach is
   !> `EXECUTE_COMMAND_LINE` with the platform `mkdir`. `mkdir -p` is a
   !> no-op when the directory already exists, so re-initialising over an
   !> existing store is fine. An empty `directory` is skipped here rather
   !> than running `mkdir -p ''`: with the netcdf4 backend the store path
   !> is built as `trim(directory)//'/'//<prefix>.nc`, so an empty
   !> `directory` yields the root-anchored `/<prefix>.nc` (it does NOT mean
   !> "current working directory"); there is no parent directory for
   !> preserf to create in that case, so the skip is correct.
   !>
   !> A failed `mkdir` (`exitstat /= 0`) or a shell that could not be
   !> launched (`cmdstat /= 0`) aborts with a clear message that names the
   !> directory, rather than letting the subsequent `nf90_create` fail with
   !> netCDF's generic "Permission denied".
   subroutine preserf_ensure_directory(directory)
      character(len=*), intent(in) :: directory
      integer :: exitstat, cmdstat
      character(len=256) :: cmdmsg

      if (len_trim(directory) == 0) return

      ! Single-quote the path so spaces and shell metacharacters are taken
      ! literally; embedded single quotes are escaped via the standard
      ! '\'' close-reopen idiom so a quote in the path cannot break out of
      ! the quoting. `--` terminates option parsing so a path beginning with
      ! `-` is treated as an operand rather than a `mkdir` flag.
      call execute_command_line( &
         "mkdir -p -- '"//replace_single_quotes(trim(directory))//"'", &
         wait=.true., exitstat=exitstat, cmdstat=cmdstat, cmdmsg=cmdmsg)

      if (cmdstat /= 0) then
         write (error_unit, '(a,a,a,a)') &
            'preserf: could not run mkdir for output directory ', &
            trim(directory), ': ', trim(cmdmsg)
         error stop 1
      end if
      if (exitstat /= 0) then
         ! Note: the Fortran standard only guarantees `cmdmsg` is defined
         ! when `cmdstat /= 0`. Here the command ran (`cmdstat == 0`) but
         ! `mkdir` returned a non-zero exit status, so `cmdmsg` may be
         ! undefined and must not be read; report only the exit status.
         write (error_unit, '(a,a,a,i0,a)') &
            'preserf: failed to create output directory ', &
            trim(directory), ' (mkdir exit status ', exitstat, ')'
         error stop 1
      end if
   end subroutine preserf_ensure_directory

   !> Return `s` with every single quote replaced by the shell-safe
   !> close-reopen escape `'\''`, so the result can be embedded inside a
   !> single-quoted shell word. Used by preserf_ensure_directory to pass an
   !> arbitrary directory path to `mkdir -p` without shell injection.
   pure function replace_single_quotes(s) result(out)
      character(len=*), intent(in) :: s
      character(len=:), allocatable :: out
      integer :: i
      out = ''
      do i = 1, len(s)
         if (s(i:i) == "'") then
            out = out//"'\''"
         else
            out = out//s(i:i)
         end if
      end do
   end function replace_single_quotes

   !> Probe whether a compression ("deflate"/zlib) request actually takes
   !> effect on an nczarr-v2 store in this runtime (issue #111 / ADR 0014).
   !>
   !> netcdf-c only applies (and reads back) an NCZarr codec when its codec
   !> plugins are resolvable (conda-forge libnetcdf >= 4.10.1, found via
   !> HDF5_PLUGIN_PATH or the compiled default plugin dir). A libnetcdf that
   !> lacks them behaves one of two ways: a recent build fails with a
   !> filter-class error (netcdf-c's `NC_ENOFILTER` / `NC_EFILTER`, matched via
   !> the local `PRESERF_NC_*` parameters), while an older build (e.g. distro-apt
   !> 4.9.x) silently writes an uncompressed store with no error — so a
   !> return-code check alone cannot catch the silent case. This writes a tiny
   !> chunked + deflated variable into a private probe directory, reopens it, and
   !> checks whether the deflate filter is actually present on read-back. All
   !> netCDF calls are raw and every error is tolerated, so the probe never
   !> aborts the caller.
   !>
   !> The probe directory is created with POSIX `mkdtemp(3)` via
   !> `preserf_make_probe_tmpdir`, which places it under a short system-temp base
   !> (`$TMPDIR`, else `/tmp`) and falls back to `directory` only if that base is
   !> unusable. Because the probe does not depend on `directory` (its path, and
   !> hence the capability verdict, is independent of the output location), the
   !> caller runs it for every compressed nczarr init whose `directory` is
   !> non-empty — a blank-padded or URI-unsafe `directory` still probes, and the
   !> real store open then emits its own specific error for a bad output
   !> directory; a zero-length `directory` is excluded by the caller so it
   !> reaches `preserf_open_serializer`'s "nczarr-v2 backend requires a non-empty
   !> directory" error directly. The name is
   !> unique and caller-owned, so concurrent per-rank writers (the `mpi_rank`
   !> `_rank<n>` store suffix) cannot collide on or delete each other's in-flight
   !> probe, and the probe removes only the directory it created — never a
   !> pre-existing path.
   !>
   !> Outcome (see the PRESERF_CODEC_* parameters):
   !>   * `PRESERF_CODEC_OK` — compression works.
   !>   * `PRESERF_CODEC_UNAVAILABLE` — the codec is genuinely missing (a
   !>     filter-class error, or the deflate silently not applied). Only this
   !>     outcome should yield the "install plugins / set HDF5_PLUGIN_PATH"
   !>     diagnostic.
   !>   * `PRESERF_CODEC_PROBE_ERROR` — some OTHER failure prevented a verdict
   !>     (e.g. an unwritable probe base / output directory failing `nf90_create`
   !>     or directory creation). `probe_ncerr` carries the netCDF status (or
   !>     NF90_NOERR for a non-netCDF failure such as mkdtemp) and `probe_where`
   !>     the failing operation, so the caller surfaces the real error rather
   !>     than mislabelling it a codec failure.
   subroutine preserf_probe_nczarr_deflate(directory, outcome, probe_ncerr, &
                                           probe_where)
      use netcdf
      character(len=*), intent(in) :: directory
      integer, intent(out) :: outcome
      integer, intent(out) :: probe_ncerr
      character(len=:), allocatable, intent(out) :: probe_where
      character(len=:), allocatable :: url, tmpdir
      logical :: made
      integer :: ncerr, close_err, ncid, did, vid, shuffle, deflate, level
      real(real64) :: probe_data(8)
      integer :: p

      outcome = PRESERF_CODEC_OK
      probe_ncerr = NF90_NOERR
      probe_where = ''

      ! Create a unique, exclusively-owned probe directory. It is placed in a
      ! short system-temp base (independent of the output directory's length),
      ! so a deeply nested but legal output path can never push the probe path
      ! past PATH_MAX and spuriously fail the probe; it falls back to the output
      ! directory only if the temp base is unusable, and that fallback is
      ! tolerant (never aborts) so this routine always returns a classified
      ! outcome (see preserf_make_probe_tmpdir). Because the probe no longer
      ! depends on the output directory's shape, the caller runs it for every
      ! write + nczarr-v2 + compression init whose directory is non-empty — a
      ! blank-padded directory still runs the probe (the real open resolves it to
      ! the CWD and writes there), while a zero-length directory is excluded by
      ! the caller so it gets the real open's specific "requires a non-empty
      ! directory" error. The capability verdict (codec present or not) is a
      ! property of the netcdf-c runtime, independent of where the probe writes.
      call preserf_make_probe_tmpdir(directory, tmpdir, made)
      if (.not. made) then
         outcome = PRESERF_CODEC_PROBE_ERROR
         probe_ncerr = NF90_NOERR
         probe_where = 'creating a temporary directory for the NCZarr '// &
                       'compression capability probe'
         return
      end if

      do p = 1, 8
         probe_data(p) = real(p, real64)
      end do
      url = 'file://'//tmpdir//'/probe.zarr#mode=nczarr,zarr2'

      ! Define a chunked + deflated variable, keeping the FIRST error and the
      ! operation that produced it. A filter-class status (at any step,
      ! including the flush at close) means the codec is missing; any other
      ! error is an environment/filesystem problem the caller should surface.
      ncerr = nf90_create(url, NF90_NETCDF4, ncid)
      if (ncerr /= NF90_NOERR) then
         call classify_probe_error(ncerr, 'nf90_create (compression probe)', &
                                   outcome, probe_ncerr, probe_where)
         call preserf_remove_dir(tmpdir)
         return
      end if

      ncerr = nf90_def_dim(ncid, 'x', 8, did)
      probe_where = 'nf90_def_dim (compression probe)'
      if (ncerr == NF90_NOERR) then
         ncerr = nf90_def_var(ncid, 'v', NF90_DOUBLE, [did], vid)
         probe_where = 'nf90_def_var (compression probe)'
      end if
      if (ncerr == NF90_NOERR) then
         ncerr = nf90_def_var_chunking(ncid, vid, NF90_CHUNKED, [4])
         probe_where = 'nf90_def_var_chunking (compression probe)'
      end if
      if (ncerr == NF90_NOERR) then
         ncerr = nf90_def_var_deflate(ncid, vid, shuffle=0, deflate=1, &
                                      deflate_level=1)
         probe_where = 'nf90_def_var_deflate (compression probe)'
      end if
      if (ncerr == NF90_NOERR) then
         ncerr = nf90_enddef(ncid)
         probe_where = 'nf90_enddef (compression probe)'
      end if
      if (ncerr == NF90_NOERR) then
         ncerr = nf90_put_var(ncid, vid, probe_data)
         probe_where = 'nf90_put_var (compression probe)'
      end if
      ! Always close to release the handle; a codec resolved only at flush
      ! surfaces its error here, so fold the close status in when no earlier
      ! step failed.
      close_err = nf90_close(ncid)
      if (ncerr == NF90_NOERR .and. close_err /= NF90_NOERR) then
         ncerr = close_err
         probe_where = 'nf90_close (compression probe)'
      end if

      if (ncerr /= NF90_NOERR) then
         ! Copy `probe_where` into a separate actual: classify_probe_error's
         ! `where` (intent in) and `probe_where` (intent out) must not alias.
         block
            character(len=:), allocatable :: failed_op
            failed_op = probe_where
            call classify_probe_error(ncerr, failed_op, outcome, probe_ncerr, &
                                      probe_where)
         end block
         call preserf_remove_dir(tmpdir)
         return
      end if

      ! The write succeeded with no error; reopen and confirm the deflate filter
      ! actually applied (the silent-drop case leaves it off with no error).
      ncerr = nf90_open(url, NF90_NOWRITE, ncid)
      if (ncerr /= NF90_NOERR) then
         call classify_probe_error(ncerr, 'nf90_open (compression probe)', &
                                   outcome, probe_ncerr, probe_where)
         call preserf_remove_dir(tmpdir)
         return
      end if
      ncerr = nf90_inq_varid(ncid, 'v', vid)
      if (ncerr == NF90_NOERR) &
         ncerr = nf90_inq_var_deflate(ncid, vid, shuffle, deflate, level)
      if (ncerr /= NF90_NOERR) then
         call classify_probe_error(ncerr, &
                                   'nf90_inq_var_deflate (compression probe)', &
                                   outcome, probe_ncerr, probe_where)
      else if (deflate /= 1) then
         ! Written and read back cleanly, but the filter was silently dropped:
         ! the codec is unavailable (older netcdf-c without the plugins).
         outcome = PRESERF_CODEC_UNAVAILABLE
         probe_ncerr = NF90_NOERR
         probe_where = ''
      end if
      close_err = nf90_close(ncid)

      call preserf_remove_dir(tmpdir)
   end subroutine preserf_probe_nczarr_deflate

   !> Classify a netCDF status from the compression probe into a codec outcome.
   !> A filter-class status (netcdf-c's `NC_ENOFILTER` / `NC_EFILTER`, held as
   !> the local `PRESERF_NC_*` parameters) means the NCZarr codec is unavailable;
   !> anything else is an environment/filesystem error the caller should surface
   !> verbatim through `preserf_check_nf_with_msg`.
   subroutine classify_probe_error(ncerr, where, outcome, probe_ncerr, &
                                   probe_where)
      integer, intent(in) :: ncerr
      character(len=*), intent(in) :: where
      integer, intent(out) :: outcome
      integer, intent(out) :: probe_ncerr
      character(len=:), allocatable, intent(out) :: probe_where

      if (ncerr == PRESERF_NC_ENOFILTER .or. ncerr == PRESERF_NC_EFILTER) then
         outcome = PRESERF_CODEC_UNAVAILABLE
         probe_ncerr = NF90_NOERR
         probe_where = ''
      else
         outcome = PRESERF_CODEC_PROBE_ERROR
         probe_ncerr = ncerr
         probe_where = where
      end if
   end subroutine classify_probe_error

   !> Resolve a short, absolute base directory for the compression probe's
   !> throwaway store: `$TMPDIR` when it is set to an absolute path (trailing
   !> slashes trimmed), else `/tmp`. Using a system-temp base keeps the probe
   !> path short and independent of the (arbitrarily long) output directory, so
   !> a deeply nested but legal output path cannot push the probe path past
   !> PATH_MAX. preserf is POSIX-only (see the runtime README), so `/tmp` is a
   !> safe fallback.
   subroutine preserf_system_tmpdir(base)
      character(len=:), allocatable, intent(out) :: base
      ! Generous buffer; an over-long / truncated TMPDIR falls back to /tmp.
      character(len=4096) :: env_value
      integer :: env_stat

      call get_environment_variable('TMPDIR', value=env_value, status=env_stat)
      if (env_stat == 0) then
         base = trim(adjustl(env_value))
         ! Drop trailing slashes so the template is `<base>/.preserf_codec_...`.
         do while (len(base) > 1)
            if (base(len(base):len(base)) /= '/') exit
            base = base(1:len(base) - 1)
         end do
         if (len(base) > 0) then
            if (base(1:1) == '/') return
         end if
      end if
      base = '/tmp'
   end subroutine preserf_system_tmpdir

   !> Create the compression probe's unique, caller-owned temporary directory.
   !>
   !> It is placed under a short system-temp base (`preserf_system_tmpdir`) so
   !> the probe path never scales with the output directory's length. Only if
   !> that base is unusable (e.g. a full or unwritable `/tmp`) does it fall back
   !> to the output directory — resolved exactly as the real open resolves it
   !> (`resolve_abs_dir(trim(...))`, mapping a blank value to the CWD). The
   !> fallback is fully tolerant: it mkdir -p's the parent directly (NOT via the
   !> error-stopping `preserf_ensure_directory`) and simply reports `ok=.false.`
   !> on any failure, so the probe never aborts from inside itself and a broken
   !> system-temp alone does not block a write the output directory would
   !> accept. `ok` is `.false.` (and `tmpdir` unallocated) only when neither
   !> base can host the probe directory.
   subroutine preserf_make_probe_tmpdir(out_directory, tmpdir, ok)
      character(len=*), intent(in) :: out_directory
      character(len=:), allocatable, intent(out) :: tmpdir
      logical, intent(out) :: ok
      character(len=:), allocatable :: base, abs_dir
      logical :: resolved
      integer :: exitstat, cmdstat
      character(len=256) :: cmdmsg

      ok = .false.
      call preserf_system_tmpdir(base)
      if (len(base) > 0) then
         if (uri_unsafe_char(base) == 0) call preserf_make_probe_dir(base, &
                                                                     tmpdir, ok)
      end if
      if (ok) return

      ! Fallback: the output directory, resolved the way the real open does —
      ! but done TOLERANTLY (never `error stop`) so the caller's probe keeps its
      ! no-abort contract and returns a classified PRESERF_CODEC_PROBE_ERROR
      ! rather than dying here with a generic message. Any failure just leaves
      ! `ok = .false.`.
      if (len(out_directory) == 0) return
      call resolve_abs_dir(trim(out_directory), abs_dir, resolved)
      if (.not. resolved) return
      if (uri_unsafe_char(abs_dir) /= 0) return
      ! mkdtemp needs the parent to exist; mkdir -p it directly (NOT via the
      ! error-stopping preserf_ensure_directory), tolerating a failure. Operate
      ! on the RESOLVED `abs_dir` — the same directory resolve_abs_dir produced
      ! and that preserf_make_probe_dir probes below — not the raw
      ! `out_directory`; otherwise a blank / whitespace-only value (which
      ! resolves to the CWD) would become `mkdir -p -- ''` and fail, falsely
      ! rejecting a run the real open would resolve to the CWD and write fine.
      call execute_command_line( &
         "mkdir -p -- '"//replace_single_quotes(abs_dir)//"'", &
         wait=.true., exitstat=exitstat, cmdstat=cmdstat, cmdmsg=cmdmsg)
      if (cmdstat /= 0 .or. exitstat /= 0) return
      call preserf_make_probe_dir(abs_dir, tmpdir, ok)
   end subroutine preserf_make_probe_tmpdir

   !> Create a unique, caller-owned directory `<parent_abs>/.preserf_codec_XXXXXX`
   !> via POSIX `mkdtemp(3)` and return its resolved path. `ok` is `.false.` (and
   !> `tmpdir` left unallocated) if mkdtemp fails. Each default-kind character is
   !> converted to/from `c_char` by code point (not by assuming the kinds match),
   !> mirroring `resolve_abs_dir`'s getcwd handling.
   subroutine preserf_make_probe_dir(parent_abs, tmpdir, ok)
      character(len=*), intent(in) :: parent_abs
      character(len=:), allocatable, intent(out) :: tmpdir
      logical, intent(out) :: ok
      ! The C buffer is sized from the actual template length (+1 for the NUL),
      ! NOT a fixed cap, so a deeply-nested but legal output path (valid under
      ! PATH_MAX) is not spuriously rejected into a PROBE_ERROR abort when the
      ! real, shorter store path would open fine. mkdtemp replaces the trailing
      ! 'XXXXXX' in place without changing the length.
      character(kind=c_char), allocatable :: cbuf(:)
      character(len=:), allocatable :: templ
      character(len=1) :: ch
      integer :: i, n

      ok = .false.
      templ = trim(parent_abs)//'/.preserf_codec_XXXXXX'
      n = len(templ)
      allocate (cbuf(n + 1))
      do i = 1, n
         cbuf(i) = char(ichar(templ(i:i)), kind=c_char)
      end do
      cbuf(n + 1) = c_null_char

      if (.not. c_associated(c_mkdtemp(cbuf))) return

      ! mkdtemp rewrote the XXXXXX in place; copy the created path back out.
      tmpdir = ''
      do i = 1, size(cbuf)
         if (cbuf(i) == c_null_char) exit
         ch = char(ichar(cbuf(i)))
         tmpdir = tmpdir//ch
      end do
      ok = (len(tmpdir) > 0)
   end subroutine preserf_make_probe_dir

   !> Remove a directory tree created by this module (the compression probe's
   !> `mkdtemp` directory). Best-effort: a failed removal does not change any
   !> result. The path is single-quoted (and embedded quotes escaped) and `--`
   !> terminates option parsing, matching `preserf_ensure_directory`.
   subroutine preserf_remove_dir(dir)
      character(len=*), intent(in) :: dir
      integer :: exitstat, cmdstat
      character(len=256) :: cmdmsg

      if (len_trim(dir) == 0) return
      call execute_command_line( &
         "rm -rf -- '"//replace_single_quotes(trim(dir))//"'", &
         wait=.true., exitstat=exitstat, cmdstat=cmdstat, cmdmsg=cmdmsg)
   end subroutine preserf_remove_dir

   subroutine preserf_close_serializer(s)
      type(t_serializer), intent(inout) :: s
      integer :: ncerr
      integer(int32) :: savepoint_count
      logical :: entered_define_mode

      if (s%ncid /= -1) then
         if (s%writable) then
            ! Refresh the savepoint count attribute before closing.
            !
            ! On NETCDF4 (HDF5-backed) datasets nf90_redef is a no-op
            ! and returns NF90_NOERR; on classic datasets it actually
            ! enters define mode. Some files may already be in define
            ! mode from earlier writes, in which case redef returns
            ! NF90_EINDEFINE — we treat that as a no-op too. Any
            ! other return code is unexpected and aborts the close
            ! rather than silently skipping the metadata refresh.
            ncerr = nf90_redef(s%ncid)
            if (ncerr == NF90_NOERR) then
               entered_define_mode = .true.
            else if (ncerr == NF90_EINDEFINE) then
               entered_define_mode = .false.
            else
               call preserf_check_nf_with_msg(ncerr, 'nf90_redef before close')
               entered_define_mode = .false.  ! unreachable
            end if

            savepoint_count = int(s%next_sp_index, int32)
            ncerr = nf90_put_att(s%ncid, NF90_GLOBAL, &
                                 '_preserf_savepoint_count', savepoint_count)
            call preserf_check_nf_with_msg(ncerr, &
                                           'nf90_put_att _preserf_savepoint_count')

            if (entered_define_mode) then
               ncerr = nf90_enddef(s%ncid)
               call preserf_check_nf_with_msg(ncerr, 'nf90_enddef before close')
            end if
         end if
         ncerr = nf90_close(s%ncid)
         call preserf_check_nf_with_msg(ncerr, 'nf90_close')
         s%ncid = -1
         s%fields_grpid = -1
         ! `/_tracers` is created lazily per session (fs_RegisterAllTracers),
         ! so this id MUST be cleared on close — otherwise a later
         ! write-mode ppser_initialize in the same process would see a stale
         ! non-(-1) id, skip the lazy create, and write tracer descriptors
         ! against a group from the previous (closed) file.
         s%tracers_grpid = -1
         s%savepoints_grpid = -1
         s%next_sp_index = 0
         s%writable = .true.
      end if
   end subroutine preserf_close_serializer

   !> Write every `_preserf_*` root attribute for a freshly created store
   !> from one place. The first four are intrinsic housekeeping; the
   !> optional `singlefile` / `archive` / `unique_id` are the metadata-only
   !> `!$SER INIT` keywords pp_ser passes through — recorded purely so a
   !> store round-trips them (they do not affect preserf's runtime
   !> behaviour). Each metadata attr is written with its effective value:
   !> the supplied keyword, or the `PPSER_DEFAULT_*` Serialbox default when
   !> absent, so the reader always finds a complete set. `singlefile`
   !> follows the Boolean storage convention (NF90_BYTE, 0/1) used for
   !> boolean metainfo in m_preserf.
   subroutine preserf_write_root_housekeeping(s, prefix, singlefile, &
                                              archive, unique_id)
      type(t_serializer), intent(inout) :: s
      character(len=*), intent(in) :: prefix
      logical, intent(in), optional :: singlefile
      character(len=*), intent(in), optional :: archive
      integer, intent(in), optional :: unique_id

      integer :: ncerr
      integer(int32) :: zero, schema_version, uid
      integer(int8) :: singlefile_flag
      logical :: singlefile_eff
      character(len=:), allocatable :: archive_eff

      zero = 0_int32
      schema_version = PRESERF_SCHEMA_VERSION

      ncerr = nf90_put_att(s%ncid, NF90_GLOBAL, &
                           '_preserf_schema_version', schema_version)
      call preserf_check_nf_with_msg(ncerr, 'put_att _preserf_schema_version')

      ncerr = nf90_put_att(s%ncid, NF90_GLOBAL, &
                           '_preserf_serialbox_prefix', trim(prefix))
      call preserf_check_nf_with_msg(ncerr, 'put_att _preserf_serialbox_prefix')

      ncerr = nf90_put_att(s%ncid, NF90_GLOBAL, &
                           '_preserf_savepoint_count', zero)
      call preserf_check_nf_with_msg(ncerr, 'put_att _preserf_savepoint_count')

      ncerr = nf90_put_att(s%ncid, NF90_GLOBAL, &
                           '_preserf_writer', preserf_writer_version())
      call preserf_check_nf_with_msg(ncerr, 'put_att _preserf_writer')

      ! Metadata-only INIT keywords (effective value = keyword or default).
      singlefile_eff = PPSER_DEFAULT_SINGLEFILE
      if (present(singlefile)) singlefile_eff = singlefile
      singlefile_flag = preserf_logical_to_byte(singlefile_eff)
      ncerr = nf90_put_att(s%ncid, NF90_GLOBAL, &
                           '_preserf_singlefile', singlefile_flag)
      call preserf_check_nf_with_msg(ncerr, 'put_att _preserf_singlefile')

      archive_eff = PPSER_DEFAULT_ARCHIVE
      if (present(archive)) archive_eff = trim(archive)
      ncerr = nf90_put_att(s%ncid, NF90_GLOBAL, '_preserf_archive', archive_eff)
      call preserf_check_nf_with_msg(ncerr, 'put_att _preserf_archive')

      uid = int(PPSER_DEFAULT_UNIQUE_ID, int32)
      if (present(unique_id)) then
         call require_fits_int32(unique_id, 'unique_id')
         uid = int(unique_id, int32)
      end if
      ncerr = nf90_put_att(s%ncid, NF90_GLOBAL, '_preserf_unique_id', uid)
      call preserf_check_nf_with_msg(ncerr, 'put_att _preserf_unique_id')
   end subroutine preserf_write_root_housekeeping

   subroutine preserf_create_skeleton_groups(s)
      type(t_serializer), intent(inout) :: s
      integer :: ncerr

      ncerr = nf90_def_grp(s%ncid, '_fields', s%fields_grpid)
      call preserf_check_nf_with_msg(ncerr, 'def_grp /_fields')

      ! `/_tracers` is created lazily by fs_RegisterAllTracers the first
      ! time a tracer is registered (ADR 0003 §1, storage_mapping.md §4a),
      ! not here — so a field-only store carries no empty tracer group.
      ! Clear the id for this fresh write session so the lazy create fires
      ! (belt-and-braces with the reset in preserf_close_serializer).
      s%tracers_grpid = -1

      ncerr = nf90_def_grp(s%ncid, 'savepoints', s%savepoints_grpid)
      call preserf_check_nf_with_msg(ncerr, 'def_grp /savepoints')
   end subroutine preserf_create_skeleton_groups

   subroutine preserf_resolve_skeleton_groups(s)
      type(t_serializer), intent(inout) :: s
      integer :: ncerr

      ncerr = nf90_inq_ncid(s%ncid, '_fields', s%fields_grpid)
      call preserf_check_nf_with_msg(ncerr, 'inq_ncid /_fields')

      ! `/_tracers` is resolved leniently: stores written before ADR 0003
      ! have no such group, and a field-only run must still open them. Any
      ! lookup failure (the common one being "group not found") leaves
      ! tracers_grpid = -1, which the tracer read path treats as "no
      ! tracers registered".
      ncerr = nf90_inq_ncid(s%ncid, '_tracers', s%tracers_grpid)
      if (ncerr /= NF90_NOERR) s%tracers_grpid = -1

      ncerr = nf90_inq_ncid(s%ncid, 'savepoints', s%savepoints_grpid)
      call preserf_check_nf_with_msg(ncerr, 'inq_ncid /savepoints')

      ! Append-mode ('a') index resumption (scanning existing /savepoints/sp_*
      ! groups to pick up where the previous run left off) is not implemented:
      ! it would require nf90_inq_grps with a pre-sized output array, so the
      ! resolver starts the savepoint index at 0.
      s%next_sp_index = 0
   end subroutine preserf_resolve_skeleton_groups

   subroutine preserf_validate_schema_version(s, version)
      type(t_serializer), intent(in) :: s
      integer, intent(out) :: version
      integer :: ncerr

      ncerr = nf90_get_att(s%ncid, NF90_GLOBAL, &
                           '_preserf_schema_version', version)
      call preserf_check_nf_with_msg(ncerr, &
                                     'get_att _preserf_schema_version (not a preserf store?)')

      if (version /= PRESERF_SCHEMA_VERSION) then
         write (error_unit, '(a,i0,a,i0)') &
            'preserf: unsupported schema version ', version, &
            '; this build supports ', PRESERF_SCHEMA_VERSION
         error stop 1
      end if
   end subroutine preserf_validate_schema_version

   ! ASCII lowercase, mirroring `m_preserf`'s `to_lower`. Duplicated here
   ! (rather than reused) because `m_preserf` already `use`s this module,
   ! so depending on it back would be a circular module dependency.
   pure function preserf_to_lower(s) result(r)
      character(len=*), intent(in) :: s
      character(len=len(s)) :: r
      integer :: i, c

      do i = 1, len(s)
         c = iachar(s(i:i))
         if (c >= iachar('A') .and. c <= iachar('Z')) then
            r(i:i) = achar(c + 32)
         else
            r(i:i) = s(i:i)
         end if
      end do
   end function preserf_to_lower

end module utils_preserf
