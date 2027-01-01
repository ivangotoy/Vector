#!/usr/bin/env bash
# KernelSU module release pipeline of this repo (module repos keep their own copies).
#
#   module-ci.sh tests <workdir>    .forgejo/tests/run.sh as the unprivileged build user
#   module-ci.sh build <workdir>    no forge token: check that upstream is merged, build the zip
#                                   (the build runs as an unprivileged user)
#   module-ci.sh release <workdir>  forge token: version + updateJson into the zip,
#                                   draft -> upload -> download back and verify ->
#                                   publish -> commit update.json (made anew on the new tip, 5
#                                   tries at most, when main moved before the push)
#                                   The release body names the run, the commit, the versionCode,
#                                   the zip's sha256, the commits of main since the newest
#                                   release ("Changes since <tag>", first parent, feed commits left out)
#                                   and the changelog section (CHANGELOG_PATH), if there is one
# The release step runs this script and the config as fetched from the dispatched
# commit, never the copies in the build workspace. A failure before publish
# deletes the draft once the forge confirms it is still one (a lost reply to the
# draft request is logged instead). The release builds the dispatched commit as it is: upstream
# commits that are not in it stop the build (merge and review them in main first), so no
# upstream code reaches a release unreviewed.
#
# Per-repo settings: .forgejo/module-ci.conf (sourced shell)
#   UPSTREAM_URL, UPSTREAM_BRANCH   upstream that must be merged into main before a release ("" = none)
#   ZIP_PREFIX                      release zip name prefix
#   VERSION_CODE_FLOOR              lowest versionCode allowed to release
#   VERSION_CODE_OFFSET             added to the built versionCode (default 0)
#   UPDATE_JSON_PATH                update.json path in main (default .forgejo/update.json)
#   SYNC_ROOT_PROP                  fork-owned module.prop in main kept at the released version
#   CHANGELOG_PATH                  changelog file in the tree ("" = none); its section headed
#                                   "... after <last released version>" goes into the release body
#   build()                         runs in the tree, leaves the module zip at "$OUT/module.zip"
#   prebuilt()                      instead of the upstream check + build: puts an upstream release zip at
#                                   "$OUT/module.zip" and a one-line source note in "$OUT/upstream-desc"
#   release_files()                 optional, release step: writes extra fork-only files for the
#                                   update.json commit (in-app update feeds) and lists them in
#                                   RELEASE_FILES; sees VERSION VC TAG ZIP_NAME ZIP_URL ZIP_SHA ZIP_SIZE
#                                   BUILT_VERSION SRC_SHA BODY CHANGELOG_URL UPDATE_URL
set -euo pipefail
# git has no timeout of its own: a fetch/clone/push whose server stops sending fails after
# 60 s below 1 KiB/s instead of holding the runner until the job timeout (values set by the
# caller are kept)
export GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1024}" GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-60}"

