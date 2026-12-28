#!/bin/bash
set -euo pipefail

# Verify two-way auto-update compatibility before publishing a release:
#   1. Incoming (old users -> this release):
#      - Manifest schema, channel/tag/asset naming (compatible with tag-first checks),
#        SHA-256 match, Ed25519 signature verified with the PREVIOUS release's public key,
#        strict version/build bump, clean tar extraction, root Glidify.app bundle,
#        Info.plist bundle id/version/build/min macOS, arm64 binary, and codesign --strict.
#   2. Outgoing (this release -> future releases):
#      - AppUpdater.swift still points at the right repo, manifest name, HTTPS GitHub hosts,
#        canonical 5-field signature payload, and valid rollback swap helper (checked with sh -n).
#      - Embedded Ed25519 public key is valid, matches previous release (unless --allow-key-rotation),
#        matches the signing key (if available), and accepts a simulated next release while
#        rejecting tampered payloads, downgrades, HTTP/lookalike download hosts.
#
# Usage:
#   ./scripts/verify-update-compat.sh                          # full check on build/release
#   ./scripts/verify-update-compat.sh --source-only            # fast pre-build check
#   ./scripts/verify-update-compat.sh --tag v2.1.2 --channel stable
#   ./scripts/verify-update-compat.sh --offline --allow-same-version

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PBXPROJ="$REPO_DIR/Glidify.xcodeproj/project.pbxproj"
UPDATER_PATH="Glidify/Updater/AppUpdater.swift"
UPDATER_FILE="$REPO_DIR/$UPDATER_PATH"

RELEASE_DIR="$REPO_DIR/build/release"
EXPECTED_TAG=""
EXPECTED_CHANNEL=""
PREV_REF=""
PREV_PUBKEY=""
SOURCE_ONLY=false
OFFLINE=false
ALLOW_SAME_VERSION=false
ALLOW_KEY_ROTATION=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --release-dir)
            RELEASE_DIR="$2"
            shift
            ;;
        --tag)
            EXPECTED_TAG="$2"
            shift
            ;;
        --channel)
            EXPECTED_CHANNEL="$2"
            shift
            ;;
        --prev-ref)
            PREV_REF="$2"
            shift
            ;;
        --prev-pubkey)
            PREV_PUBKEY="$2"
            shift
            ;;
        --source-only)
            SOURCE_ONLY=true
            ;;
        --offline)
            OFFLINE=true
            ;;
        --allow-same-version)
            ALLOW_SAME_VERSION=true
            ;;
        --allow-key-rotation)
            ALLOW_KEY_ROTATION=true
            ;;
        -h|--help)
            sed -n '4,22p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
    shift
done

ERRORS=0
WARNINGS=0

pass() { printf "  [OK]   %s\n" "$1"; }
warn() { printf "  [WARN] %s\n" "$1"; WARNINGS=$((WARNINGS + 1)); }
fail() { printf "  [FAIL] %s\n" "$1" >&2; ERRORS=$((ERRORS + 1)); }

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/glidify-compat.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

extract_swift_const() {
    local file="$1"
    local name="$2"
    python3 - "$file" "$name" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
name = re.escape(sys.argv[2])
m = re.search(rf'\b{name}\s*=\s*"([^"]*)"', text)
print(m.group(1) if m else "")
PY
}

extract_pbx_app_values() {
    local pbx_content_file="$1"
    python3 - "$pbx_content_file" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
blocks = re.findall(r'buildSettings\s*=\s*\{([^}]+)\};', text)
app_versions, app_builds, app_ids, all_versions, all_builds = [], [], [], [], []
for b in blocks:
    bid = re.search(r'PRODUCT_BUNDLE_IDENTIFIER\s*=\s*([^;]+);', b)
    ver = re.search(r'MARKETING_VERSION\s*=\s*([^;]+);', b)
    bld = re.search(r'CURRENT_PROJECT_VERSION\s*=\s*([^;]+);', b)
    bid_v = bid.group(1).strip().strip('"') if bid else ""
    ver_v = ver.group(1).strip().strip('"') if ver else ""
    bld_v = bld.group(1).strip().strip('"') if bld else ""
    if ver_v:
        all_versions.append(ver_v)
    if bld_v:
        all_builds.append(bld_v)
    if bid_v == "com.qupe.Glidify":
        app_ids.append(bid_v)
        if ver_v:
            app_versions.append(ver_v)
        if bld_v:
            app_builds.append(bld_v)
print("|".join([
    ",".join(sorted(set(app_versions))),
    ",".join(sorted(set(app_builds))),
    ",".join(sorted(set(app_ids))),
    ",".join(sorted(set(all_versions))),
    ",".join(sorted(set(all_builds))),
]))
PY
}

