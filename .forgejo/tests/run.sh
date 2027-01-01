#!/usr/bin/env bash
# Offline checks of this fork's release pipeline and module scripts, made-up values only:
#   bash .forgejo/tests/run.sh
# - module-ci.conf: build() through `module-ci.sh build-user` as the build step runs it (stub gradlew,
#   a git whose fetch is a no-op), with the manager's release-list and feed digest guards and the
#   check of the zip for bin/<abi>/dex_obfuscate;
#   release_files() as the release step calls it
# - module-ci.sh: the build step's process cleanup and its file and upstream checks (stub
#   setpriv/chown); the release cleanup, versionCode floor, release body and release notes (parts cut
#   from the script, stub curl, a fixture repository); the release step's environment and token;
#   prop_get on a key with many lines; the changelog section in the release body; the update.json
#   commit when main moves or a push fails (a local bare repository)
# - workflows: module-release.yml and check.yml (dispatched commit, no secrets, concurrency)
# - zygisk/module: daemon/cli debug gating, customize.sh's bin/dex_obfuscate for each device and Android
#   version, uninstall.sh under a fake root, sepolicy.rule hard links;
#   core.yml key umask
# - the fork's strings in every locale, the README's "This fork" section, the issue forms, the Gradle
#   wrapper and dependency verification pins
# Needs bash, git, python3, coreutils, awk, sed, grep, findutils and diffutils; no network.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
KT=manager/src/main/kotlin/org/matrix/vector/manager/data/github/GitHubRepository.kt
OLD_URL='get("$API/$REPO/releases?per_page=$CANARY_FETCH", freshness)'
S="$(mktemp -d)"
trap 'rm -rf "$S"' EXIT
fails=0
ok() { printf 'ok   %s\n' "$*"; }
bad() { printf 'FAIL %s\n' "$*"; fails=$((fails + 1)); }
expect() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got '$1', want '$2')"; fi; }

mkdir -p "$S/bin"
# STUB_FETCH_TAG: the fetch brings that one tag (as `git fetch --tags <upstream>` would)
printf '#!/bin/sh\nif [ "$1" = fetch ]; then [ -n "${STUB_FETCH_TAG:-}" ] && exec %s tag "$STUB_FETCH_TAG"; exit 0; fi\nexec %s "$@"\n' "$(command -v git)" "$(command -v git)" > "$S/bin/git"
chmod +x "$S/bin/git"
printf 'not-a-real-keystore\n' > "$S/key.expected"

# a workspace as build() sees it: a git tree with the conf, the current GitHubRepository.kt
# and a gradlew stub that records the keystore while "Gradle" runs; its zip has the program
# dex_obfuscate for every ABI but $STUB_NO_ABI
mktree() {
    local w="$S/$1"
    mkdir -p "$w/.forgejo" "$w/$(dirname "$KT")" "$w/.ci-out" "$w/.ci-home" "$w/probe"
    cp "$ROOT/.forgejo/module-ci.conf" "$w/.forgejo/"
    cp "$ROOT/$KT" "$w/$KT"
    cat > "$w/gradlew" <<'EOF'
#!/bin/sh
ks="$ORG_GRADLE_PROJECT_androidStoreFile"
echo "$*" > probe/args
stat -c %a "$ks" > probe/mode
cmp -s "$ks" "$PROBE_KEY" && echo same > probe/content
[ "${STUB_GRADLE_FAIL:-0}" = 1 ] && exit 1
mkdir -p zygisk/release && python3 -I -c 'import sys, zipfile
z = zipfile.ZipFile("zygisk/release/Vector-v9.9-1234-Release.zip", "w")
for a in ("arm64-v8a", "armeabi-v7a", "x86", "x86_64"):
    if a != sys.argv[1]: z.writestr(f"bin/{a}/dex_obfuscate", "x")' "${STUB_NO_ABI:-}"
EOF
    (cd "$w" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm t)
}
run_build() {
    local w="$S/$1" url="$2"; shift 2
    (umask 022; cd "$w" && env "$@" PATH="$S/bin:$PATH" HOME="$w/.ci-home" PROBE_KEY="$S/key.expected" \
        SERVER_URL="$url" REPOSITORY=owner/repo BASE_SHA="$(git rev-parse HEAD)" JAVA_HOME_21=/nonexistent/jdk21 \
        SIGN_KEYSTORE_B64="$(base64 -w0 < "$S/key.expected")" SIGN_KEY_ALIAS=alias \
        SIGN_STORE_PASSWORD=store-pass SIGN_KEY_PASSWORD=key-pass \
        bash "$ROOT/.forgejo/module-ci.sh" build-user "$w") > "$w/out.log" 2>&1
}

NEW='get("https://forge.example/owner/repo/raw/branch/main/.forgejo/releases.json", freshness)'
grep -qF "$OLD_URL" "$ROOT/$KT" && ok "GitHubRepository.kt still holds the release-list call" \
    || bad "GitHubRepository.kt no longer holds $OLD_URL"
# the manager unit tests run after build() rewrote that call: their fixture must answer the new address
FT=manager/src/test/kotlin/org/matrix/vector/manager/data/repository/FrameworkUpdateRepositoryTest.kt
grep -qF '/.forgejo/releases.json' "$ROOT/$FT" && ok "release-list test fixture answers the rewritten address" \
    || bad "$FT does not answer /.forgejo/releases.json: the release build fails its unit tests"

mktree good
if run_build good https://forge.example; then ok "build-user succeeds"; else bad "build-user failed: $(tail -n 3 "$S/good/out.log")"; fi
w="$S/good"
[ -f "$w/.ci-out/module.zip" ] && ok "module.zip left in OUT" || bad "no module.zip in OUT"
expect "$(cat "$w/probe/mode" 2>/dev/null)" 600 "keystore mode while Gradle runs (umask 022)"
expect "$(cat "$w/probe/content" 2>/dev/null)" same "keystore holds the decoded secret"
[ ! -e "$w/.ci-home/key.jks" ] && ok "keystore removed after the build" || bad "keystore left at \$HOME/key.jks"
expect "$(grep -cF "$NEW" "$w/$KT")" 1 "release list redirected to the forge feed"
expect "$(grep -cF "$OLD_URL" "$w/$KT")" 0 "GitHub release-list call gone"
expect "$(diff "$ROOT/$KT" "$w/$KT" | grep -c '^[<>]')" 2 "exactly one line changed"
expect "$(cd "$w" && git ls-files -v -- "$KT" | cut -c1)" h "GitHubRepository.kt marked assume-unchanged"
expect "$(cat "$w/probe/args" 2>/dev/null)" "--no-daemon zipAll testDebugUnitTest" "Gradle builds the zips and runs the JVM unit tests"

mktree gradlefail
if run_build gradlefail https://forge.example STUB_GRADLE_FAIL=1; then bad "failing Gradle not reported"; else ok "failing Gradle fails the build"; fi
expect "$(cat "$S/gradlefail/probe/mode" 2>/dev/null)" 600 "keystore mode on the failing build"
[ ! -e "$S/gradlefail/.ci-home/key.jks" ] && ok "keystore removed after a failed build" || bad "keystore left after a failed build"

# the newest upstream tag becomes versionName and a C string define: a name that is not a plain
# version (git accepts quotes and parentheses in a tag) stops build() before Gradle runs
git check-ref-format 'refs/tags/v2.3",(0),"' && ok "git accepts a tag name with a quote" || bad "git refuses the quoted tag name"
mktree badtag
if run_build badtag https://forge.example 'STUB_FETCH_TAG=v2.3",(0),"'; then bad "a quoted newest tag was built"
elif grep -q 'is not a plain version name' "$S/badtag/out.log" && [ ! -e "$S/badtag/probe/args" ]; then ok "a quoted newest tag stops build() before Gradle"
else bad "quoted newest tag: $(tail -n 1 "$S/badtag/out.log")"; fi
mktree goodtag
if run_build goodtag https://forge.example STUB_FETCH_TAG=v9.9-rc.1 && [ -e "$S/goodtag/probe/args" ]; then ok "a plain newest tag builds"
else bad "plain newest tag: $(tail -n 1 "$S/goodtag/out.log")"; fi

# without the program for an ABI the daemon on such a phone refuses every module: no release
for a in arm64-v8a armeabi-v7a x86 x86_64; do
    mktree "no-$a"
    if run_build "no-$a" https://forge.example STUB_NO_ABI="$a"; then bad "a zip without bin/$a/dex_obfuscate was taken"
    elif grep -qF "the zip has no bin/$a/dex_obfuscate" "$S/no-$a/out.log" && [ ! -e "$S/no-$a/.ci-out/module.zip" ]; then ok "a zip without bin/$a/dex_obfuscate stops build()"
    else bad "zip without bin/$a/dex_obfuscate: $(tail -n 1 "$S/no-$a/out.log")"; fi
done

mktree notfound
sed -i "s|releases?per_page=|releases?per_page=0+|" "$S/notfound/$KT"
if run_build notfound https://forge.example; then bad "missing release-list call not detected"; else ok "missing release-list call fails the build"; fi
grep -q "release list URL not found" "$S/notfound/out.log" && ok "first guard names the cause" || bad "first guard message missing"
[ ! -e "$S/notfound/probe/mode" ] && ok "no Gradle run without the redirect" || bad "Gradle ran without the redirect"

mktree notreplaced
if run_build notreplaced 'https://forge.example/a&b'; then bad "broken replacement not detected"; else ok "broken replacement fails the build"; fi
grep -q "release list URL not replaced" "$S/notreplaced/out.log" && ok "second guard names the cause" || bad "second guard message missing"

# release_files(): newest first, at most 12, a re-released tag replaced, the asset name read by
# GitHubRepository.versionCode() (ZIP_PREFIX asset, last run of 3+ digits)
grep -qF 'private const val ZIP_PREFIX = "Vector-"' "$ROOT/$KT" && grep -qF 'Regex("(\\d{3,})")' "$ROOT/$KT" \
    && ok "versionCode() rule unchanged in GitHubRepository.kt" || bad "versionCode() rule changed: update this test"
grep -qF 'private const val SHA256_PREFIX = "sha256:"' "$ROOT/$KT" && grep -qF '"digest"] = "sha256:" + zip_sha' "$ROOT/.forgejo/module-ci.conf" \
    && ok "feed digest prefix matches the one the manager checks" || bad "feed digest prefix and GitHubRepository.kt differ"
mkdir -p "$S/rel/.forgejo"
python3 -I - "$S/rel/.forgejo/releases.json" <<'PY'
import json, sys
rels = [{"id": 3100 - i, "tag_name": f"v9.8-{3100 - i}-ci{20 - i}", "name": f"Vector old {i}", "prerelease": False,
         "assets": [{"id": 3100 - i, "name": f"Vector-v9.8-{3100 - i}-Release.zip", "size": 1,
                     "browser_download_url": f"https://forge.example/owner/repo/{i}.zip"}]} for i in range(13)]
