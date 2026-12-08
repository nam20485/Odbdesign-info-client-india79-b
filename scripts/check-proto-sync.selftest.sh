#!/usr/bin/env bash
#
# Runs check-proto-sync.sh against a throwaway "server" and "client", and asserts
# its exit code and the files it names, for every way the check can fail. The
# server is a local git repository reached over file://, and the GitHub compare
# API is answered by a stand-in computed from that same repository, so no network
# is used. A canary proves that these assertions can fail.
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
SERVER="$WORK/server"      # stands in for nam20485/OdbDesign
CLIENT="$WORK/client"
LOCK="$WORK/proto-sync.lock"
FAKEBIN="$WORK/bin"        # holds the stand-in for the compare API

commit_in() {  # commits everything in the server tree; prints the commit id
  git -C "$SERVER" add -A >/dev/null
  git -C "$SERVER" -c user.name=selftest -c user.email=selftest@example.invalid commit -q -m "$1" >/dev/null
  git -C "$SERVER" rev-parse HEAD
}

write_protos() {  # <dir> [replacement a.proto]: the three original stand-in protos
  mkdir -p "$1/OdbDesignLib/protoc" "$1/OdbDesignServer/protoc/grpc"
  printf 'syntax = "proto3";\npackage a;\nmessage A { int32 n = 1; }\n' > "$1/OdbDesignLib/protoc/a.proto"
  printf 'syntax = "proto3";\npackage b;\nmessage B { string s = 1; }\n' > "$1/OdbDesignLib/protoc/b.proto"
  printf 'syntax = "proto3";\nimport "a.proto";\nservice S { rpc Call(A) returns (B); }\n' \
    > "$1/OdbDesignServer/protoc/grpc/service.proto"
  if [ -n "${2:-}" ]; then printf '%s' "$2" > "$1/OdbDesignLib/protoc/a.proto"; fi
}

# ---- the stand-in server: seven commits on branch "dev" ---------------------------------------
#   c1 base | c2 changes a.proto | c3 adds c.proto | c4 is three commits past c1, protos as in c1
#   c5 no protos | c6 only unusually named protos | c7 the ordinary three and the unusual ones
git init -q -b dev "$SERVER"
write_protos "$SERVER"
c1="$(commit_in c1)"
write_protos "$SERVER" $'syntax = "proto3";\npackage a;\nmessage A { int32 n = 1; int64 total_records = 2; }\n'
c2="$(commit_in c2)"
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
# what GitHub allows on the real server: partial clones, and fetching a commit by its id
git -C "$SERVER" config uploadpack.allowFilter true
git -C "$SERVER" config uploadpack.allowAnySHA1InWant true

server_head() { git -C "$SERVER" update-ref refs/heads/dev "$1"; }

mkclient() {  # <server commit>: the server's protos at that commit, vendored the way this repo vendors them
  rm -rf "$CLIENT"
  PDIR="$CLIENT/vendored"   # the plain tree is rebuilt, so it is the one under test again
  mkdir -p "$CLIENT/vendored" "$CLIENT/stage"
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

mklock() {  # <commit> | none | malformed | crlf <commit>
  case "$1" in
    none)      rm -f "$LOCK" ;;
    malformed) printf 'commit=not-a-commit\n' > "$LOCK" ;;
    crlf)      printf '# Server commit these protos were copied from.\r\ncommit=%s\r\n' "$2" > "$LOCK" ;;
    *)         printf '# Server commit these protos were copied from.\ncommit=%s\n' "$1" > "$LOCK" ;;
  esac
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

