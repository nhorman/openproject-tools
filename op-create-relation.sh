#!/usr/bin/env bash
#
# op-create-relation.sh - create a relation between two OpenProject
#                         work packages via the API v3.
#
# Usage:
#   op-create-relation.sh [options] -f FROM -t TO -r TYPE
#   op-create-relation.sh -L
#
# Required:
#   -f FROM      id of the work package the relation is created on
#   -t TO        id of the related work package
#   -r TYPE      relation type, read as "FROM <TYPE> TO" (see -L)
#
# Optional:
#   -u URL       OpenProject base URL (default: $OPENPROJECT_URL)
#   -k APIKEY    API key (default: $OPENPROJECT_API_KEY)
#   -d DESC      relation description
#   -l DAYS      lag in working days (precedes/follows only, >= 0)
#   -A           allow the successor of a precedes/follows relation to
#                be switched to automatic scheduling (by default a
#                manually scheduled successor is kept manual, with its
#                dates unchanged)
#   -n           dry run: show what would be created, change nothing
#   -L           list the relation types and exit
#   -h           show this help
#
# Note: parent/child is a hierarchy, not a relation, in OpenProject and
# is not created by this script.
#
# Environment:
#   OPENPROJECT_URL      e.g. https://openproject.example.com
#   OPENPROJECT_API_KEY  personal API token (My account -> Access tokens)
#
# Requires: curl, jq
#
# Exit status: 0 on success, 1 on usage error, 2 on API error.

set -euo pipefail

prog=${0##*/}

usage() {
    sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"
    exit "${1:-1}"
}

die() {
    printf '%s: %s\n' "$prog" "$*" >&2
    exit 1
}

# type|reverse|meaning of "FROM <type> TO"
relation_types=(
    "relates|relates|FROM is related to TO"
    "duplicates|duplicated|FROM duplicates TO"
    "duplicated|duplicates|FROM is duplicated by TO"
    "blocks|blocked|FROM blocks TO"
    "blocked|blocks|FROM is blocked by TO"
    "precedes|follows|FROM is a predecessor of TO"
    "follows|precedes|FROM is a successor of TO"
    "includes|partof|FROM includes TO"
    "partof|includes|FROM is part of TO"
    "requires|required|FROM requires TO"
    "required|requires|FROM is required by TO"
)

list_types() {
    printf '%-11s %-11s %s\n' TYPE REVERSE MEANING
    local t
    for t in "${relation_types[@]}"; do
        IFS='|' read -r a b c <<<"$t"
        printf '%-11s %-11s %s\n' "$a" "$b" "$c"
    done
    exit 0
}

base_url=${OPENPROJECT_URL:-}
api_key=${OPENPROJECT_API_KEY:-}
from=""
to=""
rtype=""
desc=""
lag=""
allow_auto=0
dry_run=0

while getopts ":u:k:f:t:r:d:l:AnLh" opt; do
    case $opt in
        u) base_url=$OPTARG ;;
        k) api_key=$OPTARG ;;
        f) from=$OPTARG ;;
        t) to=$OPTARG ;;
        r) rtype=$OPTARG ;;
        d) desc=$OPTARG ;;
        l) lag=$OPTARG ;;
        A) allow_auto=1 ;;
        n) dry_run=1 ;;
        L) list_types ;;
        h) usage 0 ;;
        :) die "option -$OPTARG requires an argument" ;;
        *) die "unknown option -$OPTARG (try -h)" ;;
    esac
done

for cmd in curl jq; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command '$cmd' missing"
done

[[ -n $base_url ]] || die "no URL: use -u or set OPENPROJECT_URL"
[[ -n $api_key  ]] || die "no API key: use -k or set OPENPROJECT_API_KEY"
[[ -n $from     ]] || die "missing -f FROM"
[[ -n $to       ]] || die "missing -t TO"
[[ -n $rtype    ]] || die "missing -r TYPE (see -L)"
base_url=${base_url%/}

