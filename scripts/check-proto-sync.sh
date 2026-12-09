#!/usr/bin/env bash
#
# Fails unless this repo's vendored protos are byte-identical to the server's.
#
# The server (nam20485/OdbDesign) owns the protos in two directories, and each
# one is vendored here at a fixed place:
#
#   OdbDesignLib/protoc/*.proto           ->  $PROTO_DIR/*.proto
#   OdbDesignServer/protoc/grpc/*.proto   ->  $PROTO_DIR/grpc/*.proto
#
# This script fetches the tip of $SERVER_BRANCH and compares every *.proto under
# those two directories with its vendored copy here, by content. It also checks
# that $LOCK_FILE holds exactly one line naming a server commit whose protos are
# exactly these files. That is all it can prove: such a commit passes whether or
# not the files were copied from it.
#
# Exit codes: 0 in sync; 1 out of sync, or the lock is wrong; 2 cannot run.
#
# Environment:
#   PROTO_DIR      (required) directory holding the vendored protos
#   LOCK_FILE      (default proto-sync.lock)
#   SERVER_URL     (default https://github.com/nam20485/OdbDesign.git)
#   SERVER_BRANCH  (default development)
#   SERVER_REPO    (default nam20485/OdbDesign); the distance report's commit count needs it
#
# When the server has moved on, a distance report says by how many commits and in
# which proto files. The file list comes from the server's two commits' trees. The
# commit count reads the GitHub compare API through `gh api`: with GH_TOKEN where
# it is set (GitHub Actions provides it), otherwise with the local `gh` login. A
# part that cannot be read is reported as such. The report never affects the
# verdict.
#
# When the check fails: copy the changed files from the server, make this repo
# build against them, put the commit the run names into $LOCK_FILE, open a PR.

set -euo pipefail
export LC_ALL=C

# The listing pipelines read stdout, so the annotations take another road (fd 3,
# the stdout this script was started with): written to stdout, a "cannot run"
# annotation raised inside a listing would be swallowed by the sort it feeds.
exec 3>&1

SERVER_URL="${SERVER_URL:-https://github.com/nam20485/OdbDesign.git}"
SERVER_BRANCH="${SERVER_BRANCH:-development}"
SERVER_REPO="${SERVER_REPO-nam20485/OdbDesign}"
SERVER_MESSAGE_DIR="OdbDesignLib/protoc"
SERVER_GRPC_DIR="OdbDesignServer/protoc/grpc"
LOCK_FILE="${LOCK_FILE:-proto-sync.lock}"
PROTO_DIR="${PROTO_DIR:-}"
TAB="$(printf '\t')"
NL=$'\n'

in_ci() { [ "${GITHUB_ACTIONS:-}" = "true" ]; }

# annotate <path or -> <message>: a GitHub annotation; workflow commands are one line
# The message is the command's data section (% CR LF escaped). The file is a command
# property, where a comma ends the property list and a colon ends the value, so a
# path holds the same escapes plus : and , - otherwise a name like "a,b.proto" is
# truncated at the comma and the annotation loses or misplaces the file.
annotate() {
  in_ci || return 0
  local body="${2//'%'/'%25'}" where="$1"
  body="${body//$'\r'/}"
  body="${body//$'\n'/'%0A'}"
  if [ "$1" != "-" ]; then
    where="${1//'%'/'%25'}"
    where="${where//$'\r'/}"
    where="${where//$'\n'/'%0A'}"
    where="${where//':'/'%3A'}"
    where="${where//','/'%2C'}"
  fi
  if [ "$1" = "-" ]; then printf '::error::%s\n' "$body" >&3
  else printf '::error file=%s::%s\n' "$where" "$body" >&3; fi
}

# report <client-relative path or -> <message>: one problem, on stderr and as an annotation
report() {
  printf '  - %s\n' "$2" >&2
  local where="-"
  if [ "$1" != "-" ] && [ -n "${client_top:-}" ]; then where="${PROTO_DIR#"$client_top"/}/$1"; fi
  annotate "$where" "$2"
}

cannot_run() { report - "cannot run: $*"; exit 2; }
# Inside a listing pipeline the exit status says "already said" (3): the caller
# exits 2 without printing a second "cannot run" line for the same failure.
refuse() { report - "cannot run: $*"; exit 3; }

