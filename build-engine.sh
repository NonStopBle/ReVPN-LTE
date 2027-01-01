#!/usr/bin/env bash
# Build ReVPN-engine 2.x (real encryption, libsodium) from ./ReVPN.
#
#   ./build-engine.sh          for the modem -> ReVPN/build-armhf/ReVPN-engine (static ARM)
#   ./build-engine.sh host     for this PC   -> ReVPN/build-host/ReVPN-engine  (needs libsodium-dev)
#
# REVPN_DIR=/path uses another ReVPN checkout. Jobs: JOBS=n (default: all cores).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
HERE=$PWD
TARGET=${1:-armhf}
SRC=${REVPN_DIR:-$HERE/ReVPN}
JOBS=${JOBS:-$(nproc)}
die() { echo "build-engine.sh: $*" >&2; exit 1; }

# ── ReVPN source: must be 2.x, 1.x can't talk to a 2.x server ────────────────
if [ ! -d "$SRC" ]; then
  git clone -q https://github.com/NonStopBle/ReVPN "$SRC"
  # until the 2.x branch is merged, main is still 1.x
  [ -f "$SRC/engine/secure.hpp" ] || git -C "$SRC" checkout -q secure-transport \
    || die "no 2.x source found in the ReVPN repo"
fi
[ -f "$SRC/engine/secure.hpp" ] || die "$SRC is ReVPN 1.x (old, insecure protocol).
  Update it:  git -C '$SRC' fetch && git -C '$SRC' checkout main && git -C '$SRC' pull
  (or check out the secure-transport branch if 2.x isn't merged yet)"

if [ "$TARGET" = host ]; then
  cmake -S "$SRC/engine" -B "$SRC/build-host" -DCMAKE_BUILD_TYPE=Release -DMESHVPN_XDP=OFF >/dev/null
  cmake --build "$SRC/build-host" -j"$JOBS"
  echo "built $SRC/build-host/ReVPN-engine"
  exit 0
fi
[ "$TARGET" = armhf ] || die "unknown target '$TARGET' (armhf or host)"

# ── libsodium for ARM: pinned official release, checked against its SHA-256 ──
SV=1.0.20
SHA=ebb65ef6ca439333c2bb41a0c1990587288da07f6c7fd07cb3a18cc18d30ce19
SOD=$HERE/build-sodium-armhf
if [ ! -f "$SOD/$SV/lib/libsodium.a" ]; then
  echo "building libsodium $SV for ARM (once)..."
  mkdir -p "$SOD"
  TGZ=$SOD/libsodium-$SV.tar.gz
  [ -f "$TGZ" ] || { curl -fsSL -o "$TGZ.part" \
    "https://download.libsodium.org/libsodium/releases/libsodium-$SV.tar.gz"; mv "$TGZ.part" "$TGZ"; }
  echo "$SHA  $TGZ" | sha256sum -c --quiet || { rm -f "$TGZ"; die "libsodium download is corrupt or altered"; }
  rm -rf "$SOD/src"; mkdir "$SOD/src"
  tar -xzf "$TGZ" -C "$SOD/src" --strip-components=1
  ( cd "$SOD/src"
    ./configure --host=arm-linux-gnueabihf --prefix="$SOD/$SV" --disable-shared --enable-static \
      CFLAGS="-Os -ffunction-sections -fdata-sections"
    make -j"$JOBS"
    make install ) >"$SOD/build.log" 2>&1 || { tail -20 "$SOD/build.log" >&2; die "libsodium build failed"; }
  rm -rf "$SOD/src"
fi

# ── engine ───────────────────────────────────────────────────────────────────
# The toolchain path must be absolute. MESHVPN_LTO only applies to Release, so
# -flto is given by hand; explicit linker flags replace the toolchain's own.
# Start clean: a CMake cache from a 1.x build would keep the wrong settings.
B=$SRC/build-armhf
rm -rf "$B/CMakeCache.txt" "$B/CMakeFiles"
cmake -S "$SRC/engine" -B "$B" \
  -DCMAKE_TOOLCHAIN_FILE="$HERE/toolchain-armhf.cmake" \
  -DCMAKE_BUILD_TYPE=MinSizeRel \
  -DMESHVPN_STATIC=ON -DMESHVPN_XDP=OFF -DMESHVPN_NATIVE=OFF -DMESHVPN_LTO=OFF \
  -DSODIUM_INCLUDE="$SOD/$SV/include" -DSODIUM_STATIC_LIB="$SOD/$SV/lib/libsodium.a" \
  -DCMAKE_CXX_FLAGS="-DREVPN_LOWMEM -Os -ffunction-sections -fdata-sections -flto" \
  -DCMAKE_EXE_LINKER_FLAGS="-static -no-pie -static-libstdc++ -static-libgcc -Wl,--gc-sections -flto" >/dev/null
cmake --build "$B" -j"$JOBS"
arm-linux-gnueabihf-strip --strip-all "$B/ReVPN-engine"
LC_ALL=C file "$B/ReVPN-engine" | grep -q "ARM.*statically linked" || die "engine is not a static ARM binary"
echo "built $B/ReVPN-engine ($(du -h "$B/ReVPN-engine" | cut -f1))"