echo "== Glidify two-way update compatibility check =="

if [[ ! -f "$UPDATER_FILE" ]]; then
    fail "Missing $UPDATER_PATH"
    exit 1
fi
if [[ ! -f "$PBXPROJ" ]]; then
    fail "Missing Glidify.xcodeproj/project.pbxproj"
    exit 1
fi

# --- Resolve current source metadata ---
IFS='|' read -r APP_VERSIONS APP_BUILDS APP_IDS ALL_VERSIONS ALL_BUILDS < <(extract_pbx_app_values "$PBXPROJ")
if [[ "$APP_IDS" != "com.qupe.Glidify" ]]; then
    fail "Expected PRODUCT_BUNDLE_IDENTIFIER=com.qupe.Glidify, found: '$APP_IDS'"
else
    pass "Bundle ID in project.pbxproj is com.qupe.Glidify"
fi

if [[ "$APP_VERSIONS" == *,* || -z "$APP_VERSIONS" ]]; then
    fail "Inconsistent or missing MARKETING_VERSION for app target: '$APP_VERSIONS'"
fi
if [[ "$APP_BUILDS" == *,* || -z "$APP_BUILDS" ]]; then
    fail "Inconsistent or missing CURRENT_PROJECT_VERSION for app target: '$APP_BUILDS'"
fi
CUR_VERSION="${APP_VERSIONS%%,*}"
CUR_BUILD="${APP_BUILDS%%,*}"

if [[ "$ALL_VERSIONS" == *,* ]]; then
    warn "Some targets have different MARKETING_VERSION values: $ALL_VERSIONS"
fi
if [[ "$ALL_BUILDS" == *,* ]]; then
    warn "Some targets have different CURRENT_PROJECT_VERSION values: $ALL_BUILDS"
fi

if [[ -z "$EXPECTED_CHANNEL" ]]; then
    if [[ -n "$EXPECTED_TAG" && "$EXPECTED_TAG" == exp-* ]]; then
        EXPECTED_CHANNEL="experimental"
    elif [[ "$SOURCE_ONLY" == false && -f "$RELEASE_DIR/update-manifest.json" ]]; then
        EXPECTED_CHANNEL="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("channel","stable"))' "$RELEASE_DIR/update-manifest.json")"
    else
        EXPECTED_CHANNEL="stable"
    fi
fi

if [[ -z "$EXPECTED_TAG" ]]; then
    if [[ "$SOURCE_ONLY" == false && -f "$RELEASE_DIR/update-manifest.json" ]]; then
        EXPECTED_TAG="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("tag",""))' "$RELEASE_DIR/update-manifest.json")"
    elif [[ "$EXPECTED_CHANNEL" == "experimental" ]]; then
        EXPECTED_TAG="exp-${CUR_VERSION}-b${CUR_BUILD}"
    else
        EXPECTED_TAG="v${CUR_VERSION}"
    fi
fi

echo "Target: version=$CUR_VERSION build=$CUR_BUILD tag=$EXPECTED_TAG channel=$EXPECTED_CHANNEL"

# --- Resolve previous release git ref ---
if [[ -z "$PREV_REF" ]]; then
    PREV_TAG="$(git -C "$REPO_DIR" tag --list 'v*' --sort=-v:refname 2>/dev/null | awk -v cur="$EXPECTED_TAG" '$0 != cur { print; exit }')"
    if [[ -n "$PREV_TAG" ]]; then
        PREV_REF="$PREV_TAG"
    elif git -C "$REPO_DIR" rev-parse --verify origin/main >/dev/null 2>&1; then
        PREV_REF="origin/main"
    elif git -C "$REPO_DIR" rev-parse --verify main >/dev/null 2>&1; then
        PREV_REF="main"
    fi
fi

PREV_VERSION=""
PREV_BUILD=""
if [[ -n "$PREV_REF" ]]; then
    echo "Previous baseline ref: $PREV_REF"
    PREV_UPDATER_FILE="$WORK_DIR/prev-AppUpdater.swift"
    PREV_PBX_FILE="$WORK_DIR/prev-project.pbxproj"
    if git -C "$REPO_DIR" show "$PREV_REF:$UPDATER_PATH" > "$PREV_UPDATER_FILE" 2>/dev/null; then
        if [[ -z "$PREV_PUBKEY" ]]; then
            PREV_PUBKEY="$(extract_swift_const "$PREV_UPDATER_FILE" "ed25519PublicKeyBase64")"
        fi
    fi
    if git -C "$REPO_DIR" show "$PREV_REF:Glidify.xcodeproj/project.pbxproj" > "$PREV_PBX_FILE" 2>/dev/null; then
        IFS='|' read -r P_VERS P_BLDS _ _ _ < <(extract_pbx_app_values "$PREV_PBX_FILE")
        PREV_VERSION="${P_VERS%%,*}"
        PREV_BUILD="${P_BLDS%%,*}"
    fi
