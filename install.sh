#!/usr/bin/env bash
# OpenCode Unbound installer (Linux).
#
# Installs the patched binary over an existing `opencode` installation
# (e.g. the npm @opencode/cli binary), preserving the original in a
# backup directory so --uninstall can restore it.
#
#   curl -fsSL https://raw.githubusercontent.com/gbsaito/opencode-unbound/main/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/gbsaito/opencode-unbound/main/install.sh | bash -s -- --uninstall
#
# If the detected `opencode` lives in a system directory (e.g. /usr/bin),
# the script prompts for sudo and uses it only for the final install step.
# Do NOT write `sudo curl ... | bash`: sudo applies to curl only, bash
# still runs as your user. (`curl ... | sudo bash` also works.)
set -euo pipefail

REPO="gbsaito/opencode-unbound"
APP="opencode-unbound"
# Invoked via `sudo bash`, $HOME may be root's. Backups/state belong to the
# user who ran the installer ($SUDO_USER), otherwise a later unprivileged
# --uninstall would look for them in the wrong place.
INVOKING_HOME="$HOME"
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
  INVOKING_HOME=$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6 || true)
  [ -n "$INVOKING_HOME" ] || INVOKING_HOME="$HOME"
  case "${XDG_DATA_HOME:-}" in
    ""|"$INVOKING_HOME"|"$INVOKING_HOME"/*) ;;
    *) XDG_DATA_HOME="" ;; # leftover root-session value; ignore it
  esac
fi
STATE_DIR="${XDG_DATA_HOME:-$INVOKING_HOME/.local/share}/$APP"
SUDO=""
BACKUP_ROOT="$STATE_DIR/backups"
STATE_FILE="$STATE_DIR/install-state"
WORK_TMP=""
trap '[ -n "$WORK_TMP" ] && rm -rf "$WORK_TMP" || true' EXIT

VERSION=""
UNINSTALL=0
DRY_RUN=0
TARGET_OVERRIDE=""

usage() {
  cat <<USAGE
OpenCode Unbound installer

Usage: install.sh [options]

  --uninstall        Restore the original binary from the backup (or remove
                     the installed file if there was no original).
  --dry-run          Print what would happen without changing anything.
  --version <v>      Install release <v> (without leading v), default: latest.
  --bin <path>       Install over <path> instead of the detected opencode.
  -h, --help         Show this help.

Installing into a system directory (e.g. /usr/bin) prompts for sudo for
that step only; backups/state stay in your own data directory above.

The original binary is backed up to:
  ${BACKUP_ROOT}/<timestamp>/opencode.original
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --uninstall) UNINSTALL=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --version) shift; VERSION="${1:-}" ;;
    --bin) shift; TARGET_OVERRIDE="${1:-}" ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

run() {
  if [ "$DRY_RUN" = 1 ]; then say "  [dry-run] $*"; else "$@"; fi
}

# True if dir exists and is writable, or its nearest existing ancestor is
# (a fresh install into a not-yet-created ~/.local/bin needs no root).
target_dir_writable() {
  local d="$1"
  while [ ! -e "$d" ] && [ ! -L "$d" ]; do
    [ "$d" = "$(dirname "$d")" ] && break
    d=$(dirname "$d")
  done
  [ -w "$d" ]
}

# System installs (e.g. /usr/bin/opencode from pacman) are not writable by
# the invoking user. `sudo curl ... | bash` does not fix that -- sudo wraps
# curl only -- so elevate here, early (before downloading and backing up
# hundreds of MB), and use sudo only for the operations in the target
# directory (see run_priv). sudo prompts on the tty, not stdin, so this is
# safe even though the script itself arrives on stdin.
ensure_write_access() { # target
  local target="$1" dir
  dir=$(dirname "$target")
  [ "$(id -u)" = 0 ] && return 0
  target_dir_writable "$dir" && return 0
  command -v sudo >/dev/null 2>&1 \
    || die "cannot write to $dir and sudo is not available; re-run as root or use --bin ~/.local/bin/opencode"
  SUDO="sudo"
  say "  $dir is not writable as $(id -un); sudo will be used to install into it."
  [ "$DRY_RUN" = 1 ] && return 0
  sudo -v || die "sudo authentication failed; re-run interactively, e.g. curl -fsSL https://raw.githubusercontent.com/$REPO/main/install.sh | sudo bash"
}

run_priv() {
  if [ "$DRY_RUN" = 1 ]; then
    if [ -n "$SUDO" ]; then say "  [dry-run] $SUDO $*"; else say "  [dry-run] $*"; fi
  elif [ -n "$SUDO" ]; then
    sudo "$@"
  else
    "$@"
  fi
}

# When run as `... | sudo bash`, files created under the invoking user's
# STATE_DIR would be root-owned; hand them back to that user.
chown_state_dir() {
  if [ "$(id -u)" = 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ] && [ -e "$STATE_DIR" ]; then
    chown -R "$SUDO_USER" "$STATE_DIR" 2>/dev/null || true
  fi
}

[ "$(uname -s)" = "Linux" ] || die "this installer is for Linux only (use the tarballs/AppImage on macOS/Windows)"
command -v curl >/dev/null 2>&1 || die "curl is required"
command -v tar >/dev/null 2>&1 || die "tar is required"

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64) echo "linux-x64" ;;
    aarch64|arm64) echo "linux-arm64" ;;
    *) die "unsupported architecture: $(uname -m)" ;;
  esac
}

# Resolve the file to replace: an explicit --bin wins, then the `opencode`
# on PATH (symlinks resolved, so an npm install replaces the real binary
# behind ~/.local/bin/opencode), else ~/.local/bin/opencode.
detect_target() {
  if [ -n "$TARGET_OVERRIDE" ]; then
    if [ -e "$TARGET_OVERRIDE" ] || [ -L "$TARGET_OVERRIDE" ]; then
      readlink -f "$TARGET_OVERRIDE" 2>/dev/null || echo "$TARGET_OVERRIDE"
    else
      echo "$TARGET_OVERRIDE"
    fi
  elif command -v opencode >/dev/null 2>&1; then
    readlink -f "$(command -v opencode)" 2>/dev/null || command -v opencode
  else
    echo "$INVOKING_HOME/.local/bin/opencode"
  fi
}

resolve_version() {
  if [ -n "$VERSION" ]; then
    echo "${VERSION#v}"
    return
  fi
  local json tag
  json=$(curl -fsSL -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null) || json=""
  if [ -z "$json" ]; then
    if [ "$DRY_RUN" = 1 ]; then echo "2.5.0"; return; fi
    die "failed to query latest release from $REPO (no published release yet?)"
  fi
  tag=$(printf '%s' "$json" | sed -n 's/.*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
  [ -n "$tag" ] || die "could not determine latest release tag"
  echo "${tag#v}"
}

atomic_replace() { # src dst
  local src="$1" dst="$2" dir tmp
  dir=$(dirname "$dst")
  tmp="$dir/.$(basename "$dst").new.$$"
  run_priv cp "$src" "$tmp"
  run_priv chmod +x "$tmp"
  run_priv mv -f "$tmp" "$dst"
}

do_uninstall() {
  local target="" backup=""
  if [ -n "$TARGET_OVERRIDE" ]; then
    target=$(detect_target)
  elif [ -f "$STATE_FILE" ]; then
    target=$(sed -n 's/^target=//p' "$STATE_FILE" | head -n1)
    backup=$(sed -n 's/^backup=//p' "$STATE_FILE" | head -n1)
  fi
  if [ -z "$target" ]; then
    # Fall back to the newest backup directory; target = recorded path inside it.
    local latest
    latest=$(ls -dt "$BACKUP_ROOT"/*/ 2>/dev/null | head -n1 || true)
    if [ -n "$latest" ] && [ -f "$latest/target.path" ]; then
      target=$(cat "$latest/target.path")
      backup="$latest/opencode.original"
    fi
  fi
  [ -n "$target" ] || die "no install state found; pass --bin <path> of the installed binary"
  ensure_write_access "$target"
  if [ -n "$backup" ] && [ "$backup" != "none" ] && [ -f "$backup" ]; then
    say "Restoring original binary:"
    say "  from: $backup"
    say "  to:   $target"
    atomic_replace "$backup" "$target"
  else
    say "No backup found; removing installed binary: $target"
    run_priv rm -f "$target"
  fi
  run rm -f "$STATE_FILE"
  chown_state_dir
  say "Done. The stock binary is back (or opencode was removed if there was no original)."
  say "Backups kept in: $BACKUP_ROOT"
}

