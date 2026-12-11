#!/usr/bin/env bash
#
# op-list-versions.sh - list the versions available in an OpenProject
#                       project (id, name, dates, status) via the API v3.
#
# Usage:
#   op-list-versions.sh [options] -p PROJECT
#
# Required:
#   -p PROJECT   project identifier (e.g. "openssl") or numeric id
#
# Optional:
#   -u URL       OpenProject base URL (default: $OPENPROJECT_URL)
#   -k APIKEY    API key (default: $OPENPROJECT_API_KEY)
#   -t           tab-separated output, no header (for scripting):
#                id name start end status defining-project
#   -h           show this help
#
# "Available" includes versions shared into the project from another
# project; those are marked with the project that defines them.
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
project=""
tsv=0

while getopts ":u:k:p:th" opt; do
    case $opt in
        u) base_url=$OPTARG ;;
        k) api_key=$OPTARG ;;
        p) project=$OPTARG ;;
        t) tsv=1 ;;
        h) usage 0 ;;
        :) die "option -$OPTARG requires an argument" ;;
        *) die "unknown option -$OPTARG (try -h)" ;;
    esac
done

[[ -n $base_url ]] || die "no URL: use -u or set OPENPROJECT_URL"
[[ -n $api_key  ]] || die "no API key: use -k or set OPENPROJECT_API_KEY"
[[ -n $project  ]] || die "missing -p PROJECT"
base_url=${base_url%/}

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

# api PATH  -> sets resp_code, resp_body
api() {
    if ! resp_code=$(curl -sS -u "apikey:$api_key" \
            -H "Accept: application/hal+json" \
            -o "$tmp" -w '%{http_code}' "$base_url$1"); then
        printf '%s: connection to %s failed\n' "$prog" "$base_url" >&2
        exit 2
    fi
    resp_body=$(<"$tmp")
}

api_fail() {
    printf '%s: %s failed (HTTP %s)\n' "$prog" "$1" "$resp_code" >&2
    jq -r '"  " + (.message // tostring)' <<<"$resp_body" 2>/dev/null >&2 ||
        printf '%s\n' "$resp_body" | head -n 20 >&2
    exit 2
}

proj_enc=$(jq -rn --arg p "$project" '$p|@uri')
api "/api/v3/projects/$proj_enc"
[[ $resp_code == 200 ]] || api_fail "lookup of project '$project'"
project_id=$(jq -r '.id' <<<"$resp_body")
project_name=$(jq -r '.name' <<<"$resp_body")

api "/api/v3/projects/$project_id/versions"
[[ $resp_code == 200 ]] || api_fail "listing versions of '$project_name'"

# id, name, start, end, status, defining project ("" if this project).
rows=$(jq -r --arg pid "$project_id" '
    ._embedded.elements
    | sort_by(.startDate // "9999-99-99", .name)[]
    | [ .id, .name,
        (.startDate // "-"), (.endDate // "-"), .status,
        ( ._links.definingProject
          | if (.href // "" | split("/") | last) == $pid then ""
            else (.title // .href // "") end ) ]
    | @tsv' <<<"$resp_body")

if (( tsv )); then
    [[ -n $rows ]] && printf '%s\n' "$rows"
    exit 0
fi

if [[ -z $rows ]]; then
    printf 'No versions available in project "%s".\n' "$project_name"
    exit 0
fi

printf 'Versions in project "%s" (id %s):\n\n' "$project_name" "$project_id"
awk -F '\t' '
    { for (c = 1; c <= 5; c++) { f[NR, c] = $c
          if (length($c) > w[c]) w[c] = length($c) }
      from[NR] = ($6 == "" ? "" : "  (shared from " $6 ")") }
    END {
      split("ID NAME START END STATUS", h, " ")
      for (c = 1; c <= 5; c++) if (length(h[c]) > w[c]) w[c] = length(h[c])
      printf "%-*s  %-*s  %-*s  %-*s  %s\n",
          w[1], h[1], w[2], h[2], w[3], h[3], w[4], h[4], h[5]
      for (i = 1; i <= NR; i++)
          printf "%-*s  %-*s  %-*s  %-*s  %s%s\n",
              w[1], f[i,1], w[2], f[i,2], w[3], f[i,3],
              w[4], f[i,4], f[i,5], from[i]
    }' <<<"$rows"

printf '\n%d version(s)\n' "$(wc -l <<<"$rows")"
