#!/bin/bash
# macos-dx9-winecx-fix — Per-prefix 32-bit DirectX 9 -> DXVK -> MetalVulkan installer
# for Bridgeplay, CrossOver, and WineCX 11.x on Apple Silicon macOS.
#
# Installs MetalVulkan (DXVK i386 d3d9.dll + metalvulkan Wine module + MoltenVK)
# and compiles the WineCX 11.x VK_EXT_map_memory_placed Vulkan 1.0 proc shim
# strictly inside a single game's Wine prefix, without modifying Bridgeplay/CrossOver
# engine binaries or Steam game files.
#
# Usage:
#   ./install.sh --appid 1372280                     # Bridgeplay (MELTY BLOOD: TYPE LUMINA)
#   ./install.sh --appid <STEAM_APPID> [--d3dx9 43]  # Bridgeplay (any 32-bit DX9 game)
#   ./install.sh --prefix /path/to/pfx --dllpath-dir /path/to/dllpath
#   ./install.sh --appid 1372280 --uninstall         # Cleanly revert all prefix changes
#
# Options:
#   --appid ID           Steam AppID (Bridgeplay mode; resolves compatdata/<ID>/pfx & gamefix conf)
#   --prefix DIR         Explicit Wine prefix path (overrides --appid prefix lookup)
#   --dllpath-dir DIR    Directory on WINEDLLPATH where Wine searches for builtin modules
#                        (Bridgeplay default: <prefix>/drive_c/Program Files (x86)/Steam)
#   --d3dx9 NUM          Add native override d3dx9_<NUM>=n,b;d3dcompiler_<NUM>=n,b (e.g. 42, 43)
#                        (Auto-enabled as 42 for AppID 1372280 unless --no-d3dx9 is passed)
#   --no-d3dx9           Do not add d3dx9_XX / d3dcompiler_XX overrides
#   --version TAG        MetalVulkan release tag to download (default: v13.0)
#   --packages DIR       Use local MetalVulkan packages (.tar.zst or extracted dirs) instead of downloading
#   --no-conf            Do not write Bridgeplay gamefixes/<APPID>.conf
#   --no-shim            Skip compiling moltenvk_proc_shim.c (only for Wine versions that fixed win32u.so)
#   --uninstall          Revert prefix changes and restore original syswow64/d3d9.dll
#   -h, --help           Show this help message

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
METALVULKAN_REPO="metalsharp/MetalVulkan"
MV_VERSION="v13.0"

APPID=""
PREFIX=""
DLLPATH_DIR=""
D3DX9_VER=""
NO_D3DX9=0
PACKAGES=""
NO_CONF=0
NO_SHIM=0
UNINSTALL=0

usage() {
    sed -n '10,33p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

info() {
    printf '==> %s\n' "$*"
}

warn() {
    printf 'warning: %s\n' "$*" >&2
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "required tool '$1' not found. $2"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --appid)       [ $# -ge 2 ] || die "--appid requires a value"; APPID="$2"; shift 2 ;;
        --prefix)      [ $# -ge 2 ] || die "--prefix requires a value"; PREFIX="$2"; shift 2 ;;
        --dllpath-dir) [ $# -ge 2 ] || die "--dllpath-dir requires a value"; DLLPATH_DIR="$2"; shift 2 ;;
        --d3dx9)       [ $# -ge 2 ] || die "--d3dx9 requires a value (e.g. 42 or 43)"; D3DX9_VER="$2"; shift 2 ;;
        --no-d3dx9)    NO_D3DX9=1; shift ;;
        --version)     [ $# -ge 2 ] || die "--version requires a value"; MV_VERSION="$2"; shift 2 ;;
        --packages)    [ $# -ge 2 ] || die "--packages requires a directory"; PACKAGES="$2"; shift 2 ;;
        --no-conf)     NO_CONF=1; shift ;;
        --no-shim)     NO_SHIM=1; shift ;;
        --uninstall)   UNINSTALL=1; shift ;;
        -h|--help)     usage 0 ;;
        *)             die "unknown option: $1 (try --help)" ;;
    esac
