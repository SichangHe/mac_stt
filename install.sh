#!/bin/sh
# Installs wstt (Works STT) from the latest public release, then downloads and warms the models.
#   curl -fsSL https://raw.githubusercontent.com/SichangHe/works-stt/main/install.sh | sh
# Environment: WSTT_VERSION (tag, default latest), WSTT_PREFIX (default ~/.local),
#              WSTT_SKIP_SETUP=1 to skip the model download, WSTT_FORCE=1 to skip the macOS check.
set -eu
# The old `MAC_STT_*` names still work.
WSTT_VERSION=${WSTT_VERSION:-${MAC_STT_VERSION:-}} WSTT_PREFIX=${WSTT_PREFIX:-${MAC_STT_PREFIX:-}}
WSTT_SKIP_SETUP=${WSTT_SKIP_SETUP:-${MAC_STT_SKIP_SETUP:-}} WSTT_FORCE=${WSTT_FORCE:-${MAC_STT_FORCE:-}}

repo=SichangHe/works-stt
prefix=${WSTT_PREFIX:-$HOME/.local}
asset=wstt-macos-arm64.tar.gz

[ "$(uname -s)" = Darwin ] || { echo "wstt runs on macOS only" >&2; exit 1; }
# `uname -m` says x86_64 when the shell runs under Rosetta, so ask the hardware instead.
[ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ] || { echo "wstt needs an Apple Silicon Mac (uname -m: $(uname -m))" >&2; exit 1; }
major=$(sw_vers -productVersion | cut -d. -f1)
# 🧑 "Support my version. I'm not upgrading" (macOS 14.4) ... "Also need to be accelerated"
# Core ML's stateful decoder needs macOS 15 and did not compile in 7 minutes on a hosted macOS 15.8 runner,
# so macOS 14 and 15 use MLX on the GPU; macOS 26 uses Core ML. `wstt` picks the same way at run time.
if [ "$major" -lt 14 ] && [ "${WSTT_FORCE:-}" != 1 ]; then
    echo "wstt needs macOS 14 or newer (found $(sw_vers -productVersion)); set WSTT_FORCE=1 to try anyway" >&2
    exit 1
fi
if [ "$major" -ge 26 ]; then engine=coreml; else engine=mlx; fi
echo "macOS $(sw_vers -productVersion): using the $engine engine"

if [ -n "${WSTT_VERSION:-}" ]; then
    base=https://github.com/$repo/releases/download/$WSTT_VERSION
else
    base=https://github.com/$repo/releases/latest/download
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/wstt-install.XXXXXX")
trap 'rm -rf "$work"' EXIT
echo "downloading $base/$asset"
curl -fSL --retry 3 -o "$work/$asset" "$base/$asset"
curl -fsSL --retry 3 -o "$work/$asset.sha256" "$base/$asset.sha256"
(cd "$work" && shasum -a 256 -c "$asset.sha256")
tar -xzf "$work/$asset" -C "$work"

mkdir -p "$prefix/bin"
# An old `mac-stt` server holds the old socket and the models in memory: stop it before replacing the binary.
[ -x "$prefix/bin/mac-stt" ] && "$prefix/bin/mac-stt" quit >/dev/null 2>&1 || true
install -m 755 "$work/wstt" "$prefix/bin/wstt"
# Old name, kept working: MLX finds `mlx.metallib` next to the binary, and the symlink sits in the same directory.
# The old name is no longer provided; remove the symlink earlier installers made.
[ -L "$prefix/bin/mac-stt" ] && rm "$prefix/bin/mac-stt"
install -m 644 "$work/mlx.metallib" "$prefix/bin/mlx.metallib"
echo "installed $prefix/bin/wstt"

if [ "${WSTT_SKIP_SETUP:-}" != 1 ]; then
    WSTT_BACKEND=$engine "$prefix/bin/wstt" setup
fi

case ":$PATH:" in
    *":$prefix/bin:"*) ;;
    *) echo "add to your shell profile: export PATH=\"$prefix/bin:\$PATH\"" ;;
esac
cat <<MSG

done. Bind this command to a key with any hotkey tool (Shortcuts, skhd, Raycast, Hammerspoon,
BetterTouchTool):

    $prefix/bin/wstt toggle

First press starts recording; the second stops, transcribes, and copies the text to the clipboard.
The first press launches the background server. macOS asks for microphone access the first time.
Add --no-clipboard or --diarize by starting the server yourself: wstt serve --diarize
MSG
