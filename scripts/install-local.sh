#!/usr/bin/env bash
# Build GhostPen's AppImage with CUDA and, by default, Vulkan (like the
# release's -cuda AppImage) and install it for this user, replacing the running copy:
#   ~/.local/bin/ghostpen                 the AppImage
#   ~/.local/lib/ghostpen/ghostpen-cli    the CLI (~/.local/bin/ghostpen-cli links to it)
#
#   scripts/install-local.sh              build and install, restart GhostPen
#   scripts/install-local.sh --meetings   restart with the Meetings window open
#   NO_RESTART=1 scripts/install-local.sh leave GhostPen stopped
#   CUDA_PREBUILT=/path/libggml-cuda.so   reuse this libggml-cuda.so (built by the
#                                         same Oriel version) instead of the cache
#   CUDA_REBUILD=1                        run nvcc even when the cache has one
#   NO_VULKAN=1                           skip Vulkan when its shader build stalls
#   NATIVE_UI=1                           experimental: native widgets, no WebView
#   ORIEL_FORK=~/Code/oriel               build against a local Oriel checkout
#
# libggml-cuda.so takes minutes of nvcc, so it's cached per Oriel version in
# ${XDG_CACHE_HOME:-~/.cache}/ghostpen/cuda/<oriel>/: the first build makes it,
# later ones reuse it. A local Oriel (ORIEL_FORK) is keyed by its commit and
# rebuilt when it has uncommitted changes.
#
# Needs the CUDA toolkit (/opt/cuda) for nvcc, and glslc.
# The in-app updater replaces this build when a newer release comes out.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$here"

export CUDA_PATH="${CUDA_PATH:-/opt/cuda}"
export PATH="$CUDA_PATH/bin:$PATH"
args=(-Dupdate_target=x86_64-linux-cuda)
[ -z "${NO_VULKAN:-}" ] && args=(-Dvulkan "${args[@]}")
[ -n "${ORIEL_FORK:-}" ] && args+=(--fork="$(realpath "$ORIEL_FORK")")
[ -n "${NATIVE_UI:-}" ] && args+=(-Dnative_ui)

# The CUDA library's cache: one per Oriel version (the pinned package hash, or
# the fork's commit; a dirty fork isn't cached).
if [ -n "${ORIEL_FORK:-}" ]; then
  oriel_key="fork-$(git -C "$ORIEL_FORK" rev-parse --short=12 HEAD)"
  [ -n "$(git -C "$ORIEL_FORK" status --porcelain -- src build build.zig build.zig.zon)" ] && oriel_key=""
else
  oriel_key=$(sed -n '/\.oriel = /,/}/s/.*\.hash = "\(.*\)".*/\1/p' build.zig.zon)
fi
cuda_cache=""
[ -n "$oriel_key" ] && cuda_cache="${XDG_CACHE_HOME:-$HOME/.cache}/ghostpen/cuda/$oriel_key/libggml-cuda.so"

if [ -n "${CUDA_PREBUILT:-}" ]; then
  args+=(-Dcuda_prebuilt="$(realpath "$CUDA_PREBUILT")")
elif [ -n "$cuda_cache" ] && [ -f "$cuda_cache" ] && [ -z "${CUDA_REBUILD:-}" ]; then
  echo "Reusing $cuda_cache"
  args+=(-Dcuda_prebuilt="$cuda_cache")
else
  args+=(-Dcuda)
fi

version=$(sed -n 's/^const version = "\(.*\)";/\1/p' build.zig)
appimage="zig-out/package/ghostpen-$version-x86_64.AppImage"
rm -f "$appimage"
echo "Building GhostPen $version: oriel package ${args[*]}"
oriel package "${args[@]}"
[ -f "$appimage" ] || { echo "error: $appimage was not produced" >&2; exit 1; }

# The CLI from inside the AppImage (the one built with it).
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
(cd "$tmp" && "$here/$appimage" --appimage-extract usr/bin/ghostpen-cli >/dev/null)

# Just built by nvcc: keep it for the next build. Taken from the AppImage:
# `oriel package` doesn't refresh zig-out/bin/libggml-cuda.so, so the copy
# there can be an older build's.
if [[ " ${args[*]} " == *" -Dcuda "* ]] && [ -n "$cuda_cache" ]; then
  (cd "$tmp" && "$here/$appimage" --appimage-extract usr/bin/libggml-cuda.so >/dev/null)
  if [ -f "$tmp/squashfs-root/usr/bin/libggml-cuda.so" ]; then
    mkdir -p "$(dirname "$cuda_cache")"
    cp "$tmp/squashfs-root/usr/bin/libggml-cuda.so" "$cuda_cache"
    echo "Cached libggml-cuda.so in $cuda_cache"
  fi
