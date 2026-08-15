#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

# Preserve the container's original stdout/stderr for concise operator-facing
# progress. init_logging() later redirects normal stdout/stderr to the
# persistent run log so subprocess noise never floods `docker logs`.
exec 3>&1 4>&2

readonly ADMIN_DB="${ADMIN_DB:-postgres}"
readonly TIGER_YEAR="2025"
readonly EXPECTED_STATE_COUNT="56"

export PGHOST="${PGHOST:-}"
export PGPORT="${PGPORT:-5432}"
export PGUSER="${PGUSER:-}"
export PGSSLMODE="${PGSSLMODE:-verify-full}"
export PGSSLROOTCERT="${PGSSLROOTCERT:-system}"
export PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-20}"
export PGDATABASE="${PGDATABASE:-}"

export TIGER_DATA_DIR="${TIGER_DATA_DIR:-/data/tiger}"
readonly GENERATED_DIR="${TIGER_DATA_DIR%/}/generated"
readonly TEMP_DIR="${TIGER_DATA_DIR%/}/temp"
readonly SQL_DIR="/opt/tiger-loader/sql"
readonly LOG_DIR="${TIGER_LOG_DIR:-${TIGER_DATA_DIR%/}/logs}"

LOG_FILE=""
LOGGING_READY=0

format_duration() {
    local total_seconds="$1"
    local hours
    local minutes
    local seconds

    [[ "${total_seconds}" =~ ^[0-9]+$ ]] || total_seconds=0

    hours=$((total_seconds / 3600))
    minutes=$(((total_seconds % 3600) / 60))
    seconds=$((total_seconds % 60))

    printf '%02d:%02d:%02d' "${hours}" "${minutes}" "${seconds}"
}

log() {
    local line
    line="[$(date -u +'%Y-%m-%dT%H:%M:%SZ')] $*"

    if (( LOGGING_READY )); then
        printf '%s\n' "${line}"
    else
        printf '%s\n' "${line}" >&3
    fi
}

progress() {
    local line
    line="[$(date -u +'%Y-%m-%dT%H:%M:%SZ')] [$(format_duration "${SECONDS}")] $*"

    # fd 3 is the original container stdout. Once logging is initialized,
    # stdout itself points at the detailed run log.
    printf '%s\n' "${line}" >&3

    if (( LOGGING_READY )); then
        printf '%s\n' "${line}"
    fi
}

die() {
    local line="ERROR: $*"

    if (( LOGGING_READY )); then
        printf '%s\n' "${line}" >&2
    fi
    printf '%s\n' "${line}" >&4

    if [[ -n "${LOG_FILE}" ]]; then
        printf 'Detailed log: %s\n' "${LOG_FILE}" >&4
    fi

    exit 1
}

on_error() {
    local exit_code=$?
    local line
    line="ERROR: setup failed at line ${BASH_LINENO[0]:-unknown} (exit ${exit_code})."

    if (( LOGGING_READY )); then
        printf '%s\n' "${line}" >&2
        printf 'Generated loader scripts are retained in %s for diagnosis.\n' "${GENERATED_DIR}" >&2
    fi

    printf '%s\n' "${line}" >&4
    printf 'Generated loader scripts are retained in %s for diagnosis.\n' "${GENERATED_DIR}" >&4
    if [[ -n "${LOG_FILE}" ]]; then
        printf 'Detailed log: %s\n' "${LOG_FILE}" >&4
    fi

    exit "${exit_code}"
}
trap on_error ERR

init_logging() {
    local run_stamp

    mkdir -p "${LOG_DIR}"
    chmod 0700 "${LOG_DIR}" 2>/dev/null || true

    run_stamp="$(date -u +'%Y%m%dT%H%M%SZ')"
    LOG_FILE="${LOG_DIR%/}/tiger-loader-${run_stamp}-$$.log"
    : > "${LOG_FILE}"
    chmod 0600 "${LOG_FILE}" 2>/dev/null || true

    # Best-effort convenience pointer. The uniquely named run log remains the
    # source of truth even if the mounted filesystem does not support symlinks.
    ln -sfn "${LOG_FILE##*/}" "${LOG_DIR%/}/latest.log" 2>/dev/null || true

    # From this point forward every unclassified command/subprocess message is
    # diagnostic detail and goes to the file. progress() explicitly mirrors
    # only meaningful status lines to the original container stdout.
    exec >>"${LOG_FILE}" 2>&1
    LOGGING_READY=1

    progress "Detailed log: ${LOG_FILE}"
}

psql_db() {
    local db="$1"
    shift
    psql \
        -X \
        --no-password \
        --set=ON_ERROR_STOP=1 \
        --host="${PGHOST}" \
        --port="${PGPORT}" \
        --username="${PGUSER}" \
        --dbname="${db}" \
        "$@"
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || die "required executable not found: $1"
}

require_authentication() {
    [[ -n "${PGUSER}" ]] || die "PGUSER is required."

    if [[ -n "${PGPASSFILE:-}" ]]; then
        [[ -r "${PGPASSFILE}" ]] || die "PGPASSFILE is not readable: ${PGPASSFILE}"
        export PGPASSFILE
        return
    fi

    if [[ -n "${PGPASSWORD:-}" ]]; then
        export PGPASSWORD
        return
    fi

    die "Provide either PGPASSFILE (preferred) or PGPASSWORD."
}

