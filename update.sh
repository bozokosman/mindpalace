#!/bin/bash
# MindPalace updater: one command from the installed copy.
#   bash ~/.mindpalace/update.sh            update to the latest release (asks first)
#   bash ~/.mindpalace/update.sh --check    only report installed vs latest, change nothing
#   bash ~/.mindpalace/update.sh --yes      no question
# It downloads the latest GitHub release zip, verifies its sha256 checksum, and runs the
# release's install.sh in update mode (--yes: config, vaults and notes are kept).
# Never downgrades. Nothing is installed if the download or the checksum fails.
# Test hooks: MP_UPDATE_API_URL (URL of the "latest release" JSON), MP_UPDATE_BASE_URL
# (folder URL that holds <tag>/mindpalace.zip and <tag>/mindpalace.zip.sha256). file:// works.
set -euo pipefail

REPO="bozokosman/mindpalace"   # kept in sync by scripts/set-repo.sh
D="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MP_HOME="${MP_HOME:-$HOME/.mindpalace}"
[ -f "$D/lib/install-lib.sh" ] && LIB="$D/lib/install-lib.sh" || LIB="$MP_HOME/lib/install-lib.sh"
# shellcheck source=lib/install-lib.sh
source "$LIB"

API_URL="${MP_UPDATE_API_URL:-https://api.github.com/repos/$REPO/releases/latest}"
BASE_URL="${MP_UPDATE_BASE_URL:-https://github.com/$REPO/releases/download}"
tmp=""
cleanup() { [ -n "$tmp" ] && rm -rf "$tmp"; return 0; }
die() { printf '  \033[31m✗\033[0m %s\n' "$*" >&2; exit 1; }

# vcmp A B: prints -1, 0 or 1 comparing two X.Y.Z versions (a leading "v" is ignored).
vcmp() {
  perl -e '
    sub p { my $v = shift; $v =~ s/^v//; my @n = ($v =~ /^(\d+)\.(\d+)\.(\d+)/); return @n }
    my @a = p($ARGV[0]); my @b = p($ARGV[1]);
    for my $i (0..2) { my $c = $a[$i] <=> $b[$i]; if ($c) { print "$c\n"; exit } }
    print "0\n";' "$1" "$2"
}

sha256_of() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null; then shasum -a 256 "$1" | cut -d' ' -f1
  else return 1; fi
}

# Extract a zip: unzip if present, otherwise perl (IO::Uncompress::Unzip is part of core perl).
# Git Bash on Windows has no unzip.
extract_zip() {  # extract_zip zip destdir
  if command -v unzip >/dev/null; then unzip -q "$1" -d "$2"; return; fi
  perl -MIO::Uncompress::Unzip=unzip,\$UnzipError -MFile::Path=make_path -MFile::Basename=dirname -e '
    my ($zip, $dest) = @ARGV;
    my $z = IO::Uncompress::Unzip->new($zip) or die "cannot read zip: $UnzipError\n";
    for (my $st = 1; $st > 0; $st = $z->nextStream) {
      my $name = $z->getHeaderInfo->{Name};
      die "unsafe path in zip: $name\n" if $name =~ m{^/} || $name =~ m{(^|/)\.\.(/|$)};
      if ($name =~ m{/$}) { make_path("$dest/$name"); next }
      make_path(dirname("$dest/$name"));
      open(my $o, ">:raw", "$dest/$name") or die "cannot write $dest/$name: $!\n";
      my ($buf, $n); print $o $buf while ($n = $z->read($buf)) > 0;
      close $o; die "read error in zip\n" if $n < 0;
    }' "$1" "$2" || return 1
}