[ -n "$PROTO_DIR" ] || cannot_run "PROTO_DIR is not set"
[ -d "$PROTO_DIR" ] || cannot_run "PROTO_DIR does not exist: $PROTO_DIR"
command -v git >/dev/null 2>&1 || cannot_run "git is not installed"

# What this run creates is removed when it ends, also where no runner cleans up.
WORK="${RUNNER_TEMP:-}"
if [ -n "$WORK" ]; then
  trap 'rm -rf "$WORK/proto-sync-server"; rm -f "$WORK"/proto-sync.* "$WORK"/proto-sync-clone.log' EXIT
else
  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT
fi
SERVER_DIR="$WORK/proto-sync-server"
rm -rf "$SERVER_DIR"

clone_log="$WORK/proto-sync-clone.log"
if ! {
  git clone --quiet --depth 1 --filter=blob:none --sparse --branch "$SERVER_BRANCH" "$SERVER_URL" "$SERVER_DIR" \
    && git -C "$SERVER_DIR" sparse-checkout set --no-cone "/$SERVER_MESSAGE_DIR/" "/$SERVER_GRPC_DIR/"
} >"$clone_log" 2>&1; then
  sed 's/^/    /' "$clone_log" >&2
  rm -rf "$SERVER_DIR"
  cannot_run "could not fetch $SERVER_URL at branch '$SERVER_BRANCH'"
fi
head="$(git -C "$SERVER_DIR" rev-parse HEAD)" || cannot_run "the $SERVER_BRANCH head of $SERVER_URL could not be read"
# physical, as readlink -f reports targets: the refusal of a link into this clone
# must compare like with like, or a symlinked $WORK would slip past it
SERVER_DIR="$(cd "$SERVER_DIR" && pwd -P)"

