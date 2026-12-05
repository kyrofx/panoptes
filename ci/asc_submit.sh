#!/usr/bin/env bash
# Submit an uploaded build for App Store review through the App Store Connect API.
#
# What it does, in order:
#   1. Finds the app by bundle ID.
#   2. Waits until the build (marketing version + build number) has finished
#      processing (processingState VALID). Fails on FAILED, INVALID or timeout.
#   3. Uses the App Store version for the marketing version. If none exists it
#      renames the version that is still in preparation, or creates a new one.
#   4. Attaches the build to that version.
#   5. Reuses an open review submission (or creates one), adds the version to it
#      and submits it.
#
# Usage:
#   ci/asc_submit.sh --version 1.2.3 --build-number 42 [options]
#
# Options:
#   --version X.Y.Z       Marketing version (CFBundleShortVersionString). Required.
#   --build-number N      Build number (CFBundleVersion) of the uploaded build. Required.
#   --bundle-id ID        Default: dog.kyro.panoptes
#   --timeout SECONDS     How long to wait for build processing. Default: 3600
#   --interval SECONDS    Poll interval while waiting. Default: 30
#   --dry-run             Only send GET requests; print the changes a real run would make.
#   -h, --help            Show this help.
#
# Environment (required):
#   ASC_KEY_ID            App Store Connect API key ID (team key)
#   ASC_ISSUER_ID         Issuer ID shown on the App Store Connect API keys page
#   ASC_KEY_PATH          Path to the AuthKey_<KEY_ID>.p8 private key
#
# Needs bash 3.2+, curl, jq, openssl and od. Works on macOS and Linux runners.
# Never prints the key or the token. On any non-2xx response it prints the
# request line and the API's error list, then exits 1.
#
# References:
#   Tokens: https://developer.apple.com/documentation/appstoreconnectapi/generating-tokens-for-api-requests
#   ES256 JWS signature is the raw 32-byte R followed by the 32-byte S (RFC 7518, section 3.4);
#   openssl produces a DER ECDSA-Sig-Value, which der_to_raw_hex converts.
#   Endpoints: GET /v1/apps, GET /v1/builds, GET /v1/apps/{id}/appStoreVersions,
#   POST /v1/appStoreVersions, PATCH /v1/appStoreVersions/{id},
#   GET|PATCH /v1/appStoreVersions/{id}/relationships/build (GET via /build),
#   GET|POST /v1/reviewSubmissions, GET /v1/reviewSubmissions/{id}/items,
#   POST /v1/reviewSubmissionItems, PATCH /v1/reviewSubmissions/{id} (submitted: true).

set -euo pipefail

readonly API_BASE="https://api.appstoreconnect.apple.com"
readonly PLATFORM="IOS"
# Versions in these states can still be edited and take a new build.
readonly EDITABLE_STATES="PREPARE_FOR_SUBMISSION,DEVELOPER_REJECTED,REJECTED,METADATA_REJECTED,INVALID_BINARY,READY_FOR_REVIEW"
# Versions in these states were already submitted (or released).
readonly SUBMITTED_STATES="WAITING_FOR_REVIEW,IN_REVIEW,PENDING_APPLE_RELEASE,PENDING_DEVELOPER_RELEASE,PROCESSING_FOR_DISTRIBUTION,READY_FOR_DISTRIBUTION,ACCEPTED"

VERSION=""
BUILD_NUMBER=""
BUNDLE_ID="dog.kyro.panoptes"
TIMEOUT=3600
INTERVAL=30
DRY_RUN=0

WORK_DIR=""
RESP_FILE=""
HDR_FILE=""
TOKEN=""
TOKEN_RENEW_AT=0
APP_ID=""
BUILD_ID=""
VERSION_ID=""
ATTACHED_BUILD_ID=""

log() { printf '%s\n' "$*" >&2; }
die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p;}' "$0"; }

# ---------------------------------------------------------------------------
# Arguments and preflight (no network)
# ---------------------------------------------------------------------------

