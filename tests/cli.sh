#!/bin/bash
# Exercise the CLI with local fixtures. Never invoke the system defaults or killall.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
work="$(mktemp -d "$PWD/app/build/cli.XXXXXX")"
trap 'rm -rf "$work"' EXIT
export HOME="$work" TMPDIR="$work" MACFEEL_HOME="$work/preferences" MACFEEL_LANG=en
export PATH="$work:$PATH"
cat > "$work/defaults" <<'MOCK'
#!/bin/bash
case "$1" in
  export)
    [ "$2" != "${FAIL_EXPORT:-}" ] || exit 1
    cp "$HOME/fixture" "$3" ;;
  read) [ "$3" = KeyRepeat ] && echo 1 ;;
  write|delete)
    echo "$*" >> "$HOME/commands"
    [ "$3" != "${FAIL_KEY:-}" ] || exit 1 ;;
  *) exit 2 ;;
esac
MOCK
printf '#!/bin/bash\necho 20270101T000000Z\n' > "$work/date"
printf '#!/bin/bash\necho "restart $*" >> "$HOME/commands"\n' > "$work/killall"
chmod +x "$work"/{defaults,killall,date}
test "$(command -v defaults)" = "$work/defaults"
test "$(command -v killall)" = "$work/killall"
python3 -c 'import plistlib,sys; plistlib.dump({"KeyRepeat":7},sys.stdout.buffer)' > "$work/fixture"

expect_failure() {
  if "$@" > "$work/log" 2>&1; then echo "Unexpected success: $*"; exit 1; fi
}

# Missing exports cannot authorize deletion or a new write.
mkdir "$work/empty"
expect_failure bin/macfeel restore "$work/empty"
test ! -e "$work/commands"
export FAIL_EXPORT=com.apple.finder
expect_failure bin/macfeel set kbd.repeat
expect_failure bin/macfeel apply light
expect_failure bin/macfeel speed 1
test ! -e "$work/commands"
unset FAIL_EXPORT
mv "$work/fixture" "$work/good"
printf 'broken' > "$work/fixture"
expect_failure bin/macfeel set kbd.repeat
python3 -c 'import plistlib,sys; plistlib.dump({"KeyRepeat":[7]},sys.stdout.buffer)' > "$work/fixture"
expect_failure bin/macfeel set kbd.repeat
test ! -e "$work/commands"
mv "$work/good" "$work/fixture"

# Single-row operations must both snapshot, even in the same second.
ln -s "$PWD/bin/macfeel" "$work/macfeel"
macfeel set kbd.repeat
first="$(cat "$MACFEEL_HOME/last-snapshot")"
macfeel set kbd.repeat --unset
test "$first" != "$(cat "$MACFEEL_HOME/last-snapshot")"
test -s "$first/NSGlobalDomain.plist"
: > "$work/commands"
macfeel restore > "$work/log"
grep -q "^write -g KeyRepeat -int 7$" "$work/commands"
grep -q "^delete -g InitialKeyRepeat$" "$work/commands"
grep -Fq "$first" "$work/log"

# Corrupt later domains are detected before touching any key.
: > "$work/commands"
echo broken > "$first/com.apple.finder.plist"
expect_failure macfeel restore
test ! -s "$work/commands"
cp "$work/fixture" "$first/com.apple.finder.plist"
export FAIL_KEY=KeyRepeat
expect_failure macfeel restore
if grep -q '^restart ' "$work/commands"; then exit 1; fi
expect_failure macfeel set kbd.repeat --unset
unset FAIL_KEY

# Reads from the mock stay unchanged after successful writes.
expect_failure macfeel apply light
grep -q 'changed 0' "$work/log"
expect_failure macfeel speed 2
grep -q 'changed 1' "$work/log"
if grep -q '^restart ' "$work/commands"; then exit 1; fi
echo 'CLI snapshot and restore tests passed'
