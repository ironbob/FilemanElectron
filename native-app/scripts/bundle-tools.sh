#!/usr/bin/env bash
# Bundle third-party CLI tools + dylibs into a macOS .app, rewrite every
# non-system dependency to @rpath, then ad-hoc sign inside-out with Hardened
# Runtime. No Python/Homebrew dependency beyond the input binaries themselves.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

APP=""
ENTITLEMENTS=""
IDENTITY="-"
USE_DEFAULTS=1
TOOL_ARGS=()
DYLIB_ARGS=()

usage() {
  cat <<'EOF'
Usage: bundle-tools.sh --app <File.app> [options]

Options:
  --app <path>            Target .app bundle (required)
  --tool <path>           Extra helper executable to copy to Contents/Helpers
  --dylib <path>          Extra dylib to copy to Contents/Frameworks (recursive deps followed)
  --entitlements <plist>  Entitlements applied when signing the main executable/app/helpers
  --identity <name>       codesign identity (default "-", ad-hoc; use "Developer ID Application: ..." for release)
  --checklist             Print the Hardened Runtime signing checklist and exit
  --no-defaults           Do not auto-add repo tools (adb/hdc/7zz/ffmpeg/idevice_id/libsmb2)
  -h, --help              Show this help
EOF
}

print_checklist() {
  cat <<'EOF'
Hardened Runtime signing checklist (inside-out):
1. Build the .app with ENABLE_HARDENED_RUNTIME=YES (Xcode: Sign to Run Locally for POC).
2. Copy helper tools to Contents/Helpers; copy all non-system dylibs to Contents/Frameworks.
3. Rewrite every non-system dependency and dylib id to @rpath/<basename>.
4. Add LC_RPATH @executable_path/../Frameworks to app + helper executables; @loader_path to dylibs.
5. Verify no absolute Homebrew/user paths remain (otool -L for every Mach-O).
6. Sign inside-out: Frameworks dylibs -> Helpers -> main executable -> .app bundle.
   Always pass --options runtime. Ad-hoc signing of nested third-party dylibs needs
   com.apple.security.cs.disable-library-validation (POC entitlement file).
   For distribution, use `--identity "Developer ID Application: ..."` so every nested
   item shares the same Team ID, then notarize with notarytool and staple.
7. Verify with `codesign --verify --deep --strict --verbose=2 App.app` and
   `codesign -dv --verbose=4 App.app` (flags must include runtime).
8. Run every helper and the app with `env -i PATH=/usr/bin:/bin HOME=/tmp` to prove no user PATH dependency.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) APP="$2"; shift 2 ;;
    --tool) TOOL_ARGS+=("$2"); shift 2 ;;
    --dylib) DYLIB_ARGS+=("$2"); shift 2 ;;
    --entitlements) ENTITLEMENTS="$2"; shift 2 ;;
    --identity) IDENTITY="$2"; shift 2 ;;
    --checklist) print_checklist; exit 0 ;;
    --no-defaults) USE_DEFAULTS=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$APP" || ! -d "$APP/Contents" ]]; then
  echo "error: --app must point to a built .app bundle" >&2
  usage >&2
  exit 2
fi
APP="$(cd "$APP" && pwd)"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
FRAMEWORKS="$CONTENTS/Frameworks"
HELPERS="$CONTENTS/Helpers"
mkdir -p "$FRAMEWORKS" "$HELPERS"

DEFAULT_TOOLS=(
  "$REPO_ROOT/build/tools/adb"
  "$REPO_ROOT/build/tools/hdc/hdc"
  "$REPO_ROOT/build/tools/7zz/7zz"
  "$(command -v ffmpeg 2>/dev/null || true)"
  "$(command -v idevice_id 2>/dev/null || true)"
)
DEFAULT_DYLIBS=(
  "$REPO_ROOT/build/tools/hdc/libusb_shared.dylib"
  "$REPO_ROOT/native-app/core/vendor/libsmb2/lib/libsmb2.dylib"
)