else
    warn "No previous git tag or main ref found (shallow clone?); key/version comparison uses GitHub API or flags only."
fi

# --- Check 1: Outgoing updater contract in new AppUpdater.swift ---
echo ""
echo "1) Outgoing check (new app -> future releases):"

REPO_OWNER="$(extract_swift_const "$UPDATER_FILE" "repoOwner")"
REPO_NAME="$(extract_swift_const "$UPDATER_FILE" "repoName")"
MANIFEST_NAME="$(extract_swift_const "$UPDATER_FILE" "manifestAssetName")"
NEW_PUBKEY="$(extract_swift_const "$UPDATER_FILE" "ed25519PublicKeyBase64")"

[[ "$REPO_OWNER" == "qupe" && "$REPO_NAME" == "Glidify" ]] \
    && pass "Repo endpoint is $REPO_OWNER/$REPO_NAME" \
    || fail "Repo endpoint drifted: '$REPO_OWNER/$REPO_NAME' (expected qupe/Glidify)"

[[ "$MANIFEST_NAME" == "update-manifest.json" ]] \
    && pass "Manifest asset name is update-manifest.json" \
    || fail "Manifest asset name drifted: '$MANIFEST_NAME'"

cat > "$WORK_DIR/check-updater.py" <<'PY'
import re, sys

text = open(sys.argv[1], encoding="utf-8").read()
errors = []

if 'https://api.github.com/repos/\\(repoOwner)/\\(repoName)/releases' not in text:
    errors.append("releasesAPIURL no longer targets https://api.github.com/repos/\\(repoOwner)/\\(repoName)/releases")

hosts_m = re.search(r'allowedDownloadHostSuffixes\s*=\s*\[([^\]]+)\]', text)
if not hosts_m:
    errors.append("Missing allowedDownloadHostSuffixes")
else:
    hosts = hosts_m.group(1)
    for h in ('"github.com"', '"githubusercontent.com"'):
        if h not in hosts:
            errors.append(f"allowedDownloadHostSuffixes missing {h}")

if 'Data("\\(sha256.lowercased())\\n\\(version)\\n\\(build)\\n\\(tag)\\n\\(minMacOS)".utf8)' not in text:
    errors.append("canonicalSignaturePayload format changed — existing users will reject signatures!")

if 'info["CFBundleIdentifier"] as? String) == "com.qupe.Glidify"' not in text:
    errors.append("CFBundleIdentifier verification changed in installUpdate")

if 'appendingPathComponent("Glidify.app"' not in text:
    errors.append("Expected extracted app bundle name Glidify.app changed")

if 'codesign' not in text or '"--verify", "--deep", "--strict"' not in text:
    errors.append("codesign --verify --deep --strict check missing in installUpdate")

swap_m = re.search(r'let script = """\n(.*?)\n\s*"""', text, re.S)
if not swap_m:
    errors.append("Could not extract launchSwapHelper shell script")
else:
    swap = swap_m.group(1)
    open(sys.argv[2], "w", encoding="utf-8").write(swap + "\n")
    for token in ('/bin/mv "$TARGET" "$BACKUP"', '/bin/mv "$STAGED" "$TARGET"', '/usr/bin/open -n "$TARGET"', 'kill -0 "$PID"'):
        if token not in swap:
            errors.append(f"Swap helper missing safety token: {token}")

if errors:
    for e in errors:
        print("FAIL:" + e)
    sys.exit(1)
PY
if python3 "$WORK_DIR/check-updater.py" "$UPDATER_FILE" "$WORK_DIR/swap-helper.sh"; then
        pass "AppUpdater contract, canonical payload, host allowlist, and bundle checks intact"
        if sh -n "$WORK_DIR/swap-helper.sh" 2>"$WORK_DIR/swap-err.txt"; then
            pass "Swap helper shell script passes syntax check (sh -n)"
        else
            fail "Swap helper shell syntax error: $(cat "$WORK_DIR/swap-err.txt")"
        fi
    else
        fail "AppUpdater contract check failed (see above)"
    fi

if [[ -z "$NEW_PUBKEY" ]]; then
    fail "AppUpdater.ed25519PublicKeyBase64 is empty (in-place auto-update would be disabled!)"
else
    if [[ -n "$PREV_PUBKEY" && "$NEW_PUBKEY" != "$PREV_PUBKEY" ]]; then
        if [[ "$ALLOW_KEY_ROTATION" == true ]]; then
            warn "Ed25519 public key differs from $PREV_REF (--allow-key-rotation set)"
        else
            fail "Ed25519 public key changed compared to $PREV_REF! Old users will reject this release (or new users will fail to trust future ones)."
        fi
    elif [[ -n "$PREV_PUBKEY" ]]; then
        pass "Embedded Ed25519 public key matches previous baseline ($PREV_REF)"
    else
        pass "Embedded Ed25519 public key is present"
    fi