main() {
  local check=0 yes=0 installed tag latest cmp ans zip sumfile want got src dir
  while [ $# -gt 0 ]; do
    case "$1" in
      --check) check=1 ;;
      --yes|-y) yes=1 ;;
      -h|--help) sed -n '2,6p' "${BASH_SOURCE[0]}"; return 0 ;;
      *) echo "Unknown option: $1" >&2; return 2 ;;
    esac
    shift
  done

  [ -f "$MP_HOME/VERSION" ] && [ -f "$MP_HOME/mindpalace.conf" ] \
    || die "MindPalace is not installed in $MP_HOME. Install it first with install.sh (see README)."
  installed=$(tr -d '[:space:]' <"$MP_HOME/VERSION")
  command -v curl >/dev/null || die "curl is required to check for updates. Install curl and run again."
  command -v perl >/dev/null || die "perl is required."

  say "MindPalace update"
  ok "installed: v$installed"
  trap cleanup EXIT
  tmp=$(mktemp -d)
  if ! curl -fsSL --connect-timeout 15 --max-time 60 -H 'Accept: application/vnd.github+json' "$API_URL" -o "$tmp/latest.json" 2>"$tmp/curl.err"; then
    die "could not ask GitHub for the latest release (no network, rate limit, or no release yet): $(tr '\n' ' ' <"$tmp/curl.err")"
  fi
  tag=$(perl -0ne 'print $1 if /"tag_name"\s*:\s*"(v?\d+\.\d+\.\d+)"/' "$tmp/latest.json")
  [ -n "$tag" ] || die "the latest release has no plain X.Y.Z tag (v1.2.3); cannot update automatically."
  latest="${tag#v}"
  ok "latest:    v$latest"

  cmp=$(vcmp "$installed" "$latest")
  if [ "$cmp" = 0 ]; then ok "already up to date"; return 0; fi
  if [ "$cmp" = 1 ]; then ok "installed v$installed is newer than the latest release v$latest; nothing to do (never downgrades)"; return 0; fi
  echo "  update available: v$installed → v$latest"
  [ "$check" = 1 ] && { echo "  run: bash \"$MP_HOME/update.sh\""; return 0; }

  if [ "$yes" != 1 ]; then
    [ -t 0 ] || die "no terminal to ask on; run again with --yes to update without asking."
    read -r -p "  Update to v$latest? Config, vaults and notes are kept. [Y/n]: " ans || true
    case "$ans" in [nN]*) echo "  Cancelled."; return 0 ;; esac
  fi

  # Download, verify, then extract. Nothing is installed before the checksum matches.
  zip="$tmp/mindpalace.zip"; sumfile="$tmp/mindpalace.zip.sha256"
  curl -fsSL --connect-timeout 15 --max-time 300 "$BASE_URL/$tag/mindpalace.zip" -o "$zip" \
    || die "download failed: $BASE_URL/$tag/mindpalace.zip"
  curl -fsSL --connect-timeout 15 --max-time 60 "$BASE_URL/$tag/mindpalace.zip.sha256" -o "$sumfile" \
    || die "download failed: $BASE_URL/$tag/mindpalace.zip.sha256"
  want=$(awk 'NR==1{print tolower($1)}' "$sumfile")
  case "$want" in *[!0-9a-f]*|"") die "the checksum file is not a sha256 hash" ;; esac
  [ "${#want}" = 64 ] || die "the checksum file is not a sha256 hash"
  got=$(sha256_of "$zip") || die "no sha256sum or shasum found; cannot verify the download, so nothing was installed."
  [ "$got" = "$want" ] || die "checksum mismatch (expected $want, got $got). Nothing was installed."
  ok "checksum verified"

  dir="$tmp/x"; mkdir -p "$dir"
  extract_zip "$zip" "$dir" || die "could not unzip the release (install unzip and run again)."
  src=""
  for d in "$dir"/*/; do [ -f "${d}install.sh" ] && [ -f "${d}VERSION" ] && { src="${d%/}"; break; }; done
  [ -n "$src" ] || die "the release zip does not contain install.sh and VERSION."
  [ "$(tr -d '[:space:]' <"$src/VERSION")" = "$latest" ] || die "the release zip holds a different version than its tag v$latest; nothing was installed."

  say "Installing v$latest"
  # The installer overwrites this script; main() is already parsed, so that is safe.
  MP_HOME="$MP_HOME" bash "$src/install.sh" --yes || die "the installer failed (see above). Run: bash \"$MP_HOME/doctor.sh\" to check the install."
  got=$(tr -d '[:space:]' <"$MP_HOME/VERSION" 2>/dev/null || true)
  [ "$got" = "$latest" ] || die "installed version is '$got', expected v$latest. Run: bash \"$MP_HOME/doctor.sh\""
  ok "MindPalace is now v$got (the installer ran doctor above)"
}

main "$@"; exit $?