# bash hands environment entries whose names are no shell identifier (X-TOKEN=...) to every child
# and cannot unset them: release mode starts once more with those entries removed (names only, never
# values, in argv); MCI_ENV_CLEAN stops a second round
if [ "${1:-}" = release ] && [ -z "${MCI_ENV_CLEAN:-}" ]; then
    MCI_UNSET=()
    while IFS= read -r -d '' e; do
        [[ "${e%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || MCI_UNSET+=("--unset=${e%%=*}")
    done < "/proc/$$/environ"
    [ "${#MCI_UNSET[@]}" -eq 0 ] || exec env "${MCI_UNSET[@]}" MCI_ENV_CLEAN=1 "$BASH" "$0" "$@"
fi
MODE="${1:?mode}"; WORK="$(cd "${2:?workdir}" && pwd)"
[ "$MODE" = tests ] || : "${SERVER_URL:?}" "${REPOSITORY:?}" "${BASE_SHA:?}"
BUILD_UID=1000
OUT="$WORK/.ci-out"
export GIT_AUTHOR_NAME="Ivan Angelov" GIT_AUTHOR_EMAIL="ivangotoy@gmail.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
# first value of a key; the reader takes all its input (head -n1 would leave sed to die of SIGPIPE
# under pipefail on a key with many lines: status 141, no error line)
prop_get() { sed -n "s/^$1=//p" "$2" | sed -n 1p | tr -d '\r'; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
sedq() { printf '%s' "$1" | sed 's/[\\|&]/\\&/g'; }  # text for the replacement of a s|...|...| command
jget() { python3 -I -c 'import json,sys;d=json.load(sys.stdin)
for k in sys.argv[1].split("."): d=d[int(k)] if k.isdigit() else d[k]
print(d)' "$1"; }
# A build result in OUT: a regular file, not a link, and its only name. OUT belongs to the build
# user, and a hard link it made there to another file would turn root's read or write of the
# result into a read or write of that file.
single_file() { [ -f "$1" ] && [ ! -L "$1" ] && [ "$(stat -c %h -- "$1")" = 1 ]; }
pack_paths() { (cd "$WORK" && zip -qr9 -X "$OUT/module.zip" "$@" -x '*/.gitkeep'); }
load_conf() {
    UPSTREAM_URL="" UPSTREAM_BRANCH="" ZIP_PREFIX="${REPOSITORY#*/}" VERSION_CODE_FLOOR=0 VERSION_CODE_OFFSET=0
    UPDATE_JSON_PATH=".forgejo/update.json" SYNC_ROOT_PROP="" CHANGELOG_PATH=""
    . "$1"
}

CMD_FILES=() CMD_STATE=""
cmd_state() { stat -c '%n %d:%i %f %u:%g' -- "${CMD_FILES[@]}" && sha256sum -- "${CMD_FILES[@]}"; }
# The runner makes its command files with mode 0666 and gives the next step, which has the release
# token, the variables and PATH entries they hold: they are closed to the build user, and after his
# end must be what they were. FORGEJO_* names the same files (forgejo-runner 13.3.0,
# act/runner/step.go)
close_cmd_files() {
    local v f d
    for v in GITHUB_ENV GITHUB_PATH GITHUB_OUTPUT GITHUB_STATE GITHUB_STEP_SUMMARY; do
        f="${!v:-}"
        if [ -z "$f" ]; then
            case "$v:${GITHUB_ACTIONS:-}:${FORGEJO_ACTIONS:-}:" in
                GITHUB_ENV:*true:*|GITHUB_PATH:*true:*) die "the runner names no $v: its command files cannot be closed to the build user" ;;
            esac
            continue
        fi
        [ -f "$f" ] && [ ! -L "$f" ] && [ -O "$f" ] || die "$v: $f is not a regular file of this user"
        d="$(dirname -- "$f")"
        [ -O "$d" ] && [ $((0$(stat -L -c %a -- "$d") & 022)) = 0 ] || die "$v: others can write in the folder of $f"
        chmod 0600 -- "$f"
        CMD_FILES+=("$f")
    done
    [ "${#CMD_FILES[@]}" = 0 ] || CMD_STATE="$(cmd_state)"
}
cmd_files_unchanged() {
    [ -z "$CMD_STATE" ] || [ "$(cmd_state 2>&1)" = "$CMD_STATE" ] || die "the runner's command files were changed by the build user"
}
build_user_left() {
    local s k v r st ids ru eu su proc="${MODULE_CI_PROC:-/proc}"
    for s in "$proc"/[0-9]*/task/[0-9]*/status; do
        st="" ids=""
        { while read -r k v r; do
            case "$k" in State:) st="$v" ;; Uid:) ids="$v $r" ;; esac
        done < "$s"; } 2>/dev/null || continue
        case "$st" in Z|X|"") continue ;; esac
        read -r ru eu su r <<< "$ids"
        if [ "$ru" = "$BUILD_UID" ] || [ "$eu" = "$BUILD_UID" ] || [ "$su" = "$BUILD_UID" ]; then return 0; fi
    done
    return 1
}
# Nothing the build user started outlives the build, whether it failed or not. `--` ends the
# options, so -1 is read as the pid by every kill(1): procps reads a bare `-1` through its
# digit-option special case and util-linux as a pid, which both happen to give pid -1.
# SIGKILL is delivered, not waited for: the build user's processes are looked for until none
# is left, so nothing still writes OUT while root reads it. Every thread is looked at, not only
# the thread group leader: a leader that exited is a zombie while another thread still runs.
# The kill runs as the build user, whose code can read its environment: that holds PATH only, not
# the forge's automatic token.
# MODULE_CI_PROC and MODULE_CI_KILL_WAIT (seconds) are for the offline tests.
end_build_user() {
    local wait_s="${MODULE_CI_KILL_WAIT:-30}" n=0
    while :; do
        env -i PATH="$PATH" setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups kill -9 -- -1 2>/dev/null || true
        build_user_left || break
        [ "$n" -lt "$wait_s" ] || die "processes of uid $BUILD_UID still run ${wait_s}s after the build (MODULE_CI_KILL_WAIT)"
        n=$((n + 1)); sleep 1
    done
}

if [ "$MODE" = tests ]; then
    # The tests run files of the module and the manager that a merge of upstream changes. Like the
    # build they run as the build user, and get none of the step's variables
    close_cmd_files
    env -i PATH="$PATH" HOME=/nonexistent LANG=C.UTF-8 setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups \
        bash "$WORK/.forgejo/tests/run.sh" || tests_rc=$?
    end_build_user
    cmd_files_unchanged
    [ "${tests_rc:-0}" = 0 ] || die "the tests failed"
    exit 0