do_install() {
  local arch version asset url tmp target ts bdir
  arch=$(detect_arch)
  target=$(detect_target)
  # Fail (or prompt for sudo) before downloading/backing up anything.
  ensure_write_access "$target"
  version=$(resolve_version)
  asset="$APP-$version-$arch.tar.gz"
  url="https://github.com/$REPO/releases/download/v$version/$asset"
  tmp=$(mktemp -d)
  WORK_TMP="$tmp"

  say "Installing $APP v$version ($arch)"
  say "  download: $url"
  say "  target:   $target"
  if [ "$DRY_RUN" = 1 ]; then
    say "  [dry-run] curl -fL -o $tmp/$asset $url"
    say "  [dry-run] verify sha256 against checksums.sha256"
    say "  [dry-run] extract and install bin/opencode over $target"
  else
    curl -fL --progress-bar -o "$tmp/$asset" "$url" || die "download failed: $url"
    if curl -fsSL -o "$tmp/checksums.sha256" \
        "https://github.com/$REPO/releases/download/v$version/checksums.sha256" 2>/dev/null; then
      (cd "$tmp" && grep "  $asset\$" checksums.sha256 | sha256sum -c - >/dev/null) \
        || die "checksum verification failed for $asset"
      say "  checksum OK"
    else
      say "  warning: no checksums.sha256 in release; skipping verification"
    fi
    tar -xzf "$tmp/$asset" -C "$tmp"
    local bin="$tmp/$APP-$version-$arch/bin/opencode"
    [ -f "$bin" ] || die "unexpected tarball layout: bin/opencode not found"
  fi

  ts=$(date +%Y%m%d-%H%M%S)
  bdir="$BACKUP_ROOT/$ts"
  if [ -e "$target" ]; then
    say "Backing up original binary:"
    say "  from: $target"
    say "  to:   $bdir/opencode.original"
    run mkdir -p "$bdir"
    run cp -a "$target" "$bdir/opencode.original"
    if [ "$DRY_RUN" != 1 ]; then
      printf '%s\n' "$target" > "$bdir/target.path"
      "$target" --version > "$bdir/original.version" 2>&1 || true
    fi
    backup_path="$bdir/opencode.original"
  else
    say "No existing opencode at $target; fresh install (uninstall will remove it)."
    backup_path="none"
  fi

  [ -d "$(dirname "$target")" ] || run_priv mkdir -p "$(dirname "$target")"
  if [ "$DRY_RUN" != 1 ]; then
    atomic_replace "$bin" "$target"
    mkdir -p "$STATE_DIR"
    {
      printf 'target=%s\n' "$target"
      printf 'backup=%s\n' "$backup_path"
      printf 'version=%s\n' "$version"
      printf 'installed_at=%s\n' "$ts"
    } > "$STATE_FILE"
    chown_state_dir
    local got
    got=$("$target" --version 2>&1 | head -n1 || true)
    say "Installed: $got"
  else
    if [ -n "$SUDO" ]; then
      say "  [dry-run] $SUDO atomic replace of $target"
    else
      say "  [dry-run] atomic replace of $target"
    fi
  fi
  say ""
  say "OpenCode Unbound is installed. Close and reopen running opencode sessions to use it."
  if [ "$backup_path" != "none" ]; then
    say "Original binary backed up at: $backup_path"
  fi
  say "Uninstall / restore original:"
  say "  curl -fsSL https://raw.githubusercontent.com/$REPO/main/install.sh | bash -s -- --uninstall"
}

if [ "$UNINSTALL" = 1 ]; then
  do_uninstall
else
  do_install
fi
