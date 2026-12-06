#!/usr/bin/env bash
set -euo pipefail

VERSION="1.2.0"

###### Config file ######
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-$SCRIPT_DIR/chrony-network-stats.conf}"


####################### Built-in defaults ######################
ENABLE_NETWORK_STATS="yes"
INTERFACE="eth0"
OUTPUT_DIR="/var/www/html/chrony-network-stats"
HTML_FILENAME="index.html"
RRD_DIR="/var/lib/chrony-rrd"
ENABLE_LOGGING="no"
LOG_FILE="/var/log/chrony-network-stats.log"
AUTO_REFRESH_SECONDS=0
GITHUB_REPO_LINK_SHOW="no"
ENABLE_CLIENTS_STATS="no"
CLIENTS_MAX_ROWS=50
CLIENTS_MASK_IP="yes"
###### Advanced Configuration ######
CHRONY_ALLOW_DNS_LOOKUP="no"
DISPLAY_PRESET="default"

TIMEOUT_SECONDS=5
SERVER_STATS_UPPER_LIMIT=100000
WIDTH=800
HEIGHT=300
GRAPH_REGEN_DAY=""
GRAPH_REGEN_WEEK=3600
GRAPH_REGEN_MONTH=21600
GRAPH_REGEN_YEAR=86400
GRAPH_REGEN_NETWORK=3600
##############################################################


if [[ -f "$CONFIG_FILE" ]]; then
    source "$CONFIG_FILE"
fi

PAGE_TITLE="${PAGE_TITLE:-Network Traffic and Chrony Statistics for ${INTERFACE}}"
RRD_FILE="${RRD_FILE:-$RRD_DIR/chrony.rrd}"

log_message() {
    local level="$1"
    local message="$2"
    if [[ "$ENABLE_LOGGING" == "yes" ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $message" >> "$LOG_FILE"
    fi
        echo "[$level] $message"
}

configure_display_preset() {
    local preset="${DISPLAY_PRESET,,}"
    local scale_pct=100
    local container_px=1400
    local font_px=16

    case "$preset" in
        1080p|1080|default)
            scale_pct=100; container_px=1400; font_px=16 ;;
        2k|1440p|qhd)
            scale_pct=135; container_px=2000; font_px=18 ;;
        4k|2160p|uhd)
            scale_pct=170; container_px=2600; font_px=20 ;;
        *)
            scale_pct=100; container_px=1400; font_px=16 ;;
    esac

    WIDTH=$(( WIDTH * scale_pct / 100 ))
    HEIGHT=$(( HEIGHT * scale_pct / 100 ))

    CSS_CUSTOM_ROOT=$(cat <<EOF
:root {
    --container-max: ${container_px}px;
    --font-size-base: ${font_px}px;
}
EOF
)

    log_message "INFO" "Preset '${DISPLAY_PRESET}' -> graph ${WIDTH}x${HEIGHT}, container ${container_px}px, font ${font_px}px"
}

html_escape() {
    sed 's/&/\&amp;/g;s/</\&lt;/g;s/>/\&gt;/g'
}

validate_numeric() {
    local value="$1"
    local name="$2"
    if ! [[ "$value" =~ ^[0-9]+$ ]]; then
        log_message "ERROR" "Invalid $name: $value. Must be numeric."
        exit 1
    fi
}

check_commands() {
    local commands=("rrdtool" "chronyc" "sudo" "timeout")

    if [[ "$ENABLE_NETWORK_STATS" == "yes" ]]; then
        commands+=("vnstati")
    fi

    for cmd in "${commands[@]}"; do
        if ! command -v "$cmd" &>/dev/null; then
            log_message "ERROR" "Command '$cmd' not found in PATH."
            exit 1
        fi
    done
}

setup_directories() {
    log_message "INFO" "Checking and preparing directories..."
    for dir in "$OUTPUT_DIR" "$RRD_DIR" "$OUTPUT_DIR/img"; do
        mkdir -p "$dir" || {
            log_message "ERROR" "Failed to create directory: $dir"
            exit 1
        }
        if [ ! -w "$dir" ]; then
            log_message "ERROR" "Directory '$dir' is not writable."
            exit 1
        fi
    done
}

generate_vnstat_images() {
    if [[ "$ENABLE_NETWORK_STATS" != "yes" ]]; then
        log_message "INFO" "Network stats disabled, skipping vnStat image generation..."
        return 0
    fi

    local stamp="$RRD_DIR/.last_graph_network"
    if ! needs_regen "$stamp" "$GRAPH_REGEN_NETWORK"; then
        log_message "INFO" "Skipping network graphs (not due for another refresh)"
        return 0
    fi

    log_message "INFO" "Generating vnStat images for interface '$INTERFACE'..."
    local modes=("s" "d" "t" "h" "m" "y")
    for mode in "${modes[@]}"; do
        vnstati -"$mode" -i "$INTERFACE" -o "$OUTPUT_DIR/img/vnstat_${mode}.png" || {
            log_message "ERROR" "Failed to generate vnstat image for mode $mode Check configuaration section : INTERFACE=\"here\""
            exit 1
        }
    done
    touch "$stamp"
}

