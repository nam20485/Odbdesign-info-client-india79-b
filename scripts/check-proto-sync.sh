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
# that $LOCK_FILE names a server commit whose protos are exactly these files, so
# the lock is a truthful record of where they came from.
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
# it is set (GitHub Actions provides it), otherwise with the local `gh` login. The
# report never affects the verdict.
#
# When the check fails: copy the changed files from the server, make this repo
# build against them, put the commit the run names into $LOCK_FILE, open a PR.

set -euo pipefail
export LC_ALL=C

SERVER_URL="${SERVER_URL:-https://github.com/nam20485/OdbDesign.git}"
SERVER_BRANCH="${SERVER_BRANCH:-development}"
SERVER_REPO="${SERVER_REPO-nam20485/OdbDesign}"
SERVER_MESSAGE_DIR="OdbDesignLib/protoc"
SERVER_GRPC_DIR="OdbDesignServer/protoc/grpc"
LOCK_FILE="${LOCK_FILE:-proto-sync.lock}"
PROTO_DIR="${PROTO_DIR:-}"
TAB="$(printf '\t')"

in_ci() { [ "${GITHUB_ACTIONS:-}" = "true" ]; }

# annotate <path or -> <message>: a GitHub annotation; workflow commands are one line
annotate() {
  in_ci || return 0
  local body="${2//'%'/'%25'}"
  body="${body//$'\r'/}"
  body="${body//$'\n'/'%0A'}"
  if [ "$1" = "-" ]; then printf '::error::%s\n' "$body"
  else printf '::error file=%s::%s\n' "$1" "$body"; fi
}

# report <client-relative path or -> <message>: one problem, on stderr and as an annotation
report() {
  printf '  - %s\n' "$2" >&2
  local where="-"
  if [ "$1" != "-" ] && [ -n "${client_top:-}" ]; then where="${PROTO_DIR#"$client_top"/}/$1"; fi
  annotate "$where" "$2"
}

cannot_run() { report - "cannot run: $*"; exit 2; }

[ -n "$PROTO_DIR" ] || cannot_run "PROTO_DIR is not set"
[ -d "$PROTO_DIR" ] || cannot_run "PROTO_DIR does not exist: $PROTO_DIR"
command -v git >/dev/null 2>&1 || cannot_run "git is not installed"

# What this run creates is removed when it ends, also where no runner cleans up.
WORK="${RUNNER_TEMP:-}"
if [ -n "$WORK" ]; then
  trap 'rm -rf "$WORK/proto-sync-server"; rm -f "$WORK"/proto-sync-clone.log "$WORK"/proto-sync.server "$WORK"/proto-sync.client' EXIT
else
  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT
fi
SERVER_DIR="$WORK/proto-sync-server"
rm -rf "$SERVER_DIR"

clone_log="$WORK/proto-sync-clone.log"
if ! {
  git clone --quiet --depth 1 --filter=blob:none --sparse --branch "$SERVER_BRANCH" "$SERVER_URL" "$SERVER_DIR"
  git -C "$SERVER_DIR" sparse-checkout set --no-cone "/$SERVER_MESSAGE_DIR/" "/$SERVER_GRPC_DIR/"
} >"$clone_log" 2>&1; then
  sed 's/^/    /' "$clone_log" >&2
  rm -rf "$SERVER_DIR"
  cannot_run "could not fetch $SERVER_URL at branch '$SERVER_BRANCH'"
fi
head="$(git -C "$SERVER_DIR" rev-parse HEAD)"