fi

if [ "$MODE" = build-user ]; then
    # unprivileged part of the build step
    cd "$WORK"; load_conf .forgejo/module-ci.conf
    if declare -F prebuilt >/dev/null; then prebuilt; else build; fi
    exit 0
fi

if [ "$MODE" = build ]; then
    cd "$WORK"; load_conf .forgejo/module-ci.conf
    rm -rf "$OUT"; mkdir -p "$OUT"
    git checkout -q -B main "$BASE_SHA"
    printf '.ci-out/\n.ci-home/\n' >> .git/info/exclude
    DESC=""
    if ! declare -F prebuilt >/dev/null && [ -n "$UPSTREAM_URL" ]; then
        # nothing is merged here: upstream code is released only after it was merged (and
        # reviewed) in main
        log "checking $UPSTREAM_URL $UPSTREAM_BRANCH"
        git fetch -q "$UPSTREAM_URL" "$UPSTREAM_BRANCH" \
            || die "upstream branch '$UPSTREAM_BRANCH' of $UPSTREAM_URL cannot be fetched: check UPSTREAM_BRANCH in .forgejo/module-ci.conf"
        UP_SHA="$(git rev-parse FETCH_HEAD)"
        git merge-base --is-ancestor "$UP_SHA" HEAD \
            || die "upstream has new commits: merge and review them in main first ($UPSTREAM_BRANCH ${UP_SHA:0:12})"
        UP_NAME="${UPSTREAM_URL#https://github.com/}"; UP_NAME="${UP_NAME%.git}"
        DESC="$UP_NAME@$UPSTREAM_BRANCH ${UP_SHA:0:12}"
    fi
    mkdir -p "$WORK/.ci-home"
    chown -R "$BUILD_UID:$BUILD_UID" "$WORK" "$OUT"
    close_cmd_files
    log "building $BASE_SHA as uid $BUILD_UID"
    # Gradle's home is this workspace's own: a shared one is writable by every module repo's build
    # user, and an init script or cached jar one repo's build code leaves there runs in the next
    # repo's build, signing secrets in its environment.
    # The build user gets exactly the variables below. The signing secrets go by environment only,
    # never as argv (an `env -i NAME=value` argv is readable in /proc by other local users): take
    # the export off every other variable (not unset: the caller may export a name this script uses,
    # such as WORK, OUT or BUILD_UID), export these with the builtin, and let env(1) drop by name
    # whatever bash cannot un-export (names that are not identifiers, exported functions).
    (   keep=" PATH JAVA_HOME JAVA_HOME_21 JAVA_HOME_26 SIGN_KEYSTORE_B64 SIGN_KEY_ALIAS SIGN_STORE_PASSWORD SIGN_KEY_PASSWORD SERVER_URL REPOSITORY BASE_SHA GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME "
        drop=()
        for v in $(compgen -e); do
            case "$keep" in *" $v "*) ;; *) export -n "$v" 2>/dev/null || drop+=(-u "$v") ;; esac
        done
        while IFS= read -r -d '' e; do
            [[ "${e%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || drop+=(-u "${e%%=*}")
        done < "/proc/$BASHPID/environ"
        export PATH GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME HOME="$WORK/.ci-home" LANG=C.UTF-8 GRADLE_USER_HOME="$WORK/.ci-home/gradle" \
            JAVA_HOME="${JAVA_HOME:-}" JAVA_HOME_21="${JAVA_HOME_21:-}" JAVA_HOME_26="${JAVA_HOME_26:-}" \
            ANDROID_HOME=/opt/android-sdk ANDROID_SDK_ROOT=/opt/android-sdk \
            SIGN_KEYSTORE_B64="${SIGN_KEYSTORE_B64:-}" SIGN_KEY_ALIAS="${SIGN_KEY_ALIAS:-}" \
            SIGN_STORE_PASSWORD="${SIGN_STORE_PASSWORD:-}" SIGN_KEY_PASSWORD="${SIGN_KEY_PASSWORD:-}" \
            SERVER_URL="$SERVER_URL" REPOSITORY="$REPOSITORY" BASE_SHA="$BASE_SHA" OUT="$OUT"
        exec env ${drop[@]+"${drop[@]}"} setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups \
            bash "$WORK/.forgejo/module-ci.sh" build-user "$WORK"
    ) || build_rc=$?
    end_build_user
    [ "${build_rc:-0}" = 0 ] || die "build failed"
    cmd_files_unchanged
    # OUT belonged to the build user until the kill above: a link left in it would turn the read
    # and the write below into root's read or write of any file. Only a real directory and,
    # for each name, nothing or a regular file are used.
    [ -d "$OUT" ] && [ ! -L "$OUT" ] || die "$OUT is not a directory"
    for f in module.zip upstream-desc desc; do
        [ ! -L "$OUT/$f" ] && { [ ! -e "$OUT/$f" ] || single_file "$OUT/$f"; } || die "$OUT/$f is not a regular file (or has another link)"
    done
    [ -f "$OUT/module.zip" ] || die "build left no $OUT/module.zip"
    declare -F prebuilt >/dev/null && [ -f "$OUT/upstream-desc" ] && DESC="$(head -n1 "$OUT/upstream-desc")"
    printf '%s\n' "$DESC" > "$OUT/desc"
    log "build done"
    exit 0
fi

[ "$MODE" = release ] || die "unknown mode $MODE"
: "${RELEASE_TOKEN:?}" "${RUN_NUMBER:?}"
# the token stays a shell variable: no child process (curl, git, python3, unzip, release_files)
# gets it in its environment
# nor does the forge's automatic token (FORGEJO_TOKEN, GITHUB_TOKEN, in every step's environment),
# which is not used here at all: every *TOKEN* variable loses its export
for v in $(compgen -e); do case "$v" in *TOKEN*) export -n "$v" ;; esac; done
API="$SERVER_URL/api/v1/repos/$REPOSITORY"
# The token never goes into argv: curl reads the header from a 0600 file that is removed
# on exit, git gets it through GIT_CONFIG_* environment variables
AUTH_DIR="$(mktemp -d)"
trap 'rm -rf "$AUTH_DIR"' EXIT
AUTH_H="$AUTH_DIR/header"
(umask 077; printf 'Authorization: token %s\n' "$RELEASE_TOKEN" > "$AUTH_H")
auth() { printf 'Authorization: token %s' "$RELEASE_TOKEN"; }
# Only reads are retried: a retried POST/PATCH/DELETE can repeat a change the forge made.
# The answer goes through a file, not stdout: before a retry curl empties a regular output file,
# while on stdout the body of the retried 5xx stays in front of the answer and breaks its JSON.
api() {
    local m="$1" p="$2" r="" out rc=0; shift 2
    case "$m" in GET|HEAD) r="--retry 3" ;; esac
    out="$(mktemp "$AUTH_DIR/api.XXXXXX")" || return 1
    curl -sS --connect-timeout 30 --max-time 600 --fail-with-body $r -X "$m" -H "@$AUTH_H" -o "$out" "$@" "$API$p" || rc=$?
    cat "$out"; rm -f "$out"
    return "$rc"
}
http_code() { curl -sS --connect-timeout 30 --max-time 600 -o /dev/null -w '%{http_code}' -H "@$AUTH_H" "$API$1"; }
git_auth() {
    (n="${GIT_CONFIG_COUNT:-0}"
     export GIT_CONFIG_COUNT=$((n + 1)) "GIT_CONFIG_KEY_$n=http.extraHeader" "GIT_CONFIG_VALUE_$n=$(auth)"
     git "$@")
}