collect_chrony_data() {
    log_message "INFO" "Collecting Chrony data..."

    local CHRONYC_OPTS=""
    if [[ "$CHRONY_ALLOW_DNS_LOOKUP" == "no" ]]; then
        CHRONYC_OPTS="-n"
        log_message "INFO" "Using chronyc -n option to prevent DNS lookups"
    fi

    get_html() {
        timeout "$TIMEOUT_SECONDS"s sudo chronyc $CHRONYC_OPTS "$1" -v 2>&1 | html_escape || {
            log_message "ERROR" "Failed to collect chronyc $1 data"
            return 1
        }
    }

    RAW_TRACKING=$(timeout "$TIMEOUT_SECONDS"s sudo chronyc $CHRONYC_OPTS tracking) || {
        log_message "ERROR" "Failed to collect chronyc tracking data"
        exit 1
    }
    CHRONYC_TRACKING_HTML=$(echo "$RAW_TRACKING" | html_escape)
    CHRONYC_SOURCES=$(get_html sources) || exit 1
    CHRONYC_SOURCESTATS=$(get_html sourcestats) || exit 1
    CHRONYC_SELECTDATA=$(get_html selectdata) || exit 1
}

mask_client_addresses() {
    awk '
        function mask_ipv4(addr,    octets) {
            split(addr, octets, ".")
            return octets[1] "." octets[2] "." octets[3] ".0/24"
        }
        function expand_ipv6(addr, groups,    pos, head, tail, head_groups, tail_groups, nh, nt, i) {
            pos = index(addr, "::")
            if (pos) {
                head = substr(addr, 1, pos - 1)
                tail = substr(addr, pos + 2)
            } else {
                head = addr
                tail = ""
            }
            nh = (head == "") ? 0 : split(head, head_groups, ":")
            nt = (tail == "") ? 0 : split(tail, tail_groups, ":")
            for (i = 1; i <= nh; i++) groups[i] = head_groups[i]
            for (i = nh + 1; i <= 8 - nt; i++) groups[i] = "0"
            for (i = 1; i <= nt; i++) groups[8 - nt + i] = tail_groups[i]
        }
        function strip_trailing_zero_groups(prefix) {
            sub(/(:0+)+$/, "", prefix)
            return (prefix ~ /^0+$/) ? "" : prefix
        }
        function mask_ipv6(addr,    groups) {
            expand_ipv6(addr, groups)
            return strip_trailing_zero_groups(groups[1] ":" groups[2] ":" groups[3]) "::/48"
        }
        match($0, /^[^ ]+ +/) {
            host = $1
            if (host ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {
                host = mask_ipv4(host)
            } else if (index(host, ":")) {
                host = mask_ipv6(host)
            }
            printf "%-" (RLENGTH - 1) "s %s\n", host, substr($0, RLENGTH + 1)
            next
        }
        { print }
    '
}

collect_chrony_clients() {
    CHRONYC_CLIENTS_HTML=""
    CLIENTS_SUMMARY=""

    if [[ "$ENABLE_CLIENTS_STATS" != "yes" ]]; then
        return 0
    fi

    log_message "INFO" "Collecting chronyc clients data..."

    local raw status=0
    raw=$(timeout "$TIMEOUT_SECONDS"s sudo chronyc -n clients 2>&1) || status=$?

    local table_separator='^=+$'
    if [[ $status -ne 0 ]] || ! grep -qE "$table_separator" <<<"$raw"; then
        local reason
        if [[ $status -eq 124 ]]; then
            reason="timed out after ${TIMEOUT_SECONDS}s"
        else
            reason="${raw:-no output from chronyc}"
        fi
        log_message "WARNING" "Failed to collect chronyc clients data: $reason"
        CHRONYC_CLIENTS_HTML=$(printf 'Client data unavailable: %s\n' "$reason" | html_escape)
        CLIENTS_SUMMARY="(unavailable)"
        return 0
    fi

    local header all_rows rows total shown
    header=$(awk -v sep="$table_separator" '{ print } $0 ~ sep { exit }' <<<"$raw")
    all_rows=$(awk -v sep="$table_separator" 'after_sep && NF { print } $0 ~ sep { after_sep = 1 }' <<<"$raw")
    rows=$(LC_ALL=C sort -s -k2,2nr <<<"$all_rows" \
        | awk -v max="$CLIENTS_MAX_ROWS" 'NF && (max == 0 || NR <= max)')
    total=$(grep -c . <<<"$all_rows" || true)
    shown=$(grep -c . <<<"$rows" || true)

    if [[ "$CLIENTS_MASK_IP" != "no" ]]; then
        rows=$(mask_client_addresses <<<"$rows")
    fi

    local table="$header"
    [[ -n "$rows" ]] && table+=$'\n'"$rows"
    if (( shown < total )); then
        table+=$'\n'"... $(( total - shown )) more clients not shown (CLIENTS_MAX_ROWS=${CLIENTS_MAX_ROWS})"
    fi
    CHRONYC_CLIENTS_HTML=$(html_escape <<<"$table")

    local noun="clients"
    (( total == 1 )) && noun="client"
    if (( shown < total )); then
        CLIENTS_SUMMARY="top ${shown} of ${total} ${noun} by NTP packets"
    else
        CLIENTS_SUMMARY="${total} ${noun}"
    fi
    if [[ "$CLIENTS_MASK_IP" != "no" ]]; then
        CLIENTS_SUMMARY+=", IPs masked"
    fi

    log_message "INFO" "Collected ${total} chrony clients (${shown} displayed)"
}

extract_chronyc_values() {
    extract_val() {
        echo "$RAW_TRACKING" | awk "/$1/ {print \$($2)}" | grep -E '^[-+]?[0-9.]+$' || echo "U"
    }

    OFFSET=$(extract_val "Last offset" "NF-1")

    local systime_line
    systime_line=$(echo "$RAW_TRACKING" | grep "System time") || true
    if [[ -n "$systime_line" ]]; then
        local value
        value=$(echo "$systime_line" | awk '{print $4}')
        if [[ "$systime_line" == *"slow"* ]]; then
            SYSTIME="-$value"
        else
            SYSTIME="$value"
        fi
    else
        SYSTIME="U"
    fi

    FREQ=$(extract_val "Frequency" "NF-2")
    RESID_FREQ=$(extract_val "Residual freq" "NF-1")
    SKEW=$(extract_val "Skew" "NF-1")
    DELAY=$(extract_val "Root delay" "NF-1")
    DISPERSION=$(extract_val "Root dispersion" "NF-1")
    STRATUM=$(extract_val "Stratum" "3")
    RMS_OFFSET=$(extract_val "RMS offset" "NF-1")

    local CHRONYC_OPTS=""
    if [[ "$CHRONY_ALLOW_DNS_LOOKUP" == "no" ]]; then
        CHRONYC_OPTS="-n"
    fi

    RAW_STATS=$(LC_ALL=C sudo chronyc $CHRONYC_OPTS serverstats) || {
        log_message "ERROR" "Failed to collect chronyc serverstats"
        exit 1
    }
    get_stat() {
        echo "$RAW_STATS" | awk -F'[[:space:]]*:[[:space:]]*' "/$1/ {print \$2}" | grep -E '^[0-9]+$' || echo "U"
    }
    PKTS_RECV=$(get_stat "NTP packets received")
    PKTS_DROP=$(get_stat "NTP packets dropped")
    CMD_RECV=$(get_stat "Command packets received")
    CMD_DROP=$(get_stat "Command packets dropped")
    LOG_DROP=$(get_stat "Client log records dropped")
    NTS_KE_ACC=$(get_stat "NTS-KE connections accepted")
    NTS_KE_DROP=$(get_stat "NTS-KE connections dropped")
    AUTH_PKTS=$(get_stat "Authenticated NTP packets")
    INTERLEAVED=$(get_stat "Interleaved NTP packets")
    TS_HELD=$(get_stat "NTP timestamps held")
}

create_rrd_database() {
    if [ ! -f "$RRD_FILE" ]; then
        log_message "INFO" "Creating new RRD file: $RRD_FILE"
        LC_ALL=C rrdtool create "$RRD_FILE" --step 300 \
            DS:offset:GAUGE:600:U:U DS:frequency:GAUGE:600:U:U DS:resid_freq:GAUGE:600:U:U DS:skew:GAUGE:600:U:U \
            DS:delay:GAUGE:600:U:U DS:dispersion:GAUGE:600:U:U DS:stratum:GAUGE:600:0:16 \
            DS:systime:GAUGE:600:U:U \
            DS:pkts_recv:COUNTER:600:0:U DS:pkts_drop:COUNTER:600:0:U DS:cmd_recv:COUNTER:600:0:U \
            DS:cmd_drop:COUNTER:600:0:U DS:log_drop:COUNTER:600:0:U DS:nts_ke_acc:COUNTER:600:0:U \
            DS:nts_ke_drop:COUNTER:600:0:U DS:auth_pkts:COUNTER:600:0:U DS:interleaved:COUNTER:600:0:U \
            DS:ts_held:GAUGE:600:0:U \
            DS:rms_offset:GAUGE:600:U:U \
            RRA:AVERAGE:0.5:1:576 RRA:AVERAGE:0.5:6:672 RRA:AVERAGE:0.5:24:732 RRA:AVERAGE:0.5:288:730 \
            RRA:MAX:0.5:1:576 RRA:MAX:0.5:6:672 RRA:MAX:0.5:24:732 RRA:MAX:0.5:288:730 \
            RRA:MIN:0.5:1:576 RRA:MIN:0.5:6:672 RRA:MIN:0.5:24:732 RRA:MIN:0.5:288:730 || {
                log_message "ERROR" "Failed to create RRD database"
                exit 1
            }
    fi
}

migrate_rrd_database() {
    [ -f "$RRD_FILE" ] || return 0

    local rrd_info
    rrd_info=$(LC_ALL=C rrdtool info "$RRD_FILE" 2>/dev/null) || {
        log_message "ERROR" "Failed to read RRD info for migration check"
        return 1
    }

    local add_ds=()
    if ! grep -q 'ds\[rms_offset\]' <<<"$rrd_info"; then
        add_ds+=("DS:rms_offset:GAUGE:600:U:U")
    fi

    local del_ds=()
    if grep -q 'ds\[update_interval\]' <<<"$rrd_info"; then
        del_ds+=("DEL:update_interval")
    fi

    if [ "${#add_ds[@]}" -gt 0 ]; then
        log_message "INFO" "Migrating RRD: adding data sources -> ${add_ds[*]}"
        LC_ALL=C rrdtool tune "$RRD_FILE" "${add_ds[@]}" || {
            log_message "ERROR" "Failed to add data sources to RRD (rrdtool tune)"
            exit 1
        }
    fi

    if [ "${#del_ds[@]}" -gt 0 ]; then
        log_message "INFO" "Migrating RRD: removing data sources -> ${del_ds[*]}"
        LC_ALL=C rrdtool tune "$RRD_FILE" "${del_ds[@]}" || {
            log_message "ERROR" "Failed to remove data sources from RRD (rrdtool tune)"
            exit 1
        }
    fi
}

update_rrd_database() {
    log_message "INFO" "Updating RRD database..."
    UPDATE_STRING="N:$OFFSET:$FREQ:$RESID_FREQ:$SKEW:$DELAY:$DISPERSION:$STRATUM:$SYSTIME:$PKTS_RECV:$PKTS_DROP:$CMD_RECV:$CMD_DROP:$LOG_DROP:$NTS_KE_ACC:$NTS_KE_DROP:$AUTH_PKTS:$INTERLEAVED:$TS_HELD:$RMS_OFFSET"
    LC_ALL=C rrdtool update "$RRD_FILE" "$UPDATE_STRING" || {
        log_message "ERROR" "Failed to update RRD database"
        exit 1
    }
}

graph_chrony_serverstats() {
    local pt="$1"
    GA=(
        --title "Chrony Server Statistics - $pt"
        --vertical-label "Packets/second"
        --lower-limit 0 --rigid --units-exponent 0
        "DEF:pkts_recv_raw=$RRD_FILE:pkts_recv:AVERAGE"
        "DEF:pkts_drop_raw=$RRD_FILE:pkts_drop:AVERAGE"
        "DEF:cmd_recv_raw=$RRD_FILE:cmd_recv:AVERAGE"
        "DEF:cmd_drop_raw=$RRD_FILE:cmd_drop:AVERAGE"
        "DEF:log_drop_raw=$RRD_FILE:log_drop:AVERAGE"
        "DEF:nts_ke_acc_raw=$RRD_FILE:nts_ke_acc:AVERAGE"
        "DEF:nts_ke_drop_raw=$RRD_FILE:nts_ke_drop:AVERAGE"
        "DEF:auth_pkts_raw=$RRD_FILE:auth_pkts:AVERAGE"
        "CDEF:pkts_recv=pkts_recv_raw,$SERVER_STATS_UPPER_LIMIT,GT,UNKN,pkts_recv_raw,IF"
        "CDEF:pkts_drop=pkts_drop_raw,$SERVER_STATS_UPPER_LIMIT,GT,UNKN,pkts_drop_raw,IF"
        "CDEF:cmd_recv=cmd_recv_raw,$SERVER_STATS_UPPER_LIMIT,GT,UNKN,cmd_recv_raw,IF"
        "CDEF:cmd_drop=cmd_drop_raw,$SERVER_STATS_UPPER_LIMIT,GT,UNKN,cmd_drop_raw,IF"
        "CDEF:log_drop=log_drop_raw,$SERVER_STATS_UPPER_LIMIT,GT,UNKN,log_drop_raw,IF"
        "CDEF:nts_ke_acc=nts_ke_acc_raw,$SERVER_STATS_UPPER_LIMIT,GT,UNKN,nts_ke_acc_raw,IF"
        "CDEF:nts_ke_drop=nts_ke_drop_raw,$SERVER_STATS_UPPER_LIMIT,GT,UNKN,nts_ke_drop_raw,IF"
        "CDEF:auth_pkts=auth_pkts_raw,$SERVER_STATS_UPPER_LIMIT,GT,UNKN,auth_pkts_raw,IF"
        "COMMENT: \l"
        "AREA:pkts_recv#C4FFC4:Packets received            "
        "LINE1:pkts_recv#00E000:"
        "GPRINT:pkts_recv:LAST:Cur\: %6.2lf%s"
        "GPRINT:pkts_recv:MIN:Min\: %6.2lf%s"
        "GPRINT:pkts_recv:AVERAGE:Avg\: %6.2lf%s"
        "GPRINT:pkts_recv:MAX:Max\: %6.2lf%s\l"
        "LINE1:pkts_drop#FF8C00:Packets dropped             "
        "GPRINT:pkts_drop:LAST:Cur\: %6.2lf%s"
        "GPRINT:pkts_drop:MIN:Min\: %6.2lf%s"
        "GPRINT:pkts_drop:AVERAGE:Avg\: %6.2lf%s"
        "GPRINT:pkts_drop:MAX:Max\: %6.2lf%s\l"
        "LINE1:cmd_recv#4169E1:Command packets received    "
        "GPRINT:cmd_recv:LAST:Cur\: %6.2lf%s"
        "GPRINT:cmd_recv:MIN:Min\: %6.2lf%s"
        "GPRINT:cmd_recv:AVERAGE:Avg\: %6.2lf%s"
        "GPRINT:cmd_recv:MAX:Max\: %6.2lf%s\l"
        "LINE1:cmd_drop#FFD700:Command packets dropped     "
        "GPRINT:cmd_drop:LAST:Cur\: %6.2lf%s"
        "GPRINT:cmd_drop:MIN:Min\: %6.2lf%s"
        "GPRINT:cmd_drop:AVERAGE:Avg\: %6.2lf%s"
        "GPRINT:cmd_drop:MAX:Max\: %6.2lf%s\l"
        "LINE1:log_drop#9400D3:Client log records dropped  "
        "GPRINT:log_drop:LAST:Cur\: %6.2lf%s"
        "GPRINT:log_drop:MIN:Min\: %6.2lf%s"
        "GPRINT:log_drop:AVERAGE:Avg\: %6.2lf%s"
        "GPRINT:log_drop:MAX:Max\: %6.2lf%s\l"
        "LINE1:nts_ke_acc#8A2BE2:NTS-KE connections accepted "
        "GPRINT:nts_ke_acc:LAST:Cur\: %6.2lf%s"
        "GPRINT:nts_ke_acc:MIN:Min\: %6.2lf%s"
        "GPRINT:nts_ke_acc:AVERAGE:Avg\: %6.2lf%s"
        "GPRINT:nts_ke_acc:MAX:Max\: %6.2lf%s\l"
        "LINE1:nts_ke_drop#9370DB:NTS-KE connections dropped  "
        "GPRINT:nts_ke_drop:LAST:Cur\: %6.2lf%s"
        "GPRINT:nts_ke_drop:MIN:Min\: %6.2lf%s"
        "GPRINT:nts_ke_drop:AVERAGE:Avg\: %6.2lf%s"
        "GPRINT:nts_ke_drop:MAX:Max\: %6.2lf%s\l"
        "LINE1:auth_pkts#FF0000:Authenticated NTP packets   "
        "GPRINT:auth_pkts:LAST:Cur\: %6.2lf%s"
        "GPRINT:auth_pkts:MIN:Min\: %6.2lf%s"
        "GPRINT:auth_pkts:AVERAGE:Avg\: %6.2lf%s"
        "GPRINT:auth_pkts:MAX:Max\: %6.2lf%s\l"
    )
}

graph_chrony_tracking() {
    local pt="$1"
    GA=(
        --title "Chrony Dispersion + Stratum - $pt"
        --vertical-label "seconds"
        --right-axis "1000:0" --right-axis-label "Stratum"
        "DEF:stratum=$RRD_FILE:stratum:AVERAGE"
        "DEF:dispersion=$RRD_FILE:dispersion:AVERAGE"
        "CDEF:disp_scaled=dispersion,1,*"
        "CDEF:stratum_scaled=stratum,0.001,*"
        "COMMENT: \l"
        "LINE1:stratum_scaled#00ff00:Stratum            (right axis)               "
        "GPRINT:stratum:LAST:  Cur\: %6.2lf%s"
        "GPRINT:stratum:MIN:Min\: %6.2lf%s"
        "GPRINT:stratum:AVERAGE:Avg\: %6.2lf%s"
        "GPRINT:stratum:MAX:Max\: %6.2lf%s\l"
        "LINE1:disp_scaled#9400D3:Root dispersion    [Root dispersion]          "
        "GPRINT:disp_scaled:LAST:  Cur\: %6.2lf%s"
        "GPRINT:disp_scaled:MIN:Min\: %6.2lf%s"
        "GPRINT:disp_scaled:AVERAGE:Avg\: %6.2lf%s"
        "GPRINT:disp_scaled:MAX:Max\: %6.2lf%s\l"
    )
}

graph_chrony_offset() {
    local pt="$1"
    GA=(
        --title "Chrony System Time Offset - $pt"
        --vertical-label "seconds"
        "DEF:offset=$RRD_FILE:offset:AVERAGE"
        "DEF:systime=$RRD_FILE:systime:AVERAGE"
        "DEF:rms=$RRD_FILE:rms_offset:AVERAGE"
        "CDEF:systime_scaled=systime,1,*"
        "CDEF:offset_ms=offset,1,*"
        "CDEF:rms_scaled=rms,1,*"
        "LINE2:offset_ms#00ff00:Actual Offset from NTP Source [Last Offset] "
        "GPRINT:offset_ms:LAST:  Cur\: %7.2lf%s"
        "GPRINT:offset_ms:MIN:Min\: %7.2lf%s"
        "GPRINT:offset_ms:AVERAGE:Avg\: %7.2lf%s"
        "GPRINT:offset_ms:MAX:Max\: %7.2lf%s\l"
        "LINE1:systime_scaled#4169E1:System Clock Adjustment       [System Time] "
        "GPRINT:systime_scaled:LAST:  Cur\: %7.2lf%s"
        "GPRINT:systime_scaled:MIN:Min\: %7.2lf%s"
        "GPRINT:systime_scaled:AVERAGE:Avg\: %7.2lf%s"
        "GPRINT:systime_scaled:MAX:Max\: %7.2lf%s\l"
        "LINE1:rms_scaled#FF8C00:Long-term Average Offset      [RMS offset]  "
        "GPRINT:rms_scaled:LAST:  Cur\: %7.2lf%s"
        "GPRINT:rms_scaled:MIN:Min\: %7.2lf%s"
        "GPRINT:rms_scaled:AVERAGE:Avg\: %7.2lf%s"
        "GPRINT:rms_scaled:MAX:Max\: %7.2lf%s\l"
    )
}

graph_chrony_delay() {
    local pt="$1"
    GA=(
        --title "Chrony Root Delay - $pt"
        --vertical-label "seconds"
        "DEF:delay=$RRD_FILE:delay:AVERAGE"
        "CDEF:delay_ms=delay,1,*"
        "LINE2:delay_ms#00ff00:Network Delay to Root Source   [Root Delay]  "
        "GPRINT:delay_ms:LAST:Cur\: %7.2lf%s"
        "GPRINT:delay_ms:MIN:Min\: %7.2lf%s"
        "GPRINT:delay_ms:AVERAGE:Avg\: %7.2lf%s"
        "GPRINT:delay_ms:MAX:Max\: %7.2lf%s\l"
    )
}

graph_chrony_frequency() {
    local pt="$1"
    GA=(
        --title "Chrony Clock Frequency Error - $pt"
        --vertical-label "ppm"
        "DEF:freq=$RRD_FILE:frequency:AVERAGE"
        "DEF:resid_freq=$RRD_FILE:resid_freq:AVERAGE"
        "CDEF:resfreq_scaled=resid_freq,100,*"
        "CDEF:freq_scaled=freq,1,*"
        "LINE2:freq_scaled#00ff00:Natural Clock Drift      [Frequency]         "
        "GPRINT:freq_scaled:LAST:Cur\: %7.2lf%s"
        "GPRINT:freq_scaled:MIN:Min\: %7.2lf%s"
        "GPRINT:freq_scaled:AVERAGE:Avg\: %7.2lf%s"
        "GPRINT:freq_scaled:MAX:Max\: %7.2lf%s\n"
        "LINE1:resfreq_scaled#4169E1:Residual Drift (x100)    [Residual freq]     "
        "GPRINT:resfreq_scaled:LAST:Cur\: %7.2lf%s"
        "GPRINT:resfreq_scaled:MIN:Min\: %7.2lf%s"
        "GPRINT:resfreq_scaled:AVERAGE:Avg\: %7.2lf%s"
        "GPRINT:resfreq_scaled:MAX:Max\: %7.2lf%s\l"
    )
}

graph_chrony_drift() {
    local pt="$1"
    GA=(
        --title "Chrony Drift Margin Error - $pt"
        --vertical-label "ppm"
        --units-exponent 0
        "DEF:skew_raw=$RRD_FILE:skew:AVERAGE"
        "CDEF:skew_scaled=skew_raw,100,*"
        "COMMENT: \l"
        "LINE1:skew_scaled#00ff00:Estimate Drift Error Margin (x100)  [Skew]   "
        "GPRINT:skew_scaled:LAST:Cur\: %7.2lf"
        "GPRINT:skew_scaled:MIN:Min\: %7.2lf"
        "GPRINT:skew_scaled:AVERAGE:Avg\: %7.2lf"
        "GPRINT:skew_scaled:MAX:Max\: %7.2lf\l"
    )
}

needs_regen() {
    local stamp_file="$1"
    local threshold_seconds="$2"
    [[ ! -f "$stamp_file" ]] && return 0
    local elapsed=$(( $(date +%s) - $(date -r "$stamp_file" +%s) ))
    [[ "$elapsed" -ge "$threshold_seconds" ]]
}

generate_graphs() {
    log_message "INFO" "Generating graphs..."

    declare -A time_periods=(
        ["day"]="end-1d"
        ["week"]="end-1w"
        ["month"]="end-1m"
        ["year"]="end-1y"
    )

    declare -A period_titles=(
        ["day"]="by day"
        ["week"]="by week"
        ["month"]="by month"
        ["year"]="by year"
    )

    declare -A period_stamps=(
        ["day"]="${GRAPH_REGEN_DAY:+$RRD_DIR/.last_graph_day}"
        ["week"]="$RRD_DIR/.last_graph_week"
        ["month"]="$RRD_DIR/.last_graph_month"
        ["year"]="$RRD_DIR/.last_graph_year"
    )

    declare -A period_thresholds=(
        ["day"]="${GRAPH_REGEN_DAY:-0}"
        ["week"]="$GRAPH_REGEN_WEEK"
        ["month"]="$GRAPH_REGEN_MONTH"
        ["year"]="$GRAPH_REGEN_YEAR"
    )

    local periods=("day" "week" "month" "year")
    local graph_names=(
        "chrony_serverstats"
        "chrony_offset"
        "chrony_tracking"
        "chrony_delay"
        "chrony_frequency"
        "chrony_drift"
    )

    local period graph output_file stamp
    local GA=()

    for period in "${periods[@]}"; do
        stamp="${period_stamps[$period]}"
        if [[ -n "$stamp" ]] && ! needs_regen "$stamp" "${period_thresholds[$period]}"; then
            log_message "INFO" "Skipping $period graphs (not due for another refresh)"
            continue
        fi

        log_message "INFO" "Generating $period graphs..."
        for graph in "${graph_names[@]}"; do
            GA=()
            "graph_${graph}" "${period_titles[$period]}"
            output_file="$OUTPUT_DIR/img/${graph}_${period}.png"

            LC_ALL=C rrdtool graph "$output_file" \
                --width "$WIDTH" --height "$HEIGHT" \
                --start "${time_periods[$period]}" --end now-180s \
                "${GA[@]}" >/dev/null || {
                    log_message "ERROR" "Failed to generate graph: ${graph}_${period}"
                    exit 1
                }
        done

        [[ -n "$stamp" ]] && touch "$stamp"
    done
}

generate_html() {
    log_message "INFO" "Generating HTML report..."
    local GENERATED_TIMESTAMP
    GENERATED_TIMESTAMP=$(date)

    local CHRONYC_DISPLAY_OPTS=""
    if [[ "$CHRONY_ALLOW_DNS_LOOKUP" == "no" ]]; then
        CHRONYC_DISPLAY_OPTS=" -n"
    fi

    local AUTO_REFRESH_META=""
    if [[ "$AUTO_REFRESH_SECONDS" -gt 0 ]]; then
        AUTO_REFRESH_META="    <meta http-equiv=\"refresh\" content=\"$AUTO_REFRESH_SECONDS\">"
    fi

    cat >"$OUTPUT_DIR/$HTML_FILENAME" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
$AUTO_REFRESH_META
    <title>${PAGE_TITLE} - Server Status</title>
    <style>
        :root {
            --primary-text: #212529;
            --secondary-text: #6c757d;
            --background-color: #f8f9fa;
            --content-background: #ffffff;
            --border-color: #787879;
            --code-background: #e1e1e1;
            --code-text: #000000;
            --container-max: 1400px;
            --font-size-base: 16px;
        }
$CSS_CUSTOM_ROOT
        body {
            font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
            margin: 0;
            padding: 20px;
            background-color: var(--background-color);
            color: var(--primary-text);
            line-height: 1.6;
            font-size: var(--font-size-base);
        }
        .container {
            max-width: var(--container-max);
            margin: 0 auto;
            background-color: var(--content-background);
            padding: 20px 20px;
            border-radius: 8px;
            box-shadow: 0 4px 8px rgba(0,0,0,0.05);
        }
        section {
            margin-bottom: 40px;
        }
        h2 {
            font-size: 1.8em;
            color: var(--primary-text);
            border-bottom: 1px solid var(--border-color);
            padding-bottom: 10px;
            margin-top: 0;
            margin-bottom: 20px;
        }
        h2 a {
            font-size: 0.8em;
            font-weight: normal;
            vertical-align: middle;
            margin-left: 10px;
        }
        h3 {
            font-size: 1.3em;
            color: var(--primary-text);
            margin-top: 25px;
        }
        @media (max-width: 767px) {
            #vnstat-graphs table,
            #vnstat-graphs tbody,
            #vnstat-graphs tr,
            #vnstat-graphs td {
                display: block;
                width: 100%;
            }

            #vnstat-graphs td {
                padding-left: 0;
                padding-right: 0;
                text-align: center;
            }
        }
        .graph-grid {
            display: grid;
            grid-template-columns: 1fr;
            gap: 10px;
            text-align: center;
        }
        @media (min-width: 768px) {
            .graph-grid {
                grid-template-columns: repeat(2, 1fr);
            }
        }
        figure {
            margin: 0;
            padding: 0;
        }
        img {
            max-width: 100%;
            height: auto;
            border: 1px solid var(--border-color);
            border-radius: 4px;
            box-shadow: 0 2px 4px rgba(0,0,0,0.05);
            cursor: zoom-in;
        }
        .lightbox-overlay {
            position: fixed;
            inset: 0;
            background: rgba(0, 0, 0, 0.85);
            display: none;
            align-items: center;
            justify-content: center;
            z-index: 9999;
            cursor: zoom-out;
        }
        .lightbox-overlay.open {
            display: flex;
        }
        .lightbox-img {
            width: 96vw;
            height: 94vh;
            object-fit: contain;
            border: 0;
            cursor: zoom-out;
        }
        pre {
            background-color: var(--code-background);
            color: var(--code-text);
            padding: 10px;
            border: 1px solid #c3bebe;
            border-radius: 4px;
            overflow-x: auto;
            white-space: pre-wrap;
            word-wrap: break-word;
            font-size: 0.8em;
        }
        details {
            margin-top: 25px;
        }
        summary {
            cursor: pointer;
        }
        summary h3 {
            display: inline;
        }
        .summary-note {
            font-size: 0.75em;
            font-weight: normal;
            color: var(--secondary-text);
        }
        footer {
            text-align: center;
            margin-top: 40px;
            padding-top: 20px;
            border-top: 1px solid var(--border-color);
            font-size: 0.9em;
            color: var(--secondary-text);
        }

        .tabs {
            display: flex;
            border-bottom: 1px solid var(--border-color);
            margin-bottom: 20px;
        }
        .tab {
            padding: 10px 20px;
            cursor: pointer;
            background-color: var(--background-color);
            border: 1px solid var(--border-color);
            border-bottom: none;
            margin-right: 2px;
            transition: background-color 0.3s;
        }
        .tab:hover {
            background-color: #e9ecef;
        }
        .tab.active {
            background-color: var(--content-background);
            border-bottom: 1px solid var(--content-background);
            margin-bottom: -1px;
        }
        .tab-content {
            display: none;
        }
        .tab-content.active {
            display: block;
        }
    </style>