check_azure_extension_allowlist() {
    local configured
    local normalized
    local missing=()
    local ext

    configured="$(
        psql_db "${ADMIN_DB}" -Atqc \
            "SELECT COALESCE(current_setting('azure.extensions', true), '');"
    )"
    normalized=",${configured//[[:space:]]/},"
    normalized="${normalized,,}"

    for ext in postgis fuzzystrmatch postgis_tiger_geocoder address_standardizer; do
        if [[ "${normalized}" != *",${ext},"* ]]; then
            missing+=("${ext}")
        fi
    done

    if ((${#missing[@]} > 0)); then
        cat >&2 <<EOF
ERROR: Azure Flexible Server has not allowlisted all required extensions.

Missing from azure.extensions:
  ${missing[*]}

Required value must include:
  postgis,fuzzystrmatch,postgis_tiger_geocoder,address_standardizer

This is an Azure server parameter and cannot be changed through a normal
PostgreSQL connection. Add the missing extensions to the server's
azure.extensions parameter, wait for that Azure deployment to complete,
then rerun this container.

Current azure.extensions:
  ${configured:-<empty>}
EOF
        exit 2
    fi
}

generate_loader_script() {
    local generator_sql="$1"
    local output_file="$2"
    local raw_file="${output_file}.raw"

    psql_db "${PGDATABASE}" -Atqc "${generator_sql}" > "${raw_file}"
    [[ -s "${raw_file}" ]] || die "PostGIS generated an empty loader script: ${output_file}"

    {
        printf '%s\n' '#!/usr/bin/env bash'
        printf '%s\n' 'set -Ee'
        printf '%s\n' 'set -o pipefail'
        printf '%s\n' 'shopt -s nullglob'
        printf 'TMPDIR=%q\n' "${TEMP_DIR}/"
        printf '%s\n' 'UNZIPTOOL="$(command -v unzip)"'
        printf '%s\n' 'WGETTOOL="$(command -v wget)"'
        printf '%s\n' 'PGBIN="/usr/lib/postgresql/18/bin"'
        printf '%s\n' 'PSQL="$(command -v psql)"'
        printf '%s\n' 'SHP2PGSQL="$(command -v shp2pgsql)"'
        printf '%s\n' \
            'export PGHOST PGPORT PGUSER PGDATABASE PGSSLMODE PGSSLROOTCERT PGCONNECT_TIMEOUT'
        if [[ -n "${PGPASSFILE:-}" ]]; then
            printf '%s\n' 'export PGPASSFILE'
        else
            printf '%s\n' 'export PGPASSWORD'
        fi

        cat <<'WGET_WRAPPER'
census_wget() {
    local log_file
    local rc
    local url=""
    local local_file=""
    local attempt
    local arg

    for arg in "$@"; do
        case "${arg}" in
            https://www2.census.gov/*)
                url="${arg}"
                ;;
        esac
    done

    # The PostGIS loader emits one Census file URL per wget command.
    # If this isn't one of those URLs, preserve normal wget behavior.
    if [[ -z "${url}" ]]; then
        command wget "$@"
        return
    fi

    local_file="${TIGER_DATA_DIR%/}/${url#https://}"
    mkdir -p "$(dirname "${local_file}")"

    # Reuse only a cache entry that is demonstrably a valid ZIP.
    if [[ "${url}" == *.zip && -f "${local_file}" ]]; then
        if unzip -tqq "${local_file}" >/dev/null 2>&1; then
            printf 'Using validated cached TIGER archive: %s\n' "${local_file}" >&2
            return 0
        fi

        printf 'WARNING: removing invalid cached TIGER archive: %s\n' "${local_file}" >&2
        rm -f "${local_file}"
    fi

    download_via_ftp() {
        local ftp_url
        local tmp_file
        local ftp_log
        local ftp_rc

        ftp_url="ftp://ftp2.census.gov/${url#https://www2.census.gov/}"
        tmp_file="${local_file}.part.$$"
        ftp_log="$(mktemp "${TMPDIR%/}/wget-ftp.XXXXXX.log")"

        rm -f "${tmp_file}"

        printf 'WARNING: Census HTTPS rejected the object; retrying via official anonymous FTP: %s\n' \
            "${ftp_url}" >&2

        set +e
        command wget \
            --tries=3 \
            --timeout=60 \
            --passive-ftp \
            --output-document="${tmp_file}" \
            "${ftp_url}" \
            2> >(tee "${ftp_log}" >&2)
        ftp_rc=$?
        set -e

        if [[ "${ftp_rc}" -ne 0 ]]; then
            # Census does not publish every TIGER relationship file for every
            # county/state-equivalent. A genuine FTP "not found" is equivalent
            # to the HTTPS 404 handled below.
            if [[ "${ftp_rc}" -eq 8 ]] \
               && grep -Eqi '(^|[^0-9])550([^0-9]|$)|no such file|not found' "${ftp_log}"; then
                printf 'WARNING: Census does not publish this TIGER file; continuing after FTP not-found.\n' >&2
                rm -f "${tmp_file}" "${ftp_log}"
                return 0
            fi

            rm -f "${tmp_file}" "${ftp_log}"
            return "${ftp_rc}"
        fi

        rm -f "${ftp_log}"

        if [[ "${url}" == *.zip ]]; then
            if ! unzip -tqq "${tmp_file}" >/dev/null 2>&1; then
                printf 'ERROR: Census FTP returned an invalid ZIP for: %s\n' "${ftp_url}" >&2
                rm -f "${tmp_file}"
                return 9
            fi
        fi

        mv -f "${tmp_file}" "${local_file}"
        printf 'Downloaded and validated TIGER archive via FTP: %s\n' "${local_file}" >&2
        return 0
    }

    for attempt in 1 2; do
        log_file="$(mktemp "${TMPDIR%/}/wget-https.XXXXXX.log")"

        set +e
        command wget "$@" 2> >(tee "${log_file}" >&2)
        rc=$?
        set -e

        if [[ "${rc}" -eq 8 ]] \
           && grep -Eq '(^|[^0-9])404([^0-9]|$)|404 Not Found' "${log_file}"; then
            printf 'WARNING: Census does not publish this TIGER file; continuing after HTTP 404.\n' >&2
            rm -f "${log_file}"
            return 0
        fi

        if [[ "${rc}" -ne 0 ]]; then
            rm -f "${log_file}"
            return "${rc}"
        fi

        rm -f "${log_file}"

        # Non-ZIP downloads do not need archive validation.
        if [[ "${url}" != *.zip ]]; then
            return 0
        fi

        if [[ -f "${local_file}" ]] \
           && unzip -tqq "${local_file}" >/dev/null 2>&1; then
            return 0
        fi

        # Census' web security layer can respond HTTP 200 with a tiny HTML
        # "Request Rejected" page for a real ZIP. Do not treat that as data.
        if [[ -f "${local_file}" ]] \
           && grep -Eaqi \
                'requested URL was rejected|request rejected|support ID' \
                "${local_file}"; then
            rm -f "${local_file}"
            download_via_ftp
            return
        fi

        printf 'WARNING: downloaded TIGER archive failed ZIP integrity check: %s\n' \
            "${local_file}" >&2
        rm -f "${local_file}"

        if [[ "${attempt}" -eq 1 ]]; then
            printf 'WARNING: retrying TIGER archive from a clean HTTPS cache entry.\n' >&2
        fi
    done

    printf 'ERROR: TIGER archive is corrupt after a clean HTTPS re-download: %s\n' "${url}" >&2
    return 9
}
WGET_WRAPPER

        printf '%s\n' \
            'for layer in PLACE COUSUB FACES FEATNAMES EDGES ADDR; do' \
            "  mkdir -p \"${TIGER_DATA_DIR%/}/www2.census.gov/geo/tiger/TIGER${TIGER_YEAR}/\${layer}\"" \
            'done'

        awk '
            /^[[:space:]]*(export[[:space:]]+)?(TMPDIR|UNZIPTOOL|WGETTOOL|PGBIN|PGPORT|PGHOST|PGUSER|PGPASSWORD|PGDATABASE|PSQL|SHP2PGSQL)=/ {
                next
            }
            { print }
        ' "${raw_file}" \
        | sed -E 's/^([[:space:]]*)wget[[:space:]]+/\1census_wget /'
    } > "${output_file}"

    rm -f "${raw_file}"
    chmod 0700 "${output_file}"

    grep -q "TIGER${TIGER_YEAR}" "${output_file}" \
        || die "generated loader is not targeting TIGER${TIGER_YEAR}: ${output_file}"

    if grep -Eq '^[[:space:]]*export[[:space:]]+PGPASSWORD=' "${output_file}"; then
        die "refusing to keep a generated script containing a password assignment: ${output_file}"
    fi
}

nation_object_count() {
    psql_db "${PGDATABASE}" -Atqc "
        SELECT
              (to_regclass('tiger_data.county_all')        IS NOT NULL)::int
            + (to_regclass('tiger_data.county_all_lookup') IS NOT NULL)::int
            + (to_regclass('tiger_data.state_all')         IS NOT NULL)::int
            + (to_regclass('tiger_data.zcta5_all')         IS NOT NULL)::int;
    "
}

state_object_count() {
    local state_lc="$1"

    # state_lc is derived from tiger_data.state_all, but validate it before
    # interpolating it into SQL. psql variable substitution is intentionally
    # avoided here because -c can pass :'var' through to the server literally.
    [[ "${state_lc}" =~ ^[a-z]{2}$ ]] \
        || die "invalid TIGER state abbreviation: ${state_lc}"

    # A state is complete only after the six source-backed tables plus the
    # three derived ZIP lookup tables have been created. This stronger check is
    # important for parallel loading: if a worker is interrupted after addr is
    # created but before zip_state, the next run must repair the state rather
    # than incorrectly treating the six core tables as complete.
    psql_db "${PGDATABASE}" -Atqc "
        WITH required(suffix) AS (
            VALUES
                ('addr'),
                ('edges'),
                ('faces'),
                ('featnames'),
                ('place'),
                ('cousub'),
                ('zip_state'),
                ('zip_state_loc'),
                ('zip_lookup_base')
        )
        SELECT count(*)
        FROM required AS r
        WHERE to_regclass(
            format(
                '%I.%I',
                'tiger_data',
                '${state_lc}' || '_' || r.suffix
            )
        ) IS NOT NULL;
    "
}

load_nation() {
    local object_count
    local state_count
    local nation_script="${GENERATED_DIR}/nation-${TIGER_YEAR}.sh"

    object_count="$(nation_object_count)"

    case "${object_count}" in
        0)
            progress "[nation] Generating and loading national lookup/ZCTA5 data."
            log "Generating TIGER ${TIGER_YEAR} nation loader."
            generate_loader_script \
                "SELECT tiger.loader_generate_nation_script('sh');" \
                "${nation_script}"

            log "Loading nation-wide TIGER lookup and ZCTA5 data."
            bash "${nation_script}"
            ;;
        4)
            progress "[nation] Existing complete nation data found; skipping reload."
            log "Nation-wide TIGER data already exists; skipping nation load."
            ;;
        *)
            die "partial nation load detected (${object_count}/4 required nation objects exist). Start with a clean ${PGDATABASE} database or remove the partial TIGER nation tables before rerunning."
            ;;
    esac

    [[ "$(nation_object_count)" == "4" ]] \
        || die "nation loader completed but required nation tables are missing."

    state_count="$(
        psql_db "${PGDATABASE}" -Atqc \
            "SELECT count(*) FROM tiger_data.state_all;"
    )"

    [[ "${state_count}" == "${EXPECTED_STATE_COUNT}" ]] \
        || die "expected ${EXPECTED_STATE_COUNT} TIGER state/state-equivalent rows, found ${state_count}."

    log "Nation data verified (${state_count} states/state-equivalents)."
    progress "[nation] Verified ${state_count} states/state-equivalents."
}


