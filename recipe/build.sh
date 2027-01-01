#!/bin/bash

set -ex

if [[ ${target_platform:-} == win-* && -z "${FRICAS_MSYS_LOGIN:-}" ]]; then
  # Reproduce the MSYS2 login environment that the build previously ran under.
  export MSYSTEM=UCRT64 MSYS2_PATH_TYPE=inherit CHERE_INVOKING=1 FRICAS_MSYS_LOGIN=1
  exec bash -l "${BASH_SOURCE[0]}" "$@"
fi

# SBCL-generated lisp executables reference libzstd via @rpath and is used in the build process; ensure it's findable
export DYLD_FALLBACK_LIBRARY_PATH="$PREFIX/lib${DYLD_FALLBACK_LIBRARY_PATH:+:$DYLD_FALLBACK_LIBRARY_PATH}"
export LD_LIBRARY_PATH="$PREFIX/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

# sbcl installs share/doc/sbcl/COPYING at the prefix root (also on Windows)
copy_sbcl_license() {
  local src="${PREFIX}/share/doc/sbcl/COPYING"
  if [[ ! -f $src ]]; then
    echo "ERROR: sbcl license file not found: $src" >&2
    exit 1
  fi
  cp "$src" "${SRC_DIR}/SBCL-COPYING"
}

if [[ $target_platform == win-* ]]; then
  # rattler-build may pass backslash paths; MSYS2 bash needs forward slashes
  export PREFIX="${PREFIX//\\//}" BUILD_PREFIX="${BUILD_PREFIX//\\//}"
  export SRC_DIR="${SRC_DIR//\\//}" RECIPE_DIR="${RECIPE_DIR//\\//}"
  [[ -n "${CONDA_PREFIX:-}" ]] && export CONDA_PREFIX="${CONDA_PREFIX//\\//}"
  [[ -n "${ZIG_CC:-}" ]] && export ZIG_CC="${ZIG_CC//\\//}"
  copy_sbcl_license
  export PREFIX="${PREFIX}/Library"

  if [[ $target_platform == win-arm64 ]]; then
    # zig toolchain: CC from the vs stdlib is cl.exe and no AR/RANLIB are set.
    if [[ -z ${ZIG_CC:-} ]]; then
      echo "ERROR: ZIG_CC is empty; the zig activation did not run" >&2
      exit 1
    fi
    export CC="${ZIG_CC//\\//}"
    zig_ar="${CC%-cc.exe}-ar.exe"
    zig_ranlib="${CC%-cc.exe}-ranlib.exe"
    if [[ -f $zig_ar && -f $zig_ranlib ]]; then
      AR="$zig_ar"
      RANLIB="$zig_ranlib"
    else
      if command -v zig > /dev/null 2>&1; then
        zig_bin=zig
      elif [[ -f "$BUILD_PREFIX/Library/bin/zig.exe" ]]; then
        zig_bin="$BUILD_PREFIX/Library/bin/zig.exe"
      else
        echo "ERROR: zig not found on PATH or in $BUILD_PREFIX/Library/bin" >&2
        exit 1
      fi
      mkdir -p "$SRC_DIR/zig-tools"
      printf '#!/bin/bash\nexec "%s" ar "$@"\n' "$zig_bin" > "$SRC_DIR/zig-tools/ar"
      printf '#!/bin/bash\nexec "%s" ranlib "$@"\n' "$zig_bin" > "$SRC_DIR/zig-tools/ranlib"
      chmod +x "$SRC_DIR/zig-tools/ar" "$SRC_DIR/zig-tools/ranlib"
      export PATH="$SRC_DIR/zig-tools:$PATH"
      AR=ar
      RANLIB=ranlib
    fi
    export AR RANLIB
  fi

  # On Windows, build a standalone FRICASsys.exe (no --enable-lisp-core)
  # because SBCL can't resolve MSYS2-style paths for .core files.
  ./configure --prefix="$PREFIX" --with-lisp=sbcl
  # Skip contrib: the emacs contrib invokes FRICASsys which cannot resolve
  # MSYS2-style paths (/d/bld/...) for its .core file.
  make all-src
  # command.list generation silently fails on Windows because interpsys
  # can't resolve MSYS2 paths in ")read /d/bld/.../gen-cpl.lisp".
  for d in target/*/lib; do
    [ -d "$d" ] && touch "$d/command.list"
  done
  make install-src

  target_dirs=("$PREFIX"/lib/fricas/target/*)
  if [[ ${#target_dirs[@]} -ne 1 || ! -d ${target_dirs[0]} ]]; then
    echo "ERROR: expected exactly one entry under $PREFIX/lib/fricas/target/, found: ${target_dirs[*]}" >&2
    exit 1
  fi
  FRICAS_TARGET="${target_dirs[0]}"
  FRICAS_TRIPLE="$(basename "$FRICAS_TARGET")"

  # Copy FRICASsys.exe to fricas.exe so it can be invoked directly
  # (using a .bat wrapper is problematic because batch scripts require
  # "call fricas" instead of just "fricas").
  cp "$FRICAS_TARGET/bin/FRICASsys.exe" "$PREFIX/bin/fricas.exe"

  # Create activation scripts that set the FRICAS environment variable.
  # Use the root prefix (without /Library) since conda looks for
  # activation scripts at $CONDA_PREFIX/etc/conda/activate.d/.
  ACTIVATE_DIR="${PREFIX%/Library}/etc/conda/activate.d"
  DEACTIVATE_DIR="${PREFIX%/Library}/etc/conda/deactivate.d"
  mkdir -p "$ACTIVATE_DIR" "$DEACTIVATE_DIR"

  cat > "$ACTIVATE_DIR/fricas-activate.bat" << EOF
@echo off
set "FRICAS=%CONDA_PREFIX%\Library\lib\fricas\target\\${FRICAS_TRIPLE}"
EOF

  cat > "$ACTIVATE_DIR/fricas-activate.ps1" << EOF
\$env:FRICAS = "\$env:CONDA_PREFIX\Library\lib\fricas\target\\${FRICAS_TRIPLE}"
EOF

  cat > "$DEACTIVATE_DIR/fricas-deactivate.bat" << 'EOF'
@echo off
set "FRICAS="
EOF

  cat > "$DEACTIVATE_DIR/fricas-deactivate.ps1" << 'EOF'
Remove-Item Env:\FRICAS -ErrorAction SilentlyContinue
EOF
else
  copy_sbcl_license
  # On Unix, use --enable-lisp-core to avoid macOS codesign issues.
  LISP_BIN=sbcl
  if [[ ( ${target_platform} == linux-riscv64 || ${target_platform} == linux-ppc64le ) && "${CONDA_BUILD_CROSS_COMPILATION:-}" == "1" ]]; then
    # Cross build (riscv64, ppc64le): run the target sbcl and saved images through qemu.
    export FRICAS_RUN_LAUNCHER="${BUILD_PREFIX}/bin/qemu-execve-${target_platform#linux-}"
    if [[ ! -x "${FRICAS_RUN_LAUNCHER}" ]]; then
      echo "ERROR: qemu-execve launcher not found: ${FRICAS_RUN_LAUNCHER}" >&2
      exit 1
    fi
    LISP_BIN="${PREFIX}/bin/sbcl"
  fi

  ./configure --prefix="$PREFIX" --with-lisp="${LISP_BIN}" --enable-lisp-core

  make -j"${CPU_COUNT:-1}"
  make install
fi