fi

# --- Check 2: Optionally inspect latest published GitHub release ---
LATEST_GH_VERSION=""
LATEST_GH_BUILD=""
LATEST_GH_TAG=""
LATEST_GH_PUBKEY_CHECK_SIG=""
LATEST_GH_PAYLOAD=""
if [[ "$OFFLINE" == false ]]; then
    echo ""
    echo "2) Live GitHub Releases baseline:"
    GH_JSON="$WORK_DIR/gh-releases.json"
    CURL_ARGS=(-fsSL --max-time 10 -H "Accept: application/vnd.github+json")
    if [[ -n "${GH_TOKEN:-}" ]]; then
        CURL_ARGS+=(-H "Authorization: Bearer $GH_TOKEN")
    fi
    if curl "${CURL_ARGS[@]}" "https://api.github.com/repos/qupe/Glidify/releases?per_page=10" -o "$GH_JSON" 2>/dev/null; then
        cat > "$WORK_DIR/parse-gh.py" <<'PY'
import json, sys
releases = json.load(open(sys.argv[1], encoding="utf-8"))
channel, expected_tag = sys.argv[2], sys.argv[3]
tag_exists = False
best = None
for r in releases:
    if r.get("draft"):
        continue
    tag = r.get("tag_name", "")
    if tag == expected_tag:
        tag_exists = True
    if channel == "stable" and r.get("prerelease"):
        continue
    if best is None and tag != expected_tag:
        best = r
manifest_url = ""
if best:
    for a in best.get("assets", []):
        if a.get("name") == "update-manifest.json":
            manifest_url = a.get("browser_download_url", "")
            break
print("|".join([
    "1" if tag_exists else "0",
    best.get("tag_name", "") if best else "",
    manifest_url,
]))
PY
        GH_INFO="$(python3 "$WORK_DIR/parse-gh.py" "$GH_JSON" "$EXPECTED_CHANNEL" "$EXPECTED_TAG")"
        IFS='|' read -r TAG_EXISTS GH_PREV_TAG GH_PREV_MANIFEST_URL <<< "$GH_INFO"
        if [[ "$TAG_EXISTS" == "1" ]]; then
            if [[ "$ALLOW_SAME_VERSION" == true ]]; then
                warn "Tag $EXPECTED_TAG already exists on GitHub (--allow-same-version set)"
            else
                fail "Tag $EXPECTED_TAG already exists on GitHub Releases!"
            fi
        else
            pass "Tag $EXPECTED_TAG does not collide with existing GitHub releases"
        fi
        if [[ -n "$GH_PREV_MANIFEST_URL" ]]; then
            if curl -fsSL --max-time 10 "$GH_PREV_MANIFEST_URL" -o "$WORK_DIR/gh-prev-manifest.json" 2>/dev/null; then
                cat > "$WORK_DIR/parse-prev-manifest.py" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
payload = f"{m.get('sha256','').lower()}\n{m.get('version','')}\n{m.get('build',0)}\n{m.get('tag','')}\n{m.get('min_macos','')}"
print("|".join([
    str(m.get("version", "")),
    str(m.get("build", "")),
    str(m.get("tag", "")),
    str(m.get("signature", "")),
    payload.replace("\n", "\\n"),
]))
PY
                PREV_M_INFO="$(python3 "$WORK_DIR/parse-prev-manifest.py" "$WORK_DIR/gh-prev-manifest.json")"
                IFS='|' read -r LATEST_GH_VERSION LATEST_GH_BUILD LATEST_GH_TAG LATEST_GH_PUBKEY_CHECK_SIG LATEST_GH_PAYLOAD <<< "$PREV_M_INFO"
                pass "Fetched previous published manifest ($LATEST_GH_TAG: $LATEST_GH_VERSION build $LATEST_GH_BUILD)"
            else
                warn "Could not download previous published manifest from $GH_PREV_MANIFEST_URL"
            fi
        fi
    else
        warn "Could not reach GitHub Releases API (offline or rate-limited); continuing with local checks"
    fi
fi