done

# Validate inputs
if [ -n "$APPID" ]; then
    case "$APPID" in
        *[!0-9]*) die "--appid must be numeric (got '$APPID')" ;;
    esac
fi

if [ -n "$D3DX9_VER" ]; then
    case "$D3DX9_VER" in
        *[!0-9]*) die "--d3dx9 must be numeric, e.g. 42 or 43 (got '$D3DX9_VER')" ;;
    esac
fi

if [ -z "$PREFIX" ]; then
    [ -n "$APPID" ] || die "specify --appid <STEAM_APPID> or --prefix <DIR> (see --help)"
    PREFIX="$HOME/Library/Application Support/Steam/steamapps/compatdata/$APPID/pfx"
fi

[ -d "$PREFIX/drive_c/windows/syswow64" ] || die "32-bit syswow64 directory not found in '$PREFIX'. Launch the game once first so Steam/Bridgeplay creates the prefix."

if [ -z "$DLLPATH_DIR" ]; then
    if [ -n "$APPID" ] || [ -d "$PREFIX/drive_c/Program Files (x86)/Steam" ]; then
        DLLPATH_DIR="$PREFIX/drive_c/Program Files (x86)/Steam"
    else
        die "could not infer --dllpath-dir for non-Steam prefix. Pass --dllpath-dir <DIR> (a directory on WINEDLLPATH)."
    fi
fi

# Auto-enable d3dx9_42 for MELTY BLOOD: TYPE LUMINA unless explicitly overridden
if [ "$APPID" = "1372280" ] && [ -z "$D3DX9_VER" ] && [ "$NO_D3DX9" = 0 ]; then
    D3DX9_VER="42"
fi

SYSWOW64="$PREFIX/drive_c/windows/syswow64"
BACKUP_DIR="$PREFIX/metalvulkan-backup"
CACHE_DIR="$PREFIX/metalvulkan-cache"
CONF_DIR="$HOME/Library/Application Support/bridgeplay/gamefixes"
CONF_FILE="$CONF_DIR/$APPID.conf"

# ---------------------------------------------------------------------------
# Uninstall path
# ---------------------------------------------------------------------------
if [ "$UNINSTALL" = 1 ]; then
    info "Uninstalling MetalVulkan DX9 fix from prefix: $PREFIX"

    if [ -f "$BACKUP_DIR/syswow64/d3d9.dll" ]; then
        cp -pf "$BACKUP_DIR/syswow64/d3d9.dll" "$SYSWOW64/d3d9.dll"
        info "Restored original syswow64/d3d9.dll from backup"
    else
        warn "No backup found at $BACKUP_DIR/syswow64/d3d9.dll (leaving syswow64/d3d9.dll untouched)"
    fi

    rm -f "$SYSWOW64/metalvulkan.dll"
    rm -f "$DLLPATH_DIR/i386-windows/metalvulkan.dll"
    rm -f "$DLLPATH_DIR/x86_64-windows/metalvulkan.dll"
    rm -f "$DLLPATH_DIR/x86_64-unix/metalvulkan.so"
    rm -rf "$DLLPATH_DIR/x86_64-unix/metalvulkan"
    rmdir "$DLLPATH_DIR/i386-windows" 2>/dev/null || true
    rmdir "$DLLPATH_DIR/x86_64-windows" 2>/dev/null || true
    rmdir "$DLLPATH_DIR/x86_64-unix" 2>/dev/null || true
    rm -rf "$CACHE_DIR" "$BACKUP_DIR"

    if [ -n "$APPID" ] && [ "$NO_CONF" = 0 ] && [ -f "$CONF_FILE" ]; then
        if [ -f "$CONF_FILE.pre-dx9-fix.bak" ]; then
            mv -f "$CONF_FILE.pre-dx9-fix.bak" "$CONF_FILE"
            info "Restored previous $CONF_FILE"
        elif grep -q "macos-dx9-winecx-fix" "$CONF_FILE" 2>/dev/null; then
            rm -f "$CONF_FILE"
            info "Removed generated $CONF_FILE"
        else
            warn "Left $CONF_FILE intact (not generated by this script); remove d3d9=n,b manually if desired"
        fi
    fi

    info "Uninstall complete."
    if [ -n "$APPID" ]; then
        printf '\nRemember to remove CX_ACTIVE_GRAPHICS_BACKEND=wined3d from Steam Launch Options for AppID %s.\n' "$APPID"
    fi
    exit 0
