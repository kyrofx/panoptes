#!/usr/bin/env bash
# Shared App Store Connect API helpers for ci/asc_submit.sh and ci/asc_testflight.sh.
# Source it; do not run it. Callers define VERSION, BUILD_NUMBER, BUNDLE_ID, TIMEOUT,
# INTERVAL, DRY_RUN, and the globals set by asc_setup (RESP_FILE, HDR_FILE, TOKEN,
# TOKEN_RENEW_AT) and the steps (APP_ID, BUILD_ID).
#
# Needs bash 3.2+, curl, jq, openssl and od. Never prints the key or the token. On any
# non-2xx response api prints the request line and the API's error list, then exits 1.
#
# Tokens: https://developer.apple.com/documentation/appstoreconnectapi/generating-tokens-for-api-requests
# ES256 JWS signature is the raw 32-byte R followed by the 32-byte S (RFC 7518, section 3.4);
# openssl produces a DER ECDSA-Sig-Value, which der_to_raw_hex converts.

readonly API_BASE="https://api.appstoreconnect.apple.com"

RESP_FILE=""
HDR_FILE=""
TOKEN=""
TOKEN_RENEW_AT=0
APP_ID=""
BUILD_ID=""

log() { printf '%s\n' "$*" >&2; }
die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}


need_value() {
    [ -n "${2-}" ] || die "$1 needs a value"
}

# Tools, API key environment and the common arguments (no network).
preflight_common() {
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

# Private temp dir for the response and the auth header; removed on exit.
asc_setup() {
    umask 077
    ASC_WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/asc.XXXXXX")
    trap 'rm -rf "$ASC_WORK_DIR"' EXIT
    RESP_FILE="$ASC_WORK_DIR/response.json"
    HDR_FILE="$ASC_WORK_DIR/auth-header"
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

# api_try METHOD PATH [JSON_BODY] -> body in $RESP_FILE. Retries transient errors; on
# any other non-2xx prints the error and returns 1.
api_try() {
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
        return 1
    done
}

# api METHOD PATH [JSON_BODY] -> body in $RESP_FILE. Exits on any non-2xx.
api() {
    api_try "$@" || exit 1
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