# --- Check 3: Version / build monotonicity ---
echo ""
echo "3) Version & build monotonicity:"
check_bump() {
    local label="$1" old_v="$2" old_b="$3" new_v="$4" new_b="$5"
    [[ -z "$old_v" && -z "$old_b" ]] && return 0
    python3 - "$label" "$old_v" "${old_b:-0}" "$new_v" "${new_b:-0}" "$ALLOW_SAME_VERSION" <<'PY'
import sys
label, old_v, old_b, new_v, new_b, allow_same = sys.argv[1:]
old_b, new_b = int(old_b), int(new_b)
def nums(v):
    core = v.split("-", 1)[0]
    return [int(x) if x.isdigit() else 0 for x in core.split(".")]
def cmp_v(a, b):
    na, nb = nums(a), nums(b)
    n = max(len(na), len(nb))
    na += [0] * (n - len(na))
    nb += [0] * (n - len(nb))
    return (na > nb) - (na < nb)
# Mirror AppUpdater.isNewer exactly:
if new_b > 0 and old_b > 0 and new_b != old_b:
    is_newer = new_b > old_b
else:
    is_newer = cmp_v(new_v, old_v) > 0
is_same = (new_b == old_b and cmp_v(new_v, old_v) == 0)
if is_newer:
    print(f"OK:{new_v} ({new_b}) > {label} {old_v} ({old_b})")
elif is_same and allow_same == "true":
    print(f"WARN:{new_v} ({new_b}) == {label} {old_v} ({old_b}) (--allow-same-version)")
else:
    print(f"FAIL:{new_v} ({new_b}) is NOT newer than {label} {old_v} ({old_b}) — existing users will NOT see the update!")
PY
}

if [[ -n "$PREV_VERSION" || -n "$PREV_BUILD" ]]; then
    RES="$(check_bump "$PREV_REF" "$PREV_VERSION" "$PREV_BUILD" "$CUR_VERSION" "$CUR_BUILD")"
    case "$RES" in
        OK:*) pass "${RES#OK:}" ;;
        WARN:*) warn "${RES#WARN:}" ;;
        FAIL:*) fail "${RES#FAIL:}" ;;
    esac
fi

if [[ -n "$LATEST_GH_VERSION" || -n "$LATEST_GH_BUILD" ]]; then
    RES="$(check_bump "GitHub $LATEST_GH_TAG" "$LATEST_GH_VERSION" "$LATEST_GH_BUILD" "$CUR_VERSION" "$CUR_BUILD")"
    case "$RES" in
        OK:*) pass "${RES#OK:}" ;;
        WARN:*) warn "${RES#WARN:}" ;;
        FAIL:*) fail "${RES#FAIL:}" ;;
    esac
fi

# --- Check 4: Simulate future upgrade & verify Ed25519 / host allowlist ---
echo ""
echo "4) Simulated future upgrade & crypto self-test:"
PRIV_B64="${GLIDIFY_RELEASE_ED25519_PRIVATE_KEY:-}"
if [[ -z "$PRIV_B64" && -f "$HOME/.config/glidify-release/ed25519.private.b64" ]]; then
    PRIV_B64="$(tr -d '[:space:]' < "$HOME/.config/glidify-release/ed25519.private.b64")"
fi

cat > "$WORK_DIR/sim-upgrade.swift" <<'SWIFT'
import CryptoKit
import Foundation

let args = CommandLine.arguments
let newPubB64 = args[1]
let prevPubB64 = args[2]
let curVer = args[3]
let curBuild = Int(args[4]) ?? 0
let ghPayloadEscaped = args[5]
let ghSigB64 = args[6]
let privB64 = ProcessInfo.processInfo.environment["GLIDIFY_SIM_PRIV"] ?? ""

func fail(_ msg: String) -> Never {
    fputs("FAIL:\(msg)\n", stderr)
    exit(1)
}

func parsePub(_ b64: String, label: String) -> Curve25519.Signing.PublicKey {
    guard let data = Data(base64Encoded: b64), data.count == 32,
          let key = try? Curve25519.Signing.PublicKey(rawRepresentation: data)
    else { fail("\(label) is not a valid 32-byte raw Curve25519 public key") }
    return key
}

let newPub = parsePub(newPubB64, label: "New AppUpdater.ed25519PublicKeyBase64")
let prevPub = prevPubB64.isEmpty ? nil : parsePub(prevPubB64, label: "Previous ed25519PublicKeyBase64")

func canonical(_ sha: String, _ ver: String, _ bld: Int, _ tag: String, _ minOS: String) -> Data {
    Data("\(sha.lowercased())\n\(ver)\n\(bld)\n\(tag)\n\(minOS)".utf8)
}

// Verify latest published GitHub release signature still matches the new app's public key
// (confirms key continuity with real shipped artifacts).
if !ghPayloadEscaped.isEmpty && !ghSigB64.isEmpty {
    let ghPayload = Data(ghPayloadEscaped.replacingOccurrences(of: "\\n", with: "\n").utf8)
    guard let ghSig = Data(base64Encoded: ghSigB64),
          newPub.isValidSignature(ghSig, for: ghPayload)
    else {
        fail("New public key does NOT verify the latest published GitHub release signature!")
    }
    print("OK:New public key verifies the latest published GitHub release signature")
}