rels[4]["tag_name"] = "v9.9-3200-0123abcd-owner-repo-ci7"
json.dump(rels, open(sys.argv[1], "w"), indent=2)
PY
# run_rf <dir> [version]: release_files() in <dir> as the release step calls it (after publish)
run_rf() {
    (cd "$1" && bash -c 'set -euo pipefail
    . "$1"
    SERVER_URL=https://forge.example REPOSITORY=owner/repo TAG=v9.9-3200-0123abcd-owner-repo-ci7
    VERSION="$2" VC=3200 SRC_SHA=0123abcd0123abcd0123abcd0123abcd0123abcd
    ZIP_SHA="${RF_ZIP_SHA-0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef}"
    VERSION_CODE_OFFSET="${RF_OFFSET:-0}"  # load_conf default
    BODY="${RF_BODY:-Built by module-release #7}" ZIP_SIZE=4242 ZIP_URL="https://forge.example/owner/repo/releases/download/$TAG/Vector-$TAG.zip"
    release_files
    printf "%s" "$RELEASE_FILES"' _ "$ROOT/.forgejo/module-ci.conf" "${2:-v9.9 (3200-0123abcd-owner-repo)-ci7}" 2>"$1/err.log")
}
rf_out="$(run_rf "$S/rel")" || bad "release_files failed: $(cat "$S/rel/err.log")"
expect "$rf_out" .forgejo/releases.json "RELEASE_FILES lists the feed"
if python3 -I - "$S/rel/.forgejo/releases.json" <<'PY'
import json, re, sys
raw = open(sys.argv[1]).read()
rels = json.loads(raw)
tag = "v9.9-3200-0123abcd-owner-repo-ci7"
def vc(r):
    ours = [a for a in r["assets"] if a["name"].lower().startswith("vector-")]
    if not ours:
        return None
    runs = re.findall(r"\d{3,}", ours[0]["name"])
    return int(runs[-1]) if runs else None
checks = [
    ("file ends with a newline", raw.endswith("\n")),
    ("capped at 12", len(rels) == 12),
    ("oldest dropped", 3088 not in [r["id"] for r in rels]),
    ("new release first", rels[0]["tag_name"] == tag),
    ("re-released tag held once", [r["tag_name"] for r in rels].count(tag) == 1),
    ("older order kept, oldest dropped", [r["id"] for r in rels[1:]] == [3100, 3099, 3098, 3097, 3095, 3094, 3093, 3092, 3091, 3090, 3089]),
    ("asset name", rels[0]["assets"][0]["name"] == "Vector-v9.9-3200-Release.zip"),
    ("app reads versionCode 3200", vc(rels[0]) == 3200),
    ("stable, not a canary", rels[0]["prerelease"] is False and not tag.startswith("canary-")),
    ("download url, size, commit", rels[0]["assets"][0]["browser_download_url"].endswith(f"/{tag}/Vector-{tag}.zip")
        and rels[0]["assets"][0]["size"] == 4242 and rels[0]["target_commitish"] == "0123abcd" * 5),
    ("release page", rels[0]["html_url"] == f"https://forge.example/owner/repo/releases/tag/{tag}"),
    ("asset digest", rels[0]["assets"][0].get("digest") == "sha256:" + "0123456789abcdef" * 4),
]
bad = 0
for name, good in checks:
    print(("ok   " if good else "FAIL ") + "releases.json: " + name)
    bad += not good
sys.exit(1 if bad else 0)
PY
then :; else fails=$((fails + 1)); fi
[ -z "$(find "$S/rel/.forgejo" -name '.releases.*')" ] && ok "releases.json: no temp file left" || bad "releases.json: temp file left"

# the body as the release writes it (links, code, several lines, the change list) reaches the feed as is
RF_REAL_BODY="$(printf 'Built by [module-release #7](https://forge.example/owner/repo/actions/runs/7) from [0123abcd0123](https://forge.example/owner/repo/commit/0123abcd0123abcd0123abcd0123abcd0123abcd) (fork main).\nversionCode 3200\nsha256 %s  `Vector-v9.9-3200-0123abcd-owner-repo-ci7.zip`\nupdateJson https://forge.example/owner/repo/raw/branch/main/.forgejo/update.json\n\nChanges since `v9.9-3199-ci6`:\n- docs: a "quoted" subject\\with a backslash ([0123abcd](https://forge.example/owner/repo/commit/0123abcd0123abcd0123abcd0123abcd0123abcd))' "$(printf '0123456789abcdef%.0s' 1 2 3 4)")"
mkdir -p "$S/rf-body/.forgejo"
if RF_BODY="$RF_REAL_BODY" run_rf "$S/rf-body" >/dev/null \
    && python3 -I -c 'import json,sys; sys.exit(json.load(open(sys.argv[1]))[0]["body"] != sys.argv[2])' "$S/rf-body/.forgejo/releases.json" "$RF_REAL_BODY"; then
    ok "release_files: a multi-line body with links, code and the change list is stored exactly"
else
    bad "release_files: release body not stored exactly ($(tail -n 1 "$S/rf-body/err.log" 2>/dev/null))"
fi

# bad data must not stop release_files() after publish: a missing, unreadable, non-list or
# mixed feed starts over (logged), and a version without the v prefix is used whole
feed_case() {
    local name="$1" content="$2" version="${3:-}" want="$4" w="$S/rf-$1"
    mkdir -p "$w/.forgejo"
    [ "$content" = "-" ] || printf '%s' "$content" > "$w/.forgejo/releases.json"
    if run_rf "$w" ${version:+"$version"} >/dev/null; then
        if python3 -I - "$w/.forgejo/releases.json" "$want" <<'PY'
import json, re, sys
rels = json.load(open(sys.argv[1]))
want = json.loads(sys.argv[2])
a = rels[0]["assets"][0]["name"]
runs = re.findall(r"\d{3,}", a)
ok = (len(rels) == want["n"] and rels[0]["id"] == 3200 and a.lower().startswith("vector-")
      and runs and int(runs[-1]) == 3200 and a == want.get("asset", a))
sys.exit(0 if ok else 1)
PY
        then ok "release_files: $name"; else bad "release_files: $name (wrong feed)"; fi
    else
        bad "release_files: $name (failed: $(tail -n 1 "$w/err.log"))"
    fi
}
feed_case "missing feed" - "" '{"n": 1}'
feed_case "malformed feed" '[{"id": 1,' "" '{"n": 1}'
feed_case "feed not a list" '{"id": 1}' "" '{"n": 1}'
feed_case "non-dict entries dropped" '[1, "x", null, {"id": 3100, "tag_name": "v9.8-3100", "assets": []}]' "" '{"n": 2}'
feed_case "version without v prefix" '[]' "9.9 (3200-0123abcd-owner-repo)-ci7" \
    '{"n": 1, "asset": "Vector-9.9 (3200-0123abcd-owner-repo)-ci7-3200-Release.zip"}'
mkdir -p "$S/rf-badsha/.forgejo"
if RF_ZIP_SHA="not-a-sha" run_rf "$S/rf-badsha" >/dev/null \
    && python3 -I -c 'import json,sys; sys.exit("digest" in json.load(open(sys.argv[1]))[0]["assets"][0])' "$S/rf-badsha/.forgejo/releases.json" \
    && grep -q "no digest in the feed" "$S/rf-badsha/err.log"; then
    ok "release_files: a ZIP_SHA that is not a sha256 is left out (logged)"
else
    bad "release_files: bad ZIP_SHA not handled"
fi
# VERSION_CODE_OFFSET raises the published versionCode (VC) only; the manager compares the asset
# name's number with the framework's compiled versionCode, which never includes the offset
mkdir -p "$S/rf-offset/.forgejo"
if RF_OFFSET=1000 run_rf "$S/rf-offset" >/dev/null \
    && python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1]))[0]
sys.exit(not (r["assets"][0]["name"] == "Vector-v9.9-2200-Release.zip" and r["id"] == 3200))' "$S/rf-offset/.forgejo/releases.json"; then
    ok "release_files: asset name carries the versionCode without VERSION_CODE_OFFSET"
else
    bad "release_files: asset name with VERSION_CODE_OFFSET=1000 ($(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[0]["assets"][0]["name"])' "$S/rf-offset/.forgejo/releases.json" 2>&1))"
fi
grep -q "starting a new feed" "$S/rf-malformed feed/err.log" && ok "release_files: unreadable feed logged" \
    || bad "release_files: unreadable feed not logged"

# the /data/local/tmp/daemon.apk override is honoured only where the build set debug="true"
for f in daemon cli; do
    m="$ROOT/zygisk/module/$f"
    if grep -qx 'debug="@DEBUG@"' "$m" && grep -qF 'if [ "$debug" = "true" ] && [ -r "$tmpDaemonApk" ]; then' "$m" \
        && [ "$(grep -c 'tmpDaemonApk" ]' "$m")" = 1 ]; then
        ok "zygisk/module/$f: daemon.apk override only in debug builds"
    else
        bad "zygisk/module/$f: daemon.apk override not limited to debug builds"
    fi
done
grep -qxF "          (umask 077; printf '%s' \"\$KEY_STORE\" | base64 --decode > key.jks)" "$ROOT/.github/workflows/core.yml" \
    && ok "core.yml writes key.jks under umask 077" || bad "core.yml writes key.jks under the default umask"
grep -q 'include("daemon", "cli")' "$ROOT/zygisk/build.gradle.kts" && ok "build fills @DEBUG@ in daemon and cli" \
    || bad "build does not fill @DEBUG@ in cli"

# customize.sh: every Android version gets bin/dex_obfuscate, of the ABI the daemon runs as. Real: the
# script; stand-ins: the root manager's functions, unzip and sha256sum -c (Android's has -s).
CZ="$S/customize"; mkdir -p "$CZ"
python3 -I - "$CZ/m.zip" <<'PY'
import hashlib, sys, zipfile
names = ("module.prop action.sh service.sh uninstall.sh sepolicy.rule framework/vector.dex cli daemon.apk "
         "daemon manager.apk system.prop").split()
for a in ("arm64-v8a", "armeabi-v7a", "x86", "x86_64"):
    names += [f"lib/{a}/libzygisk.so", f"bin/{a}/dex2oat", f"bin/{a}/liboat_hook.so", f"bin/{a}/dex_obfuscate"]
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for n in names:
        z.writestr(n, n + "\n")
        z.writestr(n + ".sha256", hashlib.sha256((n + "\n").encode()).hexdigest() + "\n")
PY
customize_case() {  # customize_case <ARCH> <IS64BIT> <API> <ABI wanted>
    local m="$CZ/$1-$2-$3" got
    mkdir -p "$m/mod" "$m/tmp"
    (
        ARCH="$1" IS64BIT="$2" API="$3" ZIPFILE="$CZ/m.zip" MODPATH="$m/mod" TMPDIR="$m/tmp"
        ui_print() { echo "$*"; }
        abort() { echo "$*"; exit 1; }
        grep_prop() { :; }
        set_perm() { chmod "$4" "$1"; }
        set_perm_recursive() { find "$1" -type d -exec chmod "$4" {} +; find "$1" -type f -exec chmod "$5" {} +; }
        sha256sum() { local w f; read -r w f; echo "$w  $f" | command sha256sum -c --status -; }
        unzip() {  # unzip <-o|-oj> <zip> <file> -d <dir>
            python3 -I -c 'import os, sys, zipfile
opts, z, name, _, d = sys.argv[1:]
p = os.path.join(d, os.path.basename(name) if "j" in opts else name)
os.makedirs(os.path.dirname(p), exist_ok=True)
open(p, "wb").write(zipfile.ZipFile(z).read(name))' "$@"
        }
        set +eu
        . "$ROOT/zygisk/module/customize.sh"
    ) > "$m/out.log" 2>&1 || { bad "customize.sh, $1 64-bit=$2 API $3: $(tail -n 1 "$m/out.log")"; return; }
    got="$(stat -c %a "$m/mod/bin/dex_obfuscate" 2>&1) $(cat "$m/mod/bin/dex_obfuscate" 2>&1)"
    expect "$got" "755 bin/$4/dex_obfuscate" "customize.sh: dex_obfuscate on $1, 64-bit=$2, API $3"
}
for api in 27 28 29 36; do
    customize_case arm64 true "$api" arm64-v8a
    customize_case arm false "$api" armeabi-v7a
    customize_case x64 true "$api" x86_64
    customize_case x86 false "$api" x86
done

# uninstall.sh: removes the recorded /data/misc/<uuid> only when the record is exactly that shape;
# /data/adb/lspd goes in every case. Run with sh under a fake root.
U=0123abcd-4567-89ab-cdef-0123456789ab
uninstall_case() {
    local name="$1" record="$2" want_gone="$3" r="$S/un-$1"
    mkdir -p "$r/data/adb/lspd/config" "$r/data/misc/$U" "$r/data/misc/keep" "$r/data/adb/other"
    touch "$r/data/misc/$U/prefs" "$r/data/misc/keep/f" "$r/data/adb/other/f"
    [ "$record" = "-" ] || printf '%b' "$record" > "$r/data/adb/lspd/misc_path"
    VECTOR_TEST_ROOT="$r" sh "$ROOT/zygisk/module/uninstall.sh"
    local got=kept
    [ -e "$r/data/misc/$U" ] || got=gone
    if [ "$got" = "$want_gone" ] && [ ! -e "$r/data/adb/lspd" ] && [ -f "$r/data/misc/keep/f" ] \
        && [ -f "$r/data/adb/other/f" ] && [ -d "$r/data/misc" ]; then
        ok "uninstall.sh: $name"
    else
        bad "uninstall.sh: $name (misc dir $got, want $want_gone)"
    fi
}
uninstall_case "recorded misc dir removed" "/data/misc/$U\n" gone
uninstall_case "record without final newline" "/data/misc/$U" gone
uninstall_case "no record" - kept
uninstall_case "empty record" "" kept
uninstall_case "dot-dot" "/data/misc/../adb\n" kept
uninstall_case "dot-dot after uuid" "/data/misc/$U/../keep\n" kept
uninstall_case "trailing slash" "/data/misc/$U/\n" kept
uninstall_case "misc root" "/data/misc\n" kept
uninstall_case "upper-case uuid" "/data/misc/0123ABCD-4567-89ab-cdef-0123456789ab\n" kept
uninstall_case "relative path" "data/misc/$U\n" kept
uninstall_case "trailing space" "/data/misc/$U \n" kept
uninstall_case "CRLF" "/data/misc/$U\r\n" kept
uninstall_case "two lines" "/data/misc/$U\n/data/misc/keep\n" kept
uninstall_case "glob" "/data/misc/*\n" kept
grep -qF 'basePath.resolve("misc_path")' "$ROOT/daemon/src/main/kotlin/org/matrix/vector/daemon/data/ConfigCache.kt" \
    && ok "daemon records the misc path where uninstall.sh reads it" || bad "daemon does not record misc_path"
