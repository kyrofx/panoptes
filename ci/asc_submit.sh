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

# shellcheck source=ci/asc_lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/asc_lib.sh"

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

VERSION_ID=""
ATTACHED_BUILD_ID=""

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p;}' "$0"; }

# ---------------------------------------------------------------------------
# Arguments and preflight (no network)
# ---------------------------------------------------------------------------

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
    preflight_common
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

    asc_setup

    [ "$DRY_RUN" -eq 0 ] || log "dry run: only GET requests are sent"
    log "submitting $BUNDLE_ID $VERSION ($BUILD_NUMBER) for App Store review"

    find_app
    wait_for_build
    ensure_version
    attach_build
    submit_for_review
}

main "$@"