if [[ "$USE_DEFAULTS" -eq 1 ]]; then
  for t in "${DEFAULT_TOOLS[@]}"; do
    [[ -n "$t" && -f "$t" ]] && TOOL_ARGS+=("$t")
  done
  for d in "${DEFAULT_DYLIBS[@]}"; do
    [[ -n "$d" && -f "$d" ]] && DYLIB_ARGS+=("$d")
  done
fi

TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT
QUEUE=()
QUEUED="$TMPD/queued"
DONE="$TMPD/done"
: > "$QUEUED"
: > "$DONE"

queue_add() {
  local f="$1"
  [[ -f "$f" ]] || return 0
  if grep -Fqx "$f" "$QUEUED" 2>/dev/null; then return 0; fi
  echo "$f" >> "$QUEUED"
  QUEUE+=("$f")
}

deps_of() {
  otool -L "$1" | awk '/^[ \t]/ {print $1}' | sort -u
}

rpaths_of() {
  otool -l "$1" | awk '/cmd LC_RPATH/{found=1; next} found && /path /{print $2; found=0}'
}

is_system_path() {
  case "$1" in
    /usr/lib/*|/System/*|/Library/Apple/*) return 0 ;;
    *) return 1 ;;
  esac
}

install_name_id() {
  otool -D "$1" 2>/dev/null | awk '/^[^ ].*:$/ {next} /^[^ ]/ {print $1; exit}'
}

int_tool() {
  local out
  if ! out="$(install_name_tool "$@" 2>&1)"; then
    printf '%s\n' "$out" >&2
    return 1
  fi
}

# Main executable: derive from Info.plist when possible.
EXEC_NAME=""
if [[ -f "$CONTENTS/Info.plist" ]]; then
  EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$CONTENTS/Info.plist" 2>/dev/null || true)"
fi
if [[ -z "$EXEC_NAME" ]]; then
  EXEC_NAME="$(find "$MACOS" -maxdepth 1 -type f -perm -111 | head -n 1 | xargs -I{} basename {})"
fi
APP_EXEC="$MACOS/$EXEC_NAME"
if [[ ! -f "$APP_EXEC" ]]; then
  echo "error: main executable not found: $APP_EXEC" >&2
  exit 2
fi
queue_add "$APP_EXEC"

for tool in "${TOOL_ARGS[@]}"; do
  [[ -f "$tool" ]] || { echo "error: tool missing: $tool" >&2; exit 2; }
  dest="$HELPERS/$(basename "$tool")"
  cp -f "$tool" "$dest"
  chmod +x "$dest"
  queue_add "$dest"
done

for dylib in "${DYLIB_ARGS[@]}"; do
  [[ -f "$dylib" ]] || { echo "error: dylib missing: $dylib" >&2; exit 2; }
  id="$(install_name_id "$dylib" || true)"
  name="$id"
  [[ -n "$name" ]] && name="${name##*/}" || name="$(basename "$dylib")"
  dest="$FRAMEWORKS/$name"
  if [[ "$(realpath "$dylib")" != "$(realpath "$dest" 2>/dev/null || echo "")" ]]; then
    cp -fL "$dylib" "$dest"
  fi
  chmod u+w "$dest"
  queue_add "$dest"
done

