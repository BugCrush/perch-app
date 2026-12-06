#!/bin/sh
# Perch plugin setup step: Claude Code runs it at the start of every session, in the
# background (an async SessionStart hook), with sh (Git Bash on Windows). It keeps the
# Perch host installed and current:
#   1. quits at once when the host of this plugin's version is installed already, when
#      PERCH_NO_SETUP is set, or when this machine's autostart runs a host built from the
#      Perch repo (a developer's machine);
#   2. downloads the host build of this plugin's version for this machine from the GitHub
#      Release of the repository named in plugin.json ("repository"; PERCH_RELEASE_REPO
#      overrides it, PERCH_RELEASE_URL replaces the whole download address), with gh
#      when the plain download fails (a private repository);
#   3. checks its SHA-256 against the release's SHA256SUMS.txt (a mismatch installs nothing);
#   4. unpacks it into <state>/releases/<version>/ and runs `perch_host setup` from there:
#      autostart at log on, and the host started now (or switched to when it is idle).
# Everything goes to <state>/setup.log; nothing is printed into the session.
# PERCH_SETUP_DRY=1 downloads, checks and unpacks but does not run setup.
[ -n "$PERCH_NO_SETUP" ] && exit 0
here=$(cd "$(dirname "$0")" && pwd) || exit 0
v=$(sed -n 's/.*"version" *: *"\([^"]*\)".*/\1/p' "$here/../.claude-plugin/plugin.json" | head -n 1)
[ -n "$v" ] || exit 0
d="${PERCH_STATE_DIR:-${APPDATA:+$APPDATA/perch}}"
d="${d:-$HOME/.perch}"
[ -f "$d/releases/$v/installed" ] && exit 0
# A developer's machine: autostart runs a host built from the repo; leave it alone.
if [ -f "$d/autostart.json" ] && ! grep -q '"release"' "$d/autostart.json"; then exit 0; fi
# Whether version $1 is older than $2 (numbers between the dots; any suffix ignored).
older() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    n = split(a, x, "."); m = split(b, y, "."); if (m > n) n = m
    for (i = 1; i <= n; i++) { p = x[i] + 0; q = y[i] + 0; if (p < q) exit 0; if (p > q) exit 1 }
    exit 1 }'
}
# Never back: a session whose plugin has not updated yet does not install its older
# release over the newer one autostart runs.
if [ -f "$d/autostart.json" ]; then
  cur=$(sed -n 's/.*"release" *: *"\([^"]*\)".*/\1/p' "$d/autostart.json" | head -n 1)
  if [ -n "$cur" ] && older "$v" "$cur"; then exit 0; fi
fi
case "$OS" in
  Windows_NT) target=windows-x64; pack=zip; exe=perch_host.exe ;;
  *)
    case "$(uname -s)-$(uname -m)" in
      Darwin-arm64) target=macos-arm64; pack=tar.gz; exe=perch_host ;;
      *) exit 0 ;;
    esac ;;
esac
mkdir -p "$d/releases" || exit 0
lock="$d/releases/.lock"
# One setup at a time. The lock holds the setup's process id: a lock whose process is gone
# was left by a setup that was killed; one without an id (just taken) counts for 30 minutes.
if ! mkdir "$lock" 2>/dev/null; then
  pid=$(cat "$lock/pid" 2>/dev/null)
  if [ -n "$pid" ]; then
    kill -0 "$pid" 2>/dev/null && exit 0
  else
    [ -n "$(find "$lock" -maxdepth 0 -mmin +30 2>/dev/null)" ] || exit 0
  fi
  rm -rf "$lock"
  mkdir "$lock" 2>/dev/null || exit 0
fi
trap 'rm -rf "$lock"' EXIT
echo $$ >"$lock/pid"
{
  # The repository from plugin.json ("https://github.com/<owner>/<repo>"), so a fork changes it in one place.
  from=$(sed -n 's#.*"repository" *: *"https://github.com/\([^"]*\)".*#\1#p' "$here/../.claude-plugin/plugin.json" | head -n 1)
  from="${from%.git}"
  repo="${PERCH_RELEASE_REPO:-${from:-BugCrush/perch-app}}"
  echo "$(date) Perch $v for $target from $repo"
  base="${PERCH_RELEASE_URL:-https://github.com/$repo/releases/download}"
  asset="perch-host-$v-$target.$pack"
  tmp="$d/releases/.download-$v"
  rm -rf "$tmp"
  mkdir -p "$tmp"
  # curl and tar run inside the folders with plain names: Git Bash's curl and Windows'
  # tar.exe open a path named on their command line in the ANSI code page, so a state folder
  # under an account name in Cyrillic or Chinese letters failed; a working folder carries over.
  if (cd "$tmp" && curl -fsSL --retry 2 -o "$asset" "$base/v$v/$asset" &&
    curl -fsSL --retry 2 -o SHA256SUMS.txt "$base/v$v/SHA256SUMS.txt"); then
    :
  elif command -v gh >/dev/null 2>&1 &&
    gh release download "v$v" --repo "$repo" -p "$asset" -p SHA256SUMS.txt -D "$tmp" --clobber; then
    :
  else
    echo "Could not download $asset from $base (a private repository needs gh signed in)."
    exit 1
  fi
  want=$(grep " \*\{0,1\}$asset\$" "$tmp/SHA256SUMS.txt" | cut -d' ' -f1)
  # From stdin: with a file name, GNU sha256sum escapes a Windows path's backslashes.
  if command -v sha256sum >/dev/null 2>&1; then
    got=$(sha256sum <"$tmp/$asset" | cut -d' ' -f1)
  else
    got=$(shasum -a 256 <"$tmp/$asset" | cut -d' ' -f1)
  fi
  if [ -z "$want" ] || [ "$want" != "$got" ]; then
    echo "The SHA-256 of $asset does not match SHA256SUMS.txt: nothing installed."
    exit 1
  fi
  out="$d/releases/$v"
  rm -rf "$out.new"
  mkdir -p "$out.new"
  if [ "$pack" = zip ]; then
    # Windows' own tar (bsdtar) unpacks zip files; Git Bash's does not.
    (cd "$out.new" && "${SYSTEMROOT:-C:/Windows}/System32/tar.exe" -xf "../.download-$v/$asset")
  else
    (cd "$out.new" && tar -xzf "../.download-$v/$asset")
  fi || { echo "Could not unpack $asset."; rm -rf "$out.new"; exit 1; }
  # Swap the folders. One whose host runs cannot be moved on Windows: it then stays as it
  # is (the same version, checked when it was installed) and setup runs from it; it is
  # never half deleted.
  if [ -d "$out" ]; then
    rm -rf "$out.old"
    if ! mv "$out" "$out.old" 2>/dev/null; then
      rm -rf "$out.new" "$tmp"
      if [ ! -f "$out/$exe" ]; then
        echo "Could not replace $out (in use?) and it holds no host: nothing installed."
        exit 1
      fi
      echo "Perch $v runs from $out (in use): keeping that copy."
    fi
  fi
  if [ -d "$out.new" ]; then
    if ! mv "$out.new" "$out"; then
      [ -d "$out.old" ] && mv "$out.old" "$out"
      rm -rf "$out.new"
      echo "Could not move the new build into $out: nothing installed."
      exit 1
    fi
    rm -rf "$out.old" "$tmp"
    echo "Unpacked into $out (SHA-256 $got)."
  fi
  if [ -n "$PERCH_SETUP_DRY" ]; then
    echo "Dry run: would run $out/$exe setup"
  else
    "$out/$exe" setup
  fi
} >>"$d/setup.log" 2>&1