# API "" = no token and no repo name (as a fork's pull request would be)
# API ok = the stand-in answers; API fail = the stand-in is there but fails
CASE=""; RC=""; OUT=""; PDIR="$CLIENT/vendored"; CI=""; API=""; runs=0
run_case() {  # runs the checker on the current fixtures; fills RC and OUT
  runs=$((runs + 1))
  local rt="$WORK/run$runs" path="$PATH" repo="" token="" fail=""
  mkdir -p "$rt"
  LAST_RT="$rt"
  if [ -n "$API" ]; then path="$FAKEBIN:$PATH"; repo=stand-in/OdbDesign; token=stand-in; [ "$API" != fail ] || fail=1; fi
  RC=0
  # NOTMP: a local run, with no RUNNER_TEMP, so the check makes its own directory under TMPDIR
  local envcmd=(env -u GITHUB_ACTIONS)
  if [ -n "${NOTMP:-}" ]; then envcmd+=(-u RUNNER_TEMP); else envcmd+=(RUNNER_TEMP="$rt"); fi
  [ -n "$CI" ] && envcmd+=(GITHUB_ACTIONS=true)
  envcmd+=(TMPDIR="$rt" PATH="$path" SERVER_URL="file://$SERVER" SERVER_BRANCH=dev
           SERVER_REPO="$repo" GH_TOKEN="$token" STANDIN_FAIL="$fail" PROTO_DIR="$PDIR" LOCK_FILE="$LOCK")
  OUT="$(cd "$WORK" && "${envcmd[@]}" bash "$CHECK" 2>&1)" || RC=$?
}

cases=0; failures=0
# expect <exit code> <text that the output must contain>...
expect() {
  local want="$1"; shift
  cases=$((cases + 1))
  if [ "$RC" != "$want" ]; then
    failures=$((failures + 1))
    echo "FAIL [$CASE]: expected exit $want, got ${RC:-?}"; printf '%s\n' "$OUT" | sed 's/^/      | /'
    return 1
  fi
  local needle
  for needle in "$@"; do
    if ! grep -qF -- "$needle" <<<"$OUT"; then
      failures=$((failures + 1))
      echo "FAIL [$CASE]: the output does not mention '$needle'"; printf '%s\n' "$OUT" | sed 's/^/      | /'
      return 1
    fi
  done
  echo "ok   [$CASE]"
}
# reject <text that the output must not contain>
reject() {
  cases=$((cases + 1))
  if grep -qF -- "$1" <<<"$OUT"; then
    failures=$((failures + 1))
    echo "FAIL [$CASE]: the output must not mention '$1'"; printf '%s\n' "$OUT" | sed 's/^/      | /'
    return 1
  fi
  echo "ok   [$CASE] (does not mention '$1')"
}

# ---- cases -----------------------------------------------------------------------------------

CASE="in sync, lock at the tip"
server_head "$c1"; mkclient "$c1"; mklock "$c1"; run_case
expect 0 "RESULT: IN SYNC" "3 files match"

CASE="in sync, lock three commits behind and the server's protos unchanged since"
server_head "$c4"; mkclient "$c1"; mklock "$c1"; API=ok; run_case
expect 0 "RESULT: IN SYNC" "3 commit(s) past the recorded one" "its protos changed in these files since then: none"
API=""

CASE="in sync, and the commit count cannot be read: still in sync, and it says so"
server_head "$c4"; API=fail; run_case
expect 0 "RESULT: IN SYNC" "how far the server moved could not be read; the verdict does not depend on it"
API=""

CASE="a vendored proto was edited here while the server stood still"
server_head "$c1"; mkclient "$c1"
printf 'syntax = "proto3";\npackage a;\nmessage A { int32 n = 2; }\n' > "$CLIENT/vendored/a.proto"
mklock "$c1"; run_case
expect 1 "RESULT: OUT OF SYNC" "a.proto differs from the server's dev" \
        "-message A { int32 n = 1; }" "+message A { int32 n = 2; }" \
        "have not changed since the recorded commit: these copies were changed here"
reject "server has moved on"

CASE="the server changed a proto and the copies are behind"
server_head "$c2"; mkclient "$c1"; mklock "$c1"; run_case
expect 1 "RESULT: OUT OF SYNC" "a.proto differs from the server's dev" "the server has moved on. Copy the server's files" \
        "then set proto-sync.lock to the commit they came from:
    commit=$c2"
reject "changed here"

CASE="behind, with the distance report naming the changed server file"
server_head "$c2"; API=ok; run_case
expect 1 "RESULT: OUT OF SYNC" "1 commit(s) past the recorded one" "its protos changed in these files since then:" \
        "- OdbDesignLib/protoc/a.proto"
API=""