# server_entries <ref>: "<client-relative path><TAB><blob id>" for every *.proto
# the server has under its two directories at that ref.
# -z gives NUL-terminated records with the names as they are. Line records would
# C-quote a name with a non-ASCII byte, a quote or a backslash in it, and a name
# so wrapped no longer ends in ".proto": it would be dropped, and a proto that is
# missing here would never be reported.
# Every caller checks the exit status: a listing that could not be read must not
# pass for "the server has no protos".
server_entries() {
  git -C "$SERVER_DIR" ls-tree -z -r "$1" -- "$SERVER_MESSAGE_DIR" "$SERVER_GRPC_DIR" 2>/dev/null \
    | while IFS= read -r -d '' entry; do
        path="${entry#*"$TAB"}"
        case "$path" in
          "$SERVER_MESSAGE_DIR"/*.proto) rel="${path#"$SERVER_MESSAGE_DIR"/}" ;;
          "$SERVER_GRPC_DIR"/*.proto)   rel="grpc/${path#"$SERVER_GRPC_DIR"/}" ;;
          *) continue ;;
        esac
        # The record is <name><TAB><blob id>: a tab or a newline in the name would put
        # part of the name where the blob id belongs, and the two would compare equal.
        case "$rel" in *"$TAB"*|*"$NL"*) refuse "the server has a proto whose name holds a tab or a newline, which this check cannot compare: $rel" ;; esac
        meta="${entry%%"$TAB"*}"   # <mode> <type> <object>
        printf '%s\t%s\n' "$rel" "${meta##* }"
      done
}

# server_path <client-relative path>: where the server keeps that file
server_path() {
  case "$1" in
    grpc/*) printf '%s/%s\n' "$SERVER_GRPC_DIR" "${1#grpc/}" ;;
    *)      printf '%s/%s\n' "$SERVER_MESSAGE_DIR" "$1" ;;
  esac
}

# Blob ids are compared, not file bytes: two blobs with the same id have the same
# bytes. Inside a git repository each file is hashed the way git would add it at
# its path, so a checkout that converted the line endings still matches. That
# needs both the run from inside the repository and the path relative to its root.
# So line endings count as git sees them here. A server file with CRLF line endings
# cannot match in a repo that converts them on check-in, and a copy with CRLF line
# endings in a repo that keeps them cannot match an LF file on the server. When
# that is the only difference, the run says so.
PROTO_DIR="$(cd "$PROTO_DIR" && pwd -P)"   # physical: the same form git reports
client_top="$(git -C "$PROTO_DIR" rev-parse --show-toplevel 2>/dev/null)" || client_top=""
if [ -n "$client_top" ]; then
  hash_client_file() { git -C "$client_top" hash-object "--path=${1#"$client_top"/}" "$1"; }
else
  hash_client_file() { git hash-object "$1"; }
fi

# stdout is the list the caller reads, so every message goes through report (stderr).
# Links are listed as well as files: the build reads a *.proto link by what it points
# at, so one standing where a proto should be is compared, and an extra one is extra.
# NUL records, like the server's listing: a newline in a name would split a line
# record in two, and the halves would be hashed as files that do not exist.
# A *.proto that is neither a regular file nor a link (a fifo, a socket, a device)
# never reaches that listing, so it would read as "in sync"; it is refused instead.
client_entries() {
  local rel hashed target odd
  local err="$WORK/proto-sync.hash-err"
  if odd="$(cd "$PROTO_DIR" && find . ! -type f ! -type l -name '*.proto' -print0 | tr '\0' '\n')"; then
    if [ -n "$odd" ]; then
      refuse "this repo has a *.proto that is neither a regular file nor a link, which this check cannot hash: ${odd//$'\n'/; }"
    fi
  else
    refuse "the files under $PROTO_DIR could not be listed (find's message is above)"
  fi
  (cd "$PROTO_DIR" && find . \( -type f -o -type l \) -name '*.proto' -print0 | sort -z) \
    | while IFS= read -r -d '' rel; do
        rel="${rel#./}"
        # The record is <name><TAB><blob id>: a tab or a newline in the name would put
        # part of the name where the blob id belongs, and the two would compare equal.
        case "$rel" in *"$TAB"*|*"$NL"*) refuse "this repo has a proto whose name holds a tab or a newline, which this check cannot compare: $rel" ;; esac
        # A link into this run's own copy of the server would hash to the server's id
        # whatever this repo holds, so the file it stands for could never be wrong:
        # it is refused instead of compared.
        if [ -L "$PROTO_DIR/$rel" ]; then
          target="$(readlink -f "$PROTO_DIR/$rel" 2>/dev/null)" || target=""
          case "$target" in "$SERVER_DIR"|"$SERVER_DIR"/*)
            refuse "this repo has a proto that is a link into this run's own copy of the server ($target), so it would always hash equal: $rel" ;;
          esac
        fi
        # stderr goes to a file, not into the value: a trace-bearing environment must
        # not make a valid hash read as a failure, and a failure keeps git's reason.
        if ! hashed="$(hash_client_file "$PROTO_DIR/$rel" 2>"$err")"; then
          hashed="$(tr '\n' ' ' <"$err" | sed 's/ *$//')" || hashed=""
          refuse "$PROTO_DIR/$rel could not be hashed (git hash-object failed: ${hashed:-it printed nothing})"
        fi
        case "$hashed" in
          *[!0-9a-f]*|'') refuse "$PROTO_DIR/$rel could not be hashed (git hash-object printed: ${hashed:-nothing})" ;;
        esac
        printf '%s\t%s\n' "$rel" "$hashed"
      done
}

# compare_to <ref>: fills MISSING (server only), EXTRA (here only), DIFFER
# (in both, different content) and LISTING (the server's sorted entries):
# newline-separated client-relative paths
compare_to() {
  local server="$WORK/proto-sync.server" client="$WORK/proto-sync.client" st=0
  server_entries "$1" | sort >"$server" || st=$?
  if [ "$st" != 0 ]; then
    # a refusal has already been reported (3); anything else is an unreadable listing
    [ "$st" = 3 ] || cannot_run "the server's listing at ${1:0:12} could not be read"
    exit 2
  fi
  # A directory that cannot be listed stops the run with find's own message: a proto
  # skipped here would otherwise be reported as missing from this repo.
  st=0
  client_entries | sort >"$client" || st=$?
  if [ "$st" != 0 ]; then
    [ "$st" = 3 ] || cannot_run "the files under $PROTO_DIR could not be listed (find's message is above)"
    exit 2
  fi
  LISTING="$(cat "$server")"
  MISSING="$(comm -23 <(cut -f1 "$server") <(cut -f1 "$client"))"
  EXTRA="$(comm -13 <(cut -f1 "$server") <(cut -f1 "$client"))"
  DIFFER="$(join -t "$TAB" <(cut -f1,2 "$server") <(cut -f1,2 "$client") | awk -F'\t' '$2 != $3 { print $1 }')"
}

# show_diff <client-relative path> <ref>: the first lines of the server-to-here difference.
# Both sides without carriage returns, so that a checkout with Windows line endings
# shows the real edit and not every line. The verdict is made on git's ids, not here.
# An empty difference is not one thing: diff's own status and a byte comparison of
# the two raw files tell a real line-endings pair apart from a copy that is the
# server's file byte for byte (only its git id differs, through the conversion),
# and from a diff that itself failed. THIS_COPY_IDENTICAL records which.
show_diff() {
  local server_copy="$WORK/proto-sync.server-copy" here_copy="$WORK/proto-sync.here-copy" shown diff_rc
  THIS_COPY_IDENTICAL=false
  if ! git -C "$SERVER_DIR" show "$2:$(server_path "$1")" >"$server_copy" 2>/dev/null; then
    printf '        (the server version of %s could not be read)\n' "$1" >&2
    return 0
  fi
  if ! tr -d '\r' <"$server_copy" >"$server_copy.lf" || ! tr -d '\r' <"$PROTO_DIR/$1" >"$here_copy.lf"; then
    printf '        (the difference could not be shown: a file could not be read)\n' >&2
    return 0
  fi
  diff_rc=0
  shown="$(diff -U0 --label "server/$1" --label "here/$1" "$server_copy.lf" "$here_copy.lf" 2>/dev/null)" || diff_rc=$?
  if [ "$diff_rc" = 1 ]; then
    printf '%s\n' "$shown" | sed -n '3,18p' | sed 's/^/        /' >&2
  elif [ "$diff_rc" != 0 ]; then
    printf '        (the difference could not be shown: diff exited %s)\n' "$diff_rc" >&2
  elif cmp -s "$server_copy" "$PROTO_DIR/$1"; then
    THIS_COPY_IDENTICAL=true
    printf "        (the copy is the server's file, byte for byte; the two git ids differ only because this repo converts it on check-in)\n" >&2
  else
    printf '        (the two differ only in their line endings: one has CRLF, the other LF. The verdict is made on git ids after check-in conversion, so the line endings have to match the server ones too)\n' >&2
  fi
}

# list_problems <missing> <extra> <differ> <what to call the server side> <ref>
# One name per line, read whole: a name may contain spaces.
# COPIES_IDENTICAL ends true when every differing file is the server's file byte
# for byte. The verdict guards it with a non-empty differ list: with no differing
# file it says nothing.
list_problems() {
  local rel
  COPIES_IDENTICAL=true
  while IFS= read -r rel; do
    if [ -n "$rel" ]; then report "$rel" "$rel is missing here: the server's $4 has it, this repo does not"; fi
  done <<<"$1"
  while IFS= read -r rel; do
    if [ -n "$rel" ]; then report "$rel" "$rel is extra here: the server's $4 has no such proto"; fi
  done <<<"$2"
  while IFS= read -r rel; do
    if [ -n "$rel" ]; then
      report "$rel" "$rel differs from the server's $4"
      show_diff "$rel" "$5"
      [ "$THIS_COPY_IDENTICAL" = true ] || COPIES_IDENTICAL=false
    fi
  done <<<"$3"
}

distance() {  # how far the server moved on since the lock commit; never affects the verdict
  [ "$lock_commit" != "$head" ] || return 0
  local ahead="" changed="" listed=false
  if [ -n "$SERVER_REPO" ] && command -v gh >/dev/null 2>&1; then
    ahead="$(gh api "repos/$SERVER_REPO/compare/${lock_commit}...${head}" --jq .ahead_by 2>/dev/null)" || ahead=""
  fi
  # from the two commits' trees, so it is exact (the compare API lists at most 300 files)
  # NUL records with the names as they are: line output would C-quote a name with a
  # double quote, a backslash or a control character in it
  if changed="$(git -C "$SERVER_DIR" diff --name-only -z --no-renames "$lock_commit" "$head" \
                 -- "$SERVER_MESSAGE_DIR" "$SERVER_GRPC_DIR" 2>/dev/null | tr '\0' '\n')"; then
    listed=true
  fi
  if [ -z "$ahead" ] && [ "$listed" = false ]; then
    printf '  (how far the server moved could not be read; the verdict does not depend on it)\n' >&2
    return 0
  fi
  if [ -n "$ahead" ]; then
    printf '  server is %s commit(s) past the recorded one' "$ahead" >&2
  else
    printf '  server is past the recorded commit (by how many could not be read)' >&2
  fi
  if [ "$listed" = false ]; then
    printf '; the list of proto files changed since then could not be read\n' >&2
  elif [ -z "$changed" ]; then
    printf '; its protos changed in these files since then: none\n' >&2
  else
    printf '; its protos changed in these files since then:\n' >&2
    printf '    - %s\n' "${changed//$'\n'/$'\n'    - }" >&2
  fi
}

# An empty comparison is not a verdict: if the server had no protos here, "0 files
# match" would read as in sync. That would mean the directories moved.
st=0
head_listing="$(server_entries "$head" | sort)" || st=$?
if [ "$st" != 0 ]; then
  [ "$st" = 3 ] || cannot_run "the server's listing at ${head:0:12} could not be read"
  exit 2
fi
if [ -z "$head_listing" ]; then
  cannot_run "the server's $SERVER_BRANCH head has no .proto files under $SERVER_MESSAGE_DIR or $SERVER_GRPC_DIR"
fi

# ---- the lock -------------------------------------------------------------------------------

if [ ! -f "$LOCK_FILE" ]; then
  report - "$LOCK_FILE is missing. It names a commit of the server whose protos are exactly these files:
    # <one comment line saying what this file is>
    commit=<full commit id>"
  exit 2
fi
# A file saved as UTF-16 or UTF-32 holds zero bytes; a UTF-8 BOM lands in the first
# field. Both would be refused as "found 0" with no hint why, so name the encoding.
if head -c 64 "$LOCK_FILE" | od -An -tx1 | grep -qw 00; then
  report - "$LOCK_FILE is UTF-16- or UTF-32-encoded: it holds zero bytes, which these encodings write and text this check can read does not. Save it as UTF-8 without a byte-order mark, holding one 'commit=<40 hex digits>' line"
  exit 2
fi
# Exactly one such line: with two, one would be ignored, and it could be the stale one.
# a Windows checkout with core.autocrlf leaves the line ending in \r: not part of the id
lock_commit="$(awk -F= '$1 == "commit" { sub(/\r$/, "", $2); print $2; exit }' "$LOCK_FILE")"
lock_lines="$(awk -F= '$1 == "commit" { n++ } END { print n + 0 }' "$LOCK_FILE")"
if [ "$lock_lines" != 1 ]; then
  if [ "$(head -c 3 "$LOCK_FILE")" = $'\357\273\277' ]; then
    report - "$LOCK_FILE starts with a UTF-8 byte-order mark, which this check reads as part of the first line. Save it without one, holding one 'commit=<40 hex digits>' line"
    exit 2
  fi
  report - "$LOCK_FILE must hold exactly one 'commit=<40 hex digits>' line (found $lock_lines)"
  exit 2
fi
if ! printf '%s' "$lock_commit" | grep -Eq '^[0-9a-f]{40}$'; then
  report - "$LOCK_FILE has no 'commit=<40 hex digits>' line (found: '${lock_commit:-nothing}')"
  exit 2
fi

# the clone names its remote after clone.defaultRemoteName, which need not be origin
remote="$(git -C "$SERVER_DIR" remote | head -n 1)" || remote=""
remote="${remote:-origin}"
if ! { git -C "$SERVER_DIR" fetch --quiet --depth 1 "$remote" "$lock_commit" \
        && git -C "$SERVER_DIR" cat-file -e "${lock_commit}^{commit}"; } >"$clone_log" 2>&1; then
  report - "$LOCK_FILE names commit ${lock_commit:0:12}, which the server does not have (or it could not be fetched)"
  exit 1
fi

# ---- compare ---------------------------------------------------------------------------------

printf 'Server %s (%s) at %s; recorded commit %s.\n' "${SERVER_REPO:-server}" "$SERVER_BRANCH" "${head:0:12}" "${lock_commit:0:12}"

compare_to "$head"
head_missing="$MISSING"; head_extra="$EXTRA"; head_differ="$DIFFER"
compare_to "$lock_commit"
lock_missing="$MISSING"; lock_extra="$EXTRA"; lock_differ="$DIFFER"; lock_listing="$LISTING"

# server_moved: true when the server's protos differ between the recorded commit and its tip
server_moved=false
if [ "$head_listing" != "$lock_listing" ]; then
  server_moved=true
fi

if [ -n "$head_missing$head_extra$head_differ" ]; then
  printf 'OUT OF SYNC with %s %s:\n' "${SERVER_REPO:-the server}" "$SERVER_BRANCH" >&2
  list_problems "$head_missing" "$head_extra" "$head_differ" "$SERVER_BRANCH" "$head"
  distance
  if [ -z "$lock_missing$lock_extra$lock_differ" ]; then
    report - "these copies are exactly the recorded commit's protos, so the server has moved on. Copy the server's files, then set $LOCK_FILE to the commit they came from:
    commit=$head"
  # this branch speaks only of differing files, so it must not fire when a file is
  # missing or extra here (copying that file is exactly the fix), or after the
  # server moved on (the sentence would contradict the distance report above it)
  elif [ -n "$head_differ" ] && [ -z "$head_missing$head_extra" ] && [ "$server_moved" = false ] && [ "$COPIES_IDENTICAL" = true ]; then
    report - "the server's protos are the same at the recorded commit and at $SERVER_BRANCH, and these copies are the server's files byte for byte: their git ids differ only because this repo converts their line endings on check-in. Copying them again changes nothing. Either the server's protos get LF line endings, or this repo stops converting them on check-in (for example 'protoc/** -text' in .gitattributes)."
  # nothing missing or extra and every differing file the server's byte for byte,
  # with the server moved on: the lock is behind, and copying cannot change an id -
  # the conversion is what keeps the run red, so the remedy is the lock alone
  elif [ -n "$head_differ" ] && [ -z "$head_missing$head_extra" ] && [ "$COPIES_IDENTICAL" = true ]; then
    report - "these copies are the server's files byte for byte at $SERVER_BRANCH, and the server's protos have changed since the recorded commit: the lock is behind, and this repo converting their line endings on check-in is what keeps the run red. Set $LOCK_FILE to the commit they came from:
    commit=$head"
  # the check cannot tell a local edit from copies that are the server's files as
  # they stood at a commit between the two (telling them apart would need the
  # commits between, which the shallow clone does not have), so it names both
  elif [ "$server_moved" = true ]; then
    report - "these copies match neither the recorded commit nor $SERVER_BRANCH. Either they were changed here, or they are the server's files as they stood at some commit between the two and the lock was not moved. Copy the server's files, then set $LOCK_FILE to the commit they came from:
    commit=$head"
  else
    report - "the server's protos are the same at the recorded commit and at $SERVER_BRANCH, and these copies match neither. Either they were changed here, or a file was not copied at the last sync. Copy the server's files, then set $LOCK_FILE to the commit they came from:
    commit=$head"
  fi
  printf 'RESULT: OUT OF SYNC\n' >&2
  exit 1
fi

if [ -n "$lock_missing$lock_extra$lock_differ" ]; then
  report - "$LOCK_FILE names commit ${lock_commit:0:12}, whose protos differ from these files (they match $SERVER_BRANCH). Set it to the commit they came from:
    commit=$head"
  printf 'RESULT: OUT OF SYNC (lock file)\n' >&2
  exit 1
fi

st=0
count="$(client_entries | wc -l | tr -d ' ')" || st=$?
if [ "$st" != 0 ]; then
  [ "$st" = 3 ] || cannot_run "the files under $PROTO_DIR could not be counted"
  exit 2
fi
printf 'IN SYNC: %s files match %s %s, and the lock names a commit whose protos are these files.\n' "$count" "${SERVER_REPO:-the server}" "$SERVER_BRANCH"
if [ "$lock_commit" != "$head" ]; then distance; fi
printf 'RESULT: IN SYNC\n'