fi

# ---------------------------------------------------------------------------
# Prerequisite checks
# ---------------------------------------------------------------------------
[ "$(uname -s)" = "Darwin" ] || die "this script is for macOS"
need_cmd shasum "Standard macOS utility missing."
need_cmd tar "Standard macOS utility missing."
if [ "$NO_SHIM" = 0 ]; then
    need_cmd clang "Install Xcode Command Line Tools: xcode-select --install"
    need_cmd codesign "Install Xcode Command Line Tools: xcode-select --install"
    [ -f "$SCRIPT_DIR/shim/moltenvk_proc_shim.c" ] || die "missing $SCRIPT_DIR/shim/moltenvk_proc_shim.c"
fi

# ---------------------------------------------------------------------------
# Download or locate official MetalVulkan packages
# ---------------------------------------------------------------------------
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PKG_NAMES=(
    "dxvk-${MV_VERSION}-i386"
    "moltenvk-${MV_VERSION}-universal"
    "metalvulkan-wine-${MV_VERSION}"
)

if [ -z "$PACKAGES" ]; then
    need_cmd curl "curl is required to download official MetalVulkan releases."
    need_cmd zstd "Install zstd via Homebrew: brew install zstd"
    PACKAGES="$WORK/downloads"
    mkdir -p "$PACKAGES"
    for name in "${PKG_NAMES[@]}"; do
        url="https://github.com/${METALVULKAN_REPO}/releases/download/${MV_VERSION}/${name}.tar.zst"
        info "Downloading ${name}.tar.zst from ${METALVULKAN_REPO} (${MV_VERSION})..."
        curl -fL --progress-bar -o "$PACKAGES/${name}.tar.zst" "$url" \
            || die "failed to download $url"
    done
else
    [ -d "$PACKAGES" ] || die "--packages directory does not exist: $PACKAGES"
fi

extract_zst() {
    local archive="$1" dest="$2"
    need_cmd zstd "Install zstd via Homebrew: brew install zstd"
    # Decompress to a temp tar file first to avoid macOS tar/zstd pipe padding errors
    zstd -dqf "$archive" -o "$WORK/pkg.tar" || die "failed to decompress $archive"
    tar -xf "$WORK/pkg.tar" -C "$dest" || die "failed to extract $archive"
    rm -f "$WORK/pkg.tar"
}

mkdir -p "$WORK/unpacked"
for name in "${PKG_NAMES[@]}"; do
    if [ ! -d "$PACKAGES/$name" ]; then
        if [ -f "$PACKAGES/${name}.tar.zst" ]; then
            info "Extracting ${name}.tar.zst..."
            extract_zst "$PACKAGES/${name}.tar.zst" "$WORK/unpacked"
        else
            die "missing package '$name' (or '${name}.tar.zst') in '$PACKAGES'"
        fi
    fi
done

resolve_pkg() {
    local name="$1"
    if [ -d "$PACKAGES/$name" ]; then
        printf '%s\n' "$PACKAGES/$name"
    elif [ -d "$WORK/unpacked/$name" ]; then
        printf '%s\n' "$WORK/unpacked/$name"
    else
        die "could not locate extracted package '$name'"
    fi
}

DXVK_DIR="$(resolve_pkg "dxvk-${MV_VERSION}-i386")"
MVK_DIR="$(resolve_pkg "moltenvk-${MV_VERSION}-universal")"
MODULE_DIR="$(resolve_pkg "metalvulkan-wine-${MV_VERSION}")"