</head>
<body>
    <div class="container">
        <main>
            <section id="chrony-graphs">
                <h2>Chrony Graphs <a target="_blank" href="https://chrony-project.org/doc/latest/chronyc.html#:~:text=System%20clock-,tracking,-The%20tracking%20command">[Data Legend]</a></h2>

EOF

    {
        local _first=1 _p _cls _g
        printf '                <div class="tabs">\n'
        for _p in day week month year; do
            _cls="tab"; [ "$_first" -eq 1 ] && _cls="tab active"; _first=0
            printf '                    <div class="%s" onclick="showTab('\''%s'\'')">%s</div>\n' \
                "$_cls" "$_p" "${_p^}"
        done
        printf '                </div>\n'

        _first=1
        for _p in day week month year; do
            _cls="tab-content"; [ "$_first" -eq 1 ] && _cls="tab-content active"; _first=0
            printf '                <div id="%s-content" class="%s">\n' "$_p" "$_cls"
            printf '                    <div class="graph-grid">\n'
            for _g in serverstats offset tracking delay frequency drift; do
                printf '                        <figure>\n'
                printf '                            <img src="img/chrony_%s_%s.png" alt="Chrony %s graph - %s">\n' \
                    "$_g" "$_p" "$_g" "$_p"
                printf '                        </figure>\n'
            done
            printf '                    </div>\n'
            printf '                </div>\n'
        done
    } >>"$OUTPUT_DIR/$HTML_FILENAME"

    cat >>"$OUTPUT_DIR/$HTML_FILENAME" <<EOF
            </section>