fi

# Stop the running copy (the AppImage runtime and the app inside it).
if systemctl --user is-active --quiet 'ghostpen-app*' 2>/dev/null; then
  echo "Stopping the running GhostPen"
  inner='^/tmp/\.mount_[^/]*/usr/bin/ghostpen'
  pkill -f "$inner" || true
  for _ in $(seq 50); do pgrep -f "$inner" >/dev/null || break; sleep 0.1; done
  systemctl --user stop 'ghostpen-app*' 2>/dev/null || true
fi
if pgrep -x ghostpen >/dev/null; then
  echo "Stopping the running GhostPen"
  # The app inside the AppImage first, then the runtime: a runtime stopped at
  # the same time unmounts the image under the app, which then dies of SIGBUS
  # while it shuts down (a "process crashed" report on every reinstall).
  inner='^/tmp/\.mount_[^/]*/usr/bin/ghostpen'
  pkill -f "$inner" || true
  for _ in $(seq 50); do pgrep -f "$inner" >/dev/null || break; sleep 0.1; done
  pkill -x ghostpen 2>/dev/null || true
  for _ in $(seq 50); do pgrep -x ghostpen >/dev/null || break; sleep 0.1; done
  pkill -9 -x ghostpen 2>/dev/null || true
fi

mkdir -p ~/.local/bin ~/.local/lib/ghostpen
install -m755 "$appimage" ~/.local/bin/ghostpen
install -m755 "$tmp/squashfs-root/usr/bin/ghostpen-cli" ~/.local/lib/ghostpen/ghostpen-cli
ln -sf ~/.local/lib/ghostpen/ghostpen-cli ~/.local/bin/ghostpen-cli
echo "Installed GhostPen $version ($(du -h ~/.local/bin/ghostpen | cut -f1)) to ~/.local/bin/ghostpen"

if [ -z "${NO_RESTART:-}" ]; then
  log="${XDG_STATE_HOME:-$HOME/.local/state}/ghostpen/ghostpen.log"
  mkdir -p "$(dirname "$log")"
  # A plain launch only starts the tray. Open a window so the restart is
  # visible, and detach from the invoking terminal before it exits.
  [ "$#" -gt 0 ] || set -- --settings
  # In its own systemd user unit when there is one: setsid doesn't leave the
  # caller's cgroup, so stopping that (a terminal's or an agent's session
  # scope) took GhostPen down with it.
  if command -v systemd-run >/dev/null && systemctl --user show-environment >/dev/null 2>&1; then
    systemctl --user reset-failed 'ghostpen-app*' 2>/dev/null || true
    # KillMode=process leaves what GhostPen launched (a browser, say) running
    # in the old unit, and systemd keeps that unit's name until they end. Give
    # it a moment to unload, else start under a name of our own.
    unit=ghostpen-app
    for _ in $(seq 20); do
      [ "$(systemctl --user show -p LoadState --value "$unit" 2>/dev/null)" = loaded ] || break
      sleep 0.1
    done
    if [ "$(systemctl --user show -p LoadState --value "$unit" 2>/dev/null)" = loaded ]; then
      unit="ghostpen-app-$$"
      echo "Something the last GhostPen started is still running; using the unit $unit"
    fi
    systemd-run --user --quiet --unit="$unit" --collect -p KillMode=process \
      -p StandardOutput=append:"$log" -p StandardError=append:"$log" ~/.local/bin/ghostpen "$@"
    sleep 2
    if ! systemctl --user is-active --quiet "$unit"; then
      echo "error: GhostPen exited during startup (log: $log)" >&2
      tail -n 20 "$log" >&2
      exit 1
    fi
  else
    nohup setsid ~/.local/bin/ghostpen "$@" >>"$log" 2>&1 </dev/null &
    launch_pid=$!
    sleep 2
    if ! kill -0 "$launch_pid" 2>/dev/null; then
      echo "error: GhostPen exited during startup (log: $log)" >&2
      tail -n 20 "$log" >&2
      exit 1
    fi
  fi
  echo "Started GhostPen (log: $log)"
fi