info "Verifying official SHA256SUMS..."
for root in "$DXVK_DIR" "$MVK_DIR" "$MODULE_DIR"; do
    [ -f "$root/SHA256SUMS" ] || die "SHA256SUMS missing in $root"
    (cd "$root" && shasum -a 256 -c --quiet SHA256SUMS) \
        || die "SHA256 checksum verification failed in $root"
done

# ---------------------------------------------------------------------------
# Stage DXVK d3d9.dll + MetalVulkan Wine module strictly inside prefix
# ---------------------------------------------------------------------------
mkdir -p "$BACKUP_DIR/syswow64" "$CACHE_DIR"
if [ ! -f "$BACKUP_DIR/syswow64/d3d9.dll" ] && [ -f "$SYSWOW64/d3d9.dll" ]; then
    cp -p "$SYSWOW64/d3d9.dll" "$BACKUP_DIR/syswow64/d3d9.dll"
    info "Backed up original syswow64/d3d9.dll to $BACKUP_DIR/syswow64/d3d9.dll"
fi

info "Installing 32-bit DXVK d3d9.dll and MetalVulkan builtin into syswow64..."
cp -f "$DXVK_DIR/i386-windows/d3d9.dll" "$SYSWOW64/d3d9.dll"
cp -f "$MODULE_DIR/lib/wine/i386-windows/metalvulkan.dll" "$SYSWOW64/metalvulkan.dll"

info "Staging MetalVulkan Wine module and MoltenVK into $DLLPATH_DIR..."
MVK_DST="$DLLPATH_DIR/x86_64-unix/metalvulkan"
mkdir -p "$DLLPATH_DIR/i386-windows" "$DLLPATH_DIR/x86_64-windows" "$MVK_DST"

cp -f "$MODULE_DIR/lib/wine/i386-windows/metalvulkan.dll" "$DLLPATH_DIR/i386-windows/metalvulkan.dll"
cp -f "$MODULE_DIR/lib/wine/x86_64-windows/metalvulkan.dll" "$DLLPATH_DIR/x86_64-windows/metalvulkan.dll"
cp -f "$MODULE_DIR/lib/wine/x86_64-unix/metalvulkan.so" "$DLLPATH_DIR/x86_64-unix/metalvulkan.so"
cp -f "$MVK_DIR/MoltenVK_icd.json" "$MVK_DST/MoltenVK_icd.json"

for lib in libmetalirconverter.dylib libdxbcconverter.dylib; do
    if [ -f "$MVK_DIR/$lib" ]; then
        cp -f "$MVK_DIR/$lib" "$MVK_DST/$lib"
        chmod +x "$MVK_DST/$lib"
    fi
done

if [ "$NO_SHIM" = 0 ]; then
    info "Installing MoltenVK as libMoltenVK_real.dylib and compiling WineCX 11.x proc shim..."
    cp -f "$MVK_DIR/libMoltenVK.dylib" "$MVK_DST/libMoltenVK_real.dylib"
    chmod +x "$MVK_DST/libMoltenVK_real.dylib"
    cp -f "$SCRIPT_DIR/shim/moltenvk_proc_shim.c" "$MVK_DST/moltenvk_proc_shim.c"
    clang -arch x86_64 -shared -O2 -Wall -Wextra -Werror \
        -install_name @rpath/libMoltenVK.dylib \
        -o "$MVK_DST/libMoltenVK.dylib" \
        "$MVK_DST/moltenvk_proc_shim.c"
    codesign -f -s - "$MVK_DST/libMoltenVK.dylib"
else
    info "Installing MoltenVK directly (--no-shim)..."
    cp -f "$MVK_DIR/libMoltenVK.dylib" "$MVK_DST/libMoltenVK.dylib"
    chmod +x "$MVK_DST/libMoltenVK.dylib"
fi