// Verify synthetic next release signed with available private key.
let nextVerParts = curVer.split(separator: ".").map { Int($0) ?? 0 }
let nextVer = "\(nextVerParts.indices.contains(0) ? nextVerParts[0] : 0).\(nextVerParts.indices.contains(1) ? nextVerParts[1] : 0).\((nextVerParts.indices.contains(2) ? nextVerParts[2] : 0) + 1)"
let nextBuild = max(curBuild + 1, 1)
let nextPayload = canonical(String(repeating: "a", count: 64), nextVer, nextBuild, "v\(nextVer)", "15.4")

if !privB64.isEmpty {
    guard let privData = Data(base64Encoded: privB64),
          let priv = try? Curve25519.Signing.PrivateKey(rawRepresentation: privData)
    else {
        fail("Local/env Ed25519 private key is invalid")
    }
    guard priv.publicKey.rawRepresentation == newPub.rawRepresentation else {
        fail("Signing private key does NOT match AppUpdater.ed25519PublicKeyBase64! Users would reject future updates.")
    }
    let sig = try! priv.signature(for: nextPayload)
    guard newPub.isValidSignature(sig, for: nextPayload) else {
        fail("Synthetic future release signature failed verification against new public key")
    }
    if let prevPub, !prevPub.isValidSignature(sig, for: nextPayload) {
        fail("Synthetic signature failed verification against previous public key")
    }
    // Tamper tests across every signed field
    let tampered = [
        canonical(String(repeating: "b", count: 64), nextVer, nextBuild, "v\(nextVer)", "15.4"),
        canonical(String(repeating: "a", count: 64), "9.9.9", nextBuild, "v\(nextVer)", "15.4"),
        canonical(String(repeating: "a", count: 64), nextVer, nextBuild + 1, "v\(nextVer)", "15.4"),
        canonical(String(repeating: "a", count: 64), nextVer, nextBuild, "v9.9.9", "15.4"),
        canonical(String(repeating: "a", count: 64), nextVer, nextBuild, "v\(nextVer)", "14.0"),
    ]
    for (idx, bad) in tampered.enumerated() {
        if newPub.isValidSignature(sig, for: bad) {
            fail("Tampered payload #\(idx) unexpectedly passed verification!")
        }
    }
    print("OK:Signing key matches new public key; simulated upgrade to \(nextVer) (b\(nextBuild)) verified and tamper checks passed")
} else {
    print("WARN:No Ed25519 private key in env or ~/.config/glidify-release; skipped private-key-to-public-key match check")
}

// Host allowlist sanity matching AppUpdater.isAllowedDownloadHost
let allowedSuffixes = ["github.com", "githubusercontent.com"]
func isAllowed(_ raw: String) -> Bool {
    guard let url = URL(string: raw),
          url.scheme?.lowercased() == "https",
          let host = url.host()?.lowercased()
    else { return false }
    return allowedSuffixes.contains { host == $0 || host.hasSuffix(".\($0)") }
}
let mustAllow = [
    "https://github.com/qupe/Glidify/releases/download/v\(nextVer)/Glidify-\(nextVer)-b\(nextBuild)-arm64.tar.gz",
    "https://objects.githubusercontent.com/github-production-release-asset-123/asset",
]
let mustDeny = [
    "http://github.com/qupe/Glidify/releases/download/v\(nextVer)/file.tar.gz",
    "https://evil-github.com/file.tar.gz",
    "https://github.com.evil.example/file.tar.gz",
]
for u in mustAllow where !isAllowed(u) { fail("Allowed host rejected: \(u)") }
for u in mustDeny where isAllowed(u) { fail("Unsafe host accepted: \(u)") }
print("OK:Download host allowlist verified")
SWIFT
SIM_OUT="$(GLIDIFY_SIM_PRIV="$PRIV_B64" swift "$WORK_DIR/sim-upgrade.swift" "$NEW_PUBKEY" "$PREV_PUBKEY" "$CUR_VERSION" "$CUR_BUILD" "$LATEST_GH_PAYLOAD" "$LATEST_GH_PUBKEY_CHECK_SIG")" || {
    echo "$SIM_OUT"
    fail "Crypto / future-upgrade simulation failed"
    SIM_OUT=""
}
if [[ -n "$SIM_OUT" ]]; then
    while IFS= read -r line; do
        case "$line" in
            OK:*) pass "${line#OK:}" ;;
            WARN:*) warn "${line#WARN:}" ;;
        esac
    done <<< "$SIM_OUT"
fi

# --- Check 5: Incoming release artifact checks ---
if [[ "$SOURCE_ONLY" == true ]]; then
    echo ""
    echo "5) Artifact checks: skipped (--source-only)"
