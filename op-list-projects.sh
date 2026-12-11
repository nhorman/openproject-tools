#!/usr/bin/env bash
#
# op-list-projects.sh - list OpenProject projects (id, identifier, name)
#                       via the API v3.
#
# Usage:
#   op-list-projects.sh [options]
#
# Optional:
#   -u URL       OpenProject base URL (default: $OPENPROJECT_URL)
#   -k APIKEY    API key (default: $OPENPROJECT_API_KEY)
#   -a           include archived projects
#   -t           tab-separated output, no header (for scripting)
#   -h           show this help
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

for cmd in curl jq; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command '$cmd' missing"
done

base_url=${OPENPROJECT_URL:-}
api_key=${OPENPROJECT_API_KEY:-}
archived=0
tsv=0

while getopts ":u:k:ath" opt; do
    case $opt in
        u) base_url=$OPTARG ;;
        k) api_key=$OPTARG ;;
        a) archived=1 ;;
        t) tsv=1 ;;
        h) usage 0 ;;
        :) die "option -$OPTARG requires an argument" ;;
        *) die "unknown option -$OPTARG (try -h)" ;;
    esac
done

[[ -n $base_url ]] || die "no URL: use -u or set OPENPROJECT_URL"
[[ -n $api_key  ]] || die "no API key: use -k or set OPENPROJECT_API_KEY"
base_url=${base_url%/}

# Default API behaviour returns only active projects; with -a, ask for
# both active and archived.
filters=""
if (( archived )); then
    filters='[{"active":{"operator":"=","values":["t","f"]}}]'
fi

page_size=100
offset=1          # OpenProject's offset is a 1-based page number
rows=""
total=-1
seen=0

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

while :; do
    args=(
        -sS -G
        -u "apikey:$api_key"
        -H "Accept: application/hal+json"
        -o "$tmp" -w '%{http_code}'
        --data-urlencode "pageSize=$page_size"
        --data-urlencode "offset=$offset"
        --data-urlencode 'sortBy=[["id","asc"]]'
    )
    [[ -n $filters ]] && args+=(--data-urlencode "filters=$filters")

    if ! code=$(curl "${args[@]}" "$base_url/api/v3/projects"); then
        printf '%s: connection to %s failed\n' "$prog" "$base_url" >&2
        exit 2
    fi
    body=$(<"$tmp")

    if [[ $code != 200 ]]; then
        printf '%s: project listing failed (HTTP %s)\n' "$prog" "$code" >&2
        jq -r '"  " + (.message // tostring)' <<<"$body" 2>/dev/null >&2 ||
            printf '%s\n' "$body" | head -n 20 >&2
        exit 2
    fi

    total=$(jq -r '.total' <<<"$body")
    count=$(jq -r '.count' <<<"$body")
    rows+=$(jq -r '._embedded.elements[]
                   | [.id, .identifier, .name, (.active|tostring)]
                   | @tsv' <<<"$body")
    rows+=$'\n'
    seen=$(( seen + count ))

    # Stop after the last page. offset counts pages, so a server-side
    # pageSize cap below what we asked for still pages correctly; the
    # count > 0 check guards against looping on an empty page.
    (( count > 0 && seen < total )) || break
    offset=$(( offset + 1 ))
done

rows=${rows%$'\n'}

if (( tsv )); then
    # id <TAB> identifier <TAB> name <TAB> active
    [[ -n $rows ]] && printf '%s\n' "$rows"
    exit 0
fi

if [[ -z $rows ]]; then
    echo "No projects visible to this user."
    exit 0
fi

awk -F '\t' '
    { id[NR] = $1; ident[NR] = $2
      name[NR] = $3 ($4 == "true" ? "" : " (archived)")
      if (length($1) > w1) w1 = length($1)
      if (length($2) > w2) w2 = length($2) }
    END {
      if (w1 < 2) w1 = 2; if (w2 < 10) w2 = 10
      printf "%-*s  %-*s  %s\n", w1, "ID", w2, "IDENTIFIER", "NAME"
      for (i = 1; i <= NR; i++)
          printf "%-*s  %-*s  %s\n", w1, id[i], w2, ident[i], name[i]
    }' <<<"$rows"

printf '\n%d project(s)\n' "$seen"