# Verify code signatures on all unix binaries
for f in "$DLLPATH_DIR/x86_64-unix/metalvulkan.so" "$MVK_DST"/*.dylib; do
    [ -f "$f" ] || continue
    codesign --verify "$f" 2>/dev/null || codesign -f -s - "$f"
done

# ---------------------------------------------------------------------------
# Optional D3DX9 check & Bridgeplay gamefix config
# ---------------------------------------------------------------------------
OVERRIDES="d3d9=n,b"
if [ -n "$D3DX9_VER" ]; then
    OVERRIDES="${OVERRIDES};d3dx9_${D3DX9_VER}=n,b;d3dcompiler_${D3DX9_VER}=n,b"
    if [ ! -f "$SYSWOW64/d3dx9_${D3DX9_VER}.dll" ]; then
        warn "syswow64/d3dx9_${D3DX9_VER}.dll not found yet — ensure Steam's DirectX redist has installed it (n,b safely falls back to builtin if absent)."
    fi
fi

if [ -n "$APPID" ] && [ "$NO_CONF" = 0 ]; then
    mkdir -p "$CONF_DIR"
    if [ -f "$CONF_FILE" ] && ! grep -q "macos-dx9-winecx-fix" "$CONF_FILE" 2>/dev/null; then
        if [ ! -f "$CONF_FILE.pre-dx9-fix.bak" ]; then
            cp -p "$CONF_FILE" "$CONF_FILE.pre-dx9-fix.bak"
            info "Backed up existing $CONF_FILE to $CONF_FILE.pre-dx9-fix.bak"
        fi
    fi

    cat > "$CONF_FILE" <<EOF
# Generated by macos-dx9-winecx-fix for Steam AppID ${APPID}
# - d3d9=n,b: MetalVulkan ${MV_VERSION} DXVK (replaces slow WoW64 OpenGL wined3d)
# - RETINA=0: full-screen 1x swapchain (avoids WineCX 11.x D3D9 quarter-screen bug)
# - DXVK_CONFIG: 1-frame latency queue, smooth FIFO pacing, async shader compile
# - MVK_CONFIG_*: parallel stage compile + persistent Apple Silicon Metal binary archive cache
DLLOVERRIDES=${OVERRIDES}
RETINA=0
WINE_LARGE_ADDRESS_AWARE=1
DXVK_CONFIG=d3d9.maxFrameLatency=1;d3d9.presentInterval=1;dxvk.enableAsync=True;dxvk.tearFree=False
MVK_CONFIG_PARALLEL_STAGE_COMPILE=1
MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION=1
MVK_CONFIG_BINARY_ARCHIVE=1
MVK_CONFIG_CACHE_COMPILED_SHADERS=1
MVK_CONFIG_MSC_DISK_CACHE=1
MVK_CONFIG_PIPELINE_CACHE_PATH=${CACHE_DIR}
DXVK_LOG_LEVEL=none
EOF
    info "Wrote Bridgeplay gamefix config: $CONF_FILE"
fi

printf '\nDone! MetalVulkan %s + WineCX proc shim installed cleanly for prefix:\n  %s\n\n' "$MV_VERSION" "$PREFIX"
if [ -n "$APPID" ]; then
    cat <<EOF
NEXT STEP (REQUIRED IN STEAM):
  1. Open Steam -> Right-click the game (AppID ${APPID}) -> Properties -> General
  2. Set Launch Options to:

       CX_ACTIVE_GRAPHICS_BACKEND=wined3d %command%

  3. (Optional) Disable "Enable the Steam Overlay while in-game" for cleaner frame hooks.
  4. Make sure macOS Low Power Mode is OFF while gaming (System Settings -> Battery).

Why CX_ACTIVE_GRAPHICS_BACKEND=wined3d is required in Bridgeplay:
  WineCX's win32u.so only honors CX_LIBVULKAN when CX_ACTIVE_GRAPHICS_BACKEND=wined3d.
  metalvulkan.so only rewrites CX_ACTIVE_GRAPHICS_BACKEND if it is already set in the
  environment (CrossOver sets it; Bridgeplay leaves it unset).
EOF
else
    cat <<EOF
NEXT STEP (CrossOver / generic WineCX):
  Ensure your bottle/runner environment includes:
    WINEDLLPATH="${DLLPATH_DIR}:..."
    WINEDLLOVERRIDES="${OVERRIDES}"
    CX_ACTIVE_GRAPHICS_BACKEND=wined3d
EOF
fi