# Recursively collect and copy non-system dylib dependencies.
idx=0
while [[ $idx -lt ${#QUEUE[@]} ]]; do
  current="${QUEUE[$idx]}"
  idx=$((idx + 1))
  echo "$current" >> "$DONE"
  while IFS= read -r dep; do
    [[ -z "$dep" ]] && continue
    if is_system_path "$dep"; then continue; fi
    base="${dep##*/}"
    src=""
    case "$dep" in
      @rpath/*)
        if [[ -f "$FRAMEWORKS/$base" ]]; then
          src="$FRAMEWORKS/$base"
        elif [[ -f "$(dirname "$current")/$base" ]]; then
          src="$(dirname "$current")/$base"
        fi
        ;;
      @loader_path/*)
        src="$(dirname "$current")/${dep#@loader_path/}"
        ;;
      @executable_path/*)
        src="$(dirname "$current")/${dep#@executable_path/}"
        ;;
      /*)
        src="$dep"
        ;;
      *)
        src="$(dirname "$current")/$dep"
        ;;
    esac
    if [[ -z "$src" || ! -f "$src" ]]; then
      echo "error: cannot resolve dependency '$dep' of $current" >&2
      exit 1
    fi
    dest="$FRAMEWORKS/$base"
    if [[ "$(realpath "$src")" != "$(realpath "$dest" 2>/dev/null || echo "")" ]]; then
      cp -fL "$src" "$dest"
      chmod u+w "$dest"
    fi
    queue_add "$dest"
  done < <(deps_of "$current")
done

# Rewrite all non-system deps / dylib ids / rpaths to bundle-relative values.
rewrite_file() {
  local file="$1"
  local dep base
  while IFS= read -r dep; do
    [[ -z "$dep" ]] && continue
    if is_system_path "$dep"; then continue; fi
    base="${dep##*/}"
    if [[ "$dep" != "@rpath/$base" ]]; then
      int_tool -change "$dep" "@rpath/$base" "$file"
    fi
  done < <(deps_of "$file")

  if [[ "$file" == "$FRAMEWORKS/"* ]]; then
    int_tool -id "@rpath/$(basename "$file")" "$file"
  fi

  local rp
  while IFS= read -r rp; do
    [[ -z "$rp" ]] && continue
    if is_system_path "$rp"; then continue; fi
    case "$rp" in
      @executable_path/*|@loader_path/*) ;;
      *) int_tool -delete_rpath "$rp" "$file" || true ;;
    esac
  done < <(rpaths_of "$file")

  local want="@executable_path/../Frameworks"
  if [[ "$file" == "$FRAMEWORKS/"* ]]; then
    want="@loader_path"
  fi
  if ! rpaths_of "$file" | grep -Fqx "$want"; then
    int_tool -add_rpath "$want" "$file"
  fi
}

rewrite_file "$APP_EXEC"
for f in "$FRAMEWORKS"/*.dylib; do
  [[ -f "$f" ]] || continue
  rewrite_file "$f"
done
for f in "$HELPERS"/*; do
  [[ -f "$f" ]] || continue
  if file "$f" | grep -q "Mach-O"; then
    rewrite_file "$f"
  fi
done

# Fail if any non-system absolute dependency survived.
for f in "$APP_EXEC" "$FRAMEWORKS"/*.dylib "$HELPERS"/*; do
  [[ -f "$f" ]] || continue
  file "$f" | grep -q "Mach-O" || continue
  while IFS= read -r dep; do
    [[ -z "$dep" ]] && continue
    if is_system_path "$dep"; then continue; fi
    case "$dep" in
      @rpath/*|@loader_path/*|@executable_path/*) ;;
      *) echo "error: non-relocatable dependency remains in $f: $dep" >&2; exit 1 ;;
    esac
  done < <(deps_of "$f")
done

sign_macho() {
  local file="$1"
  local ent=""
  if [[ -n "$ENTITLEMENTS" ]]; then
    case "$file" in
      "$FRAMEWORKS"/*) ;;
      *) ent="$ENTITLEMENTS" ;;
    esac
  fi
  local args=(--force --sign "$IDENTITY" --options runtime)
  if [[ "$IDENTITY" == "-" ]]; then
    args+=(--timestamp=none)
  else
    args+=(--timestamp)
  fi
  if [[ -n "$ent" ]]; then
    args+=(--entitlements "$ent")
  fi
  codesign "${args[@]}" "$file" >/dev/null
}

# Inside-out signing: dylibs -> helpers -> main executable -> app bundle.
for f in "$FRAMEWORKS"/*.dylib; do
  [[ -f "$f" ]] && sign_macho "$f"
done
for f in "$HELPERS"/*; do
  [[ -f "$f" ]] && file "$f" | grep -q "Mach-O" && sign_macho "$f"
done
sign_macho "$APP_EXEC"
sign_macho "$APP"

codesign --verify --deep --strict --verbose=2 "$APP"
echo "BUNDLE_TOOLS_OK app=$APP tools=$(find "$HELPERS" -maxdepth 1 -type f | wc -l | tr -d ' ') dylibs=$(find "$FRAMEWORKS" -maxdepth 1 -name '*.dylib' | wc -l | tr -d ' ')"