CASE="behind, and the commit count cannot be read: the file list and the verdict are the same"
server_head "$c2"; API=fail; run_case
expect 1 "RESULT: OUT OF SYNC" "server is past the recorded commit" "- OdbDesignLib/protoc/a.proto"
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
expect 1 "RESULT: OUT OF SYNC" "a.proto differs" "b.proto differs" "changed here as well as on the server" "commit=$c2"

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
cases=$((cases + 1))
if [ -n "$(ls -A "$LAST_RT" 2>/dev/null)" ]; then
  failures=$((failures + 1)); echo "FAIL [$CASE]: left behind: $(ls -A "$LAST_RT" | tr '\n' ' ')"
else
  echo "ok   [$CASE] (nothing left in the temporary directory)"
fi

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

CASE="no lock file"
server_head "$c1"; mkclient "$c1"; mklock none; run_case
expect 2 "proto-sync.lock is missing" "commit=<full commit id>"

CASE="lock file without a commit id"
mklock malformed; run_case
expect 2 "has no 'commit=<40 hex digits>' line" "found: 'not-a-commit'"

CASE="lock file names a commit the server does not have"
mklock 0000000000000000000000000000000000000000; run_case
expect 1 "which the server does not have"

CASE="line endings converted by the checkout still count as identical"
server_head "$c1"; mkclient "$c1"
git init -q "$CLIENT/repo"
cp -r "$CLIENT/vendored" "$CLIENT/repo/vendored"
printf '*.proto text eol=lf\n' > "$CLIENT/repo/.gitattributes"
git -C "$CLIENT/repo" add -A >/dev/null
git -C "$CLIENT/repo" -c user.name=selftest -c user.email=selftest@example.invalid commit -q -m base >/dev/null
# a Windows-style working copy: every line ends CRLF, the committed blob is LF.
# Done in bash: `sed -i` takes a different form on BSD systems, and the cases that
# follow mean nothing unless the files really end in CR LF.
crlf() {  # <file>
  local line
  { while IFS= read -r line || [ -n "$line" ]; do printf '%s\r\n' "$line"; done <"$1"; } >"$1.crlf" && mv "$1.crlf" "$1"
}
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

CASE="in CI, an annotation names the file relative to the repository root"
server_head "$c1"; CI=1
printf 'syntax = "proto3";\npackage a;\nmessage A { int32 n = 3; }\n' > "$CLIENT/repo/vendored/a.proto"
PDIR="$CLIENT/repo/vendored"; run_case
expect 1 "::error file=vendored/a.proto::a.proto differs from the server's dev"
reject "::error file=/"

CASE="in CI, the annotation path is the same through a symlinked directory"
PDIR="$LINK/repo/vendored"; run_case
expect 1 "::error file=vendored/a.proto::a.proto differs from the server's dev"
reject "::error file=/"
PDIR="$CLIENT/repo/vendored"
CASE="in CI, a multi-line message is one annotation command"
server_head "$c2"; mkclient "$c2"; mklock "$c1"; run_case
expect 1 "RESULT: OUT OF SYNC (lock file)"
cases=$((cases + 1))
if ! grep -Eq "^::error::.*%0A.*commit=${c2}\$" <<<"$OUT"; then
  failures=$((failures + 1))
  echo "FAIL [$CASE]: no single-line annotation carrying the fix"; printf '%s\n' "$OUT" | sed 's/^/      | /'
else
  echo "ok   [$CASE] (one annotation line carries the fix)"
fi
PDIR="$CLIENT/vendored"; CI=""

# ---- canary: the assertions above must be able to fail ----------------------------------------
# An in-sync tree exits 0. Asking expect for a 1 on it must therefore be refused.
CASE="canary"
server_head "$c1"; mkclient "$c1"; mklock "$c1"; run_case
canary=0
( expect 1 ) >/dev/null 2>&1 || canary=1
if [ "$canary" -ne 1 ]; then
  echo "FAIL [canary]: expect accepted a wrong exit code, so every 'ok' above is worthless"
  failures=$((failures + 1))
else
  echo "ok   [canary] (a wrong expectation is refused)"
fi

echo
echo "self-test: $cases assertions over $runs runs, $failures failed"
[ "$failures" -eq 0 ]
