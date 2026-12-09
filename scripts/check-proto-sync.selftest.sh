#!/usr/bin/env bash
#
# Runs check-proto-sync.sh against a throwaway "server" and "client", and asserts
# its exit code and the files it names, for every way the check can fail. The
# server is a local git repository reached over file://, the GitHub compare API is
# answered by a stand-in computed from that same repository, and one git
# subcommand at a time can be made to fail (diff can be made to fail with it), so
# no network is used. A canary proves that these assertions can fail.
#
# Usage: check-proto-sync.selftest.sh [path/to/check-proto-sync.sh]

set -uo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "$0")" && pwd)"
CHECK="${1:-$HERE/check-proto-sync.sh}"
[ -f "$CHECK" ] || { echo "checker not found: $CHECK" >&2; exit 2; }
CHECK="$(cd "$(dirname "$CHECK")" && pwd)/$(basename "$CHECK")"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# Neither the fixtures nor the checker under test see the developer's global git
# configuration: a signing setting or a credential helper on one machine must not
# change what this test does.
: >"$WORK/gitconfig"
export GIT_CONFIG_GLOBAL="$WORK/gitconfig"
REAL_GIT="$(command -v git)"; export REAL_GIT   # the stand-in for git hands on to it
SERVER="$WORK/server"      # stands in for nam20485/OdbDesign
CLIENT="$WORK/client"
LOCK="$WORK/proto-sync.lock"
FAKEBIN="$WORK/bin"        # holds the stand-ins for the compare API and for git

commit_in() {  # commits everything in the server tree; prints the commit id
  git -C "$SERVER" add -A >/dev/null
  git -C "$SERVER" -c user.name=selftest -c user.email=selftest@example.invalid commit -q -m "$1" >/dev/null
  git -C "$SERVER" rev-parse HEAD
}

crlf_text() {  # stdin, each line ending in CR LF instead of LF
  local line
  while IFS= read -r line || [ -n "$line" ]; do printf '%s\r\n' "$line"; done
}

write_protos() {  # <dir> [replacement a.proto]: the three original stand-in protos
  mkdir -p "$1/OdbDesignLib/protoc" "$1/OdbDesignServer/protoc/grpc"
  printf 'syntax = "proto3";\npackage a;\nmessage A { int32 n = 1; }\n' > "$1/OdbDesignLib/protoc/a.proto"
  printf 'syntax = "proto3";\npackage b;\nmessage B { string s = 1; }\n' > "$1/OdbDesignLib/protoc/b.proto"
  printf 'syntax = "proto3";\nimport "a.proto";\nservice S { rpc Call(A) returns (B); }\n' \
    > "$1/OdbDesignServer/protoc/grpc/service.proto"
  if [ -n "${2:-}" ]; then printf '%s' "$2" > "$1/OdbDesignLib/protoc/a.proto"; fi
}

