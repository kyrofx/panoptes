#!/usr/bin/env bash
# Give an uploaded build to the external TestFlight group behind the public link.
#
# What it does, in order:
#   1. Finds the app by bundle ID.
#   2. Waits until the build (marketing version + build number) has finished
#      processing (processingState VALID). Fails on FAILED, INVALID or timeout.
#   3. Sets the build's What to Test text (en-US), if --whats-new is given.
#   4. Adds the build to the external beta group (default "Public").
#   5. Submits the build for Beta App Review, unless it is already submitted,
#      approved or testing. If Apple refuses the submission, prints a warning and
#      exits 0: the upload itself worked, and the next build tries again.
#
# The group, the beta app description, the feedback email, the review contact
# and the sign-in account are set once in App Store Connect (TestFlight > Test
# Information); this script does not touch them.
#
# Usage:
#   ci/asc_testflight.sh --version 1.2.3 --build-number 42 [options]
#
# Options:
#   --version X.Y.Z       Marketing version (CFBundleShortVersionString). Required.
#   --build-number N      Build number (CFBundleVersion) of the uploaded build. Required.
#   --group NAME          External beta group. Default: Public
#   --whats-new TEXT      What to Test for this build (cut to 4000 characters).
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
# Endpoints: GET /v1/apps, GET /v1/builds, GET /v1/apps/{id}/betaGroups,
#   GET /v1/builds/{id}/betaBuildLocalizations, POST|PATCH /v1/betaBuildLocalizations,
#   POST /v1/betaGroups/{id}/relationships/builds, GET /v1/builds/{id}/buildBetaDetail,
#   POST /v1/betaAppReviewSubmissions.

set -euo pipefail

# shellcheck source=ci/asc_lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/asc_lib.sh"

VERSION=""
BUILD_NUMBER=""
BUNDLE_ID="dog.kyro.panoptes"
GROUP_NAME="Public"
WHATS_NEW=""
TIMEOUT=3600
INTERVAL=30
DRY_RUN=0

GROUP_ID=""

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p;}' "$0"; }

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --version) need_value "$1" "${2-}"; VERSION=$2; shift 2 ;;
            --version=*) VERSION=${1#*=}; shift ;;
            --build-number) need_value "$1" "${2-}"; BUILD_NUMBER=$2; shift 2 ;;
            --build-number=*) BUILD_NUMBER=${1#*=}; shift ;;
            --group) need_value "$1" "${2-}"; GROUP_NAME=$2; shift 2 ;;
            --group=*) GROUP_NAME=${1#*=}; shift ;;
            --whats-new) [ $# -ge 2 ] || die "--whats-new needs a value"; WHATS_NEW=$2; shift 2 ;;
            --whats-new=*) WHATS_NEW=${1#*=}; shift ;;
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

# GitHub annotation in Actions, plain text elsewhere.
warn() {
    if [ "${GITHUB_ACTIONS-}" = "true" ]; then
        printf '::warning::%s\n' "$*"
    else
        log "warning: $*"
    fi
}

find_group() {
    api GET "/v1/apps/$APP_ID/betaGroups?fields[betaGroups]=name,isInternalGroup,publicLinkEnabled,publicLink&limit=200"
    GROUP_ID=$(jq_resp --arg n "$GROUP_NAME" \
        '[.data[] | select(.attributes.name == $n and .attributes.isInternalGroup == false)][0].id // empty')
    [ -n "$GROUP_ID" ] || die "no external beta group named '$GROUP_NAME'; create it in App Store Connect (TestFlight) first"
    log "group: $GROUP_NAME ($GROUP_ID), public link: $(jq_resp --arg id "$GROUP_ID" \
        '.data[] | select(.id == $id) | if .attributes.publicLinkEnabled then .attributes.publicLink else "off" end')"
}

set_whats_new() {
    local text loc_id body
    [ -n "$WHATS_NEW" ] || return 0
    text=${WHATS_NEW:0:4000}
    api GET "/v1/builds/$BUILD_ID/betaBuildLocalizations?limit=50"
    loc_id=$(jq_resp '[.data[] | select(.attributes.locale == "en-US")][0].id // empty')
    if [ -n "$loc_id" ]; then
        log "what to test: updating ($loc_id)"
        body=$(jq -cn --arg id "$loc_id" --arg w "$text" \
            '{data: {type: "betaBuildLocalizations", id: $id, attributes: {whatsNew: $w}}}')
        mutate PATCH "/v1/betaBuildLocalizations/$loc_id" "$body" || true
    else
        log "what to test: setting"
        body=$(jq -cn --arg b "$BUILD_ID" --arg w "$text" \
            '{data: {type: "betaBuildLocalizations", attributes: {locale: "en-US", whatsNew: $w},
              relationships: {build: {data: {type: "builds", id: $b}}}}}')
        mutate POST "/v1/betaBuildLocalizations" "$body" || true
    fi
}

add_to_group() {
    local body
    log "group: adding build $BUILD_NUMBER"
    body=$(jq -cn --arg b "$BUILD_ID" '{data: [{type: "builds", id: $b}]}')
    mutate POST "/v1/betaGroups/$GROUP_ID/relationships/builds" "$body" || true
}

submit_for_beta_review() {
    local state body
    api GET "/v1/builds/$BUILD_ID/buildBetaDetail?fields[buildBetaDetails]=externalBuildState"
    state=$(jq_resp '.data.attributes.externalBuildState // empty')
    case "$state" in
        READY_FOR_BETA_SUBMISSION)
            log "beta review: submitting build $BUILD_NUMBER"
            body=$(jq -cn --arg b "$BUILD_ID" \
                '{data: {type: "betaAppReviewSubmissions", relationships: {build: {data: {type: "builds", id: $b}}}}}')
            if [ "$DRY_RUN" -eq 1 ]; then
                log "  dry run: would POST /v1/betaAppReviewSubmissions $body"
            elif api_try POST "/v1/betaAppReviewSubmissions" "$body"; then
                log "submitted: $VERSION ($BUILD_NUMBER) is $(jq_resp '.data.attributes.betaReviewState // "unknown"')"
            else
                warn "Beta App Review refused build $VERSION ($BUILD_NUMBER) (see the error above). It is in the $GROUP_NAME group; submit it from App Store Connect, or the next build will try again."
            fi
            ;;
        WAITING_FOR_BETA_REVIEW | IN_BETA_REVIEW | BETA_APPROVED | IN_BETA_TESTING)
            log "beta review: build $BUILD_NUMBER is already $state"
            ;;
        MISSING_EXPORT_COMPLIANCE)
            die "build $VERSION ($BUILD_NUMBER) is missing export compliance; set ITSAppUsesNonExemptEncryption in Info.plist"
            ;;
        *)
            warn "build $VERSION ($BUILD_NUMBER) is in external state '${state:-unknown}'; not submitted for Beta App Review"
            ;;
    esac
}

main() {
    parse_args "$@"
    preflight_common
    [ -n "$GROUP_NAME" ] || die "--group needs a value"
    asc_setup

    [ "$DRY_RUN" -eq 0 ] || log "dry run: only GET requests are sent"
    log "giving $BUNDLE_ID $VERSION ($BUILD_NUMBER) to the $GROUP_NAME TestFlight group"

    find_app
    find_group
    wait_for_build
    set_whats_new
    add_to_group
    submit_for_beta_review
}

main "$@"