REL="$(pwd)/rel"
rm -rf "$REL"; mkdir -p "$REL"
git_auth clone -q --branch main "$SERVER_URL/$REPOSITORY.git" "$REL/repo"
cd "$REL/repo"
git cat-file -e "$BASE_SHA^{commit}" && git merge-base --is-ancestor "$BASE_SHA" HEAD || die "base $BASE_SHA not in main"
git show "$BASE_SHA:.forgejo/module-ci.conf" > "$REL/module-ci.conf"
load_conf "$REL/module-ci.conf"

# build results are data owned by the build user: regular files only, checked before use.
# The release is of the dispatched commit itself (the build merges nothing): no sha is read
# from the build
regular() { single_file "$1" || die "$1 is not a regular file (or has another link)"; }
regular "$OUT/desc"; regular "$OUT/module.zip"
SRC_SHA="$BASE_SHA"
# sed reads to the end: a reader that exits after the first line (head -n1) can kill the writer with
# SIGPIPE, and pipefail would stop the release on it
DESC="$(head -c 200 "$OUT/desc" | sed -n 1p | tr -cd '[:print:]')"
cp "$OUT/module.zip" "$REL/module.zip"

# version and updateJson inside the zip
unzip -p "$REL/module.zip" module.prop > "$REL/built.prop" || die "zip has no module.prop at its root"
BUILT_VERSION="$(prop_get version "$REL/built.prop")"
BUILT_VC="$(prop_get versionCode "$REL/built.prop")"
case "$BUILT_VC" in ''|*[!0-9]*) die "built versionCode '$BUILT_VC' is not a number" ;; esac
# The build user wrote them: a versionCode at the top of the range would end updates on every phone,
# and the version text goes into the release and the feeds. Both must be the released commit's
# (module.prop: <tag> (<commits>-<short sha>-<owner>-<repo>))
if ! declare -F prebuilt >/dev/null; then
    n="$(git rev-list --count "$SRC_SHA")"
    [ "$BUILT_VC" = "$n" ] || die "built versionCode $BUILT_VC is not the number of commits, $n"
    [[ "$BUILT_VERSION" =~ ^v[0-9][0-9A-Za-z._-]*\ \("$n"-([0-9a-f]{7,40})-"${REPOSITORY/\//-}"\)$ ]] && [[ "$SRC_SHA" = "${BASH_REMATCH[1]}"* ]] \
        || die "built version '$BUILT_VERSION' is not that of commit $SRC_SHA"
