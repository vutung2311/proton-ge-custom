#!/usr/bin/env bash
# ==============================================================================
# Build & Deploy Script for GE-Proton 11 Custom
#
# Builds the whole runner from source with GE's own build system, exactly as GE does
# (patches/protonprep-valve-staging.sh, then configure.sh and make in the SteamRT SDK
# container), plus this repository's custom patches, tuned for this machine's CPU:
#   * Every source is the commit HEAD pins: the superproject is extracted from HEAD and
#     each submodule (nested ones included) at the commit HEAD pins for it, with git
#     archive, into a disposable tree under build/. Checkouts are never modified: no git
#     reset/clean/checkout is run on them; a missing commit is fetched into the
#     submodule's object store and an uninitialized submodule is initialized.
#   * protonprep patches that tree with PROTONPREP_NO_GIT=1; patches/protonfixes is
#     applied on top. configure.sh and make dist build Wine (64- and 32-bit), DXVK,
#     vkd3d-proton, the Vulkan layers, FFmpeg, lsteamclient, wine-mono, fonts, etc.
#   * The result is checked (wineserver protocol across 64- and 32-bit clients, the
#     device manager and network stack, the storage-query regression test) before it
#     replaces the deployed runner, so a failed check leaves the old runner in place.
#
# Downloads (contrib/ tarballs), the compiler cache and the cargo home live in
# build/cache, which CLEAN_BUILD keeps: they are fetched/filled once.
# ==============================================================================
set -euo pipefail

if [[ "${1:-}" =~ ^(-h|--help)$ ]]; then
    echo "Usage: [CLEAN_BUILD=0|1] [BUILD_MARCH=native|generic|<gcc -march>] ./build_runner.sh"
    echo ""
    echo "Options / Environment Variables:"
    echo "  CLEAN_BUILD=1 (default)  Re-extract and re-patch all sources and rebuild (build/cache is kept)."
    echo "  CLEAN_BUILD=0            Do not build: re-check and deploy the output of the last completed build."
    echo "                           Refuses to run if HEAD, BUILD_MARCH or this script changed since then."
    echo "  BUILD_MARCH=native       (default) -march/-mtune for this machine's CPU, as the SDK's gcc detects it."
    echo "  BUILD_MARCH=generic      GE's own flags (-march=nocona -mtune=core-avx2): runs on any x86-64 CPU."
    echo "  RUNNER_DST               Target output path (default: ~/.local/share/lutris/runners/wine/GE-Proton11-custom)."
    exit 0
fi

PROTON_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_ROOT="${PROTON_SRC}/build"
SRC="${BUILD_ROOT}/src"            # HEAD and every submodule at its pinned commit, patched
OBJ="${BUILD_ROOT}/obj"            # configure.sh / make build directory
DIST="${OBJ}/dist"                 # make dist output: a complete Steam compatibility tool
CACHE="${BUILD_ROOT}/cache"        # kept across clean builds
DIST_STAMP="${OBJ}/.dist-built"   # inputs of the build that completed ${DIST}
PROTONPREP_LOG="${BUILD_ROOT}/protonprep.log"
MAKE_LOG="${BUILD_ROOT}/make.log"
BUILD_NAME="GE-Proton11-custom"
RUNNER_DST="${RUNNER_DST:-${XDG_DATA_HOME:-$HOME/.local/share}/lutris/runners/wine/${BUILD_NAME}}"
CLEAN_BUILD="${CLEAN_BUILD:-1}"
BUILD_MARCH="${BUILD_MARCH:-native}"

# protonprep reverts this Valve commit (it removed the generated configure files that
# wine-staging regenerates) with `git revert`; the extracted tree gets the same revert.
WINE_CONFIGURE_REVERT="e813ca5771658b00875924ab88d525322e50d39f"

