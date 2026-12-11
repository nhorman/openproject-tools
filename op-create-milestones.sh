#!/usr/bin/env bash
#
# op-create-milestones.sh - create the OpenSSL release milestones for an
#                           existing OpenProject version via the API v3.
#
# Usage:
#   op-create-milestones.sh [options] -p PROJECT -v VERSION
#
# Required:
#   -p PROJECT   project identifier (e.g. "openssl") or numeric id
#   -v VERSION   version name (e.g. "3.7.0") or numeric version id; must
#                already exist and be available in PROJECT
#
# Optional:
#   -u URL       OpenProject base URL (default: $OPENPROJECT_URL)
#   -k APIKEY    API key (default: $OPENPROJECT_API_KEY)
#   -w           allow milestone dates on non-working days
#                (sets ignoreNonWorkingDays)
#   -K           keep already-created milestones if a later step fails
#                (default: delete them again)
#   -n           dry run: print the plan, create nothing
#   -h           show this help
#
# Milestones, from the X.Y.Z found in the version name and the version's
# start/end dates:
#
#   Z == 0:  Planning start      = version start
#            Development start   = Planning start + 4 weeks
#            Feature freeze      = Alpha Release  - 1 week
#            Alpha Release       = Beta Release   - 2 weeks
#            Beta Release        = Final Release  - 2 weeks
#            Final Release       = version end
#
#   Z != 0:  Development start   = version start
#            Final Release       = version end
#
# Each is a work package of type "Milestone" named
# "OpenSSL X.Y.Z <milestone>", with its target version set to VERSION,
# manually scheduled, and made to follow the previous milestone in date
# order (the first has no predecessor).
#
# Environment:
#   OPENPROJECT_URL      e.g. https://openproject.example.com
#   OPENPROJECT_API_KEY  personal API token (My account -> Access tokens)
#
# Requires: curl, jq, GNU date
#
# Exit status: 0 on success, 1 on usage/validation error, 2 on API error.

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
version=""
ignore_nwd=false
keep_partial=0
dry_run=0

while getopts ":u:k:p:v:wKnh" opt; do
    case $opt in
        u) base_url=$OPTARG ;;
        k) api_key=$OPTARG ;;
        p) project=$OPTARG ;;
        v) version=$OPTARG ;;
        w) ignore_nwd=true ;;
        K) keep_partial=1 ;;
        n) dry_run=1 ;;
        h) usage 0 ;;
        :) die "option -$OPTARG requires an argument" ;;
        *) die "unknown option -$OPTARG (try -h)" ;;
    esac
done

[[ -n $base_url ]] || die "no URL: use -u or set OPENPROJECT_URL"
[[ -n $api_key  ]] || die "no API key: use -k or set OPENPROJECT_API_KEY"
[[ -n $project  ]] || die "missing -p PROJECT"
[[ -n $version  ]] || die "missing -v VERSION"
base_url=${base_url%/}

# ---------------------------------------------------------------------
# API helpers
# ---------------------------------------------------------------------

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