fi
VERSION="$(printf '%s' "$BUILT_VERSION" | sed -E 's/-(fork|ci)[0-9]+$//')-ci$RUN_NUMBER"
VC=$((BUILT_VC + VERSION_CODE_OFFSET))
[ "$VC" -ge "$VERSION_CODE_FLOOR" ] || die "versionCode $VC is below the floor $VERSION_CODE_FLOOR"
# The versionCode is the commit count, so a run that published and then failed before committing
# update.json leaves main where it was, and a new dispatch would publish that versionCode again.
# The newest published release (by publish time, every page of the list read) records its
# versionCode in its body; this one must exceed it. An unreadable list, or a newest release
# without that line, stops the run here, before anything is published.
page=1
while :; do
    api GET "/releases?page=$page&limit=50" > "$REL/releases-$page.json" || die "release list page $page unreadable"
    count="$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d) if isinstance(d, list) else "x")' "$REL/releases-$page.json")" \
        || die "release list page $page is not JSON"
    case "$count" in 0) break ;; x) die "release list page $page is not a list" ;; esac
    page=$((page + 1))
done
rm -f "$REL/prev"
NEWEST_VC="$(python3 -I - "$REL"/releases-*.json <<'PY'
import datetime, json, os, re, sys
rels = [r for p in sys.argv[1:] for r in json.load(open(p))]
pub = [r for r in rels if isinstance(r, dict) and not r.get("draft")]
if not pub:
    sys.exit(0)
when = lambda r: (datetime.datetime.fromisoformat(r["published_at"].replace("Z", "+00:00")), r["id"])
newest = max(pub, key=when)
# the lines this script writes: the body above its first empty line (the changelog section
# below it is never read as them)
head = re.split(r"\r?\n[ \t]*\r?\n", (newest.get("body") or ""), maxsplit=1)[0]
# the commit the newest release was built from, for "Changes since" below: "from <sha12>" (older
# bodies) or "from [<sha12>](<forge>/commit/<sha>)"; none recorded = no list
src = re.search(r"^Built by \[?module-release #[0-9]+(?:\]\([^)\s]*\))? from "
                r"(?:\[[0-9a-f]{7,40}\]\([^)\s]*/commit/([0-9a-f]{40})\)|([0-9a-f]{7,40})\b)",
                head, re.M)
with open(os.path.join(os.path.dirname(sys.argv[1]), "prev"), "w") as f:
    if src:
        f.write("%s\t%s\n" % (newest.get("tag_name") or "", src.group(1) or src.group(2)))
m = re.search(r"^versionCode ([0-9]+)\r?$", head, re.M)
if not m:
    sys.exit(f"newest release {newest.get('tag_name')} records no versionCode line")
print(m.group(1))
PY
)" || die "the newest release's versionCode cannot be read from the release list"
if [ -n "$NEWEST_VC" ] && [ "$VC" -le "$NEWEST_VC" ]; then
    die "versionCode $VC does not exceed $NEWEST_VC of the newest release (a run that published and then failed?): commit to main and dispatch again"
fi
TAG="$(printf '%s' "$VERSION" | sed -E 's/[^A-Za-z0-9._-]+/-/g; s/-+/-/g; s/^-//; s/-$//')"
case "$TAG" in v*) ;; *) TAG="v$TAG" ;; esac
ZIP_NAME="$ZIP_PREFIX-$TAG.zip"
UPDATE_URL="$SERVER_URL/$REPOSITORY/raw/branch/main/$UPDATE_JSON_PATH"
ZIP_URL="$SERVER_URL/$REPOSITORY/releases/download/$TAG/$ZIP_NAME"
CHANGELOG_URL=""
if [ -n "$CHANGELOG_PATH" ] && git cat-file -e "$SRC_SHA:$CHANGELOG_PATH" 2>/dev/null; then
    CHANGELOG_URL="$SERVER_URL/$REPOSITORY/raw/commit/$SRC_SHA/$CHANGELOG_PATH"