else
    echo ""
    echo "5) Incoming check (old users -> $RELEASE_DIR):"
    MANIFEST="$RELEASE_DIR/update-manifest.json"
    if [[ ! -f "$MANIFEST" ]]; then
        fail "Missing $MANIFEST (run ./scripts/package-release.sh --build first, or pass --source-only)"
    else
        META="$(python3 - "$MANIFEST" "$EXPECTED_TAG" "$EXPECTED_CHANNEL" "$CUR_VERSION" "$CUR_BUILD" <<'PY'
import json, re, sys
path, exp_tag, exp_channel, cur_ver, cur_bld = sys.argv[1:]
m = json.load(open(path, encoding="utf-8"))
errors = []
required = {
    "version": str,
    "build": int,
    "tag": str,
    "channel": str,
    "min_macos": str,
    "asset_name": str,
    "sha256": str,
    "signature": str,
    "notes": str,
    "published_at": str,
}
for k, t in required.items():
    if k not in m or not isinstance(m[k], t):
        errors.append(f"Manifest field '{k}' missing or wrong type")
if not errors:
    if not re.match(r'^\d+\.\d+\.\d+', m["version"]):
        errors.append(f"Invalid version format: {m['version']}")
    if m["version"] != cur_ver:
        errors.append(f"Manifest version ({m['version']}) != project.pbxproj ({cur_ver})")
    if m["build"] <= 0 or m["build"] != int(cur_bld):
        errors.append(f"Manifest build ({m['build']}) != project.pbxproj ({cur_bld})")
    if exp_tag and m["tag"] != exp_tag:
        errors.append(f"Manifest tag ({m['tag']}) != expected ({exp_tag})")
    if exp_channel and m["channel"] != exp_channel:
        errors.append(f"Manifest channel ({m['channel']}) != expected ({exp_channel})")
    if m["channel"] == "stable" and m["tag"] != f"v{m['version']}":
        errors.append(f"Stable tag '{m['tag']}' should match 'v{m['version']}'")
    if m["channel"] == "experimental" and not re.match(r'^exp-\d+\.\d+\.\d+.*-b\d+$', m["tag"]):
        errors.append(f"Experimental tag '{m['tag']}' should match 'exp-X.Y.Z-bN'")
    expected_asset = f"Glidify-{m['version']}-b{m['build']}-arm64.tar.gz"
    if m["asset_name"] != expected_asset:
        errors.append(f"asset_name '{m['asset_name']}' != '{expected_asset}' (breaks tag/asset-first build detection)")
    if not re.match(r'^[0-9a-fA-F]{64}$', m["sha256"]):
        errors.append("sha256 must be 64 hex chars")
    if not m["signature"]:
        errors.append("Manifest signature is empty (in-place auto-update would be disabled!)")
if errors:
    for e in errors:
        print("FAIL:" + e, file=sys.stderr)
    sys.exit(1)
print("|".join([
    m["version"],
    str(m["build"]),
    m["tag"],
    m["channel"],
    m["min_macos"],
    m["asset_name"],
    m["sha256"].lower(),
    m["signature"],
]))
PY
)" || {
            fail "update-manifest.json schema/consistency check failed"
            META=""
        }

        if [[ -n "$META" ]]; then
            IFS='|' read -r M_VER M_BUILD M_TAG M_CHAN M_MINOS M_ASSET M_SHA M_SIG <<< "$META"
            pass "Manifest schema, tag ($M_TAG), channel ($M_CHAN), and asset_name ($M_ASSET) valid"

            ARCHIVE="$RELEASE_DIR/$M_ASSET"
            if [[ ! -f "$ARCHIVE" ]]; then
                fail "Missing archive: $ARCHIVE"
            else
                ACTUAL_SHA="$(shasum -a 256 "$ARCHIVE" | awk '{print tolower($1)}')"
                if [[ "$ACTUAL_SHA" == "$M_SHA" ]]; then
                    pass "Archive SHA-256 matches manifest"
                else
                    fail "Archive SHA-256 mismatch (actual=$ACTUAL_SHA manifest=$M_SHA)"
                fi

                # Verify real manifest signature against BOTH previous and new public keys
                SIG_CHECK_KEYS="$NEW_PUBKEY"
                if [[ -n "$PREV_PUBKEY" && "$PREV_PUBKEY" != "$NEW_PUBKEY" ]]; then
                    SIG_CHECK_KEYS="$PREV_PUBKEY,$NEW_PUBKEY"
                fi
                if swift - "$SIG_CHECK_KEYS" "$ACTUAL_SHA" "$M_VER" "$M_BUILD" "$M_TAG" "$M_MINOS" "$M_SIG" <<'SWIFT'