# api METHOD PATH [JSON-BODY] [-- extra curl args...]
# Sets globals resp_code and resp_body.
api() {
    local method=$1 path=$2 data=""
    shift 2
    if [[ $# -gt 0 && $1 != -- ]]; then
        data=$1
        shift
    fi
    [[ ${1:-} == -- ]] && shift
    local -a args=(
        -sS -X "$method"
        -u "apikey:$api_key"
        -H "Accept: application/hal+json"
        -o "$tmp" -w '%{http_code}'
    )
    if [[ -n $data ]]; then
        args+=(-H "Content-Type: application/json" --data-binary "$data")
    fi
    if [[ $method == GET && $# -gt 0 ]]; then
        args+=(-G "$@")
    fi
    if ! resp_code=$(curl "${args[@]}" "$base_url$path"); then
        printf '%s: connection to %s failed\n' "$prog" "$base_url" >&2
        return 2
    fi
    resp_body=$(<"$tmp")
}

print_api_error() {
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
}

api_fail() {
    print_api_error "$1"
    exit 2
}

uri() { jq -rn --arg s "$1" '$s|@uri'; }

# ---------------------------------------------------------------------
# Resolve project, version, milestone type
# ---------------------------------------------------------------------

api GET "/api/v3/projects/$(uri "$project")" || exit 2
[[ $resp_code == 200 ]] || api_fail "lookup of project '$project'"
project_id=$(jq -r '.id' <<<"$resp_body")
project_href=$(jq -r '._links.self.href' <<<"$resp_body")
project_name=$(jq -r '.name' <<<"$resp_body")

# Versions available in the project (includes shared ones).
api GET "/api/v3/projects/$project_id/versions" || exit 2
[[ $resp_code == 200 ]] || api_fail "listing versions of '$project_name'"
ver_json=$(jq -c --arg v "$version" '
    [._embedded.elements[]
     | select((.id|tostring) == $v or .name == $v)]' <<<"$resp_body")
case $(jq 'length' <<<"$ver_json") in
    0) die "version '$version' not found in project '$project_name'" ;;
    1) ;;
    *) die "version '$version' is ambiguous; use the numeric id" ;;
esac
ver_json=$(jq -c '.[0]' <<<"$ver_json")
ver_id=$(jq -r '.id' <<<"$ver_json")
ver_name=$(jq -r '.name' <<<"$ver_json")
ver_href=$(jq -r '._links.self.href' <<<"$ver_json")
ver_start=$(jq -r '.startDate // empty' <<<"$ver_json")
ver_end=$(jq -r '.endDate // empty' <<<"$ver_json")

ver_status=$(jq -r '.status' <<<"$ver_json")

# OpenProject only accepts open versions as a work package's target
# version.
[[ $ver_status == open ]] ||
    die "version '$ver_name' is $ver_status; only open versions" \
        "can be set as a target version"
[[ -n $ver_start ]] || die "version '$ver_name' has no start date"
[[ -n $ver_end   ]] || die "version '$ver_name' has no end date"

if [[ $ver_name =~ ([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
    semver=${BASH_REMATCH[0]}
    patch=$((10#${BASH_REMATCH[3]}))
else
    die "version name '$ver_name' contains no X.Y.Z version number"
fi

# The "Milestone" work package type, as enabled in the project.
api GET "/api/v3/projects/$project_id/types" || exit 2
[[ $resp_code == 200 ]] || api_fail "listing types of '$project_name'"
type_href=$(jq -r '
    [._embedded.elements[] | select(.name == "Milestone")][0]
    | ._links.self.href // empty' <<<"$resp_body")
[[ -n $type_href ]] ||
    die "type 'Milestone' is not enabled in project '$project_name'"
type_label="Milestone"

# ---------------------------------------------------------------------
# Compute the plan
# ---------------------------------------------------------------------

add_days() { date -d "$1 $2 days" +%F; }

names=()
dates=()
if (( patch == 0 )); then
    planning=$ver_start
    dev=$(add_days "$planning" 28)
    final=$ver_end
    beta=$(add_days "$final" -14)
    alpha=$(add_days "$beta" -14)
    freeze=$(add_days "$alpha" -7)
    names=("Planning start" "Development start" "Feature freeze"
           "Alpha Release" "Beta Release" "Final Release")
    dates=("$planning" "$dev" "$freeze" "$alpha" "$beta" "$final")
else
    names=("Development start" "Final Release")
    dates=("$ver_start" "$ver_end")
fi

for i in "${!names[@]}"; do
    names[i]="OpenSSL $semver ${names[i]}"
done

# Dates must be strictly increasing, or the predecessor chain is
# nonsense (e.g. a version window too short for the 0-patch schedule).
for (( i = 1; i < ${#dates[@]}; i++ )); do
    if [[ ! ${dates[i-1]} < ${dates[i]} ]]; then
        die "'${names[i-1]}' (${dates[i-1]}) is not before" \
            "'${names[i]}' (${dates[i]}); version window" \
            "$ver_start..$ver_end is too short"
    fi
done

printf 'Project : %s (id %s)\n' "$project_name" "$project_id"
printf 'Version : %s (id %s)  %s .. %s\n' \
    "$ver_name" "$ver_id" "$ver_start" "$ver_end"
printf 'Type    : %s\n\n' "$type_label"
for i in "${!names[@]}"; do
    printf '  %s  %s\n' "${dates[i]}" "${names[i]}"
done
echo

# ---------------------------------------------------------------------
# Refuse to create duplicates
# ---------------------------------------------------------------------

# Check every Milestone in the project, not just those in the version,
# so milestones whose target version was never set are caught too.
type_id=${type_href##*/}
filters=$(jq -cn --arg t "$type_id" '
    [{status: {operator: "*", values: []}},
     {type:   {operator: "=", values: [$t]}}]')
existing=""
offset=1
while :; do
    api GET "/api/v3/projects/$project_id/work_packages" -- \
        --data-urlencode "filters=$filters" \
        --data-urlencode "pageSize=500" \
        --data-urlencode "offset=$offset" || exit 2
    [[ $resp_code == 200 ]] || api_fail "listing milestones in project"
    existing+=$(jq -r '._embedded.elements[].subject' <<<"$resp_body")
    existing+=$'\n'
    total=$(jq -r '.total' <<<"$resp_body")
    count=$(jq -r '.count' <<<"$resp_body")
    (( count > 0 && offset * 500 < total )) || break
    offset=$(( offset + 1 ))
done

dups=()
for n in "${names[@]}"; do
    grep -qxF -- "$n" <<<"$existing" && dups+=("$n")
done
if (( ${#dups[@]} )); then
    printf '%s: these milestones already exist in project %s:\n' \
        "$prog" "$project_name" >&2
    printf '  %s\n' "${dups[@]}" >&2
    exit 1
fi

if (( dry_run )); then
    echo "Dry run: nothing created."
    exit 0
fi

# ---------------------------------------------------------------------
# Create milestones and relations
# ---------------------------------------------------------------------

created_ids=()

rollback() {
    (( ${#created_ids[@]} )) || return 0
    if (( keep_partial )); then
        printf '%s: leaving created work packages: %s\n' \
            "$prog" "${created_ids[*]}" >&2
        return 0
    fi
    printf '%s: rolling back, deleting work packages: %s\n' \
        "$prog" "${created_ids[*]}" >&2
    local id
    for id in "${created_ids[@]}"; do
        if ! api DELETE "/api/v3/work_packages/$id" ||
           [[ $resp_code != 204 ]]; then
            printf '%s:   could not delete #%s, remove it by hand\n' \
                "$prog" "$id" >&2
        fi
    done
}

fail() {
    print_api_error "$1"
    rollback
    exit 2
}

# Read back a work package's scheduling mode, milestone date and target
# version id from resp_body into wp_sm, wp_date, wp_ver.
read_wp_state() {
    wp_sm=$(jq -r '.scheduleManually' <<<"$resp_body")
    wp_date=$(jq -r '.date // empty' <<<"$resp_body")
    wp_ver=$(jq -r '(._links.version.href // "" | split("/") | last) // ""' \
        <<<"$resp_body")
}

# ensure_wp ID DATE: make work package ID manually scheduled, with
# milestone date DATE and the target version, PATCHing whatever is
# wrong. Returns non-zero (resp_code/resp_body set) on API failure.
ensure_wp() {
    local id=$1 want=$2 lock patch fixed=()
    api GET "/api/v3/work_packages/$id" || return 1
    [[ $resp_code == 200 ]] || return 1
    read_wp_state
    [[ $wp_sm == true ]]          || fixed+=("scheduling was automatic")
    [[ $wp_date == "$want" ]]     || fixed+=("date was ${wp_date:--}")
    [[ $wp_ver == "$ver_id" ]]    || fixed+=("version was ${wp_ver:-unset}")
    (( ${#fixed[@]} )) || return 0

    lock=$(jq -r '.lockVersion' <<<"$resp_body")
    patch=$(jq -n --argjson lock "$lock" --arg date "$want" \
                  --arg ver "$ver_href" '
        { lockVersion: $lock, scheduleManually: true, date: $date,
          _links: { version: { href: $ver } } }')
    api PATCH "/api/v3/work_packages/$id" "$patch" || return 1
    [[ $resp_code == 200 ]] || return 1
    local msg
    msg=$(printf '%s, ' "${fixed[@]}")
    printf '         #%s fixed: %s\n' "$id" "${msg%, }"
}

prev_id=""
for i in "${!names[@]}"; do
    payload=$(jq -n \
        --arg subject "${names[i]}" \
        --arg date    "${dates[i]}" \
        --argjson nwd "$ignore_nwd" \
        --arg type    "$type_href" \
        --arg proj    "$project_href" \
        --arg ver     "$ver_href" '
        {
          subject: $subject,
          date: $date,
          scheduleManually: true,
          ignoreNonWorkingDays: $nwd,
          _links: {
            type:    { href: $type },
            project: { href: $proj },
            version: { href: $ver }
          }
        }')

    api POST "/api/v3/work_packages" "$payload" || { rollback; exit 2; }
    [[ $resp_code == 201 ]] || fail "creating '${names[i]}'"

    wp_id=$(jq -r '.id' <<<"$resp_body")
    created_ids+=("$wp_id")
    printf 'Created #%s  %s  %s\n' "$wp_id" "${dates[i]}" "${names[i]}"

    # Make sure the server kept manual scheduling, the date and the
    # target version as sent.
    ensure_wp "$wp_id" "${dates[i]}" || fail "updating #$wp_id"

    if [[ -n $prev_id ]]; then
        rel=$(jq -n --arg from "/api/v3/work_packages/$wp_id" \
                    --arg to   "/api/v3/work_packages/$prev_id" '
            { type: "follows",
              _links: { from: { href: $from }, to: { href: $to } } }')
        api POST "/api/v3/work_packages/$wp_id/relations" "$rel" ||
            { rollback; exit 2; }
        [[ $resp_code == 201 ]] ||
            fail "relating #$wp_id to predecessor #$prev_id"
        printf '         #%s follows #%s\n' "$wp_id" "$prev_id"

        # Gaining a predecessor can flip a work package to automatic
        # scheduling (OpenProject >= 15.4); force it back to manual
        # and restore its date in case it was moved.
        ensure_wp "$wp_id" "${dates[i]}" ||
            fail "resetting #$wp_id to manual scheduling"
    fi
    prev_id=$wp_id
done

# Final pass: every milestone manual, with the intended date and target
# version. Fix anything that drifted, then verify.
bad=0
for i in "${!created_ids[@]}"; do
    id=${created_ids[i]}
    if ! ensure_wp "$id" "${dates[i]}"; then
        print_api_error "updating #$id"
        bad=1
        continue
    fi
    api GET "/api/v3/work_packages/$id" || exit 2
    [[ $resp_code == 200 ]] || { print_api_error "re-reading #$id"; exit 2; }
    read_wp_state
    if [[ $wp_sm != true || $wp_date != "${dates[i]}" ||
          $wp_ver != "$ver_id" ]]; then
        printf '%s: WARNING: #%s has scheduleManually=%s date=%s' \
            "$prog" "$id" "$wp_sm" "${wp_date:--}" >&2
        printf ' version=%s (expected true, %s, %s)\n' \
            "${wp_ver:-unset}" "${dates[i]}" "$ver_id" >&2
        bad=1
    fi
done
(( bad == 0 )) || exit 2

printf '\n%d milestone(s) created in version %s.\n' \
    "${#created_ids[@]}" "$ver_name"