need_value() {
    [ -n "${2-}" ] || die "$1 needs a value"
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --version) need_value "$1" "${2-}"; VERSION=$2; shift 2 ;;
            --version=*) VERSION=${1#*=}; shift ;;
            --build-number) need_value "$1" "${2-}"; BUILD_NUMBER=$2; shift 2 ;;
            --build-number=*) BUILD_NUMBER=${1#*=}; shift ;;
            --bundle-id) need_value "$1" "${2-}"; BUNDLE_ID=$2; shift 2 ;;
            --bundle-id=*) BUNDLE_ID=${1#*=}; shift ;;
            --timeout) need_value "$1" "${2-}"; TIMEOUT=$2; shift 2 ;;
            --timeout=*) TIMEOUT=${1#*=}; shift ;;
            --interval) need_value "$1" "${2-}"; INTERVAL=$2; shift 2 ;;
            --interval=*) INTERVAL=${1#*=}; shift ;;
            --dry-run) DRY_RUN=1; shift ;;
            -h | --help) usage; exit 0 ;;
            *) die "unknown argument: $1 (see --help)" ;;
        esac
    done
}

preflight() {
    local tool missing=""
    for tool in curl jq openssl od tr sed; do
        command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
    done
    [ -z "$missing" ] || die "missing required tools:$missing"

    missing=""
    [ -n "${ASC_KEY_ID-}" ] || missing="$missing ASC_KEY_ID"
    [ -n "${ASC_ISSUER_ID-}" ] || missing="$missing ASC_ISSUER_ID"
    [ -n "${ASC_KEY_PATH-}" ] || missing="$missing ASC_KEY_PATH"
    [ -z "$missing" ] || die "missing required environment variables:$missing"
    [ -f "$ASC_KEY_PATH" ] && [ -r "$ASC_KEY_PATH" ] || die "ASC_KEY_PATH does not point to a readable file"
    openssl pkey -in "$ASC_KEY_PATH" -noout >/dev/null 2>&1 || die "ASC_KEY_PATH is not a valid PEM private key (.p8)"

    local num_re='^[0-9]+(\.[0-9]+){0,2}$' int_re='^[0-9]+$' bundle_re='^[A-Za-z0-9.-]+$'
    [ -n "$VERSION" ] || die "--version is required"
    [ -n "$BUILD_NUMBER" ] || die "--build-number is required"
    [[ $VERSION =~ $num_re ]] || die "--version must be one to three dot-separated integers, got '$VERSION'"
    [[ $BUILD_NUMBER =~ $num_re ]] || die "--build-number must be one to three dot-separated integers, got '$BUILD_NUMBER'"
    [[ $BUNDLE_ID =~ $bundle_re ]] || die "--bundle-id contains unexpected characters"
    [[ $TIMEOUT =~ $int_re ]] || die "--timeout must be a whole number of seconds"
    [[ $INTERVAL =~ $int_re ]] && [ "$INTERVAL" -gt 0 ] || die "--interval must be a positive whole number of seconds"
}

# ---------------------------------------------------------------------------
# JWT (ES256)
# ---------------------------------------------------------------------------

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# Prints the bytes for a hex string on stdout (no xxd needed).
hex_to_bin() {
    local escaped
    escaped=$(printf '%s' "$1" | sed 's/../\\x&/g')
    # shellcheck disable=SC2059 # the format is built from validated hex only
    printf "$escaped"
}