fi
log "version $VERSION versionCode $VC tag $TAG"

python3 -I - "$REL/module.zip" "$REL/$ZIP_NAME" "$VERSION" "$VC" "$UPDATE_URL" <<'PY'
import hashlib, sys, zipfile
src, dst, version, vc, url = sys.argv[1:]
zin = zipfile.ZipFile(src)
lines, seen = [], set()
for line in zin.read("module.prop").decode().splitlines():
    k = line.split("=", 1)[0]
    if k in ("version", "versionCode", "updateJson"):
        if k in seen:
            continue
        seen.add(k)
        line = f"{k}=" + {"version": version, "versionCode": vc, "updateJson": url}[k]
    lines.append(line)
for k, v in (("version", version), ("versionCode", vc), ("updateJson", url)):
    if k not in seen:
        lines.append(f"{k}={v}")
prop = ("\n".join(lines) + "\n").encode()
# install-time checks that pin module.prop (module.prop.sha256, verify scripts listing
# its sha256) are updated by replacing the old hash wherever an entry holds it
old_h = hashlib.sha256(zin.read("module.prop")).hexdigest().encode()
new_h = hashlib.sha256(prop).hexdigest().encode()
with zipfile.ZipFile(dst, "w") as zout:
    for info in zin.infolist():
        data = zin.read(info)
        if info.filename == "module.prop":
            data = prop
        elif old_h in data:
            data = data.replace(old_h, new_h)
            print(f"==> module.prop hash updated in {info.filename}", file=sys.stderr)
        zi = zipfile.ZipInfo(info.filename, info.date_time)
        zi.compress_type, zi.external_attr, zi.create_system = info.compress_type, info.external_attr, info.create_system
        zout.writestr(zi, data, compresslevel=9 if info.compress_type == zipfile.ZIP_DEFLATED else None)
# every <file>.sha256 entry must hold the hash of <file>
z = zipfile.ZipFile(dst)
names = set(z.namelist())
for n in names:
    if n != "module.prop" and old_h != new_h and old_h in z.read(n):
        sys.exit(f"{n} still holds the old module.prop hash")
for n in names:
    if n.endswith(".sha256") and n[:-7] in names:
        want = z.read(n).decode().split()[0].strip()
        got = hashlib.sha256(z.read(n[:-7])).hexdigest()
        if want != got:
            sys.exit(f"sidecar {n} does not match {n[:-7]}")
PY
ZIP="$REL/$ZIP_NAME"
unzip -tq "$ZIP" >/dev/null || die "zip test failed"
[ "$(unzip -p "$ZIP" module.prop | prop_get updateJson /dev/stdin)" = "$UPDATE_URL" ] || die "updateJson not set"
ZIP_SHA="$(sha "$ZIP")"
log "zip $ZIP_NAME sha256 $ZIP_SHA"

RELEASE_ID="" PUBLISHED=0 DRAFT_REQUESTED=0
cleanup() {
    rc=$?
    if [ "$rc" -ne 0 ] && [ -z "$RELEASE_ID" ] && [ "$DRAFT_REQUESTED" = 1 ]; then
        # a rejected request, or one the forge applied with its reply lost: no id to delete by
        log "failure: the draft request for $TAG failed or its reply was lost; the forge may hold that draft: check it by hand"
    fi
    if [ "$rc" -ne 0 ] && [ -n "$RELEASE_ID" ] && [ "$PUBLISHED" != 1 ]; then
        # a publish PATCH whose reply was lost may still have been applied: delete only a confirmed draft
        draft="$(api GET "/releases/$RELEASE_ID" | jget draft || true)"
        if [ "$draft" = True ]; then
            log "failure before publish: deleting draft release $RELEASE_ID"
            api DELETE "/releases/$RELEASE_ID" >/dev/null || true
        else
            log "failure: release $RELEASE_ID not deleted (draft state '${draft:-unreadable}'): check it by hand"
        fi
    fi
    rm -rf "$AUTH_DIR"
    exit "$rc"
}
trap cleanup EXIT