from=${from#\#}
to=${to#\#}
[[ $from =~ ^[0-9]+$ ]] || die "FROM '$from' is not a work package id"
[[ $to   =~ ^[0-9]+$ ]] || die "TO '$to' is not a work package id"
[[ $from != "$to" ]]    || die "a work package cannot be related to itself"

rtype=${rtype,,}
meaning=""
for t in "${relation_types[@]}"; do
    IFS='|' read -r a _ c <<<"$t"
    if [[ $a == "$rtype" ]]; then
        meaning=$c
        break
    fi
done
[[ -n $meaning ]] || die "unknown relation type '$rtype' (see -L)"

if [[ -n $lag ]]; then
    [[ $rtype == precedes || $rtype == follows ]] ||
        die "-l applies only to precedes/follows relations"
    [[ $lag =~ ^[0-9]+$ ]] || die "lag '$lag' must be an integer >= 0"
fi

# ---------------------------------------------------------------------
# API helpers
# ---------------------------------------------------------------------

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

# api METHOD PATH [JSON-BODY] -> sets resp_code, resp_body
api() {
    local method=$1 path=$2 data=${3:-}
    local -a args=(
        -sS -X "$method"
        -u "apikey:$api_key"
        -H "Accept: application/hal+json"
        -o "$tmp" -w '%{http_code}'
    )
    if [[ -n $data ]]; then
        args+=(-H "Content-Type: application/json" --data-binary "$data")
    fi
    if ! resp_code=$(curl "${args[@]}" "$base_url$path"); then
        printf '%s: connection to %s failed\n' "$prog" "$base_url" >&2
        exit 2
    fi
    resp_body=$(<"$tmp")
}

api_fail() {
    printf '%s: %s failed (HTTP %s)\n' "$prog" "$1" "$resp_code" >&2
    if jq -e . >/dev/null 2>&1 <<<"$resp_body"; then
        jq -r '
            if ._embedded.errors then
                ._embedded.errors[] | "  - " + .message
            else
                "  " + (.message // tostring)
            end' <<<"$resp_body" >&2
    else
        printf '%s\n' "$resp_body" | head -n 20 >&2
    fi
    exit 2
}

wp_label() {
    jq -r '"#\(.id) [\(._links.type.title // "?")] \(.subject)"' \
        <<<"$1"
}

# ---------------------------------------------------------------------
# Look up both work packages
# ---------------------------------------------------------------------

api GET "/api/v3/work_packages/$from"
[[ $resp_code == 200 ]] || api_fail "lookup of work package #$from"
from_json=$resp_body

api GET "/api/v3/work_packages/$to"
[[ $resp_code == 200 ]] || api_fail "lookup of work package #$to"
to_json=$resp_body

printf 'From : %s\n' "$(wp_label "$from_json")"
printf 'Type : %s  (%s)\n' "$rtype" "$meaning"
printf 'To   : %s\n' "$(wp_label "$to_json")"
[[ -n $lag  ]] && printf 'Lag  : %s day(s)\n' "$lag"
[[ -n $desc ]] && printf 'Desc : %s\n' "$desc"

# For precedes/follows, note the successor's scheduling state so it can
# be restored: adding a predecessor can switch a work package to
# automatic scheduling (OpenProject >= 15.4).
succ_id=""
succ_json=""
case $rtype in
    follows)  succ_id=$from; succ_json=$from_json ;;
    precedes) succ_id=$to;   succ_json=$to_json ;;
esac
succ_manual=false
if [[ -n $succ_id ]]; then
    succ_manual=$(jq -r '.scheduleManually' <<<"$succ_json")
fi

if (( dry_run )); then
    echo
    echo "Dry run: nothing created."
    exit 0
fi

# ---------------------------------------------------------------------
# Create the relation
# ---------------------------------------------------------------------

payload=$(jq -n \
    --arg type "$rtype" \
    --arg desc "$desc" \
    --arg lag  "$lag" \
    --arg from "/api/v3/work_packages/$from" \
    --arg to   "/api/v3/work_packages/$to" '
    { type: $type,
      _links: { from: { href: $from }, to: { href: $to } } }
    + (if $desc == "" then {} else { description: $desc } end)
    + (if $lag  == "" then {} else { lag: ($lag|tonumber) } end)')

api POST "/api/v3/work_packages/$from/relations" "$payload"
[[ $resp_code == 201 ]] || api_fail "creating the relation"
rel_id=$(jq -r '.id' <<<"$resp_body")
rel_name=$(jq -r '.name // .type' <<<"$resp_body")
printf '\nCreated relation %s: #%s %s #%s\n' \
    "$rel_id" "$from" "$rel_name" "$to"

# ---------------------------------------------------------------------
# Keep a manually scheduled successor manual
# ---------------------------------------------------------------------

[[ -n $succ_id && $succ_manual == true ]] || exit 0

api GET "/api/v3/work_packages/$succ_id"
[[ $resp_code == 200 ]] || api_fail "re-reading work package #$succ_id"
[[ $(jq -r '.scheduleManually' <<<"$resp_body") == true ]] && exit 0

if (( allow_auto )); then
    printf 'Successor #%s is now automatically scheduled (-A).\n' "$succ_id"
    exit 0
fi

# Restore manual mode with the original dates. Milestones carry a
# single "date"; other types carry startDate/dueDate.
lock=$(jq -r '.lockVersion' <<<"$resp_body")
patch=$(jq -c --argjson lock "$lock" '
    { lockVersion: $lock, scheduleManually: true }
    + (if has("date") then { date: .date }
       else { startDate: .startDate, dueDate: .dueDate } end)' \
    <<<"$succ_json")
api PATCH "/api/v3/work_packages/$succ_id" "$patch"
[[ $resp_code == 200 ]] ||
    api_fail "restoring manual scheduling on #$succ_id"
printf 'Successor #%s kept in manual scheduling, dates unchanged.\n' \
    "$succ_id"
