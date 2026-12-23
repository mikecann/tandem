#!/usr/bin/env bash
# Exercise installation in a disposable folder, without building or opening the app.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
BIN="$SCRATCH/bin with spaces"
# The skill goes under HOME; keep it out of the real one.
export HOME="$SCRATCH/home dir"

bash "$SCRIPT_DIR/install.sh" "$BIN"
[[ -L "$BIN/tandem" && "$(readlink "$BIN/tandem")" == "$SCRIPT_DIR/tandem" ]]
bash "$SCRIPT_DIR/install.sh" "$BIN"

# The agent skill is linked where Claude Code and Codex look.
for dir in "$HOME/.claude/skills" "$HOME/.agents/skills"; do
  [[ -L "$dir/tandem" && "$(readlink "$dir/tandem")" == "$SCRIPT_DIR/skills/tandem" ]]
done
[[ -f "$HOME/.claude/skills/tandem/SKILL.md" ]]
# Someone's own skill called tandem is left alone, and that's not an error.
rm "$HOME/.agents/skills/tandem"
mkdir "$HOME/.agents/skills/tandem"
bash "$SCRIPT_DIR/install.sh" "$BIN" 2>/dev/null
[[ -d "$HOME/.agents/skills/tandem" && ! -L "$HOME/.agents/skills/tandem" ]]
# TANDEM_SKILL_DIRS chooses the folders, or skips the skill when empty.
TANDEM_SKILL_DIRS="$SCRATCH/elsewhere" bash "$SCRIPT_DIR/install.sh" "$BIN" >/dev/null
[[ -L "$SCRATCH/elsewhere/tandem" ]]
rm "$HOME/.claude/skills/tandem"
TANDEM_SKILL_DIRS="" bash "$SCRIPT_DIR/install.sh" "$BIN" >/dev/null
[[ ! -e "$HOME/.claude/skills/tandem" ]]

# Moving from an older clone should replace its dangling symlink.
ln -sfn "$SCRATCH/old-clone/tandem" "$BIN/tandem"
bash "$SCRIPT_DIR/install.sh" "$BIN"
[[ "$(readlink "$BIN/tandem")" == "$SCRIPT_DIR/tandem" ]]

# Invoke the installed link with a fake app bundle to check path resolution
# and argument forwarding, without triggering setup or touching the real app.
APP="$SCRATCH/app with spaces/Tandem.app"
mkdir -p "$APP/Contents/MacOS"
cat > "$APP/Contents/MacOS/tandem" <<'CLI'
#!/usr/bin/env bash
printf '%s\n' "$@"
CLI
chmod +x "$APP/Contents/MacOS/tandem"
[[ "$(TANDEM_APP_DIR="$APP" "$BIN/tandem" 'two words' --json)" == $'two words\n--json' ]]

# `tandem url` adds this Mac's key to a tandem:// link and opens it in
# the background. A fake `open` shows what it would have opened.
FAKE_BIN="$SCRATCH/fake-bin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/open" <<'OPEN'
#!/usr/bin/env bash
printf '%s\n' "$@"
OPEN
chmod +x "$FAKE_BIN/open"
if PATH="$FAKE_BIN:$PATH" "$BIN/tandem" url 'debug?out=/tmp/tree.txt' 2>/dev/null; then
  echo "FAIL: tandem url sent a link without a key" >&2
  exit 1
fi
KEY=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
mkdir -p "$HOME/Library/Application Support/Tandem"
printf '%s' "$KEY" > "$HOME/Library/Application Support/Tandem/url-key"
# A bare [[ ]] doesn't stop macOS's bash 3.2 under `set -e`, so these
# checks say what went wrong and exit themselves. The link goes to the
# selected app (here the fake one), never whichever app claims the scheme.
opens() {
  local got want
  got="$(PATH="$FAKE_BIN:$PATH" TANDEM_APP_DIR="$APP" "$BIN/tandem" url "$1")"
  want="$(printf '%s\n' -g -a "$APP" "$2")"
  if [[ "$got" != "$want" ]]; then
    echo "FAIL: tandem url '$1' opened '$got', not '$want'" >&2
    exit 1
  fi
}
opens 'screenshot?out=/tmp/a b.png' "tandem://screenshot?out=/tmp/a b.png&key=$KEY"
opens 'command' "tandem://command?key=$KEY"
opens 'tandem-dev://seek?t=3' "tandem-dev://seek?t=3&key=$KEY"
# The key goes before a #fragment, in the query where the app reads it.
opens 'seek?t=3#here' "tandem://seek?t=3&key=$KEY#here"
# A link that isn't Tandem's never gets the key.
for link in 'https://example.com/?' 'file:///tmp/a' 'tandemx://seek?t=3'; do
  if OUT="$(PATH="$FAKE_BIN:$PATH" "$BIN/tandem" url "$link" 2>/dev/null)" || [[ -n "$OUT" ]]; then
    echo "FAIL: tandem url sent the key to $link" >&2
    exit 1
  fi