EOF

    if [[ "$ENABLE_NETWORK_STATS" == "yes" ]]; then
        cat >>"$OUTPUT_DIR/$HTML_FILENAME" <<EOF

            <section id="vnstat-graphs">
                <h2>vnStati Graphs</h2>
                <table border="0" style="margin-left: auto; margin-right: auto;">
                    <tbody>
                        <tr>
                            <td valign="top" style="padding: 0 10px;">
                                <img src="img/vnstat_s.png" alt="vnStat summary"><br>
                                <img src="img/vnstat_d.png" alt="vnStat daily" style="margin-top: 4px;"><br>
                                <img src="img/vnstat_t.png" alt="vnStat top 10" style="margin-top: 4px;"><br>
                            </td>
                            <td valign="top" style="padding: 0 10px;">
                                <img src="img/vnstat_h.png" alt="vnStat hourly"><br>
                                <img src="img/vnstat_m.png" alt="vnStat monthly" style="margin-top: 4px;"><br>
                                <img src="img/vnstat_y.png" alt="vnStat yearly" style="margin-top: 4px;"><br>
                            </td>
                        </tr>
                    </tbody>
                </table>
            </section>
EOF
    fi

    cat >>"$OUTPUT_DIR/$HTML_FILENAME" <<EOF

            <section id="chrony-stats">
                <h2>Chrony - NTP Statistics</h2>

                <h3>Command: <code>chronyc${CHRONYC_DISPLAY_OPTS} sources -v</code></h3>
                <pre><code>${CHRONYC_SOURCES}</code></pre>

                <h3>Command: <code>chronyc${CHRONYC_DISPLAY_OPTS} selectdata -v</code></h3>
                <pre><code>${CHRONYC_SELECTDATA}</code></pre>

                <h3>Command: <code>chronyc${CHRONYC_DISPLAY_OPTS} sourcestats -v</code></h3>
                <pre><code>${CHRONYC_SOURCESTATS}</code></pre>

                <h3>Command: <code>chronyc${CHRONYC_DISPLAY_OPTS} tracking</code></h3>
                <pre><code>${CHRONYC_TRACKING_HTML}</code></pre>