# ---- the stand-in server: nine commits on branch "dev" ----------------------------------------
#   c1 base | c2 changes a.proto | c3 adds c.proto, a.proto as in c1 | c4 is three commits past
#   c1, protos as in c1
#   c5 no protos | c6 only unusually named protos | c7 the ordinary three and the unusual ones
#   c8 the ordinary three and a proto whose name holds a tab | c9 the ordinary three, with
#   a.proto holding CRLF line endings | c10 the ordinary three and a proto whose name holds
#   a newline | c11 the ordinary three, a.proto CRLF at n=5 | c12 a.proto edited on the
#   server (n=4) | c13 c.proto added on the server, a.proto as in c12
git init -q -b dev "$SERVER"
write_protos "$SERVER"
c1="$(commit_in c1)"
write_protos "$SERVER" $'syntax = "proto3";\npackage a;\nmessage A { int32 n = 1; int64 total_records = 2; }\n'
c2="$(commit_in c2)"
write_protos "$SERVER"   # a.proto as in c1, so that c3 differs from c1 by the added file alone
printf 'syntax = "proto3";\npackage c;\nmessage C { bool ok = 1; }\n' > "$SERVER/OdbDesignLib/protoc/c.proto"
c3="$(commit_in c3)"
write_protos "$SERVER"
rm "$SERVER/OdbDesignLib/protoc/c.proto"
printf 'not a proto\n' > "$SERVER/README.md"
c4="$(commit_in c4)"
rm "$SERVER"/OdbDesignLib/protoc/*.proto "$SERVER"/OdbDesignServer/protoc/grpc/service.proto
c5="$(commit_in c5)"   # the server has no protos at all
# names that are unusual for git or for shell code: a non-ASCII byte, a double quote,
# a backslash (all C-quoted in git's line output), and a space
for odd in 'naïve.proto' 'a"b.proto' 'back\slash.proto' 'with space.proto'; do
  printf 'syntax = "proto3";\n' > "$SERVER/OdbDesignLib/protoc/$odd"
done
c6="$(commit_in c6)"   # the server has no ordinary protos, only unusually named ones
write_protos "$SERVER"
c7="$(commit_in c7)"   # the ordinary three and the four unusual ones
write_protos "$SERVER"
rm "$SERVER"/OdbDesignLib/protoc/naïve.proto "$SERVER"/OdbDesignLib/protoc/'a"b.proto' \
   "$SERVER"/OdbDesignLib/protoc/'back\slash.proto' "$SERVER"/OdbDesignLib/protoc/'with space.proto'
printf 'syntax = "proto3";\npackage t;\n' > "$SERVER/OdbDesignLib/protoc/ta"$'\t'"b.proto"
c8="$(commit_in c8)"   # the ordinary three and a proto whose name holds a tab
rm "$SERVER/OdbDesignLib/protoc/ta"$'\t'"b.proto"
printf 'syntax = "proto3";\npackage a;\nmessage A { int32 n = 1; }\n' | crlf_text > "$SERVER/OdbDesignLib/protoc/a.proto"
c9="$(commit_in c9)"   # the ordinary three, a.proto with CRLF line endings
write_protos "$SERVER"
printf 'syntax = "proto3";\npackage n;\n' > "$SERVER/OdbDesignLib/protoc/na"$'\n'"me.proto"
c10="$(commit_in c10)"   # the ordinary three and a proto whose name holds a newline
rm "$SERVER/OdbDesignLib/protoc/na"$'\n'"me.proto"
write_protos "$SERVER"
printf 'syntax = "proto3";\npackage a;\nmessage A { int32 n = 5; }\n' | crlf_text > "$SERVER/OdbDesignLib/protoc/a.proto"
c11="$(commit_in c11)"   # the ordinary three, a.proto CRLF at n=5: the server moved on from c9
write_protos "$SERVER"
printf 'syntax = "proto3";\npackage a;\nmessage A { int32 n = 4; }\n' > "$SERVER/OdbDesignLib/protoc/a.proto"
c12="$(commit_in c12)"   # a.proto edited on the server
printf 'syntax = "proto3";\npackage c;\nmessage C { bool ok = 1; }\n' > "$SERVER/OdbDesignLib/protoc/c.proto"
c13="$(commit_in c13)"   # c.proto added on the server, a.proto as in c12
# what GitHub allows on the real server: partial clones, and fetching a commit by its id
git -C "$SERVER" config uploadpack.allowFilter true
git -C "$SERVER" config uploadpack.allowAnySHA1InWant true

server_head() { git -C "$SERVER" update-ref refs/heads/dev "$1"; }

mkclient() {  # <server commit>: the server's protos at that commit, vendored the way this repo vendors them
  rm -rf "$CLIENT"
  PDIR="$CLIENT/vendored"   # the plain tree is rebuilt, so it is the one under test again
  mkdir -p "$CLIENT/vendored" "$CLIENT/stage"
  PCLIENT="$(cd "$CLIENT" && pwd -P)"   # what the checker prints: it resolves the path
  local dirs=() d
  for d in OdbDesignLib/protoc OdbDesignServer/protoc/grpc; do
    git -C "$SERVER" cat-file -e "$1:$d" 2>/dev/null && dirs+=("$d")
  done
  [ "${#dirs[@]}" -gt 0 ] && git -C "$SERVER" archive "$1" "${dirs[@]}" | tar -x -C "$CLIENT/stage"
  if [ -d "$CLIENT/stage/OdbDesignLib/protoc" ]; then mv "$CLIENT"/stage/OdbDesignLib/protoc/*.proto "$CLIENT/vendored/"; fi
  if [ -d "$CLIENT/stage/OdbDesignServer/protoc/grpc" ]; then
    mkdir -p "$CLIENT/vendored/grpc"
    mv "$CLIENT"/stage/OdbDesignServer/protoc/grpc/*.proto "$CLIENT/vendored/grpc/"
  fi
  rm -rf "$CLIENT/stage"
}

mklock() {  # <commit> | none | malformed | crlf <commit> | twice <commit> <commit>
  case "$1" in
    none)      rm -f "$LOCK" ;;
    malformed) printf 'commit=not-a-commit\n' > "$LOCK" ;;
    crlf)      printf '# Server commit these protos were copied from.\r\ncommit=%s\r\n' "$2" > "$LOCK" ;;
    twice)     printf '# Server commit these protos were copied from.\ncommit=%s\ncommit=%s\n' "$2" "$3" > "$LOCK" ;;
    *)         printf '# Server commit these protos were copied from.\ncommit=%s\n' "$1" > "$LOCK" ;;
  esac
}

mkrepo() {  # <dir>: a git repository holding what is under <dir>/vendored, converting line endings to LF on check-in
  git init -q "$1/repo"
  cp -r "$1/vendored" "$1/repo/vendored"
  printf '*.proto text eol=lf\n' > "$1/repo/.gitattributes"
  git -C "$1/repo" add -A >/dev/null 2>&1
  git -C "$1/repo" -c user.name=selftest -c user.email=selftest@example.invalid commit -q -m base >/dev/null
}

# ---- stand-in for `gh api repos/<repo>/compare/<a>...<b>` --------------------------------------
# Answers from the fixture repository itself; fails on anything else.
mkdir -p "$FAKEBIN"
cat >"$FAKEBIN/gh" <<STANDIN
#!/usr/bin/env bash
set -euo pipefail
[ -n "\${STANDIN_FAIL:-}" ] && exit 1
[ "\${1:-}" = api ] && [ "\${3:-}" = --jq ] || { echo "stand-in gh: unexpected arguments: \$*" >&2; exit 3; }
range="\${2##*compare/}"
a="\${range%%...*}"; b="\${range##*...}"
jq -n --argjson ahead "\$(git -C "$SERVER" rev-list --count "\$a..\$b")" '{ahead_by: \$ahead, files: []}' | jq "\$4"
STANDIN
chmod +x "$FAKEBIN/gh"

# ---- stand-in for git: one subcommand is made to fail, everything else is git -------------
# It goes in front on PATH only for the cases that ask for it. FAILSUB names the
# subcommand; FAILSUB="<subcommand>:<text>" narrows it to the calls where an
# argument holds that text. Options that take a value are skipped, so that
# `-C <dir> <subcommand>` still finds the subcommand.
cat >"$FAKEBIN/git" <<'STANDIN'
#!/usr/bin/env bash
REAL_GIT="${REAL_GIT:?}"
sub="${FAILSUB:-}"; needle=""
case "$FAILSUB" in *:*) sub="${FAILSUB%%:*}"; needle="${FAILSUB#*:}" ;; esac
skip=0; called=""; hit=""
for arg in "$@"; do
  if [ "$skip" = 1 ]; then skip=0; continue; fi
  if [ -z "$called" ]; then
    case "$arg" in
      -C|-c|--git-dir|--work-tree|--namespace) skip=1; continue ;;
      -*) continue ;;
      *) called="$arg" ;;
    esac
  fi
  if [ -n "$needle" ] && [ -z "${arg##*"$needle"*}" ]; then hit=1; fi
done
if [ "$called" = "$sub" ] && { [ -z "$needle" ] || [ "$hit" = 1 ]; }; then
  echo "stand-in git: '$sub' made to fail" >&2
  exit 128
fi
exec "$REAL_GIT" "$@"
STANDIN
chmod +x "$FAKEBIN/git"

# ---- a diff that fails with status 2, for the case that asks for it ---------------------------
mkdir -p "$WORK/badbin"
printf '#!/bin/sh\nexit 2\n' > "$WORK/badbin/diff"
chmod +x "$WORK/badbin/diff"

# API "" = no token and no repo name (as a fork's pull request would be)
# API ok = the stand-in answers; API fail = the stand-in is there but fails
CASE=""; RC=""; OUT=""; ERR=""; PDIR="$CLIENT/vendored"; CI=""; API=""; runs=0
run_case() {  # runs the checker on the current fixtures; fills RC, OUT and ERR
  runs=$((runs + 1))
  local rt="$WORK/run$runs" path="$PATH" repo="" token="" fail=""
  mkdir -p "$rt"
  # SYMLINKED: the runner's directory is reached through a link, as /var is on macOS
  if [ -n "${SYMLINKED:-}" ]; then
    rmdir "$rt"
    local real="$WORK/real$runs"
    mkdir -p "$real"
    ln -s "$real" "$rt"
  fi
  LAST_RT="$rt"
  # API puts the stand-in for `gh` in front on PATH; FAILSUB the stand-in for `git`.
  if [ -n "$API" ]; then path="$FAKEBIN:$PATH"; repo=stand-in/OdbDesign; token=stand-in; [ "$API" != fail ] || fail=1; fi
  [ -n "${FAILSUB:-}" ] && path="$FAKEBIN:$PATH"
  [ -n "${FAILDIFF:-}" ] && path="$WORK/badbin:$path"   # FAILDIFF: a diff that exits 2
  RC=0
  # NOTMP: a local run, with no RUNNER_TEMP, so the check makes its own directory under TMPDIR
  local envcmd=(env -u GITHUB_ACTIONS)
  if [ -n "${NOTMP:-}" ]; then envcmd+=(-u RUNNER_TEMP); else envcmd+=(RUNNER_TEMP="$rt"); fi
  [ -n "$CI" ] && envcmd+=(GITHUB_ACTIONS=true)
  [ -n "${TRACE:-}" ] && envcmd+=(GIT_TRACE=1)   # TRACE: git traces on everything
  # URL and BRANCH change where the checker looks for the server
  envcmd+=(TMPDIR="$rt" PATH="$path" SERVER_URL="${URL:-file://$SERVER}" SERVER_BRANCH="${BRANCH:-dev}"
           SERVER_REPO="$repo" GH_TOKEN="$token" STANDIN_FAIL="$fail" FAILSUB="${FAILSUB:-}"
           PROTO_DIR="$PDIR" LOCK_FILE="$LOCK")
  # In CI mode the two streams are kept apart: OUT is stdout, ERR stderr. An annotation
  # is a workflow command only on stdout (Actions ignores the line on stderr), so a case
  # must be able to see which stream the check put it on.
  if [ -n "$CI" ]; then
    OUT="$(cd "$WORK" && "${envcmd[@]}" bash "$CHECK" 2>"$WORK/stderr$runs.txt")" || RC=$?
    ERR="$(cat "$WORK/stderr$runs.txt" 2>/dev/null || true)"
  else
    OUT="$(cd "$WORK" && "${envcmd[@]}" bash "$CHECK" 2>&1)" || RC=$?
    ERR=""
  fi
}

cases=0; failures=0
# expect <exit code> <text that stdout must contain>...
expect() {
  local want="$1"; shift
  cases=$((cases + 1))
  if [ "$RC" != "$want" ]; then
    failures=$((failures + 1))
    echo "FAIL [$CASE]: expected exit $want, got ${RC:-?}"; show_output
    return 1
  fi
  local needle
  for needle in "$@"; do
    if ! grep -qF -- "$needle" <<<"$OUT"; then
      failures=$((failures + 1))
      echo "FAIL [$CASE]: the output does not mention '$needle'"; show_output
      return 1
    fi
  done
  echo "ok   [$CASE]"
}
# show_output: what the check printed, for a FAIL line (stderr apart, where it was kept apart)
show_output() {
  printf '%s\n' "$OUT" | sed 's/^/      | /'
  if [ -n "$ERR" ]; then
    echo "      | --- stderr ---"
    printf '%s\n' "$ERR" | sed 's/^/      | /'
  fi
}
# reject <text that stdout must not contain>...: every needle is checked.
# expect_err and reject_err say the same of stderr, for the CI cases, where the streams
# are kept apart: an annotation is a workflow command only on stdout, so a case has to
# see which stream the check put it on.
must_contain() {  # <variable holding the text> <its name> <text it must contain>...
  local v="$1" name="$2"; shift 2
  local text="${!v}" needle
  for needle in "$@"; do
    cases=$((cases + 1))
    if ! grep -qF -- "$needle" <<<"$text"; then
      failures=$((failures + 1))
      echo "FAIL [$CASE]: $name does not mention '$needle'"; show_output
      return 1
    fi
    echo "ok   [$CASE] ($name mentions it)"
  done
}
must_not_contain() {  # <variable holding the text> <its name> <text it must not contain>...
  local v="$1" name="$2"; shift 2
  local text="${!v}" needle
  for needle in "$@"; do
    cases=$((cases + 1))
    if grep -qF -- "$needle" <<<"$text"; then
      failures=$((failures + 1))
      echo "FAIL [$CASE]: $name must not mention '$needle'"; show_output
      return 1
    fi
    echo "ok   [$CASE] ($name does not mention '$needle')"
  done
}
reject() { must_not_contain OUT output "$@"; }
expect_err() { must_contain ERR stderr "$@"; }
reject_err() { must_not_contain ERR stderr "$@"; }
# expect_nothing_left <what>: the run left nothing in the directory it was given, or made
expect_nothing_left() {
  cases=$((cases + 1))
  local left
  left="$(find "$LAST_RT" -mindepth 1 2>/dev/null | tr '\n' ' ')"
  if [ -n "$left" ]; then
    failures=$((failures + 1)); echo "FAIL [$CASE]: left behind in $LAST_RT: $left"
  else
    echo "ok   [$CASE] (nothing left in $1)"
  fi
}

# ---- cases -----------------------------------------------------------------------------------

CASE="in sync, lock at the tip"
server_head "$c1"; mkclient "$c1"; mklock "$c1"; run_case
expect 0 "RESULT: IN SYNC" "3 files match" "and the lock names a commit whose protos are these files."
reject "records where they came from"
expect_nothing_left "the directory the run was given"

CASE="in sync, lock three commits behind and the server's protos unchanged since"
server_head "$c4"; mkclient "$c1"; mklock "$c1"; API=ok; run_case
expect 0 "RESULT: IN SYNC" "3 commit(s) past the recorded one" "its protos changed in these files since then: none"
API=""

CASE="in sync, the commit count cannot be read: still in sync, and the file list is still given"
server_head "$c4"; API=fail; run_case
expect 0 "RESULT: IN SYNC" "server is past the recorded commit (by how many could not be read)" \
        "its protos changed in these files since then: none"
API=""

CASE="in sync, and neither the commit count nor the file list can be read: still in sync, and it says so"
API=fail; FAILSUB="diff"; run_case; API=""; FAILSUB=""
expect 0 "RESULT: IN SYNC" "how far the server moved could not be read; the verdict does not depend on it"
reject "since then: none"

# One state, two histories: the file was edited here, or it was not copied at the last
# sync. The run cannot tell them apart, so it names both and gives the fix for either.
CASE="a vendored proto was edited here, or not copied at the last sync, while the server stood still"
server_head "$c1"; mkclient "$c1"
printf 'syntax = "proto3";\npackage a;\nmessage A { int32 n = 2; }\n' > "$CLIENT/vendored/a.proto"
mklock "$c1"; run_case
expect 1 "RESULT: OUT OF SYNC" "a.proto differs from the server's dev" \
        "-message A { int32 n = 1; }" "+message A { int32 n = 2; }" \
        "the server's protos are the same at the recorded commit and at dev" \
        "Either they were changed here, or a file was not copied at the last sync" \
        "to the commit they came from:" "    commit=$c1"
reject "server has moved on"
expect_nothing_left "the directory the run was given, the copies the difference was shown from included"

CASE="the server changed a proto and the copies are behind"
server_head "$c2"; mkclient "$c1"; mklock "$c1"; run_case
# Each needle is matched against one line of output at a time: a needle with a line
# break in it would be two needles, and its first line could never match.
expect 1 "RESULT: OUT OF SYNC" "a.proto differs from the server's dev" "the server has moved on. Copy the server's files" \
        "to the commit they came from:" "    commit=$c2"
reject "changed here"

CASE="behind, with the distance report naming the changed server file"
server_head "$c2"; API=ok; run_case
expect 1 "RESULT: OUT OF SYNC" "1 commit(s) past the recorded one" "its protos changed in these files since then:" \
        "- OdbDesignLib/protoc/a.proto"
API=""

CASE="behind, and the distance report prints names as they are, not as git quotes them"
server_head "$c7"; mkclient "$c1"; mklock "$c1"; API=ok; run_case; API=""
expect 1 "RESULT: OUT OF SYNC" "- OdbDesignLib/protoc/naïve.proto" '- OdbDesignLib/protoc/a"b.proto' \
        '- OdbDesignLib/protoc/back\slash.proto' "- OdbDesignLib/protoc/with space.proto"
reject '\303'

CASE="behind, and the commit count cannot be read: the file list and the verdict are the same"
server_head "$c2"; API=fail; run_case
expect 1 "RESULT: OUT OF SYNC" "server is past the recorded commit (by how many could not be read)" \
        "- OdbDesignLib/protoc/a.proto"
API=""

CASE="the server added a proto that is not vendored here"
server_head "$c3"; mkclient "$c1"; mklock "$c1"; run_case
expect 1 "RESULT: OUT OF SYNC" "c.proto is missing here" "the server has moved on. Copy the server's files" "commit=$c3"

CASE="this repo has a proto the server does not have"
server_head "$c1"; mkclient "$c1"
printf 'syntax = "proto3";\n' > "$CLIENT/vendored/zz.proto"
mklock "$c1"; run_case
expect 1 "RESULT: OUT OF SYNC" "zz.proto is extra here" "changed here"
reject "server has moved on"

CASE="both sides changed"
server_head "$c2"; mkclient "$c1"
printf 'syntax = "proto3";\npackage b;\nmessage B { string s = 9; }\n' > "$CLIENT/vendored/b.proto"
mklock "$c1"; run_case
expect 1 "RESULT: OUT OF SYNC" "a.proto differs" "b.proto differs" \
        "Either they were changed here, or they are the server's files as they stood at some commit between the two and the lock was not moved" "commit=$c2"

# The copies are the server's own files as they stood at a commit between the
# recorded one and the tip, a file the server added later is missing here, and
# nothing was edited here. The run cannot tell that from a local edit, so the
# diagnosis names both histories instead of claiming one.
CASE="copies from a commit between the recorded one and the tip, a file missing here: both histories are named"
server_head "$c13"; mkclient "$c12"; mklock "$c1"; run_case
expect 1 "RESULT: OUT OF SYNC" "c.proto is missing here" \
        "Either they were changed here, or they are the server's files as they stood at some commit between the two and the lock was not moved" \
        "commit=$c13"
reject "changed here as well as on the server" "server has moved on. Copy"

CASE="a proto extra here while the server moved on: the sentence stays true for a change made here"
server_head "$c2"; mkclient "$c1"; mklock "$c1"
printf 'syntax = "proto3";\n' > "$CLIENT/vendored/zz.proto"
run_case
expect 1 "RESULT: OUT OF SYNC" "zz.proto is extra here" \
        "Either they were changed here, or they are the server's files as they stood at some commit between the two and the lock was not moved" \
        "commit=$c2"

# ---- links, and names this check cannot read: none of them may read as "the same" ----------------

CASE="a proto that is only a link to another file here is extra here"
server_head "$c1"; mkclient "$c1"; mklock "$c1"
ln -s a.proto "$CLIENT/vendored/zz.proto"
run_case
expect 1 "RESULT: OUT OF SYNC" "zz.proto is extra here"

CASE="a link standing where a proto should be is compared by what it points at"
server_head "$c1"; mkclient "$c1"; mklock "$c1"
cp "$CLIENT/vendored/b.proto" "$WORK/b-elsewhere"
rm "$CLIENT/vendored/b.proto"; ln -s "$WORK/b-elsewhere" "$CLIENT/vendored/b.proto"
run_case
expect 0 "RESULT: IN SYNC" "3 files match"

CASE="the same link pointing at nothing: the run stops, it does not say 'differs'"
rm "$WORK/b-elsewhere"
run_case
expect 2 "cannot run: $PCLIENT/vendored/b.proto could not be hashed"
reject "RESULT: OUT OF SYNC" "RESULT: IN SYNC"

# Records are <name><TAB><blob id>. With a tab in the name, the rest of the name would
# sit where the blob id belongs, and two different files would compare equal.
CASE="a proto whose name holds a tab, on the server and not here: the run stops"
server_head "$c8"; mkclient "$c1"; mklock "$c1"; run_case
expect 2 "cannot run: the server has a proto whose name holds a tab or a newline"
reject "RESULT: OUT OF SYNC" "RESULT: IN SYNC" "the server's listing at"

CASE="a proto whose name holds a tab, on both sides and different here: the run stops, not 'in sync'"
server_head "$c8"; mkclient "$c8"; mklock "$c8"
printf 'syntax = "proto3";\npackage other;\n' > "$CLIENT/vendored/ta"$'\t'"b.proto"
run_case
expect 2 "cannot run: the server has a proto whose name holds a tab or a newline"
reject "RESULT: IN SYNC" "the server's listing at"

CASE="a proto whose name holds a newline, on the server and not here: the run stops"
server_head "$c10"; mkclient "$c1"; mklock "$c1"; run_case
expect 2 "cannot run: the server has a proto whose name holds a tab or a newline"
reject "RESULT: OUT OF SYNC" "RESULT: IN SYNC" "the server's listing at"

CASE="a proto whose name holds a tab, here only: the run stops, not 'extra'"
server_head "$c1"; mkclient "$c1"; mklock "$c1"
printf 'syntax = "proto3";\n' > "$CLIENT/vendored/ta"$'\t'"b.proto"
run_case
expect 2 "cannot run: this repo has a proto whose name holds a tab or a newline"
reject "RESULT: OUT OF SYNC" "RESULT: IN SYNC"

CASE="a proto whose name holds a newline, here only: the run stops, not split into two names"
server_head "$c1"; mkclient "$c1"; mklock "$c1"
printf 'syntax = "proto3";\n' > "$CLIENT/vendored/na"$'\n'"me.proto"
run_case
expect 2 "cannot run: this repo has a proto whose name holds a tab or a newline"
reject "RESULT: OUT OF SYNC" "RESULT: IN SYNC" "git hash-object failed"

CASE="a fifo standing where a proto should be: refused, not skipped"
server_head "$c1"; mkclient "$c1"; mklock "$c1"; mkfifo "$CLIENT/vendored/pipe.proto"
run_case
expect 2 "cannot run: this repo has a *.proto that is neither a regular file nor a link"
reject "RESULT: IN SYNC" "RESULT: OUT OF SYNC"

CASE="a fifo below the top of the proto directory: refused, not skipped"
server_head "$c1"; mkclient "$c1"; mklock "$c1"
mkdir "$CLIENT/vendored/sub"; mkfifo "$CLIENT/vendored/sub/pipe.proto"
run_case
expect 2 "cannot run: this repo has a *.proto that is neither a regular file nor a link" "sub/pipe.proto"
reject "RESULT: IN SYNC" "RESULT: OUT OF SYNC"

CASE="a directory under the proto directory that cannot be listed: the run stops, saying so"
server_head "$c1"; mkclient "$c1"; mklock "$c1"
mkdir "$CLIENT/vendored/unreadable"; chmod 000 "$CLIENT/vendored/unreadable"
run_case
chmod 755 "$CLIENT/vendored/unreadable"
expect 2 "cannot run: the files under" "could not be listed (find's message is above)"
reject "RESULT: OUT OF SYNC" "RESULT: IN SYNC"

# A link into this run's own copy of the server hashes to the server's id whatever
# this repo holds: with the link standing where a.proto should be, the committed
# difference below would read as "in sync". The run refuses the link instead.
CASE="a proto that is a link into this run's own copy of the server: refused"
server_head "$c1"
rm -rf "$CLIENT"; mkdir -p "$CLIENT/repo/vendored/grpc"
printf 'syntax = "proto3";\npackage a;\nmessage A { int32 n = 99; }\n' > "$CLIENT/repo/vendored/a.proto"
printf 'syntax = "proto3";\npackage b;\nmessage B { string s = 1; }\n' > "$CLIENT/repo/vendored/b.proto"
printf 'syntax = "proto3";\nimport "a.proto";\nservice S { rpc Call(A) returns (B); }\n' > "$CLIENT/repo/vendored/grpc/service.proto"
printf '*.proto text eol=lf\n' > "$CLIENT/repo/.gitattributes"
git init -q "$CLIENT/repo"
git -C "$CLIENT/repo" add -A >/dev/null 2>&1
git -C "$CLIENT/repo" -c user.name=selftest -c user.email=selftest@example.invalid commit -q -m base >/dev/null
NEXT_RT="$WORK/run$((runs + 1))"   # where this case's run will clone the server
rm "$CLIENT/repo/vendored/a.proto"
ln -s "$NEXT_RT/proto-sync-server/OdbDesignLib/protoc/a.proto" "$CLIENT/repo/vendored/a.proto"
PDIR="$CLIENT/repo/vendored"; mklock "$c1"; run_case
expect 2 "cannot run: this repo has a proto that is a link into this run's own copy of the server"
reject "RESULT: IN SYNC" "RESULT: OUT OF SYNC"

CASE="the same link, with the run's own directory reached through a symlink"
NEXT_RT="$WORK/run$((runs + 1))"
ln -sfn "$NEXT_RT/proto-sync-server/OdbDesignLib/protoc/a.proto" "$CLIENT/repo/vendored/a.proto"
PDIR="$CLIENT/repo/vendored"; mklock "$c1"; SYMLINKED=1; run_case; SYMLINKED=""
expect 2 "cannot run: this repo has a proto that is a link into this run's own copy of the server"
reject "RESULT: IN SYNC" "RESULT: OUT OF SYNC"

# The same link written the way a person makes one, relative to the vendored directory.
# A refusal that compared the link's text with the clone's path would not see it.
CASE="the same link, written relative to the vendored directory: refused"
ln -sfn "../../../run$((runs + 1))/proto-sync-server/OdbDesignLib/protoc/a.proto" "$CLIENT/repo/vendored/a.proto"
PDIR="$CLIENT/repo/vendored"; mklock "$c1"; run_case
expect 2 "cannot run: this repo has a proto that is a link into this run's own copy of the server"
reject "RESULT: IN SYNC" "RESULT: OUT OF SYNC"
PDIR="$CLIENT/vendored"

CASE="server protos with names git would quote are still compared: missing here"
server_head "$c7"; mkclient "$c1"; mklock "$c1"; run_case
expect 1 "RESULT: OUT OF SYNC" "naïve.proto is missing here" 'a"b.proto is missing here' 'back\slash.proto is missing here' \
        "with space.proto is missing here"
reject "with is missing here"

CASE="server protos with names git would quote are still compared: present here"
server_head "$c7"; mkclient "$c7"; mklock "$c7"; run_case
expect 0 "RESULT: IN SYNC" "7 files match"

CASE="a server with only unusually named protos is compared too"
server_head "$c6"; mkclient "$c6"; mklock "$c6"; run_case
expect 0 "RESULT: IN SYNC" "4 files match"

CASE="a local run removes the temporary directory it created"
server_head "$c1"; mkclient "$c1"; mklock "$c1"; NOTMP=1; run_case; NOTMP=""
expect 0 "RESULT: IN SYNC"
expect_nothing_left "the temporary directory it was given to make its own in"

CASE="the grpc service proto is compared too"
server_head "$c1"; mkclient "$c1"
printf 'syntax = "proto3";\nimport "a.proto";\nservice S { rpc Other(A) returns (B); }\n' \
  > "$CLIENT/vendored/grpc/service.proto"
mklock "$c1"; run_case
expect 1 "RESULT: OUT OF SYNC" "grpc/service.proto differs from the server's dev"

CASE="files are current but the lock still names the commit they were copied from before"
server_head "$c2"; mkclient "$c2"; mklock "$c1"; run_case
expect 1 "RESULT: OUT OF SYNC (lock file)" "commit=$c2"

CASE="lock file checked out with CRLF line endings"
server_head "$c1"; mkclient "$c1"; mklock crlf "$c1"; run_case
expect 0 "RESULT: IN SYNC"

CASE="the server has no protos, and neither does this repo: not 'in sync with 0 files'"
server_head "$c5"; rm -rf "$CLIENT"; mkdir -p "$CLIENT/vendored"; run_case
expect 2 "cannot run: the server's dev head has no .proto files"

CASE="the server has no protos, and this repo still has its copies"
server_head "$c5"; mkclient "$c1"; run_case
expect 2 "cannot run: the server's dev head has no .proto files"

# ---- the check cannot run: it says so, and never passes ----------------------------------------

CASE="the server cannot be reached"
server_head "$c1"; mkclient "$c1"; mklock "$c1"; URL="file://$WORK/no-such-server"; run_case; URL=""
expect 2 "cannot run: could not fetch"
reject "RESULT: IN SYNC"

CASE="the server has no such branch"
BRANCH=no-such-branch; run_case; BRANCH=""
expect 2 "cannot run: could not fetch" "at branch 'no-such-branch'"

CASE="a clone whose sparse checkout fails still ends as 'could not fetch'"
server_head "$c1"; mkclient "$c1"; mklock "$c1"; FAILSUB="sparse-checkout"; run_case; FAILSUB=""
expect 2 "cannot run: could not fetch"
reject "RESULT: IN SYNC" "RESULT: OUT OF SYNC"

CASE="PROTO_DIR is not set"
PDIR=""; run_case; PDIR="$CLIENT/vendored"
expect 2 "cannot run: PROTO_DIR is not set"

CASE="PROTO_DIR does not exist"
PDIR="$WORK/no-such-directory"; run_case; PDIR="$CLIENT/vendored"
expect 2 "cannot run: PROTO_DIR does not exist"

CASE="the server's listing cannot be read: not 'in sync', not 'no protos'"
FAILSUB="ls-tree"; run_case; FAILSUB=""
expect 2 "cannot run: the server's listing at ${c1:0:12} could not be read"
reject "RESULT: IN SYNC" "has no .proto files"

CASE="the server's head cannot be read: the run stops, and says so"
FAILSUB="rev-parse"; run_case; FAILSUB=""
expect 2 "cannot run: the dev head of"
reject "RESULT: IN SYNC"

CASE="the server's listing of the recorded commit cannot be read, later in the run"
server_head "$c2"; mkclient "$c1"; mklock "$c1"; FAILSUB="ls-tree:$c1"; run_case; FAILSUB=""
expect 2 "cannot run: the server's listing at ${c1:0:12} could not be read"
reject "RESULT: OUT OF SYNC"

CASE="a vendored file cannot be hashed: git's reason is kept, and CI gets the annotation"
CI=1; FAILSUB="hash-object"; run_case; FAILSUB=""; CI=""
expect 2 "::error::cannot run: $PCLIENT/vendored/a.proto could not be hashed (git hash-object failed"
expect_err "cannot run: $PCLIENT/vendored/a.proto could not be hashed (git hash-object failed: stand-in git: 'hash-object' made to fail)"
reject_err "RESULT: OUT OF SYNC" "RESULT: IN SYNC" "git hash-object printed nothing" "::error"
reject "::error file="

CASE="git traced on the hash calls still hashes"
server_head "$c1"; mkclient "$c1"; mklock "$c1"; TRACE=1; run_case; TRACE=""
expect 0 "RESULT: IN SYNC" "3 files match"
reject "could not be hashed"

# ---- a part of the report cannot be read: the rest is still true, and it says so -----------

CASE="behind, and the list of changed proto files cannot be read: it does not say 'none'"
server_head "$c2"; mkclient "$c1"; mklock "$c1"; API=ok; FAILSUB="diff"; run_case; API=""; FAILSUB=""
expect 1 "RESULT: OUT OF SYNC" "1 commit(s) past the recorded one" \
        "the list of proto files changed since then could not be read"
reject "since then: none"

CASE="behind, and the server's version of a file cannot be read: no difference against nothing"
FAILSUB="show"; run_case; FAILSUB=""
expect 1 "RESULT: OUT OF SYNC" "a.proto differs from the server's dev" "(the server version of a.proto could not be read)"
reject "@@"

CASE="no lock file"
server_head "$c1"; mkclient "$c1"; mklock none; run_case
expect 2 "proto-sync.lock is missing" "commit=<full commit id>" "names a commit of the server whose protos are exactly these files"
reject "records the server commit these protos were copied from"

CASE="a lock file in UTF-16: the encoding is named, not 'found 0'"
server_head "$c1"; mkclient "$c1"
command -v iconv >/dev/null 2>&1 || { echo "self-test: iconv is needed for the UTF-16 lock case" >&2; exit 2; }
printf 'commit=%s\n' "$c1" | iconv -f UTF-8 -t UTF-16LE > "$LOCK"
run_case
expect 2 "UTF-16- or UTF-32-encoded"
reject "RESULT: IN SYNC" "found 0"

CASE="a lock file that starts with a UTF-8 byte-order mark: the mark is named, not 'found 0'"
server_head "$c1"; mkclient "$c1"
printf '\357\273\277commit=%s\n' "$c1" > "$LOCK"
run_case
expect 2 "byte-order mark"
reject "RESULT: IN SYNC" "found 0"

CASE="lock file without a commit id"
mklock malformed; run_case
expect 2 "has no 'commit=<40 hex digits>' line" "found: 'not-a-commit'"

CASE="lock file with two commit lines: whichever is ignored could be the stale one"
mklock twice "$c1" "$c2"; run_case
expect 2 "must hold exactly one 'commit=<40 hex digits>' line" "found 2"
reject "RESULT: IN SYNC"

CASE="lock file names a commit the server does not have"
mklock 0000000000000000000000000000000000000000; run_case
expect 1 "which the server does not have"

CASE="a clone whose remote is not named origin still finds the recorded commit"
server_head "$c1"; mkclient "$c1"; mklock "$c1"
git config --file "$GIT_CONFIG_GLOBAL" clone.defaultRemoteName upstream
run_case
git config --file "$GIT_CONFIG_GLOBAL" --unset clone.defaultRemoteName
expect 0 "RESULT: IN SYNC" "3 files match"
reject "which the server does not have"

CASE="line endings converted by the checkout still count as identical"
server_head "$c1"; mkclient "$c1"; mkrepo "$CLIENT"
# a Windows-style working copy: every line ends CRLF, the committed blob is LF.
# Done in bash: `sed -i` takes a different form on BSD systems, and the cases that
# follow mean nothing unless the files really end in CR LF.
crlf() { crlf_text <"$1" >"$1.crlf" && mv "$1.crlf" "$1"; }   # <file>
for f in "$CLIENT"/repo/vendored/*.proto "$CLIENT"/repo/vendored/grpc/*.proto; do crlf "$f"; done
for f in "$CLIENT"/repo/vendored/*.proto "$CLIENT"/repo/vendored/grpc/*.proto; do
  if ! grep -q $'\r$' "$f"; then echo "self-test: could not give $f CRLF line endings" >&2; exit 2; fi
done
PDIR="$CLIENT/repo/vendored"; mklock "$c1"; run_case
expect 0 "RESULT: IN SYNC"

CASE="the same CRLF tree, reached through a symlinked directory"
LINK="$WORK/link"   # as macOS /tmp and /var are
ln -s "$CLIENT" "$LINK"
PDIR="$LINK/repo/vendored"; mklock "$c1"; run_case
expect 0 "RESULT: IN SYNC"

# The verdict is made on git's ids, with the line endings converted. The difference
# that is shown is made the same way, or a real edit drowns in carriage returns.
CASE="in a CRLF working copy, a real edit is the only difference shown"
printf 'syntax = "proto3";\r\npackage a;\r\nmessage A { int32 n = 3; }\r\n' > "$CLIENT/repo/vendored/a.proto"
PDIR="$CLIENT/repo/vendored"; mklock "$c1"; run_case
expect 1 "RESULT: OUT OF SYNC" "-message A { int32 n = 1; }" "+message A { int32 n = 3; }"
reject "-syntax" "+syntax"

CASE="in CI, an annotation names the file relative to the repository root"
server_head "$c1"; CI=1
printf 'syntax = "proto3";\npackage a;\nmessage A { int32 n = 3; }\n' > "$CLIENT/repo/vendored/a.proto"
PDIR="$CLIENT/repo/vendored"; run_case
expect 1 "::error file=vendored/a.proto::a.proto differs from the server's dev"
reject "::error file=/"
expect_err "RESULT: OUT OF SYNC" "a.proto differs from the server's dev"; reject_err "::error"

CASE="in CI, the annotation path is the same through a symlinked directory"
PDIR="$LINK/repo/vendored"; run_case
expect 1 "::error file=vendored/a.proto::a.proto differs from the server's dev"
reject "::error file=/"
expect_err "RESULT: OUT OF SYNC" "a.proto differs from the server's dev"; reject_err "::error"
PDIR="$CLIENT/repo/vendored"
CASE="in CI, a comma or a colon in the name survives in the annotation's file property"
server_head "$c1"; mkclient "$c1"; mkrepo "$CLIENT"
printf 'syntax = "proto3";\n' > "$CLIENT/repo/vendored/a,b.proto"
printf 'syntax = "proto3";\n' > "$CLIENT/repo/vendored/a:b.proto"
PDIR="$CLIENT/repo/vendored"; mklock "$c1"; run_case   # CI is already 1
expect 1 "::error file=vendored/a%2Cb.proto::a,b.proto is extra here" \
        "::error file=vendored/a%3Ab.proto::a:b.proto is extra here"
reject "::error file=vendored/a,b.proto" "::error file=vendored/a:b.proto"
expect_err "RESULT: OUT OF SYNC"; reject_err "::error"
PDIR="$CLIENT/vendored"   # CI stays 1: the case below runs in CI as well

CASE="in CI, a multi-line message is one annotation command"
server_head "$c2"; mkclient "$c2"; mklock "$c1"; run_case
expect 1
expect_err "RESULT: OUT OF SYNC (lock file)"; reject_err "::error"
cases=$((cases + 1))
if ! grep -Eq "^::error::.*%0A.*commit=${c2}\$" <<<"$OUT"; then
  failures=$((failures + 1))
  echo "FAIL [$CASE]: no single-line annotation carrying the fix"; printf '%s\n' "$OUT" | sed 's/^/      | /'
else
  echo "ok   [$CASE] (one annotation line carries the fix)"
fi
PDIR="$CLIENT/vendored"; CI=""

# The server's a.proto with CRLF line endings, copied byte for byte into a repo that
# converts them on check-in: the copy can never hash equal. The per-file note says the
# copy is the server's file, and the diagnosis names the conversion, not a stale copy
# and a "copy them again" remedy that cannot change the ids.
CASE="a server file with CRLF line endings, in a repo that converts them on check-in: the whole story"
server_head "$c9"; mkclient "$c9"; mkrepo "$CLIENT"; mklock "$c9"
PDIR="$CLIENT/repo/vendored"; run_case
expect 1 "RESULT: OUT OF SYNC" "a.proto differs from the server's dev" "the copy is the server's file, byte for byte" \
        "these copies are the server's files byte for byte" "Either the server's protos get LF line endings"
reject "@@" "one has CRLF, the other LF" "Either they were changed here" "Copy the server's files"
PDIR="$CLIENT/vendored"

# One byte-identical copy next to a genuinely edited one: the byte-identical
# diagnosis must not fire, because the edited file is exactly what "changed here"
# describes, and copying the server's files does fix that one.
CASE="a byte-identical CRLF copy next to a genuinely edited file: said to be changed here"
server_head "$c9"; mkclient "$c9"; mkrepo "$CLIENT"; mklock "$c9"
printf 'syntax = "proto3";\npackage b;\nmessage B { string s = 2; }\n' > "$CLIENT/repo/vendored/b.proto"
PDIR="$CLIENT/repo/vendored"; run_case
expect 1 "RESULT: OUT OF SYNC" "b.proto differs from the server's dev" "Either they were changed here"
reject "these copies are the server's files byte for byte"
PDIR="$CLIENT/vendored"

# A byte-identical copy next to a file that was never copied here: copying that
# file is the fix, so "copying them again changes nothing" would be untrue.
CASE="a byte-identical CRLF copy next to a file missing here: the missing file is named"
server_head "$c9"; mkclient "$c9"; mkrepo "$CLIENT"; mklock "$c9"
rm "$CLIENT/repo/vendored/b.proto"
PDIR="$CLIENT/repo/vendored"; run_case
expect 1 "RESULT: OUT OF SYNC" "b.proto is missing here" "a file was not copied at the last sync" \
        "the copy is the server's file, byte for byte"
reject "these copies are the server's files byte for byte"
PDIR="$CLIENT/vendored"

# The same copy after the server moved on from the recorded commit: neither the
# byte-identical diagnosis (whose first sentence would contradict the distance
# report just above it) nor "changed here" (nothing was changed here) may speak.
# The lock is behind, and the conversion is what keeps the run red.
CASE="a byte-identical copy of the moved-on server's file: the lock is behind, and the conversion keeps the run red"
server_head "$c11"; mkclient "$c11"; mkrepo "$CLIENT"; mklock "$c9"
PDIR="$CLIENT/repo/vendored"; run_case
expect 1 "RESULT: OUT OF SYNC" "a.proto differs from the server's dev" "its protos changed in these files since then" \
        "these copies are the server's files byte for byte at dev" "the lock is behind" "    commit=$c11"
reject "changed here as well as on the server" "are the same at the recorded commit and at" \
        "Copying them again changes nothing"
PDIR="$CLIENT/vendored"

# The other empty-difference case, where the line-endings sentence is true: an LF
# server file and a CRLF copy of it in a tree that does not convert on check-in.
CASE="a CRLF copy of an LF server file, in a tree that does not convert: said to differ only in line endings"
server_head "$c1"; mkclient "$c1"
for f in "$CLIENT"/vendored/*.proto "$CLIENT"/vendored/grpc/*.proto; do crlf "$f"; done
mklock "$c1"; run_case
expect 1 "RESULT: OUT OF SYNC" "a.proto differs from the server's dev" "the two differ only in their line endings: one has CRLF, the other LF"
reject "@@"

# diff's status is taken separately: a diff that fails is not an empty difference,
# and it must not be explained as line endings either.
CASE="diff itself failing: said, not taken for an empty difference"
server_head "$c1"; mkclient "$c1"
printf 'syntax = "proto3";\npackage a;\nmessage A { int32 n = 2; }\n' > "$CLIENT/vendored/a.proto"
mklock "$c1"; FAILDIFF=1; run_case; FAILDIFF=""
expect 1 "RESULT: OUT OF SYNC" "a.proto differs from the server's dev" "the difference could not be shown: diff exited 2"
reject "one has CRLF, the other LF" "-message A { int32 n = 1; }"

# ---- canary: the assertions above must be able to fail ----------------------------------------
# An in-sync tree exits 0. Asking expect for a 1 on it must therefore be refused.
CASE="canary"
server_head "$c1"; mkclient "$c1"; mklock "$c1"; run_case
cases=$((cases + 1))   # the expectation below runs in a subshell, so count it here
canary=0
( expect 1 ) >/dev/null 2>&1 || canary=1
if [ "$canary" -ne 1 ]; then
  echo "FAIL [canary]: expect accepted a wrong exit code, so every 'ok' above is worthless"
  failures=$((failures + 1))
else
  echo "ok   [canary] (a wrong expectation is refused)"
fi

# reject must refuse a present needle in any position, not only the first.
CASE="canary (reject)"
OUT="the rejected needle is here"
cases=$((cases + 1))   # the expectation below runs in a subshell, so count it here
rcanary=0
( reject "needle absent from the output" "is here" ) >/dev/null 2>&1 || rcanary=1
if [ "$rcanary" -ne 1 ]; then
  echo "FAIL [canary (reject)]: reject let a present second needle pass, so its 'ok' lines are worthless"
  failures=$((failures + 1))
else
  echo "ok   [canary (reject)] (a present rejected needle is refused)"
fi

# With the streams apart, a needle on the wrong stream must fail, in both helpers.
CASE="canary (streams)"
OUT="on stdout only"; ERR="on stderr only"; scanary=0
cases=$((cases + 2))   # the expectations below run in subshells, so count them here
( expect_err "on stdout only" ) >/dev/null 2>&1 || scanary=$((scanary + 1))
( reject_err "on stderr" ) >/dev/null 2>&1 || scanary=$((scanary + 1))
if [ "$scanary" -ne 2 ]; then
  echo "FAIL [canary (streams)]: a stream helper accepted a needle on the wrong stream, so the CI cases say nothing"
  failures=$((failures + 1))
else
  echo "ok   [canary (streams)] (a needle on the wrong stream is refused)"
fi

echo
echo "self-test: $cases assertions over $runs runs, $failures failed"
[ "$failures" -eq 0 ]
