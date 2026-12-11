#!/usr/bin/env bash
#
# op-create-version.sh - create a version in an OpenProject project
#                        via the API v3.
#
# Usage:
#   op-create-version.sh [options] -p PROJECT -n NAME -s START -e END
#
# Required:
#   -p PROJECT   project identifier (e.g. "openssl") or numeric id
#   -n NAME      version name
#   -s START     start date, YYYY-MM-DD
#   -e END       end (finish) date, YYYY-MM-DD
#
# Optional:
#   -u URL       OpenProject base URL (default: $OPENPROJECT_URL)
#   -k APIKEY    API key (default: $OPENPROJECT_API_KEY)
#   -d DESC      version description (markdown)
#   -S STATUS    open | locked | closed      (default: open)
#   -H SHARING   none | descendants | hierarchy | tree | system
#                                            (default: none)
#   -h           show this help
#
# Environment:
#   OPENPROJECT_URL      e.g. https://openproject.example.com
#   OPENPROJECT_API_KEY  personal API token (My account -> Access tokens)
#
# Requires: curl, jq, GNU date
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

for cmd in curl jq date; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command '$cmd' missing"
done

base_url=${OPENPROJECT_URL:-}
api_key=${OPENPROJECT_API_KEY:-}
project=""
name=""
start_date=""
end_date=""
description=""
status="open"
sharing="none"

while getopts ":u:k:p:n:s:e:d:S:H:h" opt; do
    case $opt in
        u) base_url=$OPTARG ;;
        k) api_key=$OPTARG ;;
        p) project=$OPTARG ;;
        n) name=$OPTARG ;;
        s) start_date=$OPTARG ;;
        e) end_date=$OPTARG ;;
        d) description=$OPTARG ;;
        S) status=$OPTARG ;;
        H) sharing=$OPTARG ;;
        h) usage 0 ;;
        :) die "option -$OPTARG requires an argument" ;;
        *) die "unknown option -$OPTARG (try -h)" ;;
    esac
done

[[ -n $base_url ]] || die "no URL: use -u or set OPENPROJECT_URL"
[[ -n $api_key  ]] || die "no API key: use -k or set OPENPROJECT_API_KEY"
[[ -n $project  ]] || die "missing -p PROJECT"
[[ -n $name     ]] || die "missing -n NAME"
[[ -n $start_date ]] || die "missing -s START"
[[ -n $end_date   ]] || die "missing -e END"

base_url=${base_url%/}

# Validate dates: strict YYYY-MM-DD and a real calendar date.
check_date() {
    local d=$1 what=$2
    [[ $d =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] ||
        die "$what '$d' is not in YYYY-MM-DD format"
    [[ $(date -d "$d" +%F 2>/dev/null) == "$d" ]] ||
        die "$what '$d' is not a valid date"
}
check_date "$start_date" "start date"
check_date "$end_date"   "end date"
[[ ! $end_date < $start_date ]] ||
    die "end date $end_date is before start date $start_date"

case $status in
    open|locked|closed) ;;
    *) die "invalid status '$status'" ;;
esac
case $sharing in
    none|descendants|hierarchy|tree|system) ;;
    *) die "invalid sharing '$sharing'" ;;
esac

# Issue an API request. Sets globals: resp_body, resp_code.
api() {
    local method=$1 path=$2 data=${3:-}
    local tmp
    tmp=$(mktemp)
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
        rm -f "$tmp"
        printf '%s: connection to %s failed\n' "$prog" "$base_url" >&2
        exit 2
    fi
    resp_body=$(<"$tmp")
    rm -f "$tmp"
}

# Print an OpenProject error document and exit.
api_fail() {
    local ctx=$1
    printf '%s: %s failed (HTTP %s)\n' "$prog" "$ctx" "$resp_code" >&2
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

# 1. Resolve the project (accepts identifier or id) to its canonical href.
proj_enc=$(jq -rn --arg p "$project" '$p|@uri')
api GET "/api/v3/projects/$proj_enc"
[[ $resp_code == 200 ]] || api_fail "lookup of project '$project'"
project_href=$(jq -r '._links.self.href' <<<"$resp_body")
project_name=$(jq -r '.name' <<<"$resp_body")

# 2. Build the version payload.
payload=$(jq -n \
    --arg name    "$name" \
    --arg start   "$start_date" \
    --arg end     "$end_date" \
    --arg status  "$status" \
    --arg sharing "$sharing" \
    --arg desc    "$description" \
    --arg proj    "$project_href" '
    {
      name: $name,
      startDate: $start,
      endDate: $end,
      status: $status,
      sharing: $sharing,
      _links: { definingProject: { href: $proj } }
    }
    + (if $desc == "" then {}
       else { description: { format: "markdown", raw: $desc } } end)')

# 3. Create it.
api POST "/api/v3/versions" "$payload"
[[ $resp_code == 201 ]] || api_fail "version creation"

jq -r --arg pn "$project_name" '
    "Created version \"\(.name)\" (id \(.id)) in project \"\($pn)\"\n" +
    "  start: \(.startDate // "-")  end: \(.endDate // "-")  " +
    "status: \(.status)  sharing: \(.sharing)"' <<<"$resp_body"