# draft release, upload, download back, verify
[ "$(http_code "/releases/tags/$TAG")" = 404 ] || die "release $TAG exists (or the check failed)"
[ "$(http_code "/tags/$TAG")" = 404 ] || die "tag $TAG exists (or the check failed)"
# The manager renders this body with the upstream repository as the base of `#<n>` and bare commit
# shas (ReleaseMarkdown.kt linkReferences): the run and this repository's commit are written as links
# of their own (the run number is the run's index in this repository's actions/runs/<n>) and the zip
# name, which carries a short sha, as code, so none of them is linked to an upstream issue or commit.
BODY="$(printf 'Built by [module-release #%s](%s) from [%s](%s) (%s).\nversionCode %s\nsha256 %s  `%s`\nupdateJson %s' \
    "$RUN_NUMBER" "$SERVER_URL/$REPOSITORY/actions/runs/$RUN_NUMBER" "${SRC_SHA:0:12}" "$SERVER_URL/$REPOSITORY/commit/$SRC_SHA" \
    "${DESC:-fork main}" "$VC" "$ZIP_SHA" "$ZIP_NAME" "$UPDATE_URL")"
# What changed since the newest release: the first-parent commits of main from its commit to this
# one, leaving out commits that touch only the feed files a release commits (update.json and
# releases.json), at most 30. Commits are links to this forge; a subject with a sha-like word is
# code, so the manager does not link that word to an upstream commit. No list when the newest
# release records no commit, or that commit is not in this one's history.
CHANGES="$(python3 -I - "$REL/prev" "$SRC_SHA" "$SERVER_URL/$REPOSITORY" "$UPDATE_JSON_PATH" .forgejo/releases.json <<'PY'
import re, subprocess, sys
prev_file, src, base, *feeds = sys.argv[1:]
try:
    tag, prev = open(prev_file).read().rstrip("\n").split("\t")
except (OSError, ValueError):
    sys.exit(0)
git = lambda *a: subprocess.run(["git", *a], capture_output=True, text=True)
r = git("rev-parse", "--verify", "-q", prev + "^{commit}")
if r.returncode or git("merge-base", "--is-ancestor", r.stdout.strip(), src).returncode:
    sys.exit(0)
log = git("log", "--first-parent", "--no-merges", "--format=%H%x00%s", r.stdout.strip() + ".." + src,
          "--", ".", *(":(exclude)" + f for f in feeds))
if log.returncode:
    sys.exit(0)
rows = [l.split("\0", 1) for l in log.stdout.splitlines() if "\0" in l]
if not rows:
    sys.exit(0)
out = ["Changes since `%s`:" % tag.replace("`", "'")]
for full, subject in rows[:30]:
    if re.search(r"\b(?=[0-9a-f]*[a-f])[0-9a-f]{7,40}\b", subject):
        subject = "`%s`" % subject.replace("`", "'")
    out.append("- %s ([%s](%s/commit/%s))" % (subject, full[:8], base, full))
if len(rows) > 30:
    out.append("- ... and %d more" % (len(rows) - 30))
print("\n".join(out))
PY
)" || CHANGES=""
[ -z "$CHANGES" ] || BODY="$BODY

$CHANGES"
# notes - the section of CHANGELOG_PATH at SRC_SHA headed "... after <V>", V the version
# main's UPDATE_JSON_PATH names (the last release), up to the next heading or "---", cut
# (at a whole character) where it would take more than 60000 characters JSON-escaped:
# the body goes to python3 and, escaped in the request, to curl as one argument each, and
# Linux refuses one over 128 KiB (a non-ASCII character is 6 escaped, 3 UTF-8 bytes);
# nothing when there is no such section or it cannot be read
notes() {
    local prev
    [ -n "$CHANGELOG_PATH" ] || return 0
    prev="$(git show "HEAD:$UPDATE_JSON_PATH" 2>/dev/null | python3 -I -c 'import json,sys
d=json.load(sys.stdin); v=d.get("version") if isinstance(d,dict) else None
print(v if isinstance(v,str) else "")')" || return 0
    [ -n "$prev" ] || return 0
    git show "$SRC_SHA:$CHANGELOG_PATH" 2>/dev/null | python3 -I -c 'import json,re,sys
want=re.compile(r"#{2,6} .* after "+re.escape(sys.argv[1])+r"[ \t]*")
out=None
for line in sys.stdin.read().splitlines():
    if out is None:
        if want.fullmatch(line): out=[line]
    elif re.match(r"#{1,6} |---[ \t]*$", line): break
    else: out.append(line)
if out:
    s="\n".join(out).strip(); n=0
    for i,c in enumerate(s):
        n+=len(json.dumps(c))-2
        if n>60000: s=s[:i]; break
    print(s)' "$prev"
}
# this release's changelog section after a blank line (the release list's versionCode lines are read
# only above it)
NOTES="$(notes)" || NOTES=""
[ -z "$NOTES" ] || BODY="$BODY"$'\n\n'"$NOTES"
REQ="$(python3 -I -c 'import json,sys;print(json.dumps({"tag_name":sys.argv[1],"target_commitish":"main","name":sys.argv[2],"body":sys.argv[3],"draft":True}))' "$TAG" "$ZIP_PREFIX $VERSION" "$BODY")"
DRAFT_REQUESTED=1
RELEASE_ID="$(api POST /releases -H 'Content-Type: application/json' -d "$REQ" | jget id)"
log "draft release $RELEASE_ID, uploading $ZIP_NAME"
ASSET_ID="$(api POST "/releases/$RELEASE_ID/assets?name=$ZIP_NAME" -F "attachment=@$ZIP" | jget id)"
ASSET_URL="$(api GET "/releases/$RELEASE_ID/assets/$ASSET_ID" | jget browser_download_url)"
log "downloading back $ASSET_URL"
curl -sSL --connect-timeout 30 --max-time 600 --fail-with-body -H "@$AUTH_H" -o "$REL/back.zip" "$ASSET_URL"
[ "$(sha "$REL/back.zip")" = "$ZIP_SHA" ] || die "downloaded asset sha256 differs"
unzip -tq "$REL/back.zip" >/dev/null || die "downloaded asset fails zip test"