# --- release cleanup (module-ci.sh release): delete only a release the forge still reports as a draft.
# The publish PATCH may be applied by the forge while its reply is lost; deleting on "PUBLISHED != 1"
# alone then removes a published release. Real: log/die/jget/api/cleanup and the publish statements
# (REQ= .. PUBLISHED=1) cut from .forgejo/module-ci.sh; stubbed: curl (fake forge at https://forge.invalid).
RW="$S"/release-cleanup; mkdir -p "$RW/bin"
{
    echo 'set -euo pipefail'
    echo 'API=https://forge.invalid/api/v1/repos/example/mod RELEASE_ID=7 PUBLISHED=0 SRC_SHA=0123456789abcdef0123456789abcdef01234567'
    echo 'DRAFT_REQUESTED=0 TAG=v9.9-ci7 REQ={}'
    echo 'AUTH_DIR=$(mktemp -d) AUTH_H=$AUTH_DIR/header; : > "$AUTH_H"'
    sed -n '/^log() {/p; /^die() {/p; /^jget() {/,/^print(d)/p; /^api() {/,/^}/p; /^cleanup() {/,/^}/p' "$ROOT/.forgejo/module-ci.sh"
    echo 'trap cleanup EXIT'
    echo 'if [ "$1" = create ]; then RELEASE_ID=""'
    sed -n '/^DRAFT_REQUESTED=1$/,/^RELEASE_ID="\$(api POST \/releases /p' "$ROOT/.forgejo/module-ci.sh"
    echo 'elif [ "$1" = publish ]; then'
    sed -n '/^REQ="\$(python3 -I -c .import json,sys;print(json.dumps({"draft":False/,/^PUBLISHED=1$/p' "$ROOT/.forgejo/module-ci.sh"
    echo 'else die "upload failed"; fi'
} > "$RW/rel.sh"
# fake curl: logs "METHOD URL"; PATCH exits $PATCH_RC; GET of the release answers draft=$DRAFT or fails
# (DRAFT=fail); the answer goes where -o names, as curl's would
cat > "$RW/bin/curl" <<EOF
#!/bin/sh
m=GET; p=; o=/dev/stdout; for a in "\$@"; do [ "\$p" = -X ] && m=\$a; [ "\$p" = -o ] && o=\$a; p=\$a; u=\$a; done
echo "\$m \$u" >> "$RW/calls"
case "\$m" in
  POST) exit "\${POST_RC:-0}" ;;
  PATCH) exit "\${PATCH_RC:-0}" ;;
  GET) [ "\$DRAFT" = fail ] && exit 22; printf '{"id": 7, "draft": %s}' "\$DRAFT" > "\$o" ;;
esac
EOF
chmod 755 "$RW/bin/curl"
rel() {
    rel_mode=$1; shift; : > "$RW/calls"; local r=0
    env PATH="$RW/bin:$PATH" TMPDIR="$RW" "$@" bash "$RW/rel.sh" "$rel_mode" > "$RW/err" 2>&1 || r=$?
    cat "$RW/err" >> "$RW/err.all"; return "$r"
}
if ! grep -q '^PUBLISHED=1$' "$RW/rel.sh" || ! grep -q '^cleanup() {' "$RW/rel.sh" || ! grep -q '^api() {' "$RW/rel.sh"; then
    bad "release cleanup: cleanup()/api()/publish statements not found in module-ci.sh"
else
    rel publish PATCH_RC=28 DRAFT=false && rc=0 || rc=$?
    if [ "$rc" -ne 0 ] && grep -q '^PATCH ' "$RW/calls" && ! grep -q '^DELETE ' "$RW/calls"; then
        ok "release cleanup: failed PATCH, forge reports published: release kept, job fails"
    else bad "release cleanup: failed PATCH, published (rc=$rc): $(tr '\n' ';' < "$RW/calls")"; fi
    rel upload DRAFT=true && rc=0 || rc=$?
    if [ "$rc" -ne 0 ] && grep -qx 'DELETE https://forge.invalid/api/v1/repos/example/mod/releases/7' "$RW/calls"; then
        ok "release cleanup: failure before publish deletes the draft"
    else bad "release cleanup: draft not deleted (rc=$rc): $(tr '\n' ';' < "$RW/calls")"; fi
    rel publish PATCH_RC=28 DRAFT=fail && rc=0 || rc=$?
    if [ "$rc" -ne 0 ] && ! grep -q '^DELETE ' "$RW/calls" && grep -q 'release 7' "$RW/err"; then
        ok "release cleanup: unreadable state: nothing deleted, release id logged"
    else bad "release cleanup: unreadable state (rc=$rc): $(tr '\n' ';' < "$RW/calls")"; fi
    rel publish DRAFT=false && rc=0 || rc=$?
    if [ "$rc" -eq 0 ] && ! grep -q '^DELETE ' "$RW/calls"; then
        ok "release cleanup: good publish deletes nothing, exit 0"
    else bad "release cleanup: good publish (rc=$rc): $(tr '\n' ';' < "$RW/calls")"; fi
    rel create POST_RC=28 DRAFT=true && rc=0 || rc=$?
    if [ "$rc" -ne 0 ] && grep -q '^POST ' "$RW/calls" && ! grep -q '^DELETE ' "$RW/calls" \
        && grep -q 'the draft request for v9.9-ci7 failed or its reply was lost' "$RW/err"; then
        ok "release cleanup: failed or unanswered draft request: tag logged for a check by hand"
    else bad "release cleanup: lost draft reply (rc=$rc): $(tr '\n' ';' < "$RW/err")"; fi
    grep -q 'unbound variable' "$RW/err.all" && bad "release cleanup: unbound variable in cleanup()" \
        || ok "release cleanup: no unbound variable"
fi


# --- versionCode floor (module-ci.sh release): the newest published release on the forge, by publish
# time across every page of the list, records its versionCode; the new one must exceed it, and an
# unreadable list or a newest release without that line stops the run. Real: log/die/api and the
# floor block cut from module-ci.sh; stubbed: curl (pages from files, a page past the end is []).
VF="$S/vc-floor"; mkdir -p "$VF/bin"
{
    echo 'set -euo pipefail'
    echo 'API=https://forge.invalid/api/v1/repos/example/mod REL="$VF_REL" VC="$1"'
    echo 'AUTH_H=/dev/null AUTH_DIR="$VF_REL"'
    sed -n '/^log() {/p; /^die() {/p; /^api() {/,/^}/p' "$ROOT/.forgejo/module-ci.sh"
    sed -n '/^# The versionCode is the commit count, so a run that published/,/^fi$/p' "$ROOT/.forgejo/module-ci.sh"
    echo 'echo "floor passed"'
} > "$VF/floor.sh"
# The answer goes where -o names. VF_TRANSIENT: a read with --retry first gets a 503 whose body is
# written out, then the answer, as curl does it: a regular -o file is emptied before the retry,
# stdout keeps the error body in front of the answer.
cat > "$VF/bin/curl" <<'EOF'
#!/bin/sh
o=; p=; retry=; for a in "$@"; do [ "$p" = -o ] && o=$a; [ "$a" = --retry ] && retry=1; p=$a; u=$a; done
echo "$u" >> "$VF_REL/calls"
[ -n "${VF_FAIL:-}" ] && exit 22
n=$(printf '%s' "$u" | sed -n 's/.*[?&]page=\([0-9]*\).*/\1/p')
answer() { if [ -f "$VF_PAGES/$n.json" ]; then cat "$VF_PAGES/$n.json"; else printf '[]'; fi; }
if [ -n "${VF_TRANSIENT:-}" ] && [ -n "$retry" ]; then
    echo "curl: (22) The requested URL returned error: 503" >&2
    if [ -n "$o" ]; then printf '{"message":"busy"}' > "$o"; else printf '{"message":"busy"}'; fi
fi
if [ -n "$o" ]; then answer > "$o"; else answer; fi
EOF
chmod 755 "$VF/bin/curl"
# vf_page <case> <page> <json>
vf_page() { mkdir -p "$VF/$1/pages"; printf '%s' "$3" > "$VF/$1/pages/$2.json"; }
rel_json() {  # rel_json <id> <published_at> <versionCode or -> [draft] [line end, default \n]
    local nl="${5:-\\n}"
    local body="Built by module-release #1 from 0123456789ab (fork main).${nl}versionCode $3${nl}sha256 x  y.zip"
    [ "$3" = - ] && body="hand-made release"
    printf '{"id": %s, "tag_name": "v%s", "draft": %s, "published_at": "%s", "body": "%s"}' "$1" "$1" "${4:-false}" "$2" "$body"
}
vf_case() {  # vf_case <case> <VC> <want pass|fail> [message grep]
    local c="$1" vc="$2" want="$3" msg="${4:-}" r=0
    mkdir -p "$VF/$c/rel" "$VF/$c/pages"; : > "$VF/$c/rel/calls"
    env PATH="$VF/bin:$PATH" VF_REL="$VF/$c/rel" VF_PAGES="$VF/$c/pages" ${VF_FAIL_CASE:+VF_FAIL=1} ${VF_TRANSIENT_CASE:+VF_TRANSIENT=1} \
        bash "$VF/floor.sh" "$vc" > "$VF/$c/out" 2>&1 || r=$?
    local got=fail; [ "$r" = 0 ] && grep -q "floor passed" "$VF/$c/out" && got=pass
    if [ "$got" = "$want" ] && { [ -z "$msg" ] || grep -q "$msg" "$VF/$c/out"; } && ! grep -q "unbound variable" "$VF/$c/out"; then
        ok "versionCode floor: $c"
    else
        bad "versionCode floor: $c (got $got, want $want): $(tail -n 1 "$VF/$c/out")"
    fi
}
if ! grep -q '^# The versionCode is the commit count' "$VF/floor.sh"; then
    bad "versionCode floor: block not found in module-ci.sh"
else
    vf_page above 1 "[$(rel_json 12 2026-01-02T10:00:00Z 3384), $(rel_json 11 2026-01-01T10:00:00Z 3364)]"
    vf_case above 3390 pass
    vf_page equal 1 "[$(rel_json 12 2026-01-02T10:00:00Z 3384)]"
    vf_case equal 3384 fail "does not exceed 3384"
    vf_page noline 1 "[$(rel_json 12 2026-01-02T10:00:00Z -), $(rel_json 11 2026-01-01T10:00:00Z 3364)]"
    vf_case noline 3390 fail "cannot be read"
    VF_FAIL_CASE=1 vf_case unreadable 3390 fail "unreadable"
    # a read that curl retried after a 5xx with a body is read as the answer alone
    vf_page transient 1 "[$(rel_json 12 2026-01-02T10:00:00Z 3384)]"
    VF_TRANSIENT_CASE=1 vf_case transient 3390 pass
    vf_page transient-equal 1 "[$(rel_json 12 2026-01-02T10:00:00Z 3384)]"
    VF_TRANSIENT_CASE=1 vf_case transient-equal 3384 fail "does not exceed 3384"
    # the newest release is on page 2 (the list is not in publish order), and a draft is not a release
    vf_page page2 1 "[$(rel_json 10 2026-01-01T10:00:00Z 3300), $(rel_json 13 2026-03-01T10:00:00Z 9999 true)]"
    vf_page page2 2 "[$(rel_json 12 2026-02-01T10:00:00Z 3384)]"
    vf_case page2 3384 fail "does not exceed 3384"
    # equal publish times: the later release (higher id) is the newest, wherever the list puts it
    vf_page tie 1 "[$(rel_json 11 2026-01-02T10:00:00Z 3364), $(rel_json 12 2026-01-02T10:00:00Z 3384)]"
    vf_case tie 3370 fail "does not exceed 3384"
    # a body saved with CRLF line ends still records its versionCode
    vf_page crlf 1 "[$(rel_json 12 2026-01-02T10:00:00Z 3384 false '\r\n')]"
    vf_case crlf 3390 pass
    vf_page crlf-equal 1 "[$(rel_json 12 2026-01-02T10:00:00Z 3384 false '\r\n')]"
    vf_case crlf-equal 3384 fail "does not exceed 3384"
    grep -q 'page=3' "$VF/page2/rel/calls" && ok "versionCode floor: list read until the first empty page" \
        || bad "versionCode floor: list not read to the first empty page ($(tr '\n' ' ' < "$VF/page2/rel/calls"))"
    # the body's lines this script writes are above its first empty line: the newest release's
    # versionCode and commit are not read from the changelog text below it
    nb='Built by module-release #1 from 0123456789ab (fork main).\nversionCode 3384\nsha256 x  y.zip\n\n### Fork fixes after v1-ci1\nBuilt by module-release #9 from 999999999999 (fork main).\nversionCode 9999'
    vf_page notes 1 "[{\"id\": 12, \"tag_name\": \"v12\", \"draft\": false, \"published_at\": \"2026-01-02T10:00:00Z\", \"body\": \"$nb\"}]"
    vf_case notes 3390 pass
    nb='hand-made release\r\n\r\nBuilt by module-release #9 from 999999999999 (fork main).\nversionCode 9999'
    vf_page notes-only 1 "[{\"id\": 12, \"tag_name\": \"v12\", \"draft\": false, \"published_at\": \"2026-01-02T10:00:00Z\", \"body\": \"$nb\"}]"
    vf_case notes-only 3390 fail "cannot be read"
    vf_case empty 1 pass
    # the body as module-ci.sh writes it now (this repository's commit as a link, the zip name as code)
    lb='Built by [module-release #2](https://forge.invalid/example/mod/actions/runs/2) from [0123456789ab](https://forge.invalid/example/mod/commit/0123456789abcdef0123456789abcdef01234567) (fork main).\nversionCode 3384\nsha256 x  `y.zip`'
    vf_page link 1 "[{\"id\": 12, \"tag_name\": \"v12\", \"draft\": false, \"published_at\": \"2026-01-02T10:00:00Z\", \"body\": \"$lb\"}]"
    vf_case link 3390 pass
    vf_page link-equal 1 "[{\"id\": 12, \"tag_name\": \"v12\", \"draft\": false, \"published_at\": \"2026-01-02T10:00:00Z\", \"body\": \"$lb\"}]"
    vf_case link-equal 3384 fail "does not exceed 3384"
    expect "$(cat "$VF/above/rel/prev" 2>/dev/null)" "$(printf 'v12\t0123456789ab')" \
        "versionCode floor: newest release's commit read from a bare \"from <sha12>\" body"
    expect "$(cat "$VF/link/rel/prev" 2>/dev/null)" "$(printf 'v12\t0123456789abcdef0123456789abcdef01234567')" \
        "versionCode floor: newest release's commit read from a linked \"from [<sha12>](...)\" body"
    expect "$(cat "$VF/noline/rel/prev" 2>/dev/null)" "" "versionCode floor: a body with no commit records none"
    expect "$(cat "$VF/notes/rel/prev" 2>/dev/null)" "$(printf 'v12\t0123456789ab')" \
        "versionCode floor: newest release's commit not read from the changelog text below its first empty line"
    floor_line=$(grep -n '^# The versionCode is the commit count' "$ROOT/.forgejo/module-ci.sh" | cut -d: -f1)
    draft_line=$(grep -n '^DRAFT_REQUESTED=1$' "$ROOT/.forgejo/module-ci.sh" | cut -d: -f1)
    [ "${floor_line:-0}" -gt 0 ] && [ "$floor_line" -lt "${draft_line:-0}" ] \
        && ok "versionCode floor: checked before the draft release is requested" \
        || bad "versionCode floor: not before the draft request"