import CryptoKit
import Foundation
let args = CommandLine.arguments
let keys = args[1].split(separator: ",").map(String.init)
let payload = Data("\(args[2].lowercased())\n\(args[3])\n\(args[4])\n\(args[5])\n\(args[6])".utf8)
guard let sig = Data(base64Encoded: args[7]) else { exit(1) }
for k in keys {
    guard let kd = Data(base64Encoded: k),
          let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: kd),
          pub.isValidSignature(sig, for: payload)
    else { exit(2) }
}
SWIFT
                then
                    pass "Manifest Ed25519 signature verified against previous & new public keys"
                else
                    fail "Manifest Ed25519 signature FAILED verification against previous or new public key!"
                fi

                # Unpack and verify bundle exactly as AppUpdater.installUpdate does
                EXTRACT_DIR="$WORK_DIR/extract"
                mkdir -p "$EXTRACT_DIR"
                if /usr/bin/tar -xzf "$ARCHIVE" -C "$EXTRACT_DIR"; then
                    APP="$EXTRACT_DIR/Glidify.app"
                    if [[ ! -d "$APP" ]]; then
                        fail "Archive does not contain root Glidify.app"
                    else
                        pass "Archive extracts cleanly with root Glidify.app"
                        INFO="$APP/Contents/Info.plist"
                        if [[ ! -f "$INFO" ]]; then
                            fail "Missing Glidify.app/Contents/Info.plist"
                        else
                            PLIST_INFO="$(/usr/bin/python3 - "$INFO" "$M_VER" "$M_BUILD" "$M_MINOS" <<'PY'
import plistlib, sys
info_path, m_ver, m_bld, m_minos = sys.argv[1:]
with open(info_path, "rb") as fp:
    info = plistlib.load(fp)
errors = []
bid = info.get("CFBundleIdentifier")
ver = info.get("CFBundleShortVersionString")
bld = info.get("CFBundleVersion")
minos = str(info.get("LSMinimumSystemVersion", ""))
exe = info.get("CFBundleExecutable", "")
if bid != "com.qupe.Glidify":
    errors.append(f"CFBundleIdentifier={bid!r} != 'com.qupe.Glidify'")
if ver != m_ver:
    errors.append(f"CFBundleShortVersionString={ver!r} != {m_ver!r}")
if str(bld) != m_bld:
    errors.append(f"CFBundleVersion={bld!r} != {m_bld!r}")
def nums(v):
    return tuple(int(x) if x.isdigit() else 0 for x in (v.split(".") + ["0", "0"])[:3])
if minos and nums(minos) > nums(m_minos):
    errors.append(f"LSMinimumSystemVersion ({minos}) > manifest min_macos ({m_minos})")
if not exe:
    errors.append("Missing CFBundleExecutable")
if errors:
    for e in errors:
        print("FAIL:" + e, file=sys.stderr)
    sys.exit(1)
print(exe)
PY
)" || {
                                fail "Info.plist checks failed"
                                PLIST_INFO=""
                            }
                            if [[ -n "$PLIST_INFO" ]]; then
                                pass "Info.plist matches manifest (id, version, build, min macOS)"
                                BIN="$APP/Contents/MacOS/$PLIST_INFO"
                                if [[ -x "$BIN" ]]; then
                                    ARCHS="$(/usr/bin/lipo -archs "$BIN" 2>/dev/null || echo "")"
                                    [[ "$ARCHS" == *arm64* ]] \
                                        && pass "Executable is present and contains arm64 ($ARCHS)" \
                                        || fail "Executable missing arm64 slice (found: '$ARCHS')"
                                else
                                    fail "Executable missing or not executable: Contents/MacOS/$PLIST_INFO"
                                fi
                            fi
                        fi

                        if /usr/bin/codesign --verify --deep --strict "$APP" 2>"$WORK_DIR/codesign-err.txt"; then
                            pass "codesign --verify --deep --strict passed"
                        else
                            fail "codesign verification failed: $(cat "$WORK_DIR/codesign-err.txt")"
                        fi
                    fi
                else
                    fail "tar -xzf failed on $ARCHIVE"
                fi
            fi

            DMG="$RELEASE_DIR/Glidify-${M_VER}-b${M_BUILD}-arm64.dmg"
            if [[ -s "$DMG" ]]; then
                pass "Companion DMG present ($(du -h "$DMG" | awk '{print $1}'))"
            else
                warn "Companion DMG not found or empty: $DMG"
            fi
        fi
    fi
fi

echo ""
if [[ "$ERRORS" -gt 0 ]]; then
    echo "FAILED: $ERRORS error(s), $WARNINGS warning(s). Do NOT publish this release until fixed." >&2
    exit 1
fi
echo "PASSED: 0 errors, $WARNINGS warning(s)."