done

# `tandem app` with a folder opens every project in it, and says so when
# there's none.
VIDEO="$SCRATCH/a video"
mkdir -p "$VIDEO"
if PATH="$FAKE_BIN:$PATH" TANDEM_APP_DIR="$APP" "$BIN/tandem" app "$VIDEO" 2>/dev/null; then
  echo "FAIL: tandem app opened a folder with no project in it" >&2
  exit 1
fi
touch "$VIDEO/Long cut.tandem" "$VIDEO/Short.tandem"
GOT="$(cd "$VIDEO" && PATH="$FAKE_BIN:$PATH" TANDEM_APP_DIR="$APP" "$BIN/tandem" app .)"
if [[ "$GOT" != "$(printf '%s\n' -a "$APP" './Long cut.tandem' ./Short.tandem)" ]]; then
  echo "FAIL: tandem app . opened '$GOT'" >&2
  exit 1
fi

# `tandem quit-app` runs kill.sh for the selected app. The fake app above
# isn't running, so there's nothing to stop (and Mike's real app is never
# matched: kill.sh only looks under TANDEM_APP_DIR).
QUIT="$(TANDEM_APP_DIR="$APP" "$BIN/tandem" quit-app)"
if [[ "$QUIT" != "No running Tandem instance found." ]]; then
  echo "FAIL: tandem quit-app said '$QUIT'" >&2
  exit 1
fi

if TANDEM_APP_DIR="$APP" "$BIN/tandem" quit-app --help 2>/dev/null; then
  echo "FAIL: tandem quit-app --help quit the app instead of saying how to use it" >&2
  exit 1
fi

# While an install swaps the app in, the launcher waits for it instead of
# starting a build of its own. A copy of it with a fake setup shows which.
LAUNCHER="$SCRATCH/launcher"
mkdir -p "$LAUNCHER"
cp "$SCRIPT_DIR/tandem" "$LAUNCHER/tandem"
cat > "$LAUNCHER/setup_mac.sh" <<'SETUP'
#!/usr/bin/env bash
touch "$(dirname "$0")/setup-ran"
exit 1
SETUP
SWAPPING="$SCRATCH/swapping/Tandem.app"
( sleep 1; mkdir -p "$SWAPPING/Contents/MacOS"; cp "$APP/Contents/MacOS/tandem" "$SWAPPING/Contents/MacOS/tandem" ) &
[[ "$(TANDEM_APP_DIR="$SWAPPING" bash "$LAUNCHER/tandem" waited)" == "waited" ]]
wait
[[ ! -e "$LAUNCHER/setup-ran" ]]

# A regular executable or directory with the same name belongs to the user.
rm "$BIN/tandem"
printf 'keep me\n' > "$BIN/tandem"
if bash "$SCRIPT_DIR/install.sh" "$BIN"; then
  echo "FAIL: installer overwrote a regular file" >&2
  exit 1
fi
[[ "$(cat "$BIN/tandem")" == "keep me" ]]
rm "$BIN/tandem"
mkdir "$BIN/tandem"
if bash "$SCRIPT_DIR/install.sh" "$BIN"; then
  echo "FAIL: installer replaced a directory" >&2
  exit 1
fi
[[ -d "$BIN/tandem" && ! -L "$BIN/tandem/tandem" ]]

bash "$SCRIPT_DIR/install.sh" --help
if bash "$SCRIPT_DIR/install.sh" --unknown; then
  echo "FAIL: installer accepted an unknown option" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/install.sh" "$BIN" extra; then
  echo "FAIL: installer accepted extra arguments" >&2
  exit 1
fi
echo "Installer tests passed."