# protonprep steps that already fail on GE's own tree. GE's build does not stop on
# patch failures, so a released GE-Proton can ship with such a step partially applied;
# list exactly those (and their rejects, relative to build/src) so the result matches
# GE. Anything else is fatal.
KNOWN_UPSTREAM_FAILED_STEPS=()
KNOWN_UPSTREAM_REJECTS=()

# patches/protonfixes entries that are not applied, by file basename:
#   0003-gamefix-kingdoms-of-amalur-re-reckoning-d3dcompiler.patch: upstream GE added
#   this patch before bumping the protonfixes submodule (commit 58ce172b); the pinned
#   submodule commit already includes the fix files in-tree.
SKIP_PROTONFIXES_PATCHES=(
    "0003-gamefix-kingdoms-of-amalur-re-reckoning-d3dcompiler.patch"
)

BOLD='\033[1m'
G='\033[0;32m'
Y='\033[1;33m'
C='\033[0;36m'
R='\033[0;31m'
NC='\033[0m'

info()  { echo -e "${BOLD}${C}::${NC} $*"; }
ok()    { echo -e "${BOLD}${G}✓${NC} $*"; }
warn()  { echo -e "${BOLD}${Y}▲${NC} $*"; }
err()   { echo -e "${BOLD}${R}✗${NC} $*" >&2; }

in_list() {
    local needle="$1"; shift
    local item
    for item in "$@"; do
        if [ "$item" = "$needle" ]; then return 0; fi
    done
    return 1
}

# Make <sha> available in <repo> without touching its checkout.
ensure_commit() {
    local repo="$1" sha="$2"
    if ! git -C "$repo" cat-file -e "${sha}^{commit}" 2>/dev/null; then
        info "Fetching ${sha:0:12} into ${repo#"${PROTON_SRC}/"}..."
        git -C "$repo" fetch --depth=1 origin "$sha"
    fi
}

# Extract <sha> of <repo> into <dest>, then every submodule that commit pins, recursively.
# All of them are initialized beforehand (see below), so none is skipped.
extract_tree() {
    local repo="$1" sha="$2" dest="$3" mode type sub path
    ensure_commit "$repo" "$sha"
    mkdir -p "$dest"
    git -C "$repo" archive "$sha" | tar -x -C "$dest"
    while read -r mode type sub path; do
        [ "$type" = "commit" ] || continue
        if [ ! -e "${repo}/${path}/.git" ]; then
            err "Submodule ${repo#"${PROTON_SRC}"}/${path} is not initialized."
            return 1
        fi
        extract_tree "${repo}/${path}" "$sub" "${dest}/${path}"
    done < <(git -C "$repo" ls-tree -r "$sha")
}

# Apply one patch to an extracted tree; a patch that does not apply cleanly is fatal.
apply_patch_tree() {
    local target_dir="$1" patch_file="$2"
    if patch -d "$target_dir" -Np1 --dry-run -s -f -i "$patch_file" >/dev/null; then
        patch -d "$target_dir" -Np1 -s -i "$patch_file"
        ok "Applied $(basename "$patch_file") to $(basename "$target_dir")."
        return 0
    fi
    err "Failed to apply patch $(basename "$patch_file") to $(basename "$target_dir"):"
    if ! patch -d "$target_dir" -Np1 --dry-run -i "$patch_file" >&2; then
        err "Dry-run failed: see diagnostic above."
    fi
    return 1
}