fi

# --- release body (module-ci.sh release): the manager renders it with the upstream repository as the
# base of `#<n>` and bare commit shas, so the run and this repository's commit are links of their own
# and the zip name (which carries a short sha) is code; the versionCode line stays on a line of its own for the floor above.
# Real: the BODY assignment cut from module-ci.sh.
RB="$S/release-body"; mkdir -p "$RB"
sed -n '/^BODY="\$(printf /,/"\$UPDATE_URL")"$/p' "$ROOT/.forgejo/module-ci.sh" > "$RB/body.sh"
RUN_NUMBER=7 SRC_SHA=0123456789abcdef0123456789abcdef01234567 DESC='JingMatrix/Vector@master 7afa2b83a37c' VC=3440 \
    ZIP_SHA="$(printf '0123456789abcdef%.0s' 1 2 3 4)" ZIP_NAME=Vector-v9.9-3440-01234567-example-mod-ci7.zip \
    UPDATE_URL=https://forge.invalid/example/mod/raw/branch/main/.forgejo/update.json \
    SERVER_URL=https://forge.invalid REPOSITORY=example/mod \
    bash -c 'set -eu; . "$1"; printf "%s\n" "$BODY"' _ "$RB/body.sh" > "$RB/body" 2> "$RB/err" || true
expect "$(sed -n 1p "$RB/body")" "Built by [module-release #7](https://forge.invalid/example/mod/actions/runs/7) from [0123456789ab](https://forge.invalid/example/mod/commit/0123456789abcdef0123456789abcdef01234567) (JingMatrix/Vector@master 7afa2b83a37c)." \
    "release body: the run and this repository's commit are links to this forge"
expect "$(sed -n 3p "$RB/body")" "sha256 $(printf '0123456789abcdef%.0s' 1 2 3 4)  \`Vector-v9.9-3440-01234567-example-mod-ci7.zip\`" \
    "release body: the zip name is code"
grep -qx 'versionCode 3440' "$RB/body" && ok "release body: versionCode on a line of its own" \
    || bad "release body: no versionCode line ($(head -c 300 "$RB/body" "$RB/err" | tr '\n' ' '))"

# --- release notes (module-ci.sh release): "Changes since <tag>" lists the first-parent commits of main
# from the newest release's commit to this one, without merges, the side branch a merge brought in or
# commits that touch only the feed files, at most 30, each linked to this forge. Real: the BODY and
# CHANGES assignments cut from module-ci.sh, run in a fixture repository.
RN="$S/release-notes"; mkdir -p "$RN"
sed -n '/^BODY="\$(printf /,/"\$UPDATE_URL")"$/p; /^CHANGES="\$(python3 /,/^\$CHANGES"$/p' "$ROOT/.forgejo/module-ci.sh" > "$RN/notes.sh"
rn_git() { git -C "$RN/repo" -c user.name=t -c user.email=t@example.invalid "$@"; }
rn_commit() { mkdir -p "$RN/repo/$(dirname "$1")"; echo "$RANDOM $2" >> "$RN/repo/$1"; rn_git add -- "$1"; rn_git commit -qm "$2"; }
git init -q -b main "$RN/repo"
rn_commit src/a.txt "first released"; RN_PREV="$(rn_git rev-parse HEAD)"
rn_commit src/b.txt "release: fix the floor left by a0224a9e"
rn_commit .forgejo/update.json "update.json: v9.9-ci1 (versionCode 3440)"
echo '[]' > "$RN/repo/.forgejo/releases.json"; rn_git add -- .forgejo/releases.json; rn_git commit -qm "update.json: feed only"
rn_git checkout -q -b side; rn_commit src/side.txt "side branch commit"; rn_git checkout -q main
rn_git merge -q --no-ff -m "Merge upstream" side
rn_commit README.md "docs: describe the update channel (#12)"
rn_notes() {  # rn_notes <prev file content or -> <src>
    rm -f "$RN/prev"; [ "$1" = - ] || printf '%s\n' "$1" > "$RN/prev"
    (cd "$RN/repo" && RUN_NUMBER=7 SRC_SHA="$2" DESC='fork main' VC=3440 ZIP_SHA=x ZIP_NAME=y.zip \
        UPDATE_URL=https://forge.invalid/example/mod/raw/branch/main/.forgejo/update.json \
        SERVER_URL=https://forge.invalid REPOSITORY=example/mod REL="$RN" UPDATE_JSON_PATH=.forgejo/update.json \
        bash -c 'set -euo pipefail; . "$1"; printf "%s\n" "$BODY"' _ "$RN/notes.sh") > "$RN/body" 2> "$RN/err" || true
}
RN_HEAD="$(rn_git rev-parse HEAD)"; RN_B="$(rn_git log -1 --format=%H --grep='fix the floor')"
rn_notes "$(printf 'v9.9-3439-ci6\t%s' "${RN_PREV:0:12}")" "$RN_HEAD"
if [ "$(sed -n '5,$p' "$RN/body")" = "$(printf '\nChanges since `v9.9-3439-ci6`:\n- docs: describe the update channel (#12) ([%s](https://forge.invalid/example/mod/commit/%s))\n- `release: fix the floor left by a0224a9e` ([%s](https://forge.invalid/example/mod/commit/%s))' \
        "${RN_HEAD:0:8}" "$RN_HEAD" "${RN_B:0:8}" "$RN_B")" ] && grep -qx 'versionCode 3440' "$RN/body"; then
    ok "release notes: first-parent commits since the newest release, linked, feed-only commits, merges and side branches left out"
else
    bad "release notes: $(tr '\n' '|' < "$RN/body") $(tr '\n' ' ' < "$RN/err")"
fi
rn_notes "$(printf 'v9.9-3439-ci6\t%s' "$RN_PREV")" "$RN_HEAD"
grep -qF -- "- docs: describe the update channel (#12) ([${RN_HEAD:0:8}]" "$RN/body" \
    && ok "release notes: a full commit sha (linked body) works as well" || bad "release notes: full sha: $(tr '\n' '|' < "$RN/body")"
rn_notes - "$RN_HEAD"
[ "$(wc -l < "$RN/body")" = 4 ] && ok "release notes: no recorded commit, no list" || bad "release notes: list without a commit: $(tr '\n' '|' < "$RN/body")"
# The recorded commit sits on a branch main never merged, so main still has commits it lacks: without
# the ancestor check they would be listed.
rn_git checkout -q -b other "$RN_PREV"; rn_commit src/other.txt "never merged"; RN_OTHER="$(rn_git rev-parse HEAD)"
rn_git checkout -q main
rn_notes "$(printf 'v9.9-3439-ci6\t%s' "$RN_OTHER")" "$RN_HEAD"
[ "$(wc -l < "$RN/body")" = 4 ] && ok "release notes: a recorded commit that is not in this one's history: no list" \
    || bad "release notes: unrelated base: $(tr '\n' '|' < "$RN/body")"
for i in $(seq 1 33); do rn_commit "src/n$i.txt" "change $i"; done
rn_notes "$(printf 'v9.9-3439-ci6\t%s' "$RN_PREV")" "$(rn_git rev-parse HEAD)"
[ "$(grep -c '^- ' "$RN/body")" = 31 ] && grep -qx -- '- ... and 5 more' "$RN/body" \
    && ok "release notes: at most 30 commits, then a count of the rest" || bad "release notes: cap: $(grep -c '^- ' "$RN/body") rows"

# --- build step (module-ci.sh build): whatever the build user started is killed after the build,
# failed or not. setpriv, kill and chown are stubs. A kill is only ever recorded, never run, not
# even with signal 0: the test user may well be the build uid, and a real `kill -9 -1` ends every
# process of that user on the host. The setpriv stub records the argv of a kill and refuses any
# form but `kill -9 -- -1`; it runs only the build-user half of the script. Every build step goes
# through build_step, which refuses to run unless both stubs are the ones on PATH.
BW="$S/build-mode"; mkdir -p "$BW/bin" "$BW/proc-empty"
cat > "$BW/bin/setpriv" <<'EOF'
#!/bin/sh
case " $* " in
  *" kill "*)
    echo "kill-requested $*" >> "${0%/*}/log"
    env | sed -n 's/^\([^=]*\(TOKEN\|SIGN_\)[^=]*\)=.*/token-seen \1/p' >> "${0%/*}/log"
    case " $* " in *" --clear-groups kill -9 -- -1 ") exit 0 ;; esac
    echo "kill-refused $*" >> "${0%/*}/log"; exit 1 ;;