EOF

    if [[ "$ENABLE_CLIENTS_STATS" == "yes" ]]; then
        cat >>"$OUTPUT_DIR/$HTML_FILENAME" <<EOF

                <details>
                    <summary><h3>Command: <code>chronyc -n clients</code> <span class="summary-note">${CLIENTS_SUMMARY}</span></h3></summary>
                    <pre><code>${CHRONYC_CLIENTS_HTML}</code></pre>
                </details>
EOF
    fi

    cat >>"$OUTPUT_DIR/$HTML_FILENAME" <<EOF
            </section>
        </main>

        <footer>
            <p>Page generated on: ${GENERATED_TIMESTAMP} &nbsp;·&nbsp; v${VERSION}</p>
EOF
    if [[ "$GITHUB_REPO_LINK_SHOW" == "yes" ]]; then
        cat >>"$OUTPUT_DIR/$HTML_FILENAME" <<EOF
            <p>Made with ❤️ by TheHuman00 | <a href="https://github.com/TheHuman00/chrony-stats" target="_blank">View on GitHub</a></p>
EOF
    fi
    cat >>"$OUTPUT_DIR/$HTML_FILENAME" <<EOF
        </footer>
    </div>

    <div id="lightbox" class="lightbox-overlay" aria-hidden="true" role="dialog">
        <img id="lightbox-img" class="lightbox-img" alt="Expanded graph">
    </div>

    <script>
        function showTab(period) {
            const contents = document.querySelectorAll('.tab-content');
            contents.forEach(content => content.classList.remove('active'));
            const tabs = document.querySelectorAll('.tab');
            tabs.forEach(tab => tab.classList.remove('active'));
            document.getElementById(period + '-content').classList.add('active');
            const evt = event || window.event; // works with inline onclick
            if (evt && evt.target) {
                evt.target.classList.add('active');
            }
        }

        (function enableImageLightbox() {
            const overlay = document.getElementById('lightbox');
            const overlayImg = document.getElementById('lightbox-img');
            if (!overlay || !overlayImg) return;

            const open = (src, alt) => {
                overlayImg.src = src;
                overlayImg.alt = alt || 'Expanded image';
                overlay.classList.add('open');
                overlay.setAttribute('aria-hidden', 'false');
                // Prevent background scroll
                document.body.style.overflow = 'hidden';
            };
            const close = () => {
                overlay.classList.remove('open');
                overlay.setAttribute('aria-hidden', 'true');
                overlayImg.src = '';
                document.body.style.overflow = '';
            };

            document.querySelectorAll('.container img').forEach(img => {
                img.addEventListener('click', () => open(img.src, img.alt));
            });
            overlay.addEventListener('click', close);
            overlayImg.addEventListener('click', close);
            document.addEventListener('keydown', (e) => {
                if (e.key === 'Escape' && overlay.classList.contains('open')) close();
            });
        })();
    </script>