# server_entries <ref>: "<client-relative path><TAB><blob id>" for every *.proto
# the server has under its two directories at that ref.
# -z gives NUL-terminated records with the names as they are. Line records would
# C-quote a name with a non-ASCII byte, a quote or a backslash in it, and a name
# so wrapped no longer ends in ".proto": it would be dropped, and a proto that is
# missing here would never be reported.
server_entries() {
  git -C "$SERVER_DIR" ls-tree -z -r "$1" -- "$SERVER_MESSAGE_DIR" "$SERVER_GRPC_DIR" 2>/dev/null \
    | while IFS= read -r -d '' entry; do
        path="${entry#*"$TAB"}"
        case "$path" in
          "$SERVER_MESSAGE_DIR"/*.proto) rel="${path#"$SERVER_MESSAGE_DIR"/}" ;;
          "$SERVER_GRPC_DIR"/*.proto)   rel="grpc/${path#"$SERVER_GRPC_DIR"/}" ;;
          *) continue ;;
        esac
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
PROTO_DIR="$(cd "$PROTO_DIR" && pwd -P)"   # physical: the same form git reports
client_top="$(git -C "$PROTO_DIR" rev-parse --show-toplevel 2>/dev/null)" || client_top=""
if [ -n "$client_top" ]; then
  hash_client_file() { git -C "$client_top" hash-object "--path=${1#"$client_top"/}" "$1"; }
else
  hash_client_file() { git hash-object "$1"; }
fi

client_entries() {
  (cd "$PROTO_DIR" && find . -type f -name '*.proto' | sed 's|^\./||' | sort) \
    | while IFS= read -r rel; do
        printf '%s\t%s\n' "$rel" "$(hash_client_file "$PROTO_DIR/$rel")"
      done
}

# compare_to <ref>: fills MISSING (server only), EXTRA (here only) and DIFFER
# (in both, different content): newline-separated client-relative paths
compare_to() {
  local server="$WORK/proto-sync.server" client="$WORK/proto-sync.client"
  server_entries "$1" | sort >"$server"
  client_entries | sort >"$client"
  MISSING="$(comm -23 <(cut -f1 "$server") <(cut -f1 "$client"))"
  EXTRA="$(comm -13 <(cut -f1 "$server") <(cut -f1 "$client"))"
  DIFFER="$(join -t "$TAB" <(cut -f1,2 "$server") <(cut -f1,2 "$client") | awk -F'\t' '$2 != $3 { print $1 }')"
}

# show_diff <client-relative path> <ref>: the first lines of the server-to-here difference
show_diff() {
  {
    diff -U0 --label "server/$1" --label "here/$1" \
      <(git -C "$SERVER_DIR" show "$2:$(server_path "$1")" 2>/dev/null) "$PROTO_DIR/$1" 2>/dev/null \
      || true
  } | sed -n '3,18p' | sed 's/^/        /' >&2
}

# list_problems <missing> <extra> <differ> <what to call the server side> <ref>
# One name per line, read whole: a name may contain spaces.
list_problems() {
  local rel
  while IFS= read -r rel; do
    if [ -n "$rel" ]; then report "$rel" "$rel is missing here: the server's $4 has it, this repo does not"; fi
  done <<<"$1"
  while IFS= read -r rel; do
    if [ -n "$rel" ]; then report "$rel" "$rel is extra here: the server's $4 has no such proto"; fi
  done <<<"$2"
  while IFS= read -r rel; do
    if [ -n "$rel" ]; then report "$rel" "$rel differs from the server's $4"; show_diff "$rel" "$5"; fi
  done <<<"$3"
}

distance() {  # how far the server moved on since the lock commit; never affects the verdict
  [ "$lock_commit" != "$head" ] || return 0
  local ahead="" changed
  if [ -n "$SERVER_REPO" ] && command -v gh >/dev/null 2>&1; then
    ahead="$(gh api "repos/$SERVER_REPO/compare/${lock_commit}...${head}" --jq .ahead_by 2>/dev/null)" || ahead=""
  fi
  # from the two commits' trees, so it is exact (the compare API lists at most 300 files)
  changed="$(git -C "$SERVER_DIR" diff --name-only --no-renames "$lock_commit" "$head" \
               -- "$SERVER_MESSAGE_DIR" "$SERVER_GRPC_DIR" 2>/dev/null)" || changed=""
  if [ -z "$ahead" ] && [ -z "$changed" ]; then
    printf '  (how far the server moved could not be read; the verdict does not depend on it)\n' >&2
    return 0
  fi
  if [ -n "$ahead" ]; then
    printf '  server is %s commit(s) past the recorded one' "$ahead" >&2
  else
    printf '  server is past the recorded commit' >&2
  fi
  printf '; its protos changed in these files since then: ' >&2
  if [ -z "$changed" ]; then
    printf 'none\n' >&2
  else
    printf '\n' >&2
    sed 's/^/    - /' <<<"$changed" >&2
  fi
}

# An empty comparison is not a verdict: if the server had no protos here, "0 files
# match" would read as in sync. That would mean the directories moved.
if [ -z "$(server_entries "$head")" ]; then
  cannot_run "the server's $SERVER_BRANCH head has no .proto files under $SERVER_MESSAGE_DIR or $SERVER_GRPC_DIR"
fi

# ---- the lock -------------------------------------------------------------------------------

if [ ! -f "$LOCK_FILE" ]; then
  report - "$LOCK_FILE is missing. It records the server commit these protos were copied from:
    # <one comment line saying what this file is>
    commit=<full commit id>"
  exit 2
fi
# a Windows checkout with core.autocrlf leaves the line ending in \r: not part of the id
lock_commit="$(awk -F= '$1 == "commit" { sub(/\r$/, "", $2); print $2; exit }' "$LOCK_FILE")"
if ! printf '%s' "$lock_commit" | grep -Eq '^[0-9a-f]{40}$'; then
  report - "$LOCK_FILE has no 'commit=<40 hex digits>' line (found: '${lock_commit:-nothing}')"
  exit 2
fi

if ! { git -C "$SERVER_DIR" fetch --quiet --depth 1 origin "$lock_commit" \
        && git -C "$SERVER_DIR" cat-file -e "${lock_commit}^{commit}"; } >"$clone_log" 2>&1; then
  report - "$LOCK_FILE names commit ${lock_commit:0:12}, which the server does not have (or it could not be fetched)"
  exit 1
fi

# ---- compare ---------------------------------------------------------------------------------

printf 'Server %s (%s) at %s; recorded commit %s.\n' "${SERVER_REPO:-server}" "$SERVER_BRANCH" "${head:0:12}" "${lock_commit:0:12}"

compare_to "$head"
head_missing="$MISSING"; head_extra="$EXTRA"; head_differ="$DIFFER"
compare_to "$lock_commit"
lock_missing="$MISSING"; lock_extra="$EXTRA"; lock_differ="$DIFFER"

# server_moved: true when the server's protos differ between the recorded commit and its tip
server_moved=false
if [ "$(server_entries "$head" | sort)" != "$(server_entries "$lock_commit" | sort)" ]; then
  server_moved=true
fi

if [ -n "$head_missing$head_extra$head_differ" ]; then
  printf 'OUT OF SYNC with %s %s:\n' "${SERVER_REPO:-the server}" "$SERVER_BRANCH" >&2
  list_problems "$head_missing" "$head_extra" "$head_differ" "$SERVER_BRANCH" "$head"
  distance
  if [ -z "$lock_missing$lock_extra$lock_differ" ]; then
    report - "these copies are exactly the recorded commit's protos, so the server has moved on. Copy the server's files, then set $LOCK_FILE to the commit they came from:
    commit=$head"
  elif [ "$server_moved" = true ]; then
    report - "these copies match neither the recorded commit nor $SERVER_BRANCH: they were changed here as well as on the server. Copy the server's files, then set $LOCK_FILE to the commit they came from:
    commit=$head"
  else
    report - "the server's protos have not changed since the recorded commit: these copies were changed here"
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

count="$(client_entries | wc -l | tr -d ' ')"
printf 'IN SYNC: %s files match %s %s, and the lock records where they came from.\n' "$count" "${SERVER_REPO:-the server}" "$SERVER_BRANCH"
if [ "$lock_commit" != "$head" ]; then distance; fi
printf 'RESULT: IN SYNC\n'