repair_partial_state() {
    local state="$1"
    local cleanup_sql="${GENERATED_DIR}/${state,,}-cleanup.sql"

    [[ "${state}" =~ ^[A-Z]{2}$ ]] \
        || die "invalid state abbreviation for cleanup: ${state}"

    log "[${state}] removing partial TIGER state tables before retry."

    psql_db "${PGDATABASE}" -Atqc \
        "SELECT tiger.drop_state_tables_generate_script('${state}');" \
        > "${cleanup_sql}"

    if [[ -s "${cleanup_sql}" ]]; then
        psql_db "${PGDATABASE}" -f "${cleanup_sql}"
    fi
}



extract_state_urls() {
    local script_file="$1"

    grep -Eo 'https://www2\.census\.gov/geo/tiger/TIGER[0-9]{4}/[^[:space:]]+\.zip' \
        "${script_file}" \
    | sed -E 's/[;"'"'"']+$//' \
    | sort -u
}

quick_zip_check() {
    local file="$1"

    [[ -f "${file}" ]] || return 1

    # Read only ZIP structure/central-directory metadata here. Full CRC/data
    # validation is deliberately deferred to the extraction step so a normal
    # archive is not decompressed twice before shp2pgsql can use it.
    unzip -Z1 "${file}" >/dev/null 2>&1
}