esac
while [ $# -gt 0 ]; do case "$1" in --*) shift ;; *) break ;; esac; done
# the build user's environment holds none of this test's variables: the one command allowed is
# checked from its own argv
[ "$#" = 4 ] && [ "$1" = bash ] && [ "$2" = "$4/.forgejo/module-ci.sh" ] && [ "$3" = build-user ] && exec "$@"
[ "$#" = 2 ] && [ "$1" = bash ] && case "$2" in */made-up-tests/.forgejo/tests/run.sh) exec "$@" ;; esac
echo "setpriv stub: refused $*" >&2; exit 1
EOF
printf '#!/bin/sh\necho "kill-stub $*" >> "${0%%/*}/log"\nexit 1\n' > "$BW/bin/kill"
printf '#!/bin/sh\nexit 0\n' > "$BW/bin/chown"
chmod 755 "$BW/bin/setpriv" "$BW/bin/kill" "$BW/bin/chown"
# build_step <workspace> [VAR=value...]: module-ci.sh build in <workspace> with the stubs first on
# PATH, a fake /proc without processes and a short kill wait; rc in $rc, output in <workspace>/out.log
build_step() {
    local w="$1"; shift
    rc=0
    if [ "$(PATH="$BW/bin:$PATH" type -P setpriv)" != "$BW/bin/setpriv" ] \
        || [ "$(PATH="$BW/bin:$PATH" type -P kill)" != "$BW/bin/kill" ]; then
        bad "build step in $w: setpriv/kill stubs not first on PATH, not run"; rc=99; return 0
    fi
    # the stubs write through a link beside them: the kill gets no variable of this test
    : > "$w/setpriv.log"; ln -sfn "$w/setpriv.log" "$BW/bin/log"
    (cd "$w" && env PATH="$BW/bin:$PATH" \
        MODULE_CI_PROC="$BW/proc-empty" MODULE_CI_KILL_WAIT=2 "$@" SERVER_URL=https://forge.example \
        REPOSITORY=owner/repo BASE_SHA="$(git rev-parse HEAD)" bash .forgejo/module-ci.sh build "$w") > "$w/out.log" 2>&1 || rc=$?
}
build_case() {
    local name="$1" rc_want="$2" w="$BW/$1"
    mkdir -p "$w/.forgejo"
    cp "$ROOT/.forgejo/module-ci.sh" "$w/.forgejo/"
    # build() sees only the curated build environment, so each case gets its own conf
    if [ "$name" = ok ]; then
        printf 'build() { echo zip > "$OUT/module.zip"; }\n' > "$w/.forgejo/module-ci.conf"
    else
        printf 'build() { echo "stub build failed" >&2; return 1; }\n' > "$w/.forgejo/module-ci.conf"
    fi
    (cd "$w" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm t)
    build_step "$w"; [ "$rc" = 99 ] && return
    local result=missing
    if [ "$name" = ok ]; then [ -f "$w/.ci-out/module.zip" ] && result=zip
    else grep -q "stub build failed" "$w/out.log" && result=stub-failure; fi
    if [ "$([ "$rc" = 0 ] && echo 0 || echo 1)" = "$rc_want" ] && [ "$result" != missing ] \
        && ! grep -q "unbound variable" "$w/out.log" && grep -qx 'kill-requested --reuid=1000 --regid=1000 --clear-groups kill -9 -- -1' "$w/setpriv.log" \
        && ! grep -qv '^kill-requested --reuid=1000 --regid=1000 --clear-groups kill -9 -- -1$' "$w/setpriv.log"; then
        ok "build step $name: exit as expected, build user's processes killed"
    else
        bad "build step $name (rc=$rc, $result, kills: $(grep -c kill-requested "$w/setpriv.log")): $(tail -n 2 "$w/out.log" | tr '\n' ' ')"
    fi
}
build_case ok 0
build_case failed 1
# Gradle's home is the workspace's own, not a directory other repos' builds can write
w="$BW/gradle-home"; mkdir -p "$w/.forgejo"
cp "$ROOT/.forgejo/module-ci.sh" "$w/.forgejo/"
printf 'build() { printf "%%s\\n" "$GRADLE_USER_HOME" > "$OUT/module.zip"; }\n' > "$w/.forgejo/module-ci.conf"
(cd "$w" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm t)
build_step "$w"
if [ "$rc" != 99 ]; then
    expect "$rc:$(cat "$w/.ci-out/module.zip" 2>/dev/null)" "0:$w/.ci-home/gradle" "build step: GRADLE_USER_HOME is the workspace's own"
fi

# The runner gives the Release step, which has the release token, what the command files of the
# Build step hold (forgejo-runner 13.3.0, act/runner/step.go: mode 0666 in one folder). The build
# user must not reach them, a changed one stops the step, and the kill that runs as the build user
# carries none of the step's tokens or signing secrets.
# cmd_case <id> <name> <statements run by build()> <done|text of the error> [setup statements]
cmd_case() {
    local w="$BW/cmd-$1" act="$BW/act-$1" f want got
    mkdir -p "$w/.forgejo" "$act"; chmod 755 "$act"
    for f in env path output state summary; do : > "$act/$f"; chmod 666 "$act/$f"; done
    cp "$ROOT/.forgejo/module-ci.sh" "$w/.forgejo/"
    printf 'ACT=%q\nbuild() { echo zip > "$OUT/module.zip"; stat -c %%a "$ACT"/* > "$OUT/modes"; %s; }\n' "$act" "$3" > "$w/.forgejo/module-ci.conf"
    (cd "$w" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm t)
    local names=(GITHUB_ENV="$act/env" GITHUB_PATH="$act/path" GITHUB_OUTPUT="$act/output" GITHUB_STATE="$act/state" GITHUB_STEP_SUMMARY="$act/summary")
    eval "${5:-:}"
    build_step "$w" GITHUB_ACTIONS=true FORGEJO_TOKEN=made-up GITHUB_TOKEN=made-up SIGN_KEY_PASSWORD=made-up ${names[@]+"${names[@]}"}
    [ "$rc" = 99 ] && return
    if [ "$4" = done ]; then
        want="rc=0 modes=600 600 600 600 600 "
        got="rc=$rc modes=$(tr '\n' ' ' < "$w/.ci-out/modes")"
        grep -q '^kill-requested ' "$w/setpriv.log" || got="$got(no kill recorded)"
        ! grep -q '^token-seen ' "$w/setpriv.log" || got="$got(secrets in the environment of the kill)"
    else
        want="rc=1 error desc=no"
        got="rc=$rc $(grep '^ERROR: ' "$w/out.log" | grep -qF -e "$4" && echo error || echo no-error) desc=$([ -e "$w/.ci-out/desc" ] && echo yes || echo no)"
    fi
    expect "$got" "$want" "build step command files: $2"
}
cmd_case plain "closed to the build user, and no secret in the kill's environment" : done
for f in env path output state summary; do
    cmd_case "add-$f" "a line added to $f stops the step" "echo BASH_ENV=/evil >> \"\$ACT/$f\"" "command files were changed"
done
cmd_case swap "another file in the place of env stops the step" 'cp "$ACT/env" "$ACT/n"; chmod 600 "$ACT/n"; mv "$ACT/n" "$ACT/env"' "command files were changed"
cmd_case folder "a folder others can write in stops the step" : "others can write in the folder" 'chmod 777 "$act"'
cmd_case link "a link stops the step" : "is not a regular file of this user" 'mv "$act/env" "$act/real"; ln -s real "$act/env"'
cmd_case none "a runner that names no files stops the step" : "the runner names no GITHUB_ENV" 'names=()'

# These tests run files that a merge of upstream changes (uninstall.sh, check_translations.py), in
# the job that holds the forge's automatic token and, in module-release, later the release token:
# `module-ci.sh tests` runs them as the build user, with none of the step's variables.
# tests_case <id> <name> <last statement of the made-up run.sh> <rc wanted> <text of the error>
tests_case() {
    local w="$BW/$1/made-up-tests" act="$BW/$1/act" f got
    mkdir -p "$w/.forgejo/tests" "$act"; chmod 755 "$act"
    for f in env path output state summary; do : > "$act/$f"; chmod 666 "$act/$f"; done
    cp "$ROOT/.forgejo/module-ci.sh" "$w/.forgejo/"
    printf 'ACT=%q\n{ compgen -e; stat -c "mode %%a" "$ACT"/*; } > "$ACT/../seen"\n%s\n' "$act" "$3" > "$w/.forgejo/tests/run.sh"
    : > "$w/setpriv.log"; ln -sfn "$w/setpriv.log" "$BW/bin/log"; rc=0
    (cd "$BW/$1" && env PATH="$BW/bin:$PATH" MODULE_CI_PROC="$BW/proc-empty" MODULE_CI_KILL_WAIT=2 GITHUB_ACTIONS=true \
        FORGEJO_TOKEN=made-up GITHUB_TOKEN=made-up X-TOKEN=made-up GITHUB_ENV="$act/env" GITHUB_PATH="$act/path" GITHUB_OUTPUT="$act/output" \
        GITHUB_STATE="$act/state" GITHUB_STEP_SUMMARY="$act/summary" bash "$w/.forgejo/module-ci.sh" tests made-up-tests) > "$w/out.log" 2>&1 || rc=$?
    got="$rc $(grep -qF -e "$5" "$w/out.log" && echo text || echo no-text) $(LC_ALL=C sort -u "$BW/$1/seen" 2>/dev/null | grep -vxE '_|PWD|OLDPWD|SHLVL' | tr '\n' ' ')$(sort -u "$w/setpriv.log" | tr '\n' ' ')"
    expect "$got" "$4 text HOME LANG PATH mode 600 kill-requested --reuid=1000 --regid=1000 --clear-groups kill -9 -- -1 " "tests step: $2"
}
tests_case tests-ok "as the build user, command files closed, no variable of the step, processes ended" 'echo all well' 0 "all well"
tests_case tests-red "a failed test fails the step" 'exit 3' 1 "the tests failed"
tests_case tests-env "a changed command file fails the step" 'echo BASH_ENV=/evil >> "$ACT/env"' 1 "command files were changed"

# Root reads upstream-desc and writes desc in OUT after the build: a link the build user left
# there, or OUT itself replaced by a link, fails the step instead of reaching another file.
build_link_case() {
    local name="$1" body="$2" w="$BW/$1" t="$BW/$1.target"
    mkdir -p "$w/.forgejo" "$t.dir"
    printf 'secret line\n' > "$t"
    cp "$ROOT/.forgejo/module-ci.sh" "$w/.forgejo/"
    printf 'build() { echo zip > "$OUT/module.zip"; T=%q; %s; }\n' "$t" "$body" > "$w/.forgejo/module-ci.conf"
    (cd "$w" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm t)
    build_step "$w"; [ "$rc" = 99 ] && return
    if [ "$rc" != 0 ] && grep -qE 'is not a (regular file|directory)' "$w/out.log" \
        && [ "$(cat "$t")" = "secret line" ] && [ ! -e "$t.dir/desc" ] \
        && { [ -L "$w/.ci-out/desc" ] || [ "$w/.ci-out/desc" -ef "$t" ] || ! grep -qs "secret line" "$w/.ci-out/desc"; }; then
        ok "build step $name: refused, no file outside OUT read or written"
    else
        bad "build step $name (rc=$rc): $(tail -n 1 "$w/out.log")"
    fi
}
build_link_case desc-link 'ln -s "$T" "$OUT/desc"'
build_link_case upstream-desc-link 'ln -s "$T" "$OUT/upstream-desc"'
build_link_case out-link 'cp "$OUT/module.zip" "$T.dir/"; mv "$OUT" "$T.moved"; ln -s "$T.dir" "$OUT"'
# a hard link passes a regular-file test: root's write of desc would land in the linked file
build_link_case desc-hardlink 'ln "$T" "$OUT/desc"'
build_link_case upstream-desc-hardlink 'ln "$T" "$OUT/upstream-desc"'
build_link_case module-zip-hardlink 'rm "$OUT/module.zip"; ln "$T" "$OUT/module.zip"'
# upstream-desc is the source note of prebuilt(): one that build() leaves is not read
desc_case() {  # desc_case <build|prebuilt> <desc wanted> <name>
    local w="$BW/desc-$1"
    mkdir -p "$w/.forgejo"
    cp "$ROOT/.forgejo/module-ci.sh" "$w/.forgejo/"
    printf '%s() { echo zip > "$OUT/module.zip"; echo "made-up note" > "$OUT/upstream-desc"; }\n' "$1" > "$w/.forgejo/module-ci.conf"
    (cd "$w" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm t)
    build_step "$w"; [ "$rc" = 99 ] && return
    expect "$rc:$(cat "$w/.ci-out/desc" 2>/dev/null)" "0:$2" "build step: $3"
}
desc_case prebuilt "made-up note" "the source note of prebuilt() is used"
desc_case build "" "an upstream-desc that build() left is not read"

# --- version of the zip (module-ci.sh release): the build user wrote module.prop, so its versionCode
# and version must be those of the released commit. The statements from the unzip of module.prop to
# VC= are cut from the script; a local repository of two commits.
NW="$S/release-ver"; mkdir -p "$NW/repo" "$NW/rel"
{
    echo 'set -euo pipefail; RUN_NUMBER=7 VERSION_CODE_OFFSET=0 REPOSITORY=owner/re.po; eval "${CONF:-}"'
    sed -n '/^log() {/p; /^die() {/p; /^prop_get() {/p' "$ROOT/.forgejo/module-ci.sh"
    sed -n '/^unzip -p "\$REL\/module.zip" module.prop/,/^VC=/p' "$ROOT/.forgejo/module-ci.sh"
    echo 'echo "$VC|$VERSION"'
} > "$NW/ver.sh"
# unzip is not in the list of what these tests need
mkdir -p "$NW/bin"; printf '#!/bin/sh\nexec python3 -I -c "import sys, zipfile; sys.stdout.buffer.write(zipfile.ZipFile(sys.argv[1]).read(sys.argv[2]))" "$2" "$3"\n' > "$NW/bin/unzip"; chmod 755 "$NW/bin/unzip"
(cd "$NW/repo" && git init -q && for m in a b; do git -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m "$m"; done)
NW_SHA="$(git -C "$NW/repo" rev-parse HEAD)"
# ver_case <name> <versionCode> <version> <want: VC|VERSION or "refused"> [conf]
ver_case() {
    local got
    python3 -I -c 'import sys, zipfile
zipfile.ZipFile(sys.argv[1], "w").writestr("module.prop", "id=x\nversion=%s\nversionCode=%s\n" % (sys.argv[2], sys.argv[3]))' "$NW/rel/module.zip" "$3" "$2"
    got="$(cd "$NW/repo" && env PATH="$NW/bin:$PATH" REL="$NW/rel" SRC_SHA="$NW_SHA" CONF="${5:-}" bash "$NW/ver.sh" 2> "$NW/err")" || got=fails
    [ "$got" != fails ] || ! grep -q '^ERROR: built version' "$NW/err" || got=refused
    expect "$got" "$4" "release version of the zip: $1"
}
ver_case "the commit's own is taken" 2 "v2.2 (2-${NW_SHA:0:8}-owner-re.po)" "2|v2.2 (2-${NW_SHA:0:8}-owner-re.po)-ci7"
ver_case "a longer short hash and another tag name are taken" 2 "v3.0-rc.1_b (2-${NW_SHA:0:12}-owner-re.po)" "2|v3.0-rc.1_b (2-${NW_SHA:0:12}-owner-re.po)-ci7"
ver_case "a versionCode that is not the number of commits is refused" 2147483647 "v2.2 (2-${NW_SHA:0:8}-owner-re.po)" refused
ver_case "another number in the version is refused" 2 "v2.2 (3-${NW_SHA:0:8}-owner-re.po)" refused
ver_case "another commit in the version is refused" 2 "v2.2 (2-00000000-owner-re.po)" refused
ver_case "another repository in the version is refused" 2 "v2.2 (2-${NW_SHA:0:8}-owner-re-po)" refused
ver_case "other text in the version is refused" 2 "v2.2 [x](https://evil.invalid) (2-${NW_SHA:0:8}-owner-re.po)" refused
ver_case "a prebuilt zip keeps its own" 9 "v7" "9|v7-ci7" 'prebuilt() { :; }'