</body>
</html>
EOF
}

main() {
    log_message "INFO" "Starting chrony-network-stats script v${VERSION}..."
    if [[ -f "$CONFIG_FILE" ]]; then
        log_message "INFO" "Loaded configuration from: $CONFIG_FILE"
    else
        log_message "INFO" "No configuration file found, using built-in defaults"
    fi
    validate_numeric "$WIDTH" "WIDTH"
    validate_numeric "$HEIGHT" "HEIGHT"
    validate_numeric "$TIMEOUT_SECONDS" "TIMEOUT_SECONDS"
    validate_numeric "$SERVER_STATS_UPPER_LIMIT" "SERVER_STATS_UPPER_LIMIT"
    validate_numeric "$AUTO_REFRESH_SECONDS" "AUTO_REFRESH_SECONDS"
    [[ -n "$GRAPH_REGEN_DAY" ]] && validate_numeric "$GRAPH_REGEN_DAY" "GRAPH_REGEN_DAY"
    validate_numeric "$GRAPH_REGEN_WEEK" "GRAPH_REGEN_WEEK"
    validate_numeric "$GRAPH_REGEN_MONTH" "GRAPH_REGEN_MONTH"
    validate_numeric "$GRAPH_REGEN_YEAR" "GRAPH_REGEN_YEAR"
    validate_numeric "$GRAPH_REGEN_NETWORK" "GRAPH_REGEN_NETWORK"
    validate_numeric "$CLIENTS_MAX_ROWS" "CLIENTS_MAX_ROWS"
    configure_display_preset
    check_commands
    setup_directories
    generate_vnstat_images
    collect_chrony_data
    collect_chrony_clients
    extract_chronyc_values
    create_rrd_database
    migrate_rrd_database
    update_rrd_database
    generate_graphs
    generate_html
    log_message "INFO" "HTML page and graphs generated in: $OUTPUT_DIR/$HTML_FILENAME"
    echo "✅ Successfully generated report"
}

main