# publish at the built commit
REQ="$(python3 -I -c 'import json,sys;print(json.dumps({"draft":False,"target_commitish":sys.argv[1]}))' "$SRC_SHA")"
api PATCH "/releases/$RELEASE_ID" -H 'Content-Type: application/json' -d "$REQ" >/dev/null
PUBLISHED=1
TAG_SHA="$(api GET "/tags/$TAG" | jget commit.sha)"
[ "$TAG_SHA" = "$SRC_SHA" ] || die "published tag $TAG points at $TAG_SHA, expected $SRC_SHA"
for i in 1 2 3 4 5; do curl -fsSL --connect-timeout 30 --max-time 600 -o "$REL/anon.zip" "$ZIP_URL" && break; sleep 5; done
[ "$(sha "$REL/anon.zip")" = "$ZIP_SHA" ] || die "anonymous download of $ZIP_URL differs"
log "published $TAG"

# update.json (and the fork-owned module.prop) in main. A commit that lands between the fetch and
# the push makes the forge refuse the push: each try makes the commit anew on main as fetched then.
# A push that failed here may still have landed (its reply lost), even after the next fetch: any
# commit of an earlier try that main contains ends the tries.
made="" pushed=0
for attempt in 1 2 3 4 5; do
    git_auth fetch -q origin main || { log "fetch of main failed (attempt $attempt)"; continue; }
    for c in $made; do
        if git merge-base --is-ancestor "$c" FETCH_HEAD; then pushed=1; break 2; fi
    done
    git checkout -q -B main FETCH_HEAD
    mkdir -p "$(dirname "$UPDATE_JSON_PATH")"
    python3 -I - "$UPDATE_JSON_PATH" "$VERSION" "$VC" "$ZIP_URL" "$CHANGELOG_URL" <<'PY'
import json, sys
path, version, vc, zip_url, changelog = sys.argv[1:]
with open(path, "w") as f:
    f.write(json.dumps({"version": version, "versionCode": int(vc), "zipUrl": zip_url, "changelog": changelog}, indent=2) + "\n")
PY
    git add -- "$UPDATE_JSON_PATH"
    if declare -F release_files >/dev/null; then
        RELEASE_FILES="" ZIP_SIZE="$(stat -c %s "$ZIP")"
        release_files
        for f in $RELEASE_FILES; do git add -- "$f"; done
    fi
    if [ -n "$SYNC_ROOT_PROP" ]; then
        sed -i -E "s|^version=.*|version=$(sedq "$VERSION")|; s|^versionCode=.*|versionCode=$VC|; s|^updateJson=.*|updateJson=$(sedq "$UPDATE_URL")|" "$SYNC_ROOT_PROP"
        git add -- "$SYNC_ROOT_PROP"
    fi
    git commit -q -m "update.json: $VERSION (versionCode $VC)"
    made="$made $(git rev-parse HEAD)"
    if git_auth push -q origin HEAD:refs/heads/main; then pushed=1; break; fi
    log "push of update.json failed (attempt $attempt)"
done
[ "$pushed" = 1 ] || die "push of update.json failed"
got=""
for i in 1 2 3 4 5; do
    got="$(curl -fsS --connect-timeout 30 --max-time 600 "$UPDATE_URL" | jget versionCode || true)"
    [ "$got" = "$VC" ] && break; sleep 5
done
[ "$got" = "$VC" ] || die "$UPDATE_URL answers versionCode '$got', expected $VC"
log "done: $UPDATE_URL -> $TAG"