# the release step reads desc and module.zip from OUT through regular():
# cut from module-ci.sh with what it calls
RG="$S/release-regular"; mkdir -p "$RG"
{
    echo 'set -euo pipefail'
    sed -n '/^die() {/p; /^single_file() {/p; /^regular() {/p' "$ROOT/.forgejo/module-ci.sh"
    echo 'regular "$1"'
} > "$RG/regular.sh"
printf 'build output\n' > "$RG/plain"; printf 'other file\n' > "$RG/other"; ln "$RG/other" "$RG/hard"; ln -s "$RG/other" "$RG/soft"
if grep -q '^regular() {' "$RG/regular.sh" && bash "$RG/regular.sh" "$RG/plain" 2>/dev/null \
    && ! bash "$RG/regular.sh" "$RG/hard" 2>/dev/null && ! bash "$RG/regular.sh" "$RG/soft" 2>/dev/null; then
    ok "release step: a build result that is a hard or soft link is refused"
else
    bad "release step: regular() accepts a hard link, a soft link, or not a plain file"
fi

# An upstream branch that cannot be fetched (renamed upstream) stops the build step with an error that
# names the setting, before anything is built. Upstream is a local bare repo with master only.
UPS="$BW/upstream.git"; git init -q --bare "$UPS"
git -C "$BW" init -q upstream-seed && git -C "$BW/upstream-seed" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m up \
    && git -C "$BW/upstream-seed" push -q "$UPS" HEAD:refs/heads/master
w="$BW/renamed"; mkdir -p "$w/.forgejo"
cp "$ROOT/.forgejo/module-ci.sh" "$w/.forgejo/"
printf 'UPSTREAM_URL=%q\nUPSTREAM_BRANCH=renamed\nbuild() { echo zip > "$OUT/module.zip"; }\n' "file://$UPS" > "$w/.forgejo/module-ci.conf"
(cd "$w" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm t)
build_step "$w"
if [ "$rc" != 0 ] && [ "$rc" != 99 ] && grep -q "ERROR: upstream branch 'renamed' of file://.* cannot be fetched: check UPSTREAM_BRANCH" "$w/out.log" \
    && [ ! -e "$w/.ci-out/module.zip" ]; then
    ok "build step: an upstream branch that cannot be fetched is named, nothing built"
else
    bad "build step: unfetchable upstream branch (rc=$rc): $(tail -n 1 "$w/out.log")"
fi
# Upstream code is released only after it was merged (and reviewed) in main: the build step
# merges nothing. Upstream is a local bare repo; the workspace is built on its first commit.
# Upstream at that commit builds; one more upstream commit stops the build before anything is
# built, and nothing of upstream's lands in the workspace.
UP3="$BW/upstream3.git"; git init -q --bare "$UP3"
git -C "$BW" init -q upstream3-seed
(cd "$BW/upstream3-seed" && echo base > base.txt && git add base.txt \
    && git -c user.name=t -c user.email=t@example.invalid commit -qm seed && git push -q "$UP3" HEAD:refs/heads/master)
up_case() {
    local name="$1" w="$BW/$1"
    git clone -q "$UP3" "$w" && mkdir -p "$w/.forgejo"
    cp "$ROOT/.forgejo/module-ci.sh" "$w/.forgejo/"
    printf 'UPSTREAM_URL=%q\nUPSTREAM_BRANCH=master\nbuild() { echo zip > "$OUT/module.zip"; }\n' "file://$UP3" > "$w/.forgejo/module-ci.conf"
    (cd "$w" && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm fork)
}
up_case upstream-merged
build_step "$BW/upstream-merged"
if [ "$rc" != 99 ]; then
    w="$BW/upstream-merged"
    if [ "$rc" = 0 ] && [ -f "$w/.ci-out/module.zip" ]; then
        ok "build step: upstream already in the dispatched commit builds"
    else
        bad "build step: upstream already merged (rc=$rc): $(tail -n 1 "$w/out.log")"
    fi
fi
up_case upstream-ahead
(cd "$BW/upstream3-seed" && echo new > upstream-only.txt && git add upstream-only.txt \
    && git -c user.name=t -c user.email=t@example.invalid commit -qm ahead && git push -q "$UP3" HEAD:refs/heads/master)
w="$BW/upstream-ahead"; base3="$(git -C "$w" rev-parse HEAD)"
build_step "$w"
if [ "$rc" != 99 ]; then
    if [ "$rc" != 0 ] && grep -q "ERROR: upstream has new commits: merge and review them in main first (master " "$w/out.log" \
        && [ ! -e "$w/.ci-out/module.zip" ] && [ ! -e "$w/upstream-only.txt" ] \
        && [ "$(git -C "$w" rev-parse HEAD)" = "$base3" ]; then
        ok "build step: upstream commits not in the dispatched commit stop the build, nothing merged or built"
    else
        bad "build step: upstream ahead was not refused (rc=$rc, HEAD $(git -C "$w" rev-parse --short HEAD)): $(tail -n 1 "$w/out.log")"
    fi
fi

