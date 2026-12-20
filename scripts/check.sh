#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "==> Validating JSON files"
node -e '
const fs = require("node:fs");
const files = [
  "cli/package.json",
  "site/package.json",
  "sage/Assets.xcassets/Contents.json",
  "sage/Assets.xcassets/AccentColor.colorset/Contents.json",
  "sage/Assets.xcassets/AppIcon.appiconset/Contents.json",
];
for (const file of files) {
  JSON.parse(fs.readFileSync(file, "utf8"));
}
console.log(`JSON OK (${files.length} files)`);
'

echo "==> Checking JS syntax"
while IFS= read -r jsfile; do
  node --check "$jsfile"
done < <(find cli/bin cli/src -name '*.js' | sort)
echo "JS syntax OK"

echo "==> Checking version sync & Xcode project invariants"
PKG_VER="$(node -p "require('./cli/package.json').version")"
PBX="sage.xcodeproj/project.pbxproj"
grep -q 'objectVersion = 77;' "$PBX" || { echo "FAIL: objectVersion must stay 77 in $PBX" >&2; exit 1; }
grep -q 'preferredProjectObjectVersion = 77;' "$PBX" || { echo "FAIL: preferredProjectObjectVersion must stay 77 in $PBX" >&2; exit 1; }
if grep -q 'DEVELOPMENT_TEAM =' "$PBX"; then
  echo "FAIL: hardcoded DEVELOPMENT_TEAM found in $PBX" >&2
  exit 1
fi
while IFS= read -r ver; do
  if [ "$ver" != "$PKG_VER" ]; then
    echo "FAIL: MARKETING_VERSION ($ver) != cli/package.json ($PKG_VER)" >&2
    exit 1
  fi
done < <(sed -n 's/.*MARKETING_VERSION = \([^;]*\);/\1/p' "$PBX")
echo "Version sync ($PKG_VER) & pbxproj invariants OK"

echo "==> Checking static safety invariants"
node -e '
const fs = require("node:fs");
const path = require("node:path");
function walk(dir) {
  let out = [];
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) out = out.concat(walk(full));
    else if (/\.(js|swift)$/.test(entry.name)) out.push(full);
  }
  return out;
}
for (const file of [...walk("cli/src"), ...walk("sage")]) {
  const lines = fs.readFileSync(file, "utf8").split("\n");
  lines.forEach((line, idx) => {
    if (/sqlite3/.test(line)) {
      const windowText = lines.slice(idx, idx + 3).join(" ");
      if (!windowText.includes("-readonly")) {
        console.error(`FAIL: ${file}:${idx + 1} invokes sqlite3 without -readonly`);
        process.exit(1);
      }
    }
    if (file.endsWith(".swift") && /URLComponents\s*\(\s*string:.*!/.test(line)) {
      console.error(`FAIL: ${file}:${idx + 1} force-unwraps URLComponents(string:)!`);
      process.exit(1);
    }
  });
}
console.log("Static safety invariants OK");
'

echo "==> Running CLI unit tests"
bun test cli/test/

echo "==> Testing CLI flag guards & simulated Homebrew libexec layout"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

# Simulated Homebrew Formula layout: libexec/bin/sage.js + libexec/skills/sage/SKILL.md
mkdir -p "$TMP_ROOT/libexec/skills" "$TMP_ROOT/home"
cp -R cli/bin cli/src cli/package.json "$TMP_ROOT/libexec/"
cp -R skills/sage "$TMP_ROOT/libexec/skills/"
HOME="$TMP_ROOT/home" node "$TMP_ROOT/libexec/bin/sage.js" skill install </dev/null
test -f "$TMP_ROOT/home/.agents/skills/sage/SKILL.md" || { echo "FAIL: Homebrew layout skill install failed" >&2; exit 1; }

# Non-interactive flag validation guards
if HOME="$TMP_ROOT/home" node cli/bin/sage.js cycle --set-reset-day </dev/null >/dev/null 2>&1; then
  echo "FAIL: valueless --set-reset-day should fail" >&2
  exit 1
fi
if HOME="$TMP_ROOT/home" node cli/bin/sage.js add openai --key --admin-key sk-test </dev/null >/dev/null 2>&1; then
  echo "FAIL: valueless --key should fail" >&2
  exit 1
fi
HOME="$TMP_ROOT/home" node cli/bin/sage.js add openai --admin-key sk-admin-fake </dev/null >/dev/null || true
node -e "const c = JSON.parse(require('node:fs').readFileSync('$TMP_ROOT/home/.sage/config.json','utf8')); if (c.providers.openai?.adminKey !== 'sk-admin-fake') process.exit(1);"
HOME="$TMP_ROOT/home" node cli/bin/sage.js --json </dev/null | node -e "JSON.parse(require('node:fs').readFileSync(0,'utf8'))"
echo "CLI packaging & flag checks OK"

if [ "$(uname -s)" = "Darwin" ]; then
  echo "==> Running Swift unit tests (warnings as errors)"
  SWIFT_BIN="$TMP_ROOT/sage-swift-tests"
  swiftc -default-isolation MainActor -warnings-as-errors -parse-as-library \
    sage/Models.swift sage/Cycle.swift sage/Runtime.swift sage/GoogleAuth.swift \
    sage/Providers.swift sage/SubscriptionHelpers.swift sage/ClaudeSubscription.swift \
    sage/KimiSubscription.swift sage/Subscriptions.swift sage/SageStore.swift \
    scripts/test-swift.swift -o "$SWIFT_BIN"
  "$SWIFT_BIN"

  if [ "${SKIP_XCODEBUILD:-0}" != "1" ]; then
    echo "==> Building macOS app"
    xcodebuild -project sage.xcodeproj -scheme sage -destination 'platform=macOS' -derivedDataPath build build >/dev/null
    echo "xcodebuild OK"
  fi
fi

echo "All checks passed."