not_found_marker_for_file() {
    local file="$1"
    printf '%s.not-found\n' "${file}"
}

mark_url_not_found() {
    local url="$1"
    local local_file="$2"
    local marker

    marker="$(not_found_marker_for_file "${local_file}")"
    {
        printf 'url=%s\n' "${url}"
        printf 'confirmed_at=%s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    } > "${marker}"
    chmod 0600 "${marker}" 2>/dev/null || true
}

is_confirmed_not_found() {
    local url="$1"
    local local_file="$2"
    local marker

    marker="$(not_found_marker_for_file "${local_file}")"
    [[ -f "${marker}" ]] || return 1
    grep -Fqx "url=${url}" "${marker}"
}

prefetch_one_url() {
    local url="$1"
    local local_file
    local log_file
    local rc
    local tmp_file
    local ftp_url
    local not_found_marker

    [[ "${url}" =~ ^https://www2\.census\.gov/geo/tiger/TIGER[0-9]{4}/ ]] \
        || die "refusing unexpected prefetch URL: ${url}"

    local_file="${TIGER_DATA_DIR%/}/${url#https://}"
    not_found_marker="$(not_found_marker_for_file "${local_file}")"
    mkdir -p "$(dirname "${local_file}")"

    if [[ -f "${local_file}" ]]; then
        if unzip -tqq "${local_file}" >/dev/null 2>&1; then
            rm -f "${not_found_marker}"
            return 0
        fi
        rm -f "${local_file}" "${not_found_marker}"
    elif is_confirmed_not_found "${url}" "${local_file}"; then
        return 0
    fi

    log_file="$(mktemp "${TEMP_DIR%/}/prefetch-https.XXXXXX.log")"

    if (
        cd "${TIGER_DATA_DIR}"
        command wget \
            --mirror \
            --reject=html \
            --tries=3 \
            --timeout=60 \
            "${url}"
    ) 2> >(tee "${log_file}" >&2); then
        rc=0
    else
        rc=$?
    fi

    if [[ "${rc}" -eq 8 ]] \
       && grep -Eq '(^|[^0-9])404([^0-9]|$)|404 Not Found' "${log_file}"; then
        mark_url_not_found "${url}" "${local_file}"
        rm -f "${local_file}" "${local_file}.aria2" "${log_file}"
        return 0
    fi

    if [[ "${rc}" -ne 0 ]]; then
        rm -f "${log_file}"
        return "${rc}"
    fi

    rm -f "${log_file}"

    if [[ -f "${local_file}" ]] \
       && unzip -tqq "${local_file}" >/dev/null 2>&1; then
        rm -f "${not_found_marker}"
        return 0
    fi

    # Census HTTPS can return HTTP 200 with a tiny "request rejected" HTML
    # document for a real ZIP. Retry that exact object via Census anonymous FTP.
    if [[ -f "${local_file}" ]] \
       && grep -Eaqi \
            'requested URL was rejected|request rejected|support ID' \
            "${local_file}"; then
        rm -f "${local_file}"

        ftp_url="ftp://ftp2.census.gov/${url#https://www2.census.gov/}"
        tmp_file="${local_file}.part.$$"

        if command wget \
            --tries=3 \
            --timeout=60 \
            --passive-ftp \
            --output-document="${tmp_file}" \
            "${ftp_url}"; then
            rc=0
        else
            rc=$?
        fi

        if [[ "${rc}" -ne 0 ]]; then
            rm -f "${tmp_file}"
            return "${rc}"
        fi

        if ! unzip -tqq "${tmp_file}" >/dev/null 2>&1; then
            rm -f "${tmp_file}"
            return 9
        fi

        mv -f "${tmp_file}" "${local_file}"
        rm -f "${not_found_marker}"
        return 0
    fi

    rm -f "${local_file}"
    return 9
}

aria2_input_add() {
    local input_file="$1"
    local url="$2"
    local local_file
    local local_dir
    local local_name
    local not_found_marker

    [[ "${url}" =~ ^https://www2\.census\.gov/geo/tiger/TIGER[0-9]{4}/ ]] \
        || die "refusing unexpected aria2 URL: ${url}"

    local_file="${TIGER_DATA_DIR%/}/${url#https://}"
    local_dir="$(dirname "${local_file}")"
    local_name="$(basename "${local_file}")"
    not_found_marker="$(not_found_marker_for_file "${local_file}")"

    mkdir -p "${local_dir}"

    if [[ -f "${local_file}" ]]; then
        if quick_zip_check "${local_file}"; then
            rm -f "${local_file}.aria2" "${not_found_marker}"
            return 1
        fi

        log "Removing structurally invalid cached TIGER archive before aria2 retry: ${local_file}"
        rm -f "${local_file}" "${local_file}.aria2" "${not_found_marker}"
    elif is_confirmed_not_found "${url}" "${local_file}"; then
        rm -f "${local_file}.aria2"
        return 1
    else
        rm -f "${local_file}.aria2" "${not_found_marker}"
    fi

    {
        printf '%s\n' "${url}"
        printf '  dir=%s\n' "${local_dir}"
        printf '  out=%s\n' "${local_name}"
    } >> "${input_file}"

    return 0
}

prefetch_remaining_states() {
    local -a states=()
    local -a urls=()
    local -a unique_urls=()
    local state
    local state_lc
    local script_file
    local object_count
    local url
    local local_file
    local aria2_input
    local heartbeat_pid=""
    local queued=0
    local aria2_rc=0
    local unresolved=0
    local checked=0
    local total_unique=0
    local pct=0
    local pending_states=0

    mapfile -t states < <(
        psql_db "${PGDATABASE}" -Atqc "
            SELECT stusps
            FROM tiger_data.state_all
            WHERE stusps ~ '^[A-Z]{2}$'
            ORDER BY stusps;
        "
    )

    log "Generating loaders for remaining states before download prefetch."

    for state in "${states[@]}"; do
        state_lc="${state,,}"
        object_count="$(state_object_count "${state_lc}")"

        if [[ "${object_count}" == "9" ]]; then
            continue
        fi

        pending_states=$((pending_states + 1))

        if [[ "${object_count}" != "0" ]]; then
            repair_partial_state "${state}"
        fi

        script_file="${GENERATED_DIR}/${state_lc}-${TIGER_YEAR}.sh"

        generate_loader_script \
            "SELECT tiger.loader_generate_script(ARRAY['${state}']::text[], 'sh');" \
            "${script_file}"

        while IFS= read -r url; do
            [[ -n "${url}" ]] && urls+=("${url}")
        done < <(extract_state_urls "${script_file}")
    done

    if ((${#urls[@]} == 0)); then
        log "No remaining TIGER files require prefetch."
        progress "[download] No state archives need prefetch; all state data is already complete."
        return 0
    fi

    mapfile -t unique_urls < <(
        printf '%s\n' "${urls[@]}" | sort -u
    )
    total_unique="${#unique_urls[@]}"

    progress "[download] Prepared ${total_unique} unique archive references for ${pending_states} pending states."

    aria2_input="$(mktemp "${TEMP_DIR%/}/aria2-input.XXXXXX")"

    for url in "${unique_urls[@]}"; do
        if aria2_input_add "${aria2_input}" "${url}"; then
            queued=$((queued + 1))
        fi
    done

    if (( queued == 0 )); then
        rm -f "${aria2_input}"
        log "All ${total_unique} TIGER archives are already present or previously confirmed unpublished."
        progress "[download] Cache already satisfies all ${total_unique} archive references; no network transfer needed."
        return 0
    fi

    log "Prefetching ${queued}/${total_unique} TIGER archives with aria2 adaptive concurrency."
    log "aria2 policy: N = 2 + 4*log10(observed Mbps), capped at 16 downloads; one connection per archive."
    progress "[download] aria2 is fetching ${queued}/${total_unique} archives; transfer details are in ${LOG_FILE}."

    # Keep Docker logs alive during a long Census transfer without forwarding
    # aria2's verbose per-object output. The diagnostic log still receives
    # aria2's native 15-second summaries and all warnings.
    (
        heartbeat_sleep_pid=""

        trap '
            if [[ -n "${heartbeat_sleep_pid}" ]]; then
                kill "${heartbeat_sleep_pid}" 2>/dev/null || true
            fi
            exit 0
        ' TERM INT

        while :; do
            sleep 30 &
            heartbeat_sleep_pid=$!

            if wait "${heartbeat_sleep_pid}"; then
                heartbeat_sleep_pid=""
            else
                exit 0
            fi

            progress "[download] aria2 transfer is still active; ${queued} archives were queued (see detailed log for throughput)."
        done
    ) &
    heartbeat_pid=$!

    # aria2's adaptive scheduler changes the number of concurrently active
    # downloads from observed throughput. The fixed value below is only a
    # fail-safe ceiling; it is not the operating worker count.
    #
    # Some TIGER relationship URLs legitimately return HTTP 404, and Census
    # can occasionally return an HTTP 200 HTML rejection page for a ZIP.
    # Therefore aria2 is the fast-path bulk downloader, while the existing
    # wget/FTP path below remains the authoritative postflight classifier.
    if aria2c \
        --input-file="${aria2_input}" \
        --optimize-concurrent-downloads=2:4 \
        --max-concurrent-downloads=16 \
        --split=1 \
        --max-connection-per-server=1 \
        --continue=true \
        --auto-file-renaming=false \
        --allow-overwrite=true \
        --file-allocation=none \
        --max-tries=3 \
        --max-file-not-found=1 \
        --retry-wait=2 \
        --connect-timeout=20 \
        --timeout=60 \
        --check-certificate=true \
        --summary-interval=15 \
        --console-log-level=warn \
        --download-result=full \
        --no-conf=true; then
        aria2_rc=0
    else
        aria2_rc=$?
        log "aria2 completed with status ${aria2_rc}; validating each object and classifying unresolved Census responses."
    fi

    kill "${heartbeat_pid}" 2>/dev/null || true
    wait "${heartbeat_pid}" 2>/dev/null || true
    heartbeat_pid=""

    rm -f "${aria2_input}"

    progress "[download] Transfer phase finished; validating ${total_unique} archive references and resolving 404/rejection cases."

    # Validate every object because aria2 cannot identify the Census-specific
    # HTTP-200 "request rejected" HTML body as a bad ZIP. Any unresolved item
    # is retried through prefetch_one_url(), which preserves the existing
    # strict HTTP 404 classification and official FTP fallback behavior.
    for url in "${unique_urls[@]}"; do
        local_file="${TIGER_DATA_DIR%/}/${url#https://}"

        if ! quick_zip_check "${local_file}"; then
            unresolved=$((unresolved + 1))
            rm -f "${local_file}" "${local_file}.aria2"

            if ! prefetch_one_url "${url}"; then
                die "TIGER prefetch failed after aria2 and wget/FTP fallback: ${url}"
            fi
        fi

        checked=$((checked + 1))
        if (( checked == total_unique || checked % 1000 == 0 )); then
            pct=$((checked * 100 / total_unique))
            progress "[download] Postflight validation ${checked}/${total_unique} (${pct}%); ${unresolved} required classification/retry so far."
        fi
    done

    if (( unresolved > 0 )); then
        log "Postflight classified/retried ${unresolved} aria2-unresolved TIGER archives."
    fi

    log "TIGER download prefetch completed with adaptive concurrency."
    progress "[download] Prefetch complete; ${total_unique} archive references validated (${unresolved} fallback classifications/retries)."
}


validate_parallel_state_staging() {
    local state="$1"
    local script_file="$2"
    local state_lc="${state,,}"
    local table_name
    local seen=0

    [[ "${state}" =~ ^[A-Z]{2}$ ]] \
        || die "invalid state abbreviation for staging validation: ${state}"

    while IFS= read -r table_name; do
        [[ -n "${table_name}" ]] || continue
        seen=1

        if [[ "${table_name,,}" != "${state_lc}_"* ]]; then
            die "[${state}] generated loader references shared staging table tiger_staging.${table_name}; refusing parallel execution."
        fi
    done < <(
        grep -Eo 'tiger_staging\.[A-Za-z0-9_]+' "${script_file}" \
        | cut -d. -f2 \
        | sort -u
    )

    [[ "${seen}" == "1" ]] \
        || die "[${state}] generated loader contains no state-scoped tiger_staging tables."

    while IFS= read -r table_name; do
        [[ -n "${table_name}" ]] || continue

        if [[ "${table_name,,}" != "${state_lc}_"* ]]; then
            die "[${state}] generated loader writes shared tiger_data table tiger_data.${table_name}; refusing parallel execution."
        fi
    done < <(
        grep -Eo 'tiger_data\.[A-Za-z0-9_]+' "${script_file}" \
        | cut -d. -f2 \
        | sort -u
    )
}

prepare_parallel_state_script() {
    local state="$1"
    local source_script="$2"
    local output_script="$3"
    local work_dir="$4"
    local tmpdir_q

    validate_parallel_state_staging "${state}" "${source_script}"

    printf -v tmpdir_q '%q' "${work_dir%/}/"

    # The stock PostGIS state script assumes it is the only loader running:
    # it clears one shared TMPDIR and repeatedly drops/recreates tiger_staging.
    # Our state workers pre-extract into a private TMPDIR and share only the
    # tiger_staging schema itself; every generated staging table is state-
    # prefixed, which validate_parallel_state_staging() verifies above.
    awk -v tmpdir_line="TMPDIR=${tmpdir_q}" '
        /^TMPDIR=/ {
            print tmpdir_line
            next
        }

        /^[[:space:]]*census_wget[[:space:]]+.*\.zip([[:space:]]|$)/ {
            next
        }

        /^[[:space:]]*rm -f \$\{TMPDIR\}\/\*\.\*[[:space:]]*$/ {
            next
        }

        /DROP SCHEMA IF EXISTS tiger_staging CASCADE/ {
            next
        }

        /CREATE SCHEMA tiger_staging;/ {
            next
        }

        /^[[:space:]]*for z in .*\.zip[[:space:]]*; do \$UNZIPTOOL -o -d \$TMPDIR \$z; done[[:space:]]*$/ {
            next
        }

        { print }
    ' "${source_script}" > "${output_script}"

    chmod 0700 "${output_script}"

    if grep -q 'DROP SCHEMA IF EXISTS tiger_staging CASCADE' "${output_script}"; then
        die "[${state}] optimized loader still drops tiger_staging."
    fi

    if grep -Eq '^[[:space:]]*census_wget[[:space:]]+.*\.zip' "${output_script}"; then
        die "[${state}] optimized loader still performs network downloads."
    fi

    if grep -Eq '^[[:space:]]*for z in .*\.zip.*UNZIPTOOL' "${output_script}"; then
        die "[${state}] optimized loader still performs stock ZIP extraction."
    fi
}

extract_state_archives() {
    local state="$1"
    local script_file="$2"
    local work_dir="$3"
    local url
    local local_file
    local rc
    local extracted=0
    local missing=0

    rm -rf "${work_dir}"
    mkdir -p "${work_dir}"

    while IFS= read -r url; do
        [[ -n "${url}" ]] || continue

        local_file="${TIGER_DATA_DIR%/}/${url#https://}"

        # A missing local ZIP is expected only when prefetch previously
        # confirmed a Census HTTP 404 and persisted its negative-cache marker.
        # This prevents accidental cache deletion from being mistaken for an
        # unpublished TIGER object.
        if [[ ! -f "${local_file}" ]]; then
            if is_confirmed_not_found "${url}" "${local_file}"; then
                missing=$((missing + 1))
                continue
            fi

            printf 'ERROR: [%s] prefetched archive disappeared without a confirmed 404 marker: %s\n' \
                "${state}" "${url}" >&2
            return 9
        fi

        # Extraction is also the full CRC/data validation pass. This avoids
        # the old "unzip -tqq, then unzip again" double decompression for the
        # normal fast path.
        if unzip -oq "${local_file}" -d "${work_dir}"; then
            extracted=$((extracted + 1))
            continue
        fi

        log "[${state}] cached archive failed extraction/CRC; retrying through validated Census fallback: ${url}"
        rm -f "${local_file}" "${local_file}.aria2"

        if prefetch_one_url "${url}"; then
            :
        else
            rc=$?
            return "${rc}"
        fi

        # A successful fallback with no local file is valid only when Census
        # confirmed the 404 and prefetch_one_url() persisted that decision.
        if [[ ! -f "${local_file}" ]]; then
            if is_confirmed_not_found "${url}" "${local_file}"; then
                missing=$((missing + 1))
                continue
            fi
            return 9
        fi

        if ! unzip -oq "${local_file}" -d "${work_dir}"; then
            printf 'ERROR: [%s] archive is invalid after clean fallback download: %s\n' \
                "${state}" "${url}" >&2
            return 9
        fi

        extracted=$((extracted + 1))
    done < <(extract_state_urls "${script_file}")

    log "[${state}] extracted ${extracted} TIGER archives into private scratch (${missing} unpublished archives skipped)."
}

state_import_concurrency() {
    local cpu_count
    local max_connections
    local active_connections
    local db_headroom
    local workers

    cpu_count="$(nproc)"
    [[ "${cpu_count}" =~ ^[0-9]+$ ]] || cpu_count=1
    (( cpu_count > 0 )) || cpu_count=1

    max_connections="$(
        psql_db "${PGDATABASE}" -Atqc "SHOW max_connections;"
    )"
    active_connections="$(
        psql_db "${PGDATABASE}" -Atqc "
            SELECT count(*)
            FROM pg_catalog.pg_stat_activity
            WHERE pid <> pg_backend_pid();
        "
    )"

    [[ "${max_connections}" =~ ^[0-9]+$ ]] || max_connections=10
    [[ "${active_connections}" =~ ^[0-9]+$ ]] || active_connections=0

    # Keep eight connection slots clear for normal database activity and the
    # coordinator. Each active state worker opens at most one psql session at
    # a time because the generated state script is sequential internally.
    db_headroom=$((max_connections - active_connections - 8))
    (( db_headroom > 0 )) || db_headroom=1

    workers="${cpu_count}"

    # Four concurrent state streams is a guardrail, not a tuning knob. More
    # can easily shift the bottleneck to Azure WAL/storage and make the total
    # load slower even on a large client host.
    (( workers > 4 )) && workers=4
    (( workers > db_headroom )) && workers="${db_headroom}"
    (( workers > 0 )) || workers=1

    printf '%s\n' "${workers}"
}

load_one_state() {
    local state="$1"
    local state_lc="${state,,}"
    local source_script="${GENERATED_DIR}/${state_lc}-${TIGER_YEAR}.sh"
    local optimized_script="${GENERATED_DIR}/${state_lc}-${TIGER_YEAR}.parallel.sh"
    local work_dir="${TEMP_DIR%/}/states/${state_lc}"
    local object_count
    local state_started="${SECONDS}"

    progress "[state ${state}] Extracting and CRC-validating its cached TIGER archives."
    log "[${state}] preparing extracted state working set."
    extract_state_archives "${state}" "${source_script}" "${work_dir}"
    prepare_parallel_state_script \
        "${state}" \
        "${source_script}" \
        "${optimized_script}" \
        "${work_dir}"

    progress "[state ${state}] Importing with an isolated shp2pgsql/COPY stream."
    log "[${state}] loading with state-isolated shp2pgsql/COPY stream."
    bash "${optimized_script}"

    object_count="$(state_object_count "${state_lc}")"
    [[ "${object_count}" == "9" ]] \
        || die "[${state}] loader completed but only ${object_count}/9 required state tables exist."

    rm -rf "${work_dir}"
    log "[${state}] complete in $(format_duration "$((SECONDS - state_started))")."
}

load_all_states() {
    local -a states=()
    local -a weighted_states=()
    local -a states_to_load=()
    local -A pid_state=()
    local -A pid_started=()
    local state
    local state_lc
    local object_count
    local state_script
    local weight
    local worker_limit
    local running=0
    local pid
    local finished_pid
    local finished_state
    local failed_state
    local started_at
    local state_seconds
    local skipped=0
    local total_to_load=0
    local launched=0
    local completed=0
    local rc

    mapfile -t states < <(
        psql_db "${PGDATABASE}" -Atqc "
            SELECT stusps
            FROM tiger_data.state_all
            WHERE stusps ~ '^[A-Z]{2}$'
            ORDER BY stusps;
        "
    )

    [[ "${#states[@]}" == "${EXPECTED_STATE_COUNT}" ]] \
        || die "expected ${EXPECTED_STATE_COUNT} state/state-equivalent abbreviations, found ${#states[@]}."

    # Repair/generate serially before any state worker starts. Once workers are
    # live, no operation is allowed to drop the shared tiger_staging schema.
    for state in "${states[@]}"; do
        state_lc="${state,,}"
        object_count="$(state_object_count "${state_lc}")"

        case "${object_count}" in
            9)
                skipped=$((skipped + 1))
                log "[${state}] already loaded; skipping."
                continue
                ;;
            0)
                ;;
            *)
                log "[${state}] partial state load detected (${object_count}/9 required tables exist)."
                repair_partial_state "${state}"
                ;;
        esac

        state_script="${GENERATED_DIR}/${state_lc}-${TIGER_YEAR}.sh"

        if [[ ! -s "${state_script}" ]]; then
            log "[${state}] generating state loader."
            generate_loader_script \
                "SELECT tiger.loader_generate_script(ARRAY['${state}']::text[], 'sh');" \
                "${state_script}"
        fi

        validate_parallel_state_staging "${state}" "${state_script}"

        # Largest states start first. This longest-processing-time heuristic
        # avoids ending the run with Texas or another county-heavy state as a
        # single-worker tail.
        weight="$(
            extract_state_urls "${state_script}" \
            | awk 'END { print NR + 0 }'
        )"
        weighted_states+=("${weight}"$'\t'"${state}")
    done

    if ((${#weighted_states[@]} == 0)); then
        log "All TIGER states/state-equivalents are already loaded."
        progress "[states] All ${EXPECTED_STATE_COUNT} states/state-equivalents are already complete."
        return 0
    fi

    mapfile -t states_to_load < <(
        printf '%s\n' "${weighted_states[@]}" \
        | sort -t $'\t' -k1,1nr -k2,2 \
        | cut -f2
    )
    total_to_load="${#states_to_load[@]}"

    # Nation loading is complete and no state worker is running yet, so this
    # is the one safe point to clear any stock-loader staging leftovers.
    psql_db "${PGDATABASE}" -c "
        DROP SCHEMA IF EXISTS tiger_staging CASCADE;
        CREATE SCHEMA tiger_staging;
    "

    mkdir -p "${TEMP_DIR%/}/states"

    worker_limit="$(state_import_concurrency)"
    log "Parallel state import policy: ${worker_limit} worker(s) = min(container CPUs, DB connection headroom, hard cap 4)."
    log "States are scheduled largest-first; each worker pre-extracts one state and then runs one shp2pgsql/COPY stream."
    progress "[states] ${total_to_load} pending, ${skipped} already complete; using up to ${worker_limit} parallel worker(s), largest states first."

    for state in "${states_to_load[@]}"; do
        while (( running >= worker_limit )); do
            finished_pid=""

            if wait -n -p finished_pid; then
                finished_state="${pid_state[${finished_pid}]:-unknown}"
                started_at="${pid_started[${finished_pid}]:-${SECONDS}}"
                state_seconds=$((SECONDS - started_at))
                completed=$((completed + 1))
                running=$((running - 1))

                progress "[states ${completed}/${total_to_load}] Completed ${finished_state} in $(format_duration "${state_seconds}"); ${running} worker(s) still active."

                unset 'pid_state['"${finished_pid}"']'
                unset 'pid_started['"${finished_pid}"']'
            else
                rc=$?
                failed_state="${pid_state[${finished_pid:-0}]:-unknown}"
                log "State worker ${failed_state} failed with status ${rc}; terminating remaining state workers."

                while IFS= read -r pid; do
                    kill "${pid}" 2>/dev/null || true
                done < <(jobs -pr)

                wait 2>/dev/null || true
                die "parallel TIGER state import failed in ${failed_state}; rerun will repair any partial states."
            fi
        done

        launched=$((launched + 1))
        progress "[states ${completed}/${total_to_load}] Starting ${state} (job ${launched}/${total_to_load}; $((running + 1))/${worker_limit} worker slots active)."

        load_one_state "${state}" &
        pid=$!
        pid_state["${pid}"]="${state}"
        pid_started["${pid}"]="${SECONDS}"
        running=$((running + 1))
    done

    while (( running > 0 )); do
        finished_pid=""

        if wait -n -p finished_pid; then
            finished_state="${pid_state[${finished_pid}]:-unknown}"
            started_at="${pid_started[${finished_pid}]:-${SECONDS}}"
            state_seconds=$((SECONDS - started_at))
            completed=$((completed + 1))
            running=$((running - 1))

            progress "[states ${completed}/${total_to_load}] Completed ${finished_state} in $(format_duration "${state_seconds}"); ${running} worker(s) still active."

            unset 'pid_state['"${finished_pid}"']'
            unset 'pid_started['"${finished_pid}"']'
        else
            rc=$?
            failed_state="${pid_state[${finished_pid:-0}]:-unknown}"
            log "State worker ${failed_state} failed with status ${rc}; terminating remaining state workers."

            while IFS= read -r pid; do
                kill "${pid}" 2>/dev/null || true
            done < <(jobs -pr)

            wait 2>/dev/null || true
            die "parallel TIGER state import failed in ${failed_state}; rerun will repair any partial states."
        fi
    done

    log "All TIGER state imports completed."
    progress "[states] Completed all ${total_to_load} pending state/state-equivalent imports."
}

main() {
    local server_major
    local tiger_ext_version
    local final_state_count
    local final_zcta_count

    init_logging
    progress "PostGIS TIGER ${TIGER_YEAR} loader starting for ${PGHOST}:${PGPORT}/${PGDATABASE}."

    progress "[phase 1/7] Preflight: tools, credentials, PostgreSQL 18, and Azure extension allowlist."
    for cmd in psql shp2pgsql aria2c wget unzip awk grep cut sort nproc; do
        require_command "${cmd}"
    done
    require_authentication

    mkdir -p "${TEMP_DIR}" "${GENERATED_DIR}"
    chmod 0700 "${TIGER_DATA_DIR}" "${TEMP_DIR}" "${GENERATED_DIR}" 2>/dev/null || true

    log "Connecting to ${PGHOST}:${PGPORT}/${ADMIN_DB} as ${PGUSER} using sslmode=${PGSSLMODE}."
    server_major="$(
        psql_db "${ADMIN_DB}" -Atqc \
            "SELECT current_setting('server_version_num')::int / 10000;"
    )"
    [[ "${server_major}" == "18" ]] \
        || die "this bundle targets PostgreSQL 18; remote server reports major version ${server_major}."

    check_azure_extension_allowlist
    progress "[phase 1/7] Preflight complete."

    progress "[phase 2/7] Database bootstrap: database, extensions, and TIGER loader configuration."
    log "Creating database ${PGDATABASE} if needed."
    psql_db "${ADMIN_DB}" -f "${SQL_DIR}/00_create_database.sql"

    log "Installing PostGIS/TIGER extensions."
    psql_db "${PGDATABASE}" -f "${SQL_DIR}/10_extensions.sql"

    tiger_ext_version="$(
        psql_db "${PGDATABASE}" -Atqc \
            "SELECT extversion FROM pg_catalog.pg_extension WHERE extname = 'postgis_tiger_geocoder';"
    )"
    if [[ "$(printf '%s\n' '3.6.1' "${tiger_ext_version}" | sort -V | head -n1)" != "3.6.1" ]]; then
        die "postgis_tiger_geocoder ${tiger_ext_version} is too old; TIGER 2025 loading requires at least 3.6.1."
    fi

    log "Configuring TIGER ${TIGER_YEAR} loader."
    psql_db "${PGDATABASE}" \
        --set=staging_fold="${TIGER_DATA_DIR%/}" \
        -f "${SQL_DIR}/20_loader_config.sql"
    progress "[phase 2/7] Database bootstrap complete (postgis_tiger_geocoder ${tiger_ext_version})."

    progress "[phase 3/7] Nation data: lookup tables and ZCTA5."
    load_nation

    progress "[phase 4/7] State archive prefetch: cache reuse, adaptive downloads, and validation."
    prefetch_remaining_states

    progress "[phase 5/7] State imports: bounded parallel shp2pgsql/COPY workers."
    load_all_states

    progress "[phase 6/7] Post-load maintenance: missing indexes and parent-table statistics."
    log "Installing any missing geocoder indexes and refreshing statistics."
    psql_db "${PGDATABASE}" -f "${SQL_DIR}/30_post_load.sql"
    progress "[phase 6/7] Post-load maintenance complete."

    progress "[phase 7/7] Validation: structure, normalization, PAGC, and forward geocoding smoke tests."
    log "Running structural and geocoding smoke tests."
    psql_db "${PGDATABASE}" -f "${SQL_DIR}/40_smoke_test.sql"

    final_state_count="$(
        psql_db "${PGDATABASE}" -Atqc \
            "SELECT count(*) FROM tiger_data.state_all;"
    )"
    final_zcta_count="$(
        psql_db "${PGDATABASE}" -Atqc \
            "SELECT count(*) FROM tiger_data.zcta5_all;"
    )"

    log "PostGIS TIGER geocoder setup completed successfully."
    psql_db "${PGDATABASE}" -P pager=off -c "
        SELECT extname, extversion
        FROM pg_catalog.pg_extension
        WHERE extname IN (
            'postgis',
            'fuzzystrmatch',
            'postgis_tiger_geocoder',
            'address_standardizer'
        )
        ORDER BY extname;

        SELECT
            (SELECT count(*) FROM tiger_data.state_all) AS state_equivalents,
            (SELECT count(*) FROM tiger_data.zcta5_all) AS zcta5_rows;
    "

    progress "[phase 7/7] Validation complete."
    progress "SUCCESS: ${final_state_count} state/state-equivalent rows and ${final_zcta_count} ZCTA5 rows loaded. Detailed log: ${LOG_FILE}"
}

main "$@"