# After the kill the build step waits until no thread of the build uid is left: a fake /proc, each
# entry <pid>/task/<tid>/status (and the leader's own <pid>/status, which a leader-only reader
# would use). A live thread, including one behind a zombie leader, fails the step once the wait
# is over; zombies and other users' threads do not hold it.
fake_task() {  # fake_task <proc> <pid> <tid> <state> <uid>[,<euid>,<suid>] (one uid fills every field)
    local ru eu su
    IFS=, read -r ru eu su <<< "$5"
    mkdir -p "$1/$2/task/$3"
    printf 'Name:\tjava\nState:\t%s (x)\nTgid:\t%s\nPid:\t%s\nUid:\t%s\t%s\t%s\t%s\n' "$4" "$2" "$3" "$ru" "${eu:-$ru}" "${su:-$ru}" "${su:-$ru}" > "$1/$2/task/$3/status"
    [ "$2" = "$3" ] && cp "$1/$2/task/$3/status" "$1/$2/status"
    return 0
}
wait_case() {
    local name="$1" want="$2" w="$BW/wait-$1" p="$BW/wait-$1.proc"; shift 2
    mkdir -p "$w/.forgejo" "$p"
    cp "$ROOT/.forgejo/module-ci.sh" "$w/.forgejo/"
    printf 'build() { echo zip > "$OUT/module.zip"; }\n' > "$w/.forgejo/module-ci.conf"
    (cd "$w" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm t)
    while [ $# -gt 0 ]; do fake_task "$p" $1; shift; done
    build_step "$w" MODULE_CI_PROC="$p" MODULE_CI_KILL_WAIT=1; [ "$rc" = 99 ] && return
    local got=pass
    [ "$rc" = 0 ] || got=fail
    if [ "$got" = "$want" ] && { [ "$want" = pass ] || grep -q 'processes of uid 1000 still run' "$w/out.log"; } \
        && ! grep -qv '^kill-requested --reuid=1000 --regid=1000 --clear-groups kill -9 -- -1$' "$w/setpriv.log"; then
        ok "build step waits for the build user: $name"
    else
        bad "build step waits for the build user: $name (got $got, want $want): $(tail -n 1 "$w/out.log")"
    fi
}
wait_case "live thread of the build uid" fail "4242 4242 S 1000"
wait_case "zombie leader, live second thread" fail "4242 4242 Z 1000" "4242 4243 R 1000"
wait_case "zombies only" pass "4242 4242 Z 1000" "4242 4243 Z 1000"
wait_case "other users only" pass "4242 4242 S 0" "4300 4300 R 2000"
# a thread another user started that runs as the build user (effective or saved uid) holds it too
wait_case "effective uid of the build user" fail "4242 4242 S 0,1000,0"
wait_case "saved uid of the build user" fail "4242 4242 S 0,0,1000"

# --- module-release.yml: the job builds the dispatched commit even when main has moved since.
# Runs the steps whose run text clones or calls `module-ci.sh build`, against a local bare repo
# whose main has a commit after BASE_SHA. The fixture's .forgejo/module-ci.sh is a marker script
# that records which commit's copy ran; the real pipeline is never reachable from here.
WF="$S/workflow"; mkdir -p "$WF/job" "$WF/forge/owner"
git init -q --bare "$WF/forge/owner/repo.git"
git init -q "$WF/seed"
wf_commit() {
    mkdir -p "$WF/seed/.forgejo"
    printf '#!/bin/sh\necho "%s $*" >> "$MARKER_LOG"\n' "$1" > "$WF/seed/.forgejo/module-ci.sh"
    (cd "$WF/seed" && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm "$1")
}
wf_commit dispatched; wf_base="$(git -C "$WF/seed" rev-parse HEAD)"
wf_commit later-on-main
git -C "$WF/seed" push -q "$WF/forge/owner/repo.git" HEAD:refs/heads/main
# run blocks without PyYAML (the CI image has none): `run: |` bodies at the step indent
python3 -I - "$ROOT/.forgejo/workflows/module-release.yml" > "$WF/steps.sh" <<'PY'
import re, sys
steps, cur = [], None
for l in open(sys.argv[1]).read().split("\n"):
    if re.match(r"^      - name:", l):
        cur = {"run": [], "in": False}; steps.append(cur); continue
    if cur is None:
        continue
    if re.match(r"^        run: \|\s*$", l):
        cur["in"] = True; continue
    m = re.match(r"^        run: (.+)$", l)
    if m:
        cur["run"].append(m.group(1)); continue
    if cur["in"]:
        if l.startswith("          ") or not l.strip():
            cur["run"].append(l[10:])
        else:
            cur["in"] = False
for st in steps:
    text = "\n".join(st["run"])
    if "git clone" in text or "module-ci.sh build" in text:
        print("(\n" + text + "\n)")
PY
: > "$WF/marker.log"
if (cd "$WF/job" && env SERVER_URL="file://$WF/forge" REPOSITORY=owner/repo BASE_SHA="$wf_base" \
        MARKER_LOG="$WF/marker.log" sh "$WF/steps.sh") > "$WF/out.log" 2>&1 \
    && [ "$(git -C "$WF/job/src" rev-parse HEAD)" = "$wf_base" ] \
    && [ "$(cat "$WF/marker.log")" = "dispatched build src" ]; then
    ok "module-release.yml: checkout and build use the dispatched commit after main moved"
else
    bad "module-release.yml: dispatched commit not used (ran: $(tr '\n' ';' < "$WF/marker.log") $(tail -n 2 "$WF/out.log" | tr '\n' ' '))"
fi
# the release job runs these tests after the checkout and before the build, in a step without secrets
python3 -I - "$ROOT/.forgejo/workflows/module-release.yml" <<'PY' && ok "module-release.yml: run.sh runs before the build, without secrets" \
    || bad "module-release.yml: run.sh step missing, after the build, or given secrets"
import re, sys
steps = re.split(r"\n      - name:", open(sys.argv[1]).read())
test = [i for i, s in enumerate(steps) if "run: bash src/.forgejo/module-ci.sh tests src" in s]
build = [i for i, s in enumerate(steps) if "module-ci.sh build src" in s]
direct = [s for s in steps if "src/.forgejo/tests/" in s.split("run:")[-1]]  # as root, beside the token
sys.exit(0 if len(test) == 1 and build and test[0] < build[0] and "secrets." not in steps[test[0]] and not direct else 1)
PY

# a tree the daemon walks gets no hard link from the module's own policy: the last rule on
# file:link for each walked label and each domain that can write there is a deny
python3 -I - "$ROOT/zygisk/module/sepolicy.rule" <<'PY' && ok "sepolicy.rule: no domain may hard-link an xposed_data or shell an xposed_file file" \
    || bad "sepolicy.rule: a walked label still grants file link"
import re, sys
rules = []
for line in open(sys.argv[1]):
    line = line.split("#", 1)[0].strip()
    m = re.match(r"(allow|deny)\s+(.*)$", line)
    if not m:
        continue
    terms = re.findall(r"\{[^}]*\}|\S+", m.group(2))
    if len(terms) != 4:
        continue
    rules.append((m.group(1), [t.strip("{}").split() for t in terms]))
covers = lambda names, x: "*" in names or x in names
def last(src, tgt):
    state = None
    for op, (s, t, c, p) in rules:
        if covers(s, src) and covers(t, tgt) and covers(c, "file") and covers(p, "link"):
            state = op
    return state
cases = [(d, "xposed_data") for d in ("untrusted_app", "shell", "isolated_app", "system_server", "platform_app")]
cases.append(("shell", "xposed_file"))
sys.exit(0 if all(last(d, t) in (None, "deny") for d, t in cases) else 1)
PY

# overlapping dispatches queue: a workflow-level concurrency group that does not cancel the run in progress
python3 -I - "$ROOT/.forgejo/workflows/module-release.yml" <<'PY' && ok "module-release.yml: runs queue in one concurrency group" \
    || bad "module-release.yml: no workflow-level concurrency group with cancel-in-progress false"
import re, sys
m = re.search(r"^concurrency:\n((?:[ \t]+.*\n)+)", open(sys.argv[1]).read(), re.M)
block = m.group(1) if m else ""
keys = dict(re.findall(r"^\s+([\w-]+):\s*(\S+)\s*$", block, re.M))
sys.exit(0 if keys.get("group") and keys.get("cancel-in-progress") == "false" else 1)
PY

# --- check.yml: every push to main runs these tests and the static checks, without secrets, in a
# concurrency group of its own, and the release's feed-only commit does not start it. Its run blocks
# are cut from the file like module-release's above: the checkout against the local bare repo (main
# has moved past the pushed commit), the static step against this tree.
CK="$ROOT/.forgejo/workflows/check.yml"
python3 -I - "$CK" <<'PY' && ok "check.yml: push to main only, feed files ignored, kernelsu-ci, own concurrency group, run.sh, no secrets" \
    || bad "check.yml: trigger, runner, concurrency, run.sh step or secrets not as required"
import re, sys
t = open(sys.argv[1]).read()
on = re.search(r"^on:\n((?:[ \t]+.*\n)+)", t, re.M)
on = on.group(1) if on else ""
ignored = re.search(r"^    paths-ignore:\n((?:      - .*\n)+)", on, re.M)
ignored = sorted(l.strip()[2:] for l in ignored.group(1).splitlines()) if ignored else []
conc = re.search(r"^concurrency:\n((?:[ \t]+.*\n)+)", t, re.M)
keys = dict(re.findall(r"^\s+([\w-]+):\s*(\S+)\s*$", conc.group(1), re.M)) if conc else {}
sys.exit(0 if re.fullmatch(r"  push:\n    branches: \[main\]\n    paths-ignore:\n(      - .*\n)+", on)
         and ignored == [".forgejo/releases.json", ".forgejo/update.json"]
         and re.search(r"^    runs-on: kernelsu-ci$", t, re.M)
         and keys.get("group") not in (None, "module-release") and keys.get("cancel-in-progress") == "false"
         and "run: bash src/.forgejo/module-ci.sh tests src\n" in t and "src/.forgejo/tests/" not in t
         and "check_translations.py" not in t and "secrets." not in t and "workflow_dispatch" not in t else 1)
PY
python3 -I - "$CK" > "$WF/check-steps.sh" 2> "$WF/check-steps.err" <<'PY' || true
import re, sys
steps, cur = [], None
for l in open(sys.argv[1]).read().split("\n"):
    if re.match(r"^      - name:", l):
        cur = {"run": [], "in": False}; steps.append(cur); continue
    if cur is None:
        continue
    if re.match(r"^        run: \|\s*$", l):
        cur["in"] = True; continue
    m = re.match(r"^        run: (.+)$", l)
    if m:
        cur["run"].append(m.group(1)); continue
    if cur["in"]:
        if l.startswith("          ") or not l.strip():
            cur["run"].append(l[10:])
        else:
            cur["in"] = False
for st in steps:
    text = "\n".join(st["run"])
    if "git clone" in text:
        print("(\n" + text + "\n)")
print("#static")
for st in steps:
    text = "\n".join(st["run"])
    if "bash -n" in text:
        print("(\n" + text + "\n)")
PY
mkdir -p "$WF/check-job"
sed -n '1,/^#static$/p' "$WF/check-steps.sh" > "$WF/check-checkout.sh"
sed -n '/^#static$/,$p' "$WF/check-steps.sh" > "$WF/check-static.sh"
if (cd "$WF/check-job" && env SERVER_URL="file://$WF/forge" REPOSITORY=owner/repo GITHUB_SHA="$wf_base" sh "$WF/check-checkout.sh") > "$WF/check.out" 2>&1 \
    && [ "$(git -C "$WF/check-job/src" rev-parse HEAD)" = "$wf_base" ]; then
    ok "check.yml: the checkout step checks out the pushed commit after main moved"
else
    bad "check.yml: checkout step: $(tail -n 2 "$WF/check.out" | tr '\n' ' ')"
fi
mkdir -p "$WF/check-tree"; ln -sfn "$ROOT" "$WF/check-tree/src"
if grep -q 'bash -n .forgejo/module-ci.sh' "$WF/check-static.sh" \
    && (cd "$WF/check-tree" && sh "$WF/check-static.sh") > "$WF/check-static.out" 2>&1; then
    ok "check.yml: the static step passes on this tree"
else
    bad "check.yml: static step: $(tail -n 2 "$WF/check-static.out" | tr '\n' ' ')"
fi

for d in manager daemon; do
    python3 -I "$ROOT/manager/tools/check_translations.py" "$ROOT/$d/src/main/res" > "$WF/translations.out" 2>&1 \
        && ok "translations of $d" || bad "translations of $d: $(tail -n 3 "$WF/translations.out" | tr '\n' ' ')"
done

# release env: an environment entry whose name is no shell identifier stays exported in bash and
# reaches every child; release mode must drop it. Real: the start block cut from module-ci.sh, then a
# child (env) that records its environment.
XW="$S/release-xenv"; rm -rf "$XW"; mkdir -p "$XW"
{ echo 'set -euo pipefail'; sed -n '/^# bash hands environment entries whose names are no shell identifier/,/^fi$/p' "$ROOT/.forgejo/module-ci.sh"; echo 'env > "$XENV_OUT"'; } > "$XW/x.sh"
if (cd "$XW" && env 'X-TOKEN=fixture' 'A.B-TOKEN=fixture' XENV_OUT="$XW/env" bash "$XW/x.sh" release) > "$XW/err" 2>&1 && grep -q '^XENV_OUT=' "$XW/env" && ! grep -q -e '^X-TOKEN=' -e '^A\.B-TOKEN=' "$XW/env"; then
    ok "release env: an environment entry whose name is no shell identifier (X-TOKEN=..., A.B-TOKEN=...) reaches no child of release mode, the other variables do"
else
    bad "release env: an environment entry whose name is no shell identifier (X-TOKEN=..., A.B-TOKEN=...) reaches no child of release mode, the other variables do: $(grep -c -e '^X-TOKEN=' -e '^A\.B-TOKEN=' "$XW/env" 2>/dev/null) in the child, $(tail -n 1 "$XW/err")"
fi

# release token (module-ci.sh release): a shell variable of the script only, never in the
# environment of a child. Real: the statements from the RELEASE_TOKEN check through git_auth(),
# cut from module-ci.sh, then api(), git_auth() and a python3 call; stubbed: curl and git, which
# record whether RELEASE_TOKEN is in their environment.
EW="$S/release-env"; mkdir -p "$EW/bin"
{
    echo 'set -euo pipefail'
    echo 'SERVER_URL=https://forge.example REPOSITORY=owner/repo'
    awk '/^: "\$\{RELEASE_TOKEN:\?\}"/ { on = 1 } on { print } on && /^git_auth\(\) \{/ { g = 1 } g && /^}$/ { exit }' \
        "$ROOT/.forgejo/module-ci.sh"
    echo 'api GET /releases > /dev/null'
    echo 'git_auth version > /dev/null'
    echo 'python3 -I -c "import os; print(\"python3\", \"token-in-env\" if \"RELEASE_TOKEN\" in os.environ else \"clean\")" >> "$CALLS"'
} > "$EW/env.sh"
for t in curl git; do
    printf '#!/bin/sh\nif [ -n "${RELEASE_TOKEN+x}${FORGEJO_TOKEN+x}${GITHUB_TOKEN+x}" ]; then echo "%s token-in-env"; else echo "%s clean"; fi >> "$CALLS"\n' "$t" "$t" > "$EW/bin/$t"
    chmod 755 "$EW/bin/$t"
done
: > "$EW/calls"
if ! grep -q '^git_auth() {' "$EW/env.sh" || ! grep -q '^api() {' "$EW/env.sh"; then
    bad "release token: RELEASE_TOKEN check, api() or git_auth() not found in module-ci.sh"
elif env PATH="$EW/bin:$PATH" TMPDIR="$EW" FORGEJO_TOKEN="$(printf 'fixture-%s' forge)" GITHUB_TOKEN="$(printf 'fixture-%s' gh)" CALLS="$EW/calls" RELEASE_TOKEN=made-up-token RUN_NUMBER=7 bash "$EW/env.sh" > "$EW/err" 2>&1 \
    && [ "$(sort "$EW/calls" | tr '\n' ' ')" = "curl clean git clean python3 clean " ]; then
    ok "release token: curl, git and python3 run without RELEASE_TOKEN, FORGEJO_TOKEN or GITHUB_TOKEN in their environment"
else
    bad "release token: in a child's environment: $(sort "$EW/calls" | tr '\n' ' ')$(tail -n 1 "$EW/err")"
fi

# release token, workflow side: the Release step's fetch of module-ci.sh runs without RELEASE_TOKEN,
# module-ci.sh still gets it. Real: the Release step's run block, cut from the workflow; stubbed:
# curl and bash, which record whether RELEASE_TOKEN is in their environment.
SW="$S/release-step"; mkdir -p "$SW/bin"
awk '/- name: Release/ { r = 1; next }
     r && !on && /^ *run: \|/ { match($0, /^ */); ind = RLENGTH + 2; on = 1; next }
     on && /^ *$/ { print ""; next }
     on { if (match($0, /^ */) && RLENGTH >= ind) { print substr($0, ind + 1); next } exit }' \
    "$ROOT/.forgejo/workflows/module-release.yml" > "$SW/step.sh"
for t in curl bash; do
    printf '#!/bin/sh\nif [ -n "${RELEASE_TOKEN+x}${FORGEJO_TOKEN+x}${GITHUB_TOKEN+x}" ]; then echo "%s token-in-env"; else echo "%s clean"; fi >> "%s"\n' "$t" "$t" "$SW/calls" > "$SW/bin/$t"
    chmod 755 "$SW/bin/$t"
done
REALBASH="$(command -v bash)"
: > "$SW/calls"
if ! grep -q 'module-ci.sh release' "$SW/step.sh"; then
    bad "release token: the Release step's run block was not found in the workflow"
elif (cd "$SW" && env PATH="$SW/bin:$PATH" FORGEJO_TOKEN="$(printf 'fixture-%s' forge)" GITHUB_TOKEN="$(printf 'fixture-%s' gh)" RELEASE_TOKEN=made-up-token SERVER_URL=https://forge.invalid \
        REPOSITORY=example/mod BASE_SHA=0123 RUN_NUMBER=7 "$REALBASH" -e step.sh) > "$SW/step.err" 2>&1 \
    && [ "$(tr '\n' ' ' < "$SW/calls")" = "curl clean bash token-in-env " ]; then
    ok "release token: the Release step fetches module-ci.sh without RELEASE_TOKEN, FORGEJO_TOKEN or GITHUB_TOKEN, the script gets it"
else
    bad "release token: Release step children: $(tr '\n' ' ' < "$SW/calls") $(tail -n 1 "$SW/step.err")"
fi

# --- fork strings (strings_fork.xml of manager and manager-ui): every string the fork adds is translated
# into every locale the module has (each values-<locale> with a strings*.xml besides strings_fork.xml:
# manager-ui's locales hold only strings_<area>.xml), with the same format arguments, and none is
# marked translatable="false".
python3 -I - "$ROOT" > "$S/fork-strings.out" <<'PY' || true
import pathlib, re, sys
import xml.etree.ElementTree as ET
root = pathlib.Path(sys.argv[1])
args = lambda t: sorted(re.findall(r"%[0-9]+\$[a-z]", t or ""))
for mod in ("manager", "manager-ui"):
    res = root / mod / "src/main/res"
    base = {e.get("name"): e for e in ET.parse(res / "values/strings_fork.xml").getroot().iter("string")}
    marked = sorted(n for n, e in base.items() if e.get("translatable") == "false")
    print("%s marked %s" % (mod, " ".join(marked) or "none"))
    locales = (d for d in res.glob("values-*") if any(f.name != "strings_fork.xml" for f in d.glob("strings*.xml")))
    for loc in sorted(locales):
        f = loc / "strings_fork.xml"
        got = {e.get("name"): e.text for e in ET.parse(f).getroot().iter("string")} if f.is_file() else {}
        missing = sorted(n for n in base if n not in got)
        wrong = sorted(n for n in base if n in got and args(got[n]) != args(base[n].text))
        if missing or wrong:
            print("%s %s missing %s args %s" % (mod, loc.name, " ".join(missing) or "-", " ".join(wrong) or "-"))
PY
if [ "$(cat "$S/fork-strings.out")" = "$(printf 'manager marked none\nmanager-ui marked none')" ]; then
    ok "fork strings: every key translated in every locale of manager and manager-ui, same format arguments"
else
    bad "fork strings: $(head -n 6 "$S/fork-strings.out" | tr '\n' ';') ($(wc -l < "$S/fork-strings.out") lines)"
fi

# --- README.md (packaged into the zip): a "This fork" section after upstream's text names where the
# fork releases and where the module and the manager look for updates.
python3 -I - "$ROOT/README.md" <<'PY' && ok "README: \"This fork\" section names the releases, update.json and releases.json" \
    || bad "README: no \"This fork\" section after upstream's License naming the releases and both feeds"
import re, sys
t = open(sys.argv[1]).read()
lic, sec = t.find("\n### License\n"), t.find("\n## This fork\n")
body = t[sec:].split("\n## ", 2)[1] if sec >= 0 else ""
sys.exit(0 if 0 <= lic < sec and all(w in body for w in ("/releases", "`.forgejo/update.json`", "`.forgejo/releases.json`", "/issues")) else 1)
PY

# --- issue forms: Forgejo offers the forms of every one of these folders, not only of the first that
# has some (templateDirCandidates in its services/issue/template.go); none asks for a build of
# upstream's GitHub Actions, which this fork's releases do not come from.
expect "$(cd "$ROOT" && grep -rlisE 'GitHub Actions|github\.com/JingMatrix/Vector/actions' \
    {,.forgejo/,.gitea/,.github/,.gitlab/,docs/}{ISSUE_TEMPLATE,issue_template} | tr '\n' ' ')" "" \
    "issue forms: none in a folder Forgejo reads asks for a build of upstream's GitHub Actions"

# --- Gradle wrapper: the release builds with a fresh Gradle home, so every release downloads the
# distribution; the wrapper refuses one whose sha256 differs from distributionSha256Sum.
grep -Eq '^distributionSha256Sum=[0-9a-f]{64}$' "$ROOT/gradle/wrapper/gradle-wrapper.properties" \
    && ok "gradle wrapper pins the distribution's sha256" \
    || bad "gradle wrapper downloads its distribution without distributionSha256Sum"

# --- Gradle dependency verification: every dependency the release build, its tests and the
# ktfmt/lint checks resolve is pinned by sha256 in gradle/verification-metadata.xml (signatures off).
python3 -I - "$ROOT/gradle/verification-metadata.xml" <<'PY' && ok "gradle verification metadata pins dependencies by sha256" \
    || bad "no gradle/verification-metadata.xml pinning dependencies by sha256 with metadata verification on"
import sys, xml.etree.ElementTree as ET
n = "{https://schema.gradle.org/dependency-verification}"
try:
    r = ET.parse(sys.argv[1]).getroot()
except (OSError, ET.ParseError):
    sys.exit(1)
c = r.find(n + "configuration")
on = lambda k: c is not None and (c.findtext(n + k) or "").strip()
groups = {e.get("group") for e in r.iter(n + "component")}
need = {"com.android.tools.build", "com.android.tools.lint", "com.android.tools.smali", "org.jetbrains.kotlinx"}
sys.exit(0 if on("verify-metadata") == "true" and on("verify-signatures") == "false"
         and need <= groups and len(list(r.iter(n + "sha256"))) > 100 else 1)
PY

# module-ci.sh prop_get under pipefail, cut from the script and run as it runs it: the first value of
# a key with many lines (module.prop in the zip is build-user data), not a SIGPIPE exit (status 141,
# no error line) from a reader that quits after line 1
PGD="$S/pipefail"; mkdir -p "$PGD"
{ printf 'id=x\nversion=v1-first\n'; awk 'BEGIN { for (i = 0; i < 40000; i++) print "version=v0-dup" }'; } > "$PGD/module.prop"
pg_out=$(bash -c 'set -euo pipefail; eval "$(sed -n "/^prop_get() /p" "$1")"; v="$(prop_get version "$2")"; echo "v=$v"' _ "$ROOT/.forgejo/module-ci.sh" "$PGD/module.prop" 2>&1) && pg_rc=0 || pg_rc=$?
expect "$pg_rc:$pg_out" "0:v=v1-first" "release: prop_get of a key on 40000 lines under pipefail: the first value, no SIGPIPE exit"

# module-ci.sh notes() and the body lines after it, cut from the script and run in a release clone
# whose update.json names the last release 1.0-ci4: the changelog section headed "... after 1.0-ci4"
# as written (backticks, $, quotes, a versionCode line) after a blank line, not the older section or
# what follows "---"; with no such section the body stays as it was
NTD="$S/notes"
rm -rf "$NTD"; mkdir -p "$NTD"; git init -q "$NTD"
printf '%s\n' '{"version": "1.0-ci4", "versionCode": 5}' > "$NTD/u.json"
printf '%s\n' '# Changelog' '' '### Fork fixes after 1.0-ci3' '' '* an older fix' '' '### Fork fixes after 1.0-ci4' '' \
    '* a `ctl.sh` fix for $HOME "quoted"' 'versionCode 9999' '' '---' '' '## 0.9' '' '* upstream text' > "$NTD/CL.md"
(cd "$NTD" && git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm c)
nt_prog='/^notes() {/,/^\[ -z "$NOTES" \] || BODY=/p'
nt_run() { (cd "$NTD" && CHANGELOG_PATH=CL.md UPDATE_JSON_PATH=u.json SRC_SHA="$(git rev-parse HEAD)" BODY="$(printf 'Built by module-release #1.\nversionCode 6')" \
    bash -c 'set -euo pipefail; eval "$(sed -n "$2" "$1")"; printf "%s" "$BODY"' _ "$ROOT/.forgejo/module-ci.sh" "$nt_prog" 2>&1); }
nt_got=$(nt_run)
nt_want=$(printf '%s\n' 'Built by module-release #1.' 'versionCode 6' '' '### Fork fixes after 1.0-ci4' '' '* a `ctl.sh` fix for $HOME "quoted"' 'versionCode 9999')
printf '%s\n' '{"version": "1.0-ci5", "versionCode": 6}' > "$NTD/u.json"
(cd "$NTD" && git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm c)
nt_none=$(nt_run)
nt_none_want=$(printf 'Built by module-release #1.\nversionCode 6')
expect "$nt_got" "$nt_want" "release body: the changelog section after the last release, as written, after a blank line; not the older one or what follows ---"
expect "$nt_none" "$nt_none_want" "release body: no changelog section after the last release: the body as it was"

# module-ci.sh, the update.json commit after publish: cut from the script with git_auth() and run with
# the conf's release_files() in a clone of a local bare repository. The git on PATH is the real one;
# around a push (or a fetch) it does what PU_CASE names:
#   moved    somebody's commit, with a feed entry of its own, lands on main before the first push
#   lost     the push lands, its reply does not (a second later, so published_at differs)
#   late     the first push fails here and lands after the next fetch
#   refused  every push fails; nofetch: every fetch fails
PU="$S/push-update"; mkdir -p "$PU/bin"
{
    cat <<'EOF'
set -euo pipefail
. "$1"; SERVER_URL=https://example.invalid REPOSITORY=owner/repo RELEASE_TOKEN=made-up-token
VERSION="v9.9 (3200-0123abcd)-ci7" VC=3200 TAG=v9.9-3200-0123abcd-ci7 BODY="Built by module-release #7"
SRC_SHA=0123abcd0123abcd0123abcd0123abcd0123abcd ZIP="$1" ZIP_SHA=x ZIP_URL=https://example.invalid/x.zip
CHANGELOG_URL="" UPDATE_JSON_PATH=.forgejo/update.json SYNC_ROOT_PROP=""
EOF
    sed -n '/^log() {/p; /^die() {/p; /^auth() {/p; /^git_auth() {/,/^}/p; /^# update.json (and the fork-owned/,/^got=""$/p' "$ROOT/.forgejo/module-ci.sh"
} > "$PU/push.sh"
cat > "$PU/bin/git" <<EOF
#!/bin/sh
git() { "$(command -v git)" "\$@"; }
case "\$PU_CASE:\$1" in
  nofetch:fetch) exit 128 ;;
  *:push) echo push >> ../pushes ;;