# Left-pads (or strips DER sign padding from) a big-endian integer to 32 bytes.
pad32() {
    local v=$1
    while [ ${#v} -gt 64 ] && [ "${v:0:2}" = "00" ]; do v=${v:2}; done
    [ ${#v} -le 64 ] || return 1
    while [ ${#v} -lt 64 ]; do v="00$v"; done
    printf '%s' "$v"
}

# Reads a DER ECDSA-Sig-Value (SEQUENCE { INTEGER r, INTEGER s }) on stdin and
# prints r||s as 128 hex characters.
der_to_raw_hex() {
    local hex pos len rlen slen r s
    hex=$(od -An -v -tx1 | tr -d ' \n') || return 1
    [ "${hex:0:2}" = "30" ] || return 1
    pos=2
    len=$((16#${hex:pos:2}))
    pos=$((pos + 2))
    if [ "$len" -ge 128 ]; then
        # Long-form length (not expected for P-256, handled for safety).
        [ "$len" -eq 129 ] || return 1
        pos=$((pos + 2))
    fi
    [ "${hex:pos:2}" = "02" ] || return 1
    rlen=$((16#${hex:pos+2:2}))
    r=${hex:pos+4:rlen*2}
    pos=$((pos + 4 + rlen * 2))
    [ "${hex:pos:2}" = "02" ] || return 1
    slen=$((16#${hex:pos+2:2}))
    s=${hex:pos+4:slen*2}
    [ ${#r} -eq $((rlen * 2)) ] && [ ${#s} -eq $((slen * 2)) ] || return 1
    r=$(pad32 "$r") || return 1
    s=$(pad32 "$s") || return 1
    printf '%s%s' "$r" "$s"
}

make_jwt() {
    local now header payload input sig_hex sig
    now=$(date +%s)
    header=$(jq -cn --arg kid "$ASC_KEY_ID" '{alg: "ES256", kid: $kid, typ: "JWT"}' | tr -d '\n' | b64url) || return 1
    # 20 minutes is the maximum lifetime; use ~11 and renew every 5.
    payload=$(jq -cn --arg iss "$ASC_ISSUER_ID" --argjson iat "$((now - 60))" --argjson exp "$((now + 600))" \
        '{iss: $iss, iat: $iat, exp: $exp, aud: "appstoreconnect-v1"}' | tr -d '\n' | b64url) || return 1
    input="$header.$payload"
    sig_hex=$(printf '%s' "$input" | openssl dgst -sha256 -sign "$ASC_KEY_PATH" -binary | der_to_raw_hex) || return 1
    [ ${#sig_hex} -eq 128 ] || return 1
    sig=$(hex_to_bin "$sig_hex" | b64url) || return 1
    printf '%s.%s' "$input" "$sig"
}

refresh_token() {
    local now
    now=$(date +%s)
    if [ -z "$TOKEN" ] || [ "$now" -ge "$TOKEN_RENEW_AT" ]; then
        TOKEN=$(make_jwt) || die "could not sign the App Store Connect token (check ASC_KEY_PATH)"
        TOKEN_RENEW_AT=$((now + 300))
        if [ "${GITHUB_ACTIONS-}" = "true" ]; then
            echo "::add-mask::$TOKEN"
        fi
        # The header lives in a 0600 file so the token never appears on a command line.
        printf 'Authorization: Bearer %s\n' "$TOKEN" >"$HDR_FILE"
    fi
}

# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------

print_api_error() {
    local method=$1 path=$2 status=$3
    log "error: $method $path returned HTTP $status"
    if jq -e '.errors | length > 0' "$RESP_FILE" >/dev/null 2>&1; then
        jq -r '.errors[] | "  [\(.status // "")] \(.code // "") \(.title // ""): \(.detail // "")"
            + (if .source then " (source: \(.source | tostring))" else "" end)' "$RESP_FILE" >&2
    elif [ -s "$RESP_FILE" ]; then
        head -c 2000 "$RESP_FILE" >&2
        log ""
    fi
}

# api METHOD PATH [JSON_BODY] -> body in $RESP_FILE. Exits on any non-2xx.
api() {
    local method=$1 path=$2 body=${3-} status attempt=0
    while :; do
        refresh_token
        : >"$RESP_FILE"
        if [ -n "$body" ]; then
            status=$(curl -sS --globoff --max-time 60 -o "$RESP_FILE" -w '%{http_code}' -X "$method" \
                -H "@$HDR_FILE" -H 'Content-Type: application/json' --data-binary "$body" \
                "$API_BASE$path") || status="000"
        else
            status=$(curl -sS --globoff --max-time 60 -o "$RESP_FILE" -w '%{http_code}' -X "$method" \
                -H "@$HDR_FILE" "$API_BASE$path") || status="000"
        fi
        case "$status" in
            2??) return 0 ;;
            000 | 429 | 500 | 502 | 503 | 504)
                if [ "$attempt" -lt 5 ]; then
                    attempt=$((attempt + 1))
                    log "  $method $path: HTTP $status, retrying in $((attempt * 10))s ($attempt/5)"
                    sleep $((attempt * 10))
                    continue
                fi
                ;;
        esac
        print_api_error "$method" "$path" "$status"
        exit 1
    done
}

# Like api, but in --dry-run only prints what it would send.
mutate() {
    local method=$1 path=$2 body=$3
    if [ "$DRY_RUN" -eq 1 ]; then
        log "  dry run: would $method $path $body"
        return 1
    fi
    api "$method" "$path" "$body"
}

jq_resp() { jq -r "$@" "$RESP_FILE"; }

state_in() { case ",$2," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }

# ---------------------------------------------------------------------------
# Steps
# ---------------------------------------------------------------------------

find_app() {
    api GET "/v1/apps?filter[bundleId]=$BUNDLE_ID&fields[apps]=bundleId,name&limit=200"
    APP_ID=$(jq_resp --arg b "$BUNDLE_ID" '[.data[] | select(.attributes.bundleId == $b)][0].id // empty')
    [ -n "$APP_ID" ] || die "no App Store Connect app record with bundle ID $BUNDLE_ID; create it in App Store Connect first"
    log "app: $(jq_resp --arg b "$BUNDLE_ID" '[.data[] | select(.attributes.bundleId == $b)][0].attributes.name') ($APP_ID)"
}

wait_for_build() {
    local deadline state expired
    deadline=$(($(date +%s) + TIMEOUT))
    BUILD_ID=""
    while :; do
        api GET "/v1/builds?filter[app]=$APP_ID&filter[version]=$BUILD_NUMBER&filter[preReleaseVersion.version]=$VERSION&fields[builds]=version,processingState,expired&limit=1"
        BUILD_ID=$(jq_resp '.data[0].id // empty')
        state=$(jq_resp '.data[0].attributes.processingState // empty')
        expired=$(jq_resp '.data[0].attributes.expired // false')
        [ "$expired" != "true" ] || die "build $VERSION ($BUILD_NUMBER) has expired"
        case "$state" in
            VALID)
                log "build: $VERSION ($BUILD_NUMBER) processed ($BUILD_ID)"
                return 0
                ;;
            FAILED | INVALID)
                die "build $VERSION ($BUILD_NUMBER) processing ended in state $state; Apple emails the reason to the team"
                ;;
            "") log "build: $VERSION ($BUILD_NUMBER) not visible in App Store Connect yet" ;;
            *) log "build: $VERSION ($BUILD_NUMBER) is $state" ;;
        esac
        if [ "$DRY_RUN" -eq 1 ]; then
            log "  dry run: a real run would wait up to ${TIMEOUT}s for processing"
            [ -n "$BUILD_ID" ] || BUILD_ID="<build-id>"
            return 0
        fi
        [ "$(date +%s)" -lt "$deadline" ] || die "timed out after ${TIMEOUT}s waiting for build $VERSION ($BUILD_NUMBER) to finish processing"
        sleep "$INTERVAL"
    done
}

# Sets ATTACHED_BUILD_ID to the build attached to version $1 (empty if none).
# Runs in the current shell (not in $(...)) so API errors still stop the script.
attached_build() {
    api GET "/v1/appStoreVersions/$1/build?fields[builds]=version"
    ATTACHED_BUILD_ID=$(jq_resp '.data.id // empty')
}

ensure_version() {
    local vstate other_id other_ver body
    api GET "/v1/apps/$APP_ID/appStoreVersions?filter[platform]=$PLATFORM&filter[versionString]=$VERSION&fields[appStoreVersions]=versionString,appVersionState&limit=1"
    VERSION_ID=$(jq_resp '.data[0].id // empty')
    if [ -n "$VERSION_ID" ]; then
        vstate=$(jq_resp '.data[0].attributes.appVersionState // empty')
        log "version: $VERSION exists ($VERSION_ID, $vstate)"
        if state_in "$vstate" "$SUBMITTED_STATES"; then
            attached_build "$VERSION_ID"
            if [ "$ATTACHED_BUILD_ID" = "$BUILD_ID" ]; then
                log "version $VERSION was already submitted with this build; nothing to do"
                exit 0
            fi
            die "version $VERSION is $vstate with a different build; it can't take build $BUILD_NUMBER"
        fi
        state_in "$vstate" "$EDITABLE_STATES" || die "version $VERSION is in state $vstate, which can't take a new build"
        return 0
    fi

    # Only one version per platform can be in preparation. Rename it if it exists.
    api GET "/v1/apps/$APP_ID/appStoreVersions?filter[platform]=$PLATFORM&filter[appVersionState]=$EDITABLE_STATES&fields[appStoreVersions]=versionString,appVersionState&limit=1"
    other_id=$(jq_resp '.data[0].id // empty')
    if [ -n "$other_id" ]; then
        other_ver=$(jq_resp '.data[0].attributes.versionString // empty')
        log "version: renaming the version in preparation from $other_ver to $VERSION ($other_id)"
        body=$(jq -cn --arg id "$other_id" --arg v "$VERSION" \
            '{data: {type: "appStoreVersions", id: $id, attributes: {versionString: $v}}}')
        mutate PATCH "/v1/appStoreVersions/$other_id" "$body" || true
        VERSION_ID=$other_id
    else
        log "version: creating $VERSION"
        body=$(jq -cn --arg app "$APP_ID" --arg v "$VERSION" --arg p "$PLATFORM" \
            '{data: {type: "appStoreVersions", attributes: {platform: $p, versionString: $v},
              relationships: {app: {data: {type: "apps", id: $app}}}}}')
        if mutate POST "/v1/appStoreVersions" "$body"; then
            VERSION_ID=$(jq_resp '.data.id')
        else
            VERSION_ID="<new-version-id>"
        fi
    fi
}

attach_build() {
    local body
    if [ "$DRY_RUN" -eq 0 ] || [ "${VERSION_ID:0:1}" != "<" ]; then
        attached_build "$VERSION_ID"
        if [ "$ATTACHED_BUILD_ID" = "$BUILD_ID" ]; then
            log "build already attached to version $VERSION"
            return 0
        fi
    fi
    log "attaching build $BUILD_NUMBER to version $VERSION"
    body=$(jq -cn --arg id "$BUILD_ID" '{data: {type: "builds", id: $id}}')
    mutate PATCH "/v1/appStoreVersions/$VERSION_ID/relationships/build" "$body" || true
}

submit_for_review() {
    local sub_id busy body has_item
    api GET "/v1/reviewSubmissions?filter[app]=$APP_ID&filter[platform]=$PLATFORM&filter[state]=WAITING_FOR_REVIEW,IN_REVIEW,CANCELING,COMPLETING&limit=1"
    busy=$(jq_resp '.data[0] | select(.) | "\(.id) (\(.attributes.state))"')
    [ -z "$busy" ] || die "another review submission is in progress: $busy; wait for it or cancel it in App Store Connect"

    # Reuse a draft or a submission returned with issues; otherwise create one.
    api GET "/v1/reviewSubmissions?filter[app]=$APP_ID&filter[platform]=$PLATFORM&filter[state]=READY_FOR_REVIEW,UNRESOLVED_ISSUES&limit=1"
    sub_id=$(jq_resp '.data[0].id // empty')
    if [ -n "$sub_id" ]; then
        log "review submission: reusing $sub_id ($(jq_resp '.data[0].attributes.state'))"
        api GET "/v1/reviewSubmissions/$sub_id/items?include=appStoreVersion&limit=50"
        has_item=$(jq_resp --arg v "$VERSION_ID" '[.data[]? | .relationships.appStoreVersion.data.id? // empty] | any(. == $v)')
    else
        log "review submission: creating"
        body=$(jq -cn --arg app "$APP_ID" --arg p "$PLATFORM" \
            '{data: {type: "reviewSubmissions", attributes: {platform: $p},
              relationships: {app: {data: {type: "apps", id: $app}}}}}')
        if mutate POST "/v1/reviewSubmissions" "$body"; then
            sub_id=$(jq_resp '.data.id')
        else
            sub_id="<new-submission-id>"
        fi
        has_item=false
    fi

    if [ "$has_item" != "true" ]; then
        log "review submission: adding version $VERSION"
        body=$(jq -cn --arg s "$sub_id" --arg v "$VERSION_ID" \
            '{data: {type: "reviewSubmissionItems", relationships: {
              reviewSubmission: {data: {type: "reviewSubmissions", id: $s}},
              appStoreVersion: {data: {type: "appStoreVersions", id: $v}}}}}')
        mutate POST "/v1/reviewSubmissionItems" "$body" || true
    fi

    log "review submission: submitting $sub_id"
    body=$(jq -cn --arg s "$sub_id" '{data: {type: "reviewSubmissions", id: $s, attributes: {submitted: true}}}')
    if mutate PATCH "/v1/reviewSubmissions/$sub_id" "$body"; then
        log "submitted: version $VERSION ($BUILD_NUMBER), submission $sub_id is $(jq_resp '.data.attributes.state // "unknown"')"
    fi
}

main() {
    parse_args "$@"
    preflight

    umask 077
    WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/asc_submit.XXXXXX")
    trap 'rm -rf "$WORK_DIR"' EXIT
    RESP_FILE="$WORK_DIR/response.json"
    HDR_FILE="$WORK_DIR/auth-header"

    [ "$DRY_RUN" -eq 0 ] || log "dry run: only GET requests are sent"
    log "submitting $BUNDLE_ID $VERSION ($BUILD_NUMBER) for App Store review"

    find_app
    wait_for_build
    ensure_version
    attach_build
    submit_for_review
}

main "$@"