# protonprep keeps GE's semantics (it does not stop on a failed patch), so check its
# log and the tree afterwards: every failure must be a known upstream one. A step is
# the last "NAME: description" line protonprep echoed before the failure.
verify_protonprep_result() {
    local failures step msg rej fatal=0
    failures=$(awk '/^[A-Z][A-Z0-9_-]*: /{step=$0}
                    /FAILED|Reversed \(or previously applied\)|can.t find file to patch|malformed patch|Only garbage|ERROR:/ {print step "\t" $0}' \
               "$PROTONPREP_LOG")
    while IFS=$'\t' read -r step msg; do
        [ -n "$step$msg" ] || continue
        if in_list "$step" "${KNOWN_UPSTREAM_FAILED_STEPS[@]}"; then
            warn "Known upstream GE patch failure (tolerated, as in GE's build): ${step} -> ${msg}"
        else
            err "Patch failure in: ${step} -> ${msg}"
            fatal=1
        fi
    done <<< "$failures"

    while IFS= read -r rej; do
        [ -n "$rej" ] || continue
        rej="${rej#"${SRC}/"}"
        if ! in_list "$rej" "${KNOWN_UPSTREAM_REJECTS[@]}"; then
            err "Unexpected reject file: ${rej}"
            fatal=1
        fi
    done < <(find "$SRC" -path "${SRC}/contrib" -prune -o -name '*.rej' -print)

    if [ "$fatal" = "1" ]; then
        err "Patching did not match GE's known result; full log: ${PROTONPREP_LOG}"
        return 1
    fi
    ok "Sources patched by protonprep (log: ${PROTONPREP_LOG})."
}

echo -e "\n${BOLD}${C}=== GE-Proton 11 Custom: full build from source ===${NC}\n"

# 1. Environment checks
info "Verifying Docker and host tools..."
if ! docker info &>/dev/null; then
    err "Docker daemon is not running or accessible."
    exit 1
fi
for tool in git patch python3 make rsync sha256sum readelf timeout; do
    if ! command -v "$tool" &>/dev/null; then
        err "Required host tool not found: ${tool}"
        exit 1
    fi
done
# The SDK image is the one GE's Makefile names (configure.sh asks it the same way).
STEAMRT_IMAGE="$(make --silent "SRCDIR=${PROTON_SRC}" --file "${PROTON_SRC}/Makefile.in" TARGET_ARCH=x86_64 get-steamrt-image)"
if [ -z "${STEAMRT_IMAGE}" ]; then
    err "Makefile.in did not name a SteamRT SDK image."
    exit 1
fi
ok "Docker, host tools and SDK image (${STEAMRT_IMAGE}) verified."

# GE's Makefile passes i386_CFLAGS/x86_64_CFLAGS to every component, Unix and PE alike
# (make/rules-common.mk, rules-meson.mk); both take their CPU flags from X86_CPU_FLAGS
# (Makefile.in), set on the make command line here. -Wa,-muse-unaligned-vector-move
# makes the assembler emit unaligned vector moves: mingw gcc cannot realign the Win64
# stack beyond 16 bytes (GCC PR 54412), so with AVX it can spill a 32/64-byte register
# with an aligned move to a misaligned slot and fault. On current CPUs an unaligned move
# of aligned data costs nothing.
MARCH_MAKE_ARGS=()
if [ "${BUILD_MARCH}" = "generic" ]; then
    info "BUILD_MARCH=generic: GE's own CPU flags."
else
    if [ "${BUILD_MARCH}" = "native" ]; then
        BUILD_MARCH="$(docker run --rm "${STEAMRT_IMAGE}" gcc -march=native -Q --help=target | awk '$1 == "-march=" {print $2}')"
        if [ -z "${BUILD_MARCH}" ] || [ "${BUILD_MARCH}" = "native" ]; then
            err "The SDK's gcc could not name this CPU for -march=native."
            exit 1
        fi
    fi
    for cc in gcc "gcc -m32" i686-w64-mingw32-gcc x86_64-w64-mingw32-gcc; do
        if ! echo 'int f(float *a, const float *b) { for (int i = 0; i < 64; i++) a[i] += b[i]; return 0; }' |
                docker run --rm -i "${STEAMRT_IMAGE}" ${cc} -O2 -march="${BUILD_MARCH}" -mtune="${BUILD_MARCH}" \
                    -Wa,-muse-unaligned-vector-move -x c -c -o /dev/null -; then
            err "The SDK's ${cc} does not accept -march=${BUILD_MARCH}."
            exit 1
        fi
    done
    MARCH_MAKE_ARGS=("X86_CPU_FLAGS=-march=${BUILD_MARCH} -mtune=${BUILD_MARCH} -Wa,-muse-unaligned-vector-move")
    # DXVK (and its fork d7vk) refuse to build with AVX under mingw gcc
    # (src/util/util_bit.h: "AVX-enabled builds not supported due to stack alignment
    # issues"), the same problem as above, which upstream does not support working
    # around. rules-meson puts <PKG>_<arch>_CFLAGS after <arch>_CFLAGS, so -mno-avx wins
    # there and turns off AVX and everything built on it (AVX2, FMA, AVX-512) for them only.
    for pkg in DXVK D7VK; do
        MARCH_MAKE_ARGS+=("${pkg}_i386_CFLAGS=-mno-avx" "${pkg}_x86_64_CFLAGS=-mno-avx")
    done
    ok "Building for -march=${BUILD_MARCH}: the runner will only run on CPUs with this CPU's instruction set."
fi

# 2. Sources
info "Verifying sources at HEAD ($(git -C "${PROTON_SRC}" rev-parse --short HEAD))..."
if [ -n "$(git -C "${PROTON_SRC}" status --porcelain --untracked-files=no --ignore-submodules=all)" ]; then
    git -C "${PROTON_SRC}" status --short --untracked-files=no --ignore-submodules=all >&2
    warn "The changes above are not committed and are NOT part of this build (it builds HEAD)."
fi
if [ -n "$(git -C "${PROTON_SRC}" status --porcelain --untracked-files=all -- patches)" ]; then
    warn "Untracked files under patches/ are NOT part of this build (it builds HEAD)."
fi
# Every submodule HEAD pins must have a checkout to extract it from. Initializing one
# only adds its checkout; initialized ones are not touched.
while read -r line; do
    sub="${line#-}"; sub="${sub#* }"; sub="${sub%% *}"
    info "Initializing submodule ${sub} (not checked out yet)..."
    git -C "${PROTON_SRC}" submodule update --init --recursive -- "${sub}"
done < <(git -C "${PROTON_SRC}" submodule status --recursive | grep '^-' || [ $? -eq 1 ])
while read -r line; do
    sub="${line:1}"; sub="${sub#* }"; sub="${sub%% *}"
    warn "${sub}/ is not checked out at the commit HEAD pins; building the pinned commit."
done < <(git -C "${PROTON_SRC}" submodule status --recursive | grep '^+' || [ $? -eq 1 ])

INPUTS="$( { git -C "${PROTON_SRC}" rev-parse HEAD; echo "${BUILD_MARCH}"; sha256sum < "${BASH_SOURCE[0]}"; } | sha256sum | cut -d' ' -f1)"

# GE's tree cannot be rebuilt incrementally: on a second make, rules-source re-syncs
# autotools sources (sbc, xz, libpcap, ...) with --delete, which removes the files
# autoreconf generated (build-aux/missing) and breaks their existing Makefiles. GE's own
# builds are always clean. So CLEAN_BUILD=0 does not run make at all; it re-checks and
# deploys the output of the last build that completed with the same inputs.
NEED_BUILD=1
if [ "${CLEAN_BUILD}" = "1" ]; then
    if [ -d "${BUILD_ROOT}" ]; then
        info "CLEAN_BUILD=1: removing ${BUILD_ROOT} except cache/..."
        find "${BUILD_ROOT}" -mindepth 1 -maxdepth 1 ! -name cache -exec rm -rf {} +
    fi
elif [ ! -f "${DIST_STAMP}" ]; then
    err "CLEAN_BUILD=0 needs a completed build in ${DIST}; run with CLEAN_BUILD=1."
    exit 1
elif [ "$(cat "${DIST_STAMP}")" != "${INPUTS}" ]; then
    err "HEAD, BUILD_MARCH or build_runner.sh changed since ${DIST} was built; rebuild with CLEAN_BUILD=1."
    exit 1
else
    NEED_BUILD=0
    info "CLEAN_BUILD=0: re-checking and deploying ${DIST} (built from the same inputs)."
fi
mkdir -p "${CACHE}/contrib" "${CACHE}/ccache" "${CACHE}/cargo"

if [ "${NEED_BUILD}" = "1" ]; then
    info "Extracting HEAD and every submodule at its pinned commit into ${SRC}..."
    extract_tree "${PROTON_SRC}" HEAD "${SRC}"
    # Downloads (wine-mono source, gecko, ICU, ...) go to contrib/; keep them in the cache.
    ln -s "${CACHE}/contrib" "${SRC}/contrib"
    ok "Sources extracted."

    # Every pending Wine patch must be wired into protonprep, or the build silently
    # ships without it (AGENTS.md: keep protonprep aligned with the patch files).
    for p in "${SRC}"/patches/wine-hotfixes/pending/*.patch; do
        if ! grep -qF "wine-hotfixes/pending/$(basename "$p")" "${SRC}/patches/protonprep-valve-staging.sh"; then
            err "Pending patch not applied by protonprep-valve-staging.sh: $(basename "$p")"
            exit 1
        fi
    done

    info "Reverting Valve commit ${WINE_CONFIGURE_REVERT:0:8} in wine (restores configure files for wine-staging)..."
    if ! git -C "${PROTON_SRC}/wine" cat-file -e "${WINE_CONFIGURE_REVERT}^{commit}" 2>/dev/null; then
        git -C "${PROTON_SRC}/wine" fetch --depth=2 origin "${WINE_CONFIGURE_REVERT}"
    fi
    git -C "${PROTON_SRC}/wine" diff "${WINE_CONFIGURE_REVERT}^" "${WINE_CONFIGURE_REVERT}" \
        | patch -d "${SRC}/wine" -R -p1 -s
    ok "Reverted ${WINE_CONFIGURE_REVERT:0:8}."

    # wine-staging's gitapply.sh hands patches to `git apply`. Inside this checkout
    # (build/ lives in the repo) git would resolve patch paths from the repo root and
    # silently skip them all, so stop git's repository discovery at BUILD_ROOT.
    info "Running protonprep-valve-staging.sh (log: ${PROTONPREP_LOG})..."
    if ! (cd "${SRC}" && GIT_CEILING_DIRECTORIES="${BUILD_ROOT}" PROTONPREP_NO_GIT=1 \
            bash ./patches/protonprep-valve-staging.sh) > "${PROTONPREP_LOG}" 2>&1; then
        err "protonprep-valve-staging.sh exited with an error; full log: ${PROTONPREP_LOG}"
        tail -n 20 "${PROTONPREP_LOG}" >&2
        exit 1
    fi
    verify_protonprep_result

    info "Applying patches/protonfixes..."
    for p in "${SRC}"/patches/protonfixes/*.patch; do
        if in_list "$(basename "$p")" "${SKIP_PROTONFIXES_PATCHES[@]}"; then
            warn "Skipping $(basename "$p") (see SKIP_PROTONFIXES_PATCHES)"
            continue
        fi
        apply_patch_tree "${SRC}/protonfixes" "$p"
    done

    info "Configuring (configure.sh --build-name=${BUILD_NAME})..."
    mkdir -p "${OBJ}"
    (cd "${OBJ}" && "${SRC}/configure.sh" --build-name="${BUILD_NAME}" --container-engine=docker)

    # 3. Build. The Makefile runs the whole build inside the SDK container with SRC and
    # OBJ mounted; the cache is mounted too (contrib/ points into it). Command-line
    # variables reach the in-container make through MAKEOVERRIDES.
    info "Building with make dist ($(nproc) jobs; log: ${MAKE_LOG}). A first build takes a while..."
    if ! (cd "${OBJ}" && GIT_CEILING_DIRECTORIES="${BUILD_ROOT}" make dist \
            "INTERNAL_TOOL_NAME=${BUILD_NAME}" \
            ENABLE_CCACHE=1 "CCACHE_DIR=${CACHE}/ccache" "CARGO_HOME=${CACHE}/cargo" \
            "DOCKER_OPTS=-v ${CACHE}:${CACHE}" "${MARCH_MAKE_ARGS[@]}") > "${MAKE_LOG}" 2>&1; then
        err "make dist failed; full log: ${MAKE_LOG}"
        grep -n -m 20 -E '(error|Error) ' "${MAKE_LOG}" >&2 || [ $? -eq 1 ]
        tail -n 30 "${MAKE_LOG}" >&2
        exit 1
    fi
    echo "${INPUTS}" > "${DIST_STAMP}"
    ok "Built ${DIST}."
fi

# 4. Package fixups and content checks (on the build output, before deployment)
echo "$(date +%s) ${BUILD_NAME}" > "${DIST}/version"
# Steam keys each game's compatibility tool choice by this internal name; keep it stable.
if ! grep -q "\"${BUILD_NAME}\" // Internal name" "${DIST}/compatibilitytool.vdf"; then
    err "${DIST}/compatibilitytool.vdf does not register the tool as ${BUILD_NAME}."
    exit 1
fi

# The layer manifest names its library by file name only, which the loader looks up on
# the library search path, where another build of the same layer (e.g. /usr/lib) can
# win. Point it at the runner's own copy by a path relative to the manifest.
LL_MANIFEST="${DIST}/files/share/low_latency_layer/implicit_layer.d/low_latency_layer.json"
LL_LIB="$(find "${DIST}/files/lib" -path '*x86_64*' -name libVkLayer_KORTHOS_LowLatency.so -print -quit)"
if [ ! -f "${LL_MANIFEST}" ] || [ -z "${LL_LIB}" ]; then
    err "low_latency_layer manifest or x86_64 library missing from ${DIST}."
    exit 1
fi
LL_LIB_REL="$(realpath --relative-to="$(dirname "${LL_MANIFEST}")" "${LL_LIB}")"
sed -i 's|"library_path": ".*libVkLayer_KORTHOS_LowLatency.so"|"library_path": "'"${LL_LIB_REL}"'"|' "${LL_MANIFEST}"
if ! grep -qF "\"library_path\": \"${LL_LIB_REL}\"" "${LL_MANIFEST}"; then
    err "Could not point ${LL_MANIFEST} at ${LL_LIB_REL}."
    exit 1
fi
ok "low_latency_layer manifest points at the runner's library (${LL_LIB_REL})."

for f in files/bin/wine files/bin/wineserver \
         files/lib/wine/x86_64-unix/ntdll.so files/lib/wine/i386-unix/ntdll.so \
         files/lib/wine/x86_64-unix/winewayland.so files/lib/wine/x86_64-windows/winemidisynth.dll \
         files/lib/wine/vkd3d-proton/x86_64-windows/d3d12.dll files/lib/wine/vkd3d-proton/x86_64-windows/d3d12core.dll \
         files/lib/wine/dxvk/x86_64-windows/dxgi.dll files/share/soundfonts/GeneralUser-GS.sf2 \
         proton protonfixes/fix.py; do
    if [ ! -e "${DIST}/${f}" ]; then
        err "${DIST}/${f} is missing from the build output."
        exit 1
    fi
done
grep -q 'files/share/soundfonts/GeneralUser-GS.sf2' "${DIST}/proton"
WINEDMO_SO="${DIST}/files/lib/wine/x86_64-unix/winedmo.so"
while read -r lib; do
    if [ -z "$(find "${DIST}/files/lib" -name "${lib}" -print -quit)" ]; then
        err "winedmo.so needs ${lib}, which the runner does not ship."
        exit 1
    fi
done < <(readelf -d "${WINEDMO_SO}" | sed -n 's/.*Shared library: \[\(lib\(av\|sw\)[^]]*\)\].*/\1/p')
ok "Build output has Wine (64/32-bit), DXVK, vkd3d-proton, the MIDI synth and soundfont, FFmpeg and protonfixes."

# 5. Runtime checks against the build output
info "Running automated smoke test..."
WINESERVER_BIN="${DIST}/files/bin/wineserver"
WINELOADER_BIN="${DIST}/files/bin/wine"
if ! WINESERVER_VER=$("${WINESERVER_BIN}" --version 2>&1); then
    err "Smoke test failed: wineserver execution failed: ${WINESERVER_VER}"
    exit 1
fi
if ! WINE_VER=$("${WINELOADER_BIN}" --version 2>&1); then
    err "Smoke test failed: wine loader execution failed: ${WINE_VER}"
    exit 1
fi
ok "Smoke test passed: ${WINESERVER_VER} / ${WINE_VER}"

# Initialising a prefix starts 64-bit and 32-bit Wine processes (wineboot runs the
# syswow64 rundll32), so this exercises both clients against the built wineserver.
info "Checking that 64-bit and 32-bit Wine clients work with the built wineserver..."
PARITY_PFX="${BUILD_ROOT}/parity-prefix"

# Kill everything still running in the test prefix, then fail. Used when a check timed
# out: its leftover processes (e.g. wineboot waiting on a 32-bit process the server never
# resumed) would otherwise keep the prefix's wineserver alive and wineserver -w waiting.
fail_parity_prefix() {
    if ! WINEPREFIX="${PARITY_PFX}" "${WINESERVER_BIN}" -k; then
        warn "wineserver -k found no wineserver for ${PARITY_PFX}."
    fi
    err "$*"
    exit 1
}

# Wait for the test prefix's wineserver to exit (-w returns 0 when none is running),
# bounded so that a process that never exits fails the build instead of stalling it.
wait_parity_prefix() {
    local rc=0
    WINEPREFIX="${PARITY_PFX}" timeout 60 "${WINESERVER_BIN}" -w || rc=$?
    if [ "${rc}" != "0" ]; then
        fail_parity_prefix "Wine processes in ${PARITY_PFX} were still running 60 s after $1 (wineserver -w exit ${rc})."
    fi
}
rm -rf "${PARITY_PFX}"
mkdir -p "${PARITY_PFX}"
PARITY_LOG="${BUILD_ROOT}/parity.log"
parity_rc=0
WINEPREFIX="${PARITY_PFX}" WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml=" \
    timeout 120 "${WINELOADER_BIN}" cmd /c exit > "${PARITY_LOG}" 2>&1 || parity_rc=$?
if [ "${parity_rc}" = "124" ]; then
    fail_parity_prefix "Wine did not finish initialising a test prefix within 120 s; see ${PARITY_LOG}." \
        "A 32-bit client whose server protocol structures differ from the wineserver's hangs" \
        "here even when both report the same protocol version."
fi
wait_parity_prefix "the prefix initialisation"
if grep -q "version mismatch" "${PARITY_LOG}"; then
    grep "version mismatch" "${PARITY_LOG}" >&2
    err "Mixed wineserver protocols in ${DIST}."
    exit 1
fi
if [ "${parity_rc}" != "0" ]; then
    err "Wine failed to initialise a test prefix (exit ${parity_rc}); see ${PARITY_LOG}"
    exit 1
fi
ok "64-bit and 32-bit Wine clients initialised a prefix with the built wineserver."

info "Checking device manager, kernel drivers, and network subsystem..."
NET_LOG="${BUILD_ROOT}/parity_net.log"
net_rc=0
WINEPREFIX="${PARITY_PFX}" WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml=" \
    timeout 60 "${WINELOADER_BIN}" ping -n 1 127.0.0.1 > "${NET_LOG}" 2>&1 || net_rc=$?
wait_parity_prefix "the network check"
if [ "${net_rc}" != "0" ] || ! grep -q "Reply from 127.0.0.1" "${NET_LOG}"; then
    cat "${NET_LOG}" >&2
    err "Network and device manager verification failed (exit ${net_rc}); see ${NET_LOG}"
    exit 1
fi
ok "Device manager and network subsystem verified successfully."

# Regression check: the storage answers Where Winds Meet's streaming depends on
# (docs/research_notes.md §36). Without StorageDeviceTrimProperty its teleport load
# takes ~47 s instead of ~12 s.
info "Checking storage-query answers (StorageDeviceTrimProperty, tests/test_storage.c)..."
docker run --rm \
    -v "${SRC}:${SRC}:ro" \
    -v "${BUILD_ROOT}:${BUILD_ROOT}:rw" \
    -u "$(id -u):$(id -g)" \
    "${STEAMRT_IMAGE}" x86_64-w64-mingw32-gcc -O2 -Wall -o "${BUILD_ROOT}/test_storage.exe" "${SRC}/tests/test_storage.c"
STORAGE_LOG="${PARITY_PFX}/drive_c/test_storage.log"
storage_rc=0
WINEPREFIX="${PARITY_PFX}" WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml=" \
    timeout 120 "${WINELOADER_BIN}" "${BUILD_ROOT}/test_storage.exe" --log 'C:\test_storage.log' '\\.\C:' \
    > "${BUILD_ROOT}/test_storage.wine.log" 2>&1 || storage_rc=$?
wait_parity_prefix "the storage-query check"
if [ "${storage_rc}" != "0" ] || [ ! -f "${STORAGE_LOG}" ]; then
    err "test_storage.exe failed (exit ${storage_rc}); see ${BUILD_ROOT}/test_storage.wine.log"
    exit 1
fi
if ! grep -q 'TrimEnabled=1' "${STORAGE_LOG}"; then
    cat "${STORAGE_LOG}" >&2
    err "The runner does not report StorageDeviceTrimProperty (TrimEnabled); patch 0006-mountmgr-report-storage-trim-property is missing or broken."
    exit 1
fi
ok "mountmgr reports TrimEnabled=1 and IncursSeekPenalty=$(grep -oP 'IncursSeekPenalty=\K[0-9]' "${STORAGE_LOG}" | head -1)."
rm -rf "${PARITY_PFX}"

# 6. Deploy
info "Checking for processes using the target runner..."
if [ -d "${RUNNER_DST}" ] && command -v fuser &>/dev/null; then
    for bin_path in "${RUNNER_DST}/files/bin/wineserver" "${RUNNER_DST}/files/lib/wine/x86_64-unix/wine-preloader"; do
        if [ -f "${bin_path}" ] && fuser "${bin_path}" &>/dev/null; then
            err "${bin_path} is in use; quit the game/wineserver before deploying. The tested build is in ${DIST}."
            exit 1
        fi
    done
fi
info "Deploying ${DIST} to ${RUNNER_DST}..."
mkdir -p "${RUNNER_DST}"
rsync -a --delete "${DIST}/" "${RUNNER_DST}/"
ok "Deployed ${RUNNER_DST}."

STEAM_COMPAT_DIR="${HOME}/.local/share/Steam/compatibilitytools.d"
mkdir -p "${STEAM_COMPAT_DIR}"
ln -sfn "${RUNNER_DST}" "${STEAM_COMPAT_DIR}/${BUILD_NAME}"
ok "Linked runner to Steam compatibility tools: ${STEAM_COMPAT_DIR}/${BUILD_NAME}"

echo -e "\n${BOLD}${G}=== Build & Deployment Completed Successfully! ===${NC}\n"
echo -e "Runner Directory: ${RUNNER_DST}"
echo -e "Source:           $(git -C "${PROTON_SRC}" describe --tags --always HEAD)"
echo -e "CPU target:       ${BUILD_MARCH}"
echo -e "Version Tag:      $(cat "${RUNNER_DST}/version")\n"