esac
case "\$PU_CASE:\$1" in
  moved:push) git -C ../other push -q origin HEAD:refs/heads/main ;;
  lost:push) git "\$@"; sleep 1; exit 1 ;;
  late:push) if [ -f ../first ]; then git push -q origin "\$(cat ../first):refs/heads/main"; else git rev-parse HEAD > ../first; sleep 1; exit 1; fi ;;
  refused:push) exit 1 ;;
esac
git "\$@"
EOF
chmod 755 "$PU/bin/git"
pu_git() { git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
# pu_run <case>: prints <exit, 0 or 1> <release commits> <somebody's commits> <versionCode> <feed tags>
# <pushes>; the four in the middle as main has them afterwards
pu_run() {
    local w="$PU/$1" r=0; mkdir -p "$w"
    git init -q --bare -b main "$w/main.git"; git clone -q "$w/main.git" "$w/other" 2>/dev/null
    (cd "$w/other" && git checkout -q -B main && mkdir .forgejo && echo '{"versionCode": 3100}' > .forgejo/update.json \
        && echo '[{"tag_name": "v9.8"}, {"tag_name": "v9.7"}]' > .forgejo/releases.json \
        && git add -A && pu_git commit -qm base && git push -q origin main && git clone -q "$w/main.git" "$w/repo" \
        && echo '[{"tag_name": "by-hand"}, {"tag_name": "v9.8"}, {"tag_name": "v9.7"}]' > .forgejo/releases.json \
        && pu_git commit -qam "somebody's commit")
    : > "$w/pushes"
    (cd "$w/repo" && env PATH="$PU/bin:$PATH" PU_CASE="$1" GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
        GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid bash "$PU/push.sh" "$ROOT/.forgejo/module-ci.conf") > "$w/out" 2>&1 || r=1
    git -C "$w/main.git" log --format=%s main > "$w/log"
    echo "$r $(grep -cxF 'update.json: v9.9 (3200-0123abcd)-ci7 (versionCode 3200)' "$w/log") $(grep -cx "somebody's commit" "$w/log")" \
        "$(git -C "$w/main.git" show main:.forgejo/update.json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["versionCode"])')" \
        "$(git -C "$w/main.git" show main:.forgejo/releases.json | python3 -I -c 'import json,sys; print(",".join(r["tag_name"] for r in json.load(sys.stdin)))')" \
        "$(wc -l < "$w/pushes")"
}
expect "$(pu_run moved)" "0 1 1 3200 v9.9-3200-0123abcd-ci7,by-hand,v9.8,v9.7 2" \
    "update.json commit: main moved before the push: made anew on the new tip, somebody's commit and feed entry kept, the release in the feed once"
expect "$(pu_run lost)" "0 1 0 3200 v9.9-3200-0123abcd-ci7,v9.8,v9.7 1" "update.json commit: a push that landed but reported an error: success, one release commit"
expect "$(pu_run late)" "0 1 0 3200 v9.9-3200-0123abcd-ci7,v9.8,v9.7 2" "update.json commit: a push that landed after the next fetch: success, one release commit"
expect "$(pu_run refused)" "1 0 0 3100 v9.8,v9.7 5" "update.json commit: every push refused: an error after 5 tries"
expect "$(pu_run nofetch)" "1 0 0 3100 v9.8,v9.7 0" "update.json commit: every fetch failed: an error, nothing pushed"

echo
if [ "$fails" = 0 ]; then echo "all checks passed"; else echo "$fails check(s) failed"; exit 1; fi
