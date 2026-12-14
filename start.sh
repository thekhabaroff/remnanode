#!/bin/bash
SCRIPT_VERSION="1.0.6"
DIR_REMNANODE="/usr/local/remnanode/"
LANG_FILE="${DIR_REMNANODE}selected_language"
SOURCE_STAMP_FILE="${DIR_REMNANODE}source"
SOURCE_STAMP="$SCRIPT_VERSION"
INSTALL_STATE_DIR="${DIR_REMNANODE}uninstall-state"

LOCAL_SRC_DIR=""
if [ -n "${BASH_SOURCE[0]}" ]; then
    _self_dir="$(cd -- "$(dirname -- "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")")" 2>/dev/null && pwd)"
    [ -d "${_self_dir}/src" ] && LOCAL_SRC_DIR="${_self_dir}/src"
    unset _self_dir
fi

COLOR_RESET="\033[0m"
COLOR_GREEN="\033[1;32m"
COLOR_YELLOW="\033[1;33m"
COLOR_RED="\033[1;31m"
COLOR_GRAY='\033[0;90m'

CURL_IP_FLAGS=""
WGET_IP_FLAGS=""
detect_broken_ipv6() {
    command -v curl >/dev/null 2>&1 || return 0
    if curl -6 -s --connect-timeout 5 --max-time 8 -o /dev/null https://api64.ipify.org 2>/dev/null; then
        return 0
    fi
    CURL_IP_FLAGS="-4"
    WGET_IP_FLAGS="-4"
}

# Validate downloaded file content
validate_downloaded_file() {
    local file="$1"
    local file_type="$2"

    if [ ! -s "$file" ]; then
        return 1
    fi

    # Our own sources start with the bash shebang, and an HTML error page never
    # does. Decide on that first: the heuristics below grep for strings this
    # script itself contains ("404"/"Not Found", "Terms of Service"/"scraping"),
    # so running them over a genuine start.sh rejected every copy.
    if [[ "$file_type" == "script" ]] || [[ "$file_type" == "lang" ]] || [[ "$file_type" == "module" ]]; then
        if ! head -1 "$file" | grep -q "^#!/bin/bash"; then
            return 1
        fi
        if [ "$file_type" = "lang" ] && ! grep -q "declare -gA LANG" "$file"; then
            return 1
        fi
        return 0
    fi

    # Check for HTTP error responses or rate limit errors
    if grep -q "429" "$file" && grep -q "Too Many Requests" "$file"; then
        return 1
    fi

    if grep -q "404" "$file" && grep -q "Not Found" "$file"; then
        return 1
    fi

    # Check for Terms of Service warnings (GitHub scraping warning)
    if grep -q "Terms of Service" "$file" && grep -q "scraping" "$file"; then
        return 1
    fi

    return 0
}

download_script_file() {
    local url="$1"
    local dest_file="$2"

    rm -f "$dest_file"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL $CURL_IP_FLAGS --connect-timeout 10 --speed-limit 1024 --speed-time 60 -o "$dest_file" "$url" 2>/dev/null || return 1
    elif command -v wget >/dev/null 2>&1; then
        wget $WGET_IP_FLAGS -q --timeout=60 --tries=1 -O "$dest_file" "$url" 2>/dev/null || return 1
    else
        return 1
    fi

    [ -s "$dest_file" ]
}

# Download an executable script so that no single mirror can tamper with
# it: the file is kept only when two independent sources (the direct one
# and/or the GitHub proxies) served byte-identical copies. With fewer
# than two agreeing sources the answer is "no file": running an
# unverified script as root is not an option.
download_script_verified() {
    local url="$1" dest_file="$2" shebang="$3"
    local check_file="${dest_file}.check"
    local prefixes=( "" "https://gh-proxy.com/" "https://ghfast.top/" "https://ghproxy.net/" )
    local prefix sum first_sum="" agreed=0

    rm -f "$dest_file" "$check_file"
    for prefix in "${prefixes[@]}"; do
        rm -f "$check_file"
        if download_script_file "${prefix}${url}" "$check_file" \
            && head -1 "$check_file" | grep -q "^#!${shebang}"; then
            sum=$(sha256sum "$check_file" 2>/dev/null | cut -d' ' -f1)
            if [ -z "$first_sum" ]; then
                first_sum="$sum"
                agreed=1
            elif [ "$sum" = "$first_sum" ]; then
                agreed=$((agreed + 1))
            fi
            [ "$agreed" -ge 2 ] && break
        fi
    done

    if [ "$agreed" -ge 2 ]; then
        mv -f "$check_file" "$dest_file"
        return 0
    fi
    rm -f "$check_file"
    return 1
}

configure_docker_registry_mirrors() {
    local daemon_json="/etc/docker/daemon.json"
    local mirrors='["https://mirror.gcr.io/", "https://dockerhub.timeweb.cloud"]'

    mkdir -p /etc/docker

    if [ ! -s "$daemon_json" ]; then
        host_state_capture "docker-daemon" "$daemon_json"
        (umask 077; printf '{\n  "log-driver": "local",\n  "registry-mirrors": %s\n}\n' "$mirrors" > "$daemon_json")
    elif jq -e 'has("registry-mirrors")' "$daemon_json" >/dev/null 2>&1; then
        return 0
    elif jq empty "$daemon_json" 2>/dev/null; then
        host_state_capture "docker-daemon" "$daemon_json"
        (umask 077; jq --argjson m "$mirrors" '.["registry-mirrors"] = $m |
            if has("log-driver") then . else .["log-driver"] = "local" end' \
            "$daemon_json" > "${daemon_json}.tmp" 2>/dev/null) \
            && mv "${daemon_json}.tmp" "$daemon_json" \
            || {
                rm -f "${daemon_json}.tmp"
                echo -e "${COLOR_YELLOW}${LANG[DOCKER_MIRRORS_SKIP]}${COLOR_RESET}" >&2
                return 0
            }
    else
        echo -e "${COLOR_YELLOW}${LANG[DOCKER_MIRRORS_SKIP]}${COLOR_RESET}" >&2
        return 0
    fi

    host_state_mark_after "docker-daemon" "$daemon_json"
    echo -e "${COLOR_GREEN}${LANG[DOCKER_MIRRORS_APPLIED]}${COLOR_RESET}"
    systemctl restart docker >/dev/null 2>&1
}

host_state_capture() {
    local name="$1" path="$2" base="${INSTALL_STATE_DIR}/files"
    [ -f "$base/${name}.before-state" ] && return 0

    (umask 077; mkdir -p "$base") || return 1
    chmod 700 "$INSTALL_STATE_DIR" "$base" || return 1
    if [ -e "$path" ]; then
        cp -a -- "$path" "$base/${name}.before" || return 1
        printf 'present\n' > "$base/${name}.before-state"
    else
        printf 'absent\n' > "$base/${name}.before-state"
    fi
}

host_state_mark_after() {
    local name="$1" path="$2" base="${INSTALL_STATE_DIR}/files"
    (umask 077; mkdir -p "$base") || return 1
    chmod 700 "$INSTALL_STATE_DIR" "$base" || return 1
    rm -f -- "$base/${name}.after" "$base/${name}.after-state"
    if [ -e "$path" ]; then
        cp -a -- "$path" "$base/${name}.after" || return 1
        printf 'present\n' > "$base/${name}.after-state"
    else
        printf 'absent\n' > "$base/${name}.after-state"
    fi
}

host_state_restore() {
    local name="$1" path="$2" base="${INSTALL_STATE_DIR}/files"
    local before_state after_state
    [ -f "$base/${name}.before-state" ] || return 0
    [ -f "$base/${name}.after-state" ] || return 0
    before_state=$(cat "$base/${name}.before-state")
    after_state=$(cat "$base/${name}.after-state")

    if [ "$after_state" = present ]; then
        if [ ! -f "$path" ] || ! cmp -s -- "$path" "$base/${name}.after"; then
            echo -e "${COLOR_YELLOW}${LANG[NODE_REMOVE_HOST_FILE_CHANGED]}${COLOR_RESET}" "$path" >&2
            return 1
        fi
    elif [ -e "$path" ]; then
        echo -e "${COLOR_YELLOW}${LANG[NODE_REMOVE_HOST_FILE_CHANGED]}${COLOR_RESET}" "$path" >&2
        return 1
    fi

    if [ "$before_state" = present ]; then
        mkdir -p "$(dirname -- "$path")" || return 1
        cp -a -- "$base/${name}.before" "$path"
    else
        rm -f -- "$path"
    fi
}

ufw_rule_exists() {
    local port="$1" source="$2"
    ufw status 2>/dev/null | awk -v port="$port" -v source="$source" \
        '$1 == port && $2 == "ALLOW" && $3 == source { found=1 } END { exit !found }'
}

capture_host_install_state() {
    local state_file="${INSTALL_STATE_DIR}/baseline-ready"
    local spec name path
    [ -f "$state_file" ] && return 0
    [ -f "${DIR_REMNANODE}install_packages" ] && return 0

    (umask 077; mkdir -p "$INSTALL_STATE_DIR") || return 1
    chmod 700 "$INSTALL_STATE_DIR" || return 1
    for spec in \
        'apt-lock|/etc/apt/apt.conf.d/99remnawave-lock-wait' \
        'docker-daemon|/etc/docker/daemon.json' \
        'sysctl-bbr|/etc/sysctl.d/99-remnanode-bbr.conf' \
        'sysctl-conf|/etc/sysctl.conf' \
        'unattended|/etc/apt/apt.conf.d/50unattended-upgrades' \
        'auto-upgrades|/etc/apt/apt.conf.d/20auto-upgrades'; do
        IFS='|' read -r name path <<< "$spec"
        host_state_capture "$name" "$path" || return 1
    done
    if ufw status 2>/dev/null | grep -q '^Status: active'; then
        printf 'active\n' > "${INSTALL_STATE_DIR}/ufw-before"
    else
        printf 'inactive\n' > "${INSTALL_STATE_DIR}/ufw-before"
    fi
    if command -v docker >/dev/null 2>&1; then
        printf 'present\n' > "${INSTALL_STATE_DIR}/docker-before"
    else
        printf 'absent\n' > "${INSTALL_STATE_DIR}/docker-before"
    fi
    if [ -d /etc/docker ]; then
        printf 'present\n' > "${INSTALL_STATE_DIR}/docker-config-dir-before"
    else
        printf 'absent\n' > "${INSTALL_STATE_DIR}/docker-config-dir-before"
    fi
    if systemctl is-active --quiet docker 2>/dev/null; then
        printf 'active\n' > "${INSTALL_STATE_DIR}/docker-active-before"
    else
        printf 'inactive\n' > "${INSTALL_STATE_DIR}/docker-active-before"
    fi
    if systemctl is-enabled --quiet docker 2>/dev/null; then
        printf 'enabled\n' > "${INSTALL_STATE_DIR}/docker-enabled-before"
    else
        printf 'disabled\n' > "${INSTALL_STATE_DIR}/docker-enabled-before"
    fi
    : > "$state_file"
}

mark_host_install_state_after() {
    local spec name path
    for spec in \
        'apt-lock|/etc/apt/apt.conf.d/99remnawave-lock-wait' \
        'docker-daemon|/etc/docker/daemon.json' \
        'sysctl-bbr|/etc/sysctl.d/99-remnanode-bbr.conf' \
        'sysctl-conf|/etc/sysctl.conf' \
        'unattended|/etc/apt/apt.conf.d/50unattended-upgrades' \
        'auto-upgrades|/etc/apt/apt.conf.d/20auto-upgrades'; do
        IFS='|' read -r name path <<< "$spec"
        host_state_mark_after "$name" "$path" || return 1
    done
}

restore_host_install_state() {
    local spec name path warning=false daemon_config_changed=false daemon_config_restored=true
    local daemon_before_state daemon_after_state
    if [ -f "${INSTALL_STATE_DIR}/files/docker-daemon.before-state" ] && \
       [ -f "${INSTALL_STATE_DIR}/files/docker-daemon.after-state" ]; then
        daemon_before_state=$(cat "${INSTALL_STATE_DIR}/files/docker-daemon.before-state")
        daemon_after_state=$(cat "${INSTALL_STATE_DIR}/files/docker-daemon.after-state")
        if [ "$daemon_before_state" != "$daemon_after_state" ] || \
           { [ "$daemon_before_state" = present ] && ! cmp -s "${INSTALL_STATE_DIR}/files/docker-daemon.before" "${INSTALL_STATE_DIR}/files/docker-daemon.after"; }; then
            daemon_config_changed=true
        fi
    fi
    for spec in \
        'apt-lock|/etc/apt/apt.conf.d/99remnawave-lock-wait' \
        'docker-daemon|/etc/docker/daemon.json' \
        'sysctl-bbr|/etc/sysctl.d/99-remnanode-bbr.conf' \
        'sysctl-conf|/etc/sysctl.conf' \
        'unattended|/etc/apt/apt.conf.d/50unattended-upgrades' \
        'auto-upgrades|/etc/apt/apt.conf.d/20auto-upgrades'; do
        IFS='|' read -r name path <<< "$spec"
        if ! host_state_restore "$name" "$path"; then
            warning=true
            [ "$name" != docker-daemon ] || daemon_config_restored=false
        fi
    done
    host_state_restore "bashrc" /etc/bash.bashrc || warning=true

    if [ -f "${INSTALL_STATE_DIR}/ufw-before" ] && \
       [ "$(cat "${INSTALL_STATE_DIR}/ufw-before")" = inactive ] && \
       command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
        remove_recorded_ufw_rules || warning=true
        ufw --force disable >/dev/null 2>&1 || warning=true
    else
        remove_recorded_ufw_rules || warning=true
    fi

    if [ -f "${INSTALL_STATE_DIR}/baseline-ready" ]; then
        sysctl --system >/dev/null 2>&1 || warning=true
    else
        rm -f /etc/apt/apt.conf.d/99remnawave-lock-wait /etc/sysctl.d/99-remnanode-bbr.conf
        sed -i '/^net\.core\.default_qdisc = fq$/d;/^net\.ipv4\.tcp_congestion_control = bbr$/d' /etc/sysctl.conf 2>/dev/null || true
        sed -i '/^Unattended-Upgrade::Mail "root";$/d' /etc/apt/apt.conf.d/50unattended-upgrades 2>/dev/null || true
        if [ -s /etc/docker/daemon.json ] && command -v jq >/dev/null 2>&1 && \
           jq -e '."registry-mirrors" == ["https://mirror.gcr.io/", "https://dockerhub.timeweb.cloud"]' /etc/docker/daemon.json >/dev/null 2>&1; then
            local daemon_tmp="/etc/docker/daemon.json.remnanode-cleanup"
            if (umask 077; jq 'del(."registry-mirrors") | if length == 1 and .["log-driver"] == "local" then del(."log-driver") else . end' /etc/docker/daemon.json > "$daemon_tmp" 2>/dev/null); then
                if jq -e 'length == 0' "$daemon_tmp" >/dev/null 2>&1; then
                    rm -f /etc/docker/daemon.json
                else
                    mv -f "$daemon_tmp" /etc/docker/daemon.json
                fi
                daemon_config_changed=true
            else
                rm -f "$daemon_tmp"
                warning=true
            fi
        fi
        if [ -f "${INSTALL_STATE_DIR}/docker-config-dir-before" ] && \
           [ "$(cat "${INSTALL_STATE_DIR}/docker-config-dir-before")" = absent ] && \
           [ -d /etc/docker ] && [ -z "$(find /etc/docker -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
            rmdir /etc/docker 2>/dev/null || true
        fi
        sysctl --system >/dev/null 2>&1 || warning=true
        remove_legacy_remnanode_ufw_rules || warning=true
    fi

    if [ "$daemon_config_changed" = true ] && [ "$daemon_config_restored" = true ] && command -v docker >/dev/null 2>&1; then
        if [ -n "$(docker ps -q 2>/dev/null)" ]; then
            echo -e "${COLOR_YELLOW}${LANG[NODE_REMOVE_DOCKER_CONFIG_RESTART]}${COLOR_RESET}" >&2
        else
            systemctl restart docker >/dev/null 2>&1 || warning=true
        fi
    fi

    if [ "$warning" = true ]; then
        echo -e "${COLOR_YELLOW}${LANG[NODE_REMOVE_HOST_WARNING]}${COLOR_RESET}" >&2
    fi
}

restore_docker_service_state() {
    local active_before enabled_before active_now enabled_now failed=false
    command -v docker >/dev/null 2>&1 || return 0
    [ -f "${INSTALL_STATE_DIR}/docker-active-before" ] || return 0
    active_before=$(cat "${INSTALL_STATE_DIR}/docker-active-before")
    enabled_before=$(cat "${INSTALL_STATE_DIR}/docker-enabled-before" 2>/dev/null || echo disabled)
    if systemctl is-active --quiet docker 2>/dev/null; then active_now=active; else active_now=inactive; fi
    if systemctl is-enabled --quiet docker 2>/dev/null; then enabled_now=enabled; else enabled_now=disabled; fi
    [ "$active_before" != "$active_now" ] || [ "$enabled_before" != "$enabled_now" ] || return 0
    if [ -n "$(docker ps -q 2>/dev/null)" ]; then
        echo -e "${COLOR_YELLOW}${LANG[NODE_REMOVE_DOCKER_RUNNING]}${COLOR_RESET}" >&2
        return 0
    fi

    if [ "$active_before" = inactive ]; then
        systemctl stop docker >/dev/null 2>&1 || failed=true
    fi
    if [ "$enabled_before" = disabled ]; then
        systemctl disable docker >/dev/null 2>&1 || failed=true
    fi
    [ "$failed" = false ] || echo -e "${COLOR_YELLOW}${LANG[NODE_REMOVE_HOST_WARNING]}${COLOR_RESET}" >&2
}

remove_recorded_ufw_rules() {
    local port source comment rule_number failed=false
    local rules_file="${INSTALL_STATE_DIR}/ufw-added-rules"
    local -a rule_numbers=()
    [ -f "$rules_file" ] || return 0
    while IFS='|' read -r port source comment; do
        [ -n "$port" ] || continue
        if [ -n "$comment" ]; then
            mapfile -t rule_numbers < <(ufw status numbered 2>/dev/null | awk \
                -v wanted_port="$port" -v wanted_source="$source" -v wanted_comment="$comment" '
                index($0, "# " wanted_comment) {
                    line=$0
                    sub(/#.*/, "", line)
                    number=line
                    sub(/^[[:space:]]*\[/, "", number)
                    sub(/\].*$/, "", number)
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", number)
                    sub(/^[[:space:]]*\[[[:space:]]*[0-9]+\][[:space:]]*/, "", line)
                    count=split(line, fields, /[[:space:]]+/)
                    if (fields[1] != wanted_port) next
                    source_found=0
                    for (i=1; i<=count; i++) if (fields[i] == wanted_source) source_found=1
                    if (source_found && number ~ /^[0-9]+$/) print number
                }' | sort -rn)
            for rule_number in "${rule_numbers[@]}"; do
                ufw --force delete "$rule_number" >/dev/null 2>&1 || failed=true
            done
        else
            # Compatibility with state written by an earlier development build.
            if [ "$source" = Anywhere ]; then
                ufw_rule_exists "$port" "$source" || continue
                ufw --force delete allow "$port" >/dev/null 2>&1 || failed=true
            else
                ufw_rule_exists "$port" "$source" || continue
                ufw --force delete allow from "$source" to any port "${port%%/*}" proto tcp >/dev/null 2>&1 || failed=true
            fi
        fi
    done < "$rules_file"
    if ufw status 2>/dev/null | grep -q '^Status: active'; then
        ufw reload >/dev/null 2>&1 || failed=true
    fi
    [ "$failed" = false ]
}

remove_legacy_remnanode_ufw_rules() {
    local rule_number failed=false
    local -a rule_numbers=()
    command -v ufw >/dev/null 2>&1 || return 0
    mapfile -t rule_numbers < <(ufw status numbered 2>/dev/null \
        | awk '/# Remnanode([[:space:]]|$)/ || (/443\/tcp/ && /# HTTPS([[:space:]]|$)/) {
            number=$0
            sub(/^[[:space:]]*\[/, "", number)
            sub(/\].*$/, "", number)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", number)
            if (number ~ /^[0-9]+$/) print number
        }' \
        | sort -rn)
    for rule_number in "${rule_numbers[@]}"; do
        ufw --force delete "$rule_number" >/dev/null 2>&1 || failed=true
    done
    if ufw status 2>/dev/null | grep -q '^Status: active'; then
        ufw reload >/dev/null 2>&1 || failed=true
    fi
    [ "$failed" = false ]
}

allow_ufw_rule() {
    local port="$1" source="$2" comment="$3" command_status=0

    if ufw_rule_exists "$port" "$source"; then
        return 0
    fi
    mkdir -p "$INSTALL_STATE_DIR" || return 1
    if [ "$source" = "Anywhere" ]; then
        ufw allow "$port" comment "$comment" >/dev/null 2>&1 || command_status=$?
    else
        ufw allow from "$source" to any port "${port%%/*}" proto tcp comment "$comment" >/dev/null 2>&1 || command_status=$?
    fi
    [ "$command_status" -eq 0 ] || return "$command_status"
    printf '%s|%s|%s\n' "$port" "$source" "$comment" >> "${INSTALL_STATE_DIR}/ufw-added-rules"
}

load_language() {
    if [ -f "$LANG_FILE" ]; then
        local saved_lang
        saved_lang=$(cat "$LANG_FILE")
        case $saved_lang in
            1) set_language en ;;
            2) set_language ru ;;
            *)
                rm -f "$LANG_FILE"
                return 1 ;;
        esac
        return 0
    fi
    return 1
}

# Language variables
declare -gA LANG=(
    [CHOOSE_LANG]="Select language:"
    [LANG_EN]="English"
    [LANG_RU]="Русский"
    [ARROW_MENU_HINT]="Use ↑/↓ to move, Enter to select, Esc to go back."
    [MENU_REQUIRES_TTY]="This menu requires an interactive terminal."
    [ERROR_ROOT]="Script must be run as root"
    [ERROR_OS]="Supported only Debian 11/12 and Ubuntu 22.04/24.04"
)

set_language() {
    local lang="$1"
    local lang_file="${LOCAL_SRC_DIR:-${DIR_REMNANODE}src}/lang/${lang}.sh"

    unset LANG
    declare -gA LANG

    if [ ! -f "$lang_file" ]; then
        error "Language file not found: ${lang_file}"
    fi
    source "$lang_file"
}

question() {
    echo -e "${COLOR_GREEN}[?]${COLOR_RESET} ${COLOR_YELLOW}$*${COLOR_RESET}"
}

reading() {
    read -rp " $(question "$1")" "$2"
}

arrow_menu_restore_terminal() {
    [ "${_ARROW_MENU_RESTORED:-1}" = "0" ] || return 0
    _ARROW_MENU_RESTORED=1

    if [[ "${_ARROW_MENU_FD:-}" =~ ^[0-9]+$ ]]; then
        if [ -n "${_ARROW_MENU_STTY:-}" ]; then
            stty "$_ARROW_MENU_STTY" <&"$_ARROW_MENU_FD" 2>/dev/null \
                || stty sane <&"$_ARROW_MENU_FD" 2>/dev/null \
                || true
        fi
        printf '\033[0m\033[?25h' 1>&"$_ARROW_MENU_FD" 2>/dev/null || true
        eval "exec ${_ARROW_MENU_FD}>&-" 2>/dev/null || true
    fi
}

_show_arrow_menu_tty() {
    local title="$1"
    shift
    local -a options=("$@")
    local _ARROW_MENU_FD="" _ARROW_MENU_STTY="" _ARROW_MENU_RESTORED=0
    local selected=0 key sequence_start sequence_end result=255 i count=${#options[@]}

    [ "$count" -gt 0 ] || return 255
    if ! exec {_ARROW_MENU_FD}<>/dev/tty 2>/dev/null; then
        printf '%s\n' "${LANG[MENU_REQUIRES_TTY]}" >&2
        return 255
    fi
    _ARROW_MENU_STTY=$(stty -g <&"$_ARROW_MENU_FD" 2>/dev/null) || _ARROW_MENU_STTY=""
    if [ -z "$_ARROW_MENU_STTY" ]; then
        eval "exec ${_ARROW_MENU_FD}>&-" 2>/dev/null || true
        printf '%s\n' "${LANG[MENU_REQUIRES_TTY]}" >&2
        return 255
    fi

    trap 'arrow_menu_restore_terminal' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    if ! stty -icanon -echo -echoctl min 1 time 0 <&"$_ARROW_MENU_FD" 2>/dev/null; then
        stty -icanon -echo min 1 time 0 <&"$_ARROW_MENU_FD" 2>/dev/null || {
            arrow_menu_restore_terminal
            trap - EXIT INT TERM HUP
            return 255
        }
    fi

    printf '\033[?25l' >&"$_ARROW_MENU_FD"
    while true; do
        printf '\033[2J\033[H' >&"$_ARROW_MENU_FD"
        printf '%s\n\n' "$title" >&"$_ARROW_MENU_FD"

        for i in "${!options[@]}"; do
            if [ "$i" -eq "$selected" ]; then
                printf '%b▶%b %b%s%b\n' \
                    "$COLOR_GREEN" "$COLOR_RESET" "$COLOR_YELLOW" "${options[$i]}" "$COLOR_RESET" \
                    >&"$_ARROW_MENU_FD"
            else
                printf '  %s\n' "${options[$i]}" >&"$_ARROW_MENU_FD"
            fi
        done

        printf '\n%b\n' "${LANG[ARROW_MENU_HINT]}" >&"$_ARROW_MENU_FD"
        key=""
        IFS= read -r -s -N 1 -u "$_ARROW_MENU_FD" key 2>/dev/null || key=""
        case "$key" in
            $'\r'|$'\n')
                result=$selected
                break
                ;;
            $'\e')
                sequence_start=""
                IFS= read -r -s -N 1 -t 0.2 -u "$_ARROW_MENU_FD" sequence_start 2>/dev/null || sequence_start=""
                if [[ "$sequence_start" == '[' || "$sequence_start" == 'O' ]]; then
                    sequence_end=""
                    IFS= read -r -s -N 1 -t 0.2 -u "$_ARROW_MENU_FD" sequence_end 2>/dev/null || sequence_end=""
                    case "$sequence_end" in
                        A) selected=$((selected - 1)); [ "$selected" -ge 0 ] || selected=$((count - 1)) ;;
                        B) selected=$((selected + 1)); [ "$selected" -lt "$count" ] || selected=0 ;;
                    esac
                else
                    result=255
                    break
                fi
                ;;
        esac
    done

    arrow_menu_restore_terminal
    trap - EXIT INT TERM HUP
    return "$result"
}

show_arrow_menu() {
    (_show_arrow_menu_tty "$@")
    return $?
}

reading_yn() {
    read_yn "$2" "$1"
}

read_yn() {
    local __var="$1" __question="${2:-}" __choice

    __question="${__question% (y/n)*}"
    __question="${__question%:}"
    while [[ "$__question" == *" " ]]; do
        __question="${__question% }"
    done

    show_arrow_menu "$__question" "${LANG[NO]}" "${LANG[YES]}"
    __choice=$?
    case "$__choice" in
        1) printf -v "$__var" 'y'; return 0 ;;
        *) printf -v "$__var" 'n'; return 1 ;;
    esac
}

step_do() {
    echo -e "${COLOR_YELLOW}[ * ]${COLOR_RESET} ${COLOR_YELLOW}$*${COLOR_RESET}"
}

step_ok() {
    echo -e "${COLOR_GREEN}[ ✓ ]${COLOR_RESET} $*"
}

error() {
    echo -e "${COLOR_RED}$*${COLOR_RESET}"
    exit 1
}

# Abort after the superadmin already exists. The credentials live in memory and
# are printed only by the final banner, so an early exit would lose them.
check_not_running() {
    local container_pattern="$1"
    local message="$2"

    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qxE "$container_pattern"; then
        error "$message"
    fi
}

check_node_not_running() {
    check_not_running 'remnanode' "${LANG[NODE_ALREADY_RUNNING]}"
}

allow_ssh_ports() {
    local ssh_ports="" port ok=true

    if command -v sshd >/dev/null 2>&1; then
        ssh_ports=$(sshd -T 2>/dev/null | awk '/^port /{print $2}')
    fi
    if [ -z "$ssh_ports" ]; then
        ssh_ports=$(awk '/^[[:space:]]*Port[[:space:]]+[0-9]+/{print $2; exit}' /etc/ssh/sshd_config 2>/dev/null)
    fi
    [ -z "$ssh_ports" ] && ssh_ports=22

    for port in $ssh_ports; do
        allow_ufw_rule "$port/tcp" Anywhere SSH || ok=false
    done

    [ "$ok" = true ]
}

check_os() {
    local os_id os_major
    os_id=$(sed -n 's/^ID=//p' /etc/os-release | head -n 1)
    os_id="${os_id//\"/}"
    os_major=$(sed -n 's/^VERSION_ID=//p' /etc/os-release | head -n 1)
    os_major="${os_major%%.*}"
    os_major="${os_major//\"/}"

    if [ "$os_id" = "debian" ] && [ "$os_major" -ge 11 ] 2>/dev/null; then
        return 0
    fi
    if [ "$os_id" = "ubuntu" ] && [ "$os_major" -ge 22 ] 2>/dev/null; then
        return 0
    fi
    error "${LANG[ERROR_OS]}"
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        error "${LANG[ERROR_ROOT]}"
    fi
}

version_is_newer() {
    local current="$1" latest="$2" i current_part latest_part
    local -a current_parts latest_parts

    IFS='.' read -r -a current_parts <<< "$current"
    IFS='.' read -r -a latest_parts <<< "$latest"

    for i in 0 1 2; do
        current_part=$((10#${current_parts[$i]}))
        latest_part=$((10#${latest_parts[$i]}))
        if (( latest_part > current_part )); then
            return 0
        elif (( latest_part < current_part )); then
            return 1
        fi
    done

    return 1
}

wait_for_update_check() {
    if [ -r /dev/tty ]; then
        IFS= read -r -p " ${LANG[UPDATE_CHECK_PRESS_ENTER]}" _ < /dev/tty
    fi
}

check_remnanode_update() {
    local remote_script remote_version remote_url fetched=false
    local -a version_sources=(
        "https://raw.githubusercontent.com/thekhabaroff/remnanode/master/start.sh"
        "https://cdn.jsdelivr.net/gh/thekhabaroff/remnanode@master/start.sh"
    )
    remote_script=$(mktemp) || {
        echo -e "${COLOR_RED}${LANG[VERSION_CHECK_FAILED]}${COLOR_RESET}"
        wait_for_update_check
        return 0
    }

    for remote_url in "${version_sources[@]}"; do
        if download_script_file "$remote_url" "$remote_script" \
            && head -n 1 "$remote_script" | grep -q '^#!/bin/bash$'; then
            fetched=true
            break
        fi
    done

    if [ "$fetched" != true ]; then
        rm -f "$remote_script"
        echo -e "${COLOR_RED}${LANG[VERSION_CHECK_FAILED]}${COLOR_RESET}"
        wait_for_update_check
        return 0
    fi

    remote_version=$(sed -n 's/^SCRIPT_VERSION="\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)"$/\1/p' \
        "$remote_script" | head -n 1)
    rm -f "$remote_script"

    if [[ ! "$remote_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo -e "${COLOR_RED}${LANG[VERSION_CHECK_FAILED]}${COLOR_RESET}"
        wait_for_update_check
        return 0
    fi

    if version_is_newer "$SCRIPT_VERSION" "$remote_version"; then
        printf "${COLOR_YELLOW}${LANG[UPDATE_AVAILABLE]}${COLOR_RESET}\n" \
            "$remote_version" "$SCRIPT_VERSION"
        echo -e "${COLOR_YELLOW}${LANG[UPDATE_MANUAL_INSTRUCTIONS]}${COLOR_RESET}"
    else
        printf "${COLOR_GREEN}${LANG[LATEST_VERSION]}${COLOR_RESET}\n" "$SCRIPT_VERSION"
    fi

    wait_for_update_check
}

install_script_if_missing() {
    local self_path="" install_script="${DIR_REMNANODE}remnanode" source_src="$LOCAL_SRC_DIR" rn_path=/usr/local/bin/rn rn_ready=false
    [ -n "$source_src" ] || source_src="${DIR_REMNANODE}src"

    if [ -n "${BASH_SOURCE[0]}" ]; then
        self_path=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || true)
    fi
    if [ -z "$self_path" ] || [ ! -f "$self_path" ]; then
        error "Run this installer from a Remnanode checkout or its installed copy."
    fi
    if [ ! -d "$source_src" ]; then
        error "Remnanode source modules are missing beside the installer."
    fi

    mkdir -p "${DIR_REMNANODE}src/lang" "${DIR_REMNANODE}src/caddy" "${DIR_REMNANODE}src/modules"
    if [ "$self_path" != "$install_script" ]; then
        cp -f "$self_path" "${install_script}.new" && mv -f "${install_script}.new" "$install_script"
        chmod 755 "$install_script"
    fi

    local rel src dst
    for rel in lang/en.sh lang/ru.sh caddy/install.sh caddy/Caddyfile caddy/compose.yaml caddy/entrypoint.sh modules/templates.sh modules/node.sh; do
        src="${source_src}/${rel}"
        dst="${DIR_REMNANODE}src/${rel}"
        [ -f "$src" ] || continue
        mkdir -p "$(dirname "$dst")"
        if [ "$(readlink -f "$src" 2>/dev/null || echo "$src")" != "$(readlink -f "$dst" 2>/dev/null || echo "$dst")" ]; then
            cp -f "$src" "$dst"
        fi
    done
    ln -sf "$install_script" /usr/local/bin/remnanode
    if [ ! -e "$rn_path" ] || [ "$(readlink -f "$rn_path" 2>/dev/null || true)" = "$install_script" ]; then
        ln -sf "$install_script" "$rn_path"
        rn_ready=true
    else
        printf "${COLOR_YELLOW}${LANG[RN_COMMAND_CONFLICT]}${COLOR_RESET}\n" "$rn_path" >&2
    fi
    printf '%s\n' "$SOURCE_STAMP" > "$SOURCE_STAMP_FILE"

    if [ "$rn_ready" = true ]; then
        local bashrc_file="/etc/bash.bashrc"
        local alias_line="alias rn='remnanode'"
        host_state_capture "bashrc" "$bashrc_file" || return 1
        if [ ! -f "$bashrc_file" ]; then
            touch "$bashrc_file"
            chmod 644 "$bashrc_file"
        fi
        if [ -s "$bashrc_file" ] && [ "$(tail -c 1 "$bashrc_file")" != "" ]; then
            echo >> "$bashrc_file"
        fi
        if ! grep -Fxq "$alias_line" "$bashrc_file"; then
            echo "$alias_line" >> "$bashrc_file"
            printf "${COLOR_GREEN}${LANG[ALIAS_ADDED]}${COLOR_RESET}\n" "$bashrc_file"
        fi
        host_state_mark_after "bashrc" "$bashrc_file" || return 1
    fi
}

spinner() {
  local pid=$1
  local text=$2

  export LC_ALL=C.UTF-8

  local spinstr='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
  local text_code="$COLOR_GREEN"
  local bg_code=""
  local effect_code="\033[1m"
  local delay=0.1
  local reset_code="$COLOR_RESET"

  printf "${effect_code}${text_code}${bg_code}%s${reset_code}" "$text" > /dev/tty

  while kill -0 "$pid" 2>/dev/null; do
    for (( i=0; i<${#spinstr}; i++ )); do
      printf "\r${effect_code}${text_code}${bg_code}[%s] %s${reset_code}" "$(echo -n "${spinstr:$i:1}")" "$text" > /dev/tty
      sleep $delay
    done
  done

  printf "\r\033[K" > /dev/tty
}


# A freshly reinstalled box spends its first minutes running
# unattended-upgrades, which holds the dpkg lock; the -o timeout flag on our
# own apt calls cannot reach the nested apt invocations inside get.docker.com.
# A global apt.conf.d entry makes every apt on the box wait for the lock.
configure_apt_lock_wait() {
    mkdir -p /etc/apt/apt.conf.d 2>/dev/null || return 1
    host_state_capture "apt-lock" /etc/apt/apt.conf.d/99remnawave-lock-wait || return 1
    printf '# remnanode: apt waits out the dpkg lock (fresh-boot unattended-upgrades)\nDPkg::Lock::Timeout "300";\n' > /etc/apt/apt.conf.d/99remnawave-lock-wait 2>/dev/null || true
    host_state_mark_after "apt-lock" /etc/apt/apt.conf.d/99remnawave-lock-wait
}

# Wait out the dpkg lock: patiently for up to 2 minutes, then a graceful
# SIGTERM to the system update units (dpkg finishes the current package; the
# timer re-runs the updates on its own later). A lock still held after that
# falls through to the silent apt.conf.d wait.
wait_for_dpkg_lock() {
    local waited=0
    while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; do
        [ "$waited" -eq 0 ] && echo -e "${COLOR_YELLOW}${LANG[APT_WAIT_UPDATES]}${COLOR_RESET}"
        sleep 5
        waited=$((waited + 5))
        [ "$waited" -ge 120 ] && break
    done

    if fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; then
        echo -e "${COLOR_YELLOW}${LANG[APT_STOP_UPDATES]}${COLOR_RESET}"
        systemctl kill --kill-who=all --signal=SIGTERM apt-daily.service apt-daily-upgrade.service unattended-upgrades.service >/dev/null 2>&1
        local stopped=0
        while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; do
            sleep 5
            stopped=$((stopped + 5))
            [ "$stopped" -ge 120 ] && break
        done
        # a SIGTERM'd dpkg can leave a package half-configured (observed
        # live: grub-pc mid-postinst); the next apt run would complete it,
        # but finish it here so the state we hand over is clean
        dpkg --configure -a >/dev/null 2>&1 || true
    fi
    return 0
}

install_packages() {
    echo -e "${COLOR_YELLOW}${LANG[INSTALL_PACKAGES]}${COLOR_RESET}"

    if ! capture_host_install_state; then
        echo -e "${COLOR_RED}${LANG[HOST_STATE_CAPTURE_FAILED]}${COLOR_RESET}" >&2
        return 1
    fi
    configure_apt_lock_wait || {
        echo -e "${COLOR_RED}${LANG[HOST_STATE_CAPTURE_FAILED]}${COLOR_RESET}" >&2
        return 1
    }
    wait_for_dpkg_lock

    if ! apt-get -o DPkg::Lock::Timeout=300 update -y; then
        echo -e "${COLOR_RED}${LANG[ERROR_UPDATE_LIST]}${COLOR_RESET}" >&2
        return 1
    fi

    if ! apt-get -o DPkg::Lock::Timeout=300 install -y ca-certificates curl jq ufw wget gnupg unzip nano dialog git unattended-upgrades locales dnsutils coreutils grep gawk; then
        echo -e "${COLOR_RED}${LANG[ERROR_INSTALL_PACKAGES]}${COLOR_RESET}" >&2
        return 1
    fi

    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
        echo -e "${COLOR_YELLOW}${LANG[DOCKER_INSTALLING]}${COLOR_RESET}"

        # The official origin is trusted as-is; a mirror copy of install.sh
        # runs only when two independent sources served identical bytes
        # (download_script_verified), and anything less verifiable falls
        # back to the signed distro packages instead of a lone script.
        local docker_script="/tmp/get-docker.sh"
        local docker_script_ok=false

        if download_script_file "https://get.docker.com" "$docker_script" \
            && head -1 "$docker_script" | grep -q "^#!/bin/sh"; then
            docker_script_ok=true
        elif download_script_verified "https://raw.githubusercontent.com/docker/docker-install/master/install.sh" "$docker_script" "/bin/sh"; then
            docker_script_ok=true
        fi

        if [ "$docker_script_ok" != "true" ]; then
            rm -f "$docker_script"
            echo -e "${COLOR_YELLOW}${LANG[DOCKER_APT_FALLBACK]}${COLOR_RESET}" >&2
            wait_for_dpkg_lock
            if ! apt-get -o DPkg::Lock::Timeout=300 install -y docker.io docker-compose-v2 2>/dev/null \
                && ! apt-get -o DPkg::Lock::Timeout=300 install -y docker.io; then
                echo -e "${COLOR_RED}${LANG[ERROR_DOWNLOAD_DOCKER_KEY]}${COLOR_RESET}" >&2
                return 1
            fi
        else
            wait_for_dpkg_lock

            if ! sh "$docker_script"; then
                echo -e "${COLOR_YELLOW}${LANG[DOCKER_MIRROR_RETRY]}${COLOR_RESET}"
                if ! sh "$docker_script" --mirror Aliyun; then
                    rm -f "$docker_script"
                    echo -e "${COLOR_RED}${LANG[ERROR_INSTALL_DOCKER]}${COLOR_RESET}" >&2
                    return 1
                fi
            fi
            rm -f "$docker_script"
        fi
    fi

    if ! command -v docker >/dev/null 2>&1; then
        echo -e "${COLOR_RED}${LANG[ERROR_DOCKER_NOT_INSTALLED]}${COLOR_RESET}" >&2
        return 1
    fi

    if ! systemctl is-active --quiet docker; then
        if ! systemctl start docker; then
            echo -e "${COLOR_RED}${LANG[ERROR_START_DOCKER]}${COLOR_RESET}" >&2
            return 1
        fi
    fi

    if ! systemctl is-enabled --quiet docker; then
        if ! systemctl enable docker; then
            echo -e "${COLOR_RED}${LANG[ERROR_ENABLE_DOCKER]}${COLOR_RESET}" >&2
            return 1
        fi
    fi

    configure_docker_registry_mirrors

    if ! docker info >/dev/null 2>&1; then
        echo -e "${COLOR_RED}${LANG[ERROR_DOCKER_NOT_WORKING]}${COLOR_RESET}" >&2
        return 1
    fi

    # BBR. Same story as the IPv6 module: Debian 13 no longer reads
    # /etc/sysctl.conf at boot, so the values live in their own sysctl.d
    # drop-in. The name sorts after provider drop-ins, and the cleanup
    # below keeps our keys out of sysctl.conf, so nothing overrides it.
    local bbr_sysctl_conf="/etc/sysctl.d/99-remnanode-bbr.conf"
    mkdir -p /etc/sysctl.d
    host_state_capture "sysctl-bbr" "$bbr_sysctl_conf" || return 1
    host_state_capture "sysctl-conf" /etc/sysctl.conf || return 1
    {
        echo "net.core.default_qdisc = fq"
        echo "net.ipv4.tcp_congestion_control = bbr"
    } > "$bbr_sysctl_conf"
    # Older runs appended these two lines to /etc/sysctl.conf; drop them so
    # the drop-in stays the single source of truth.
    sed -i '/^net\.core\.default_qdisc = fq$/d;/^net\.ipv4\.tcp_congestion_control = bbr$/d' /etc/sysctl.conf 2>/dev/null
    sysctl -p "$bbr_sysctl_conf" >/dev/null
    host_state_mark_after "sysctl-bbr" "$bbr_sysctl_conf" || return 1
    host_state_mark_after "sysctl-conf" /etc/sysctl.conf || return 1

    # UFW
    if ! allow_ssh_ports || ! allow_ufw_rule 443/tcp Anywhere 'Remnanode HTTPS' || ! ufw --force enable; then
        echo -e "${COLOR_RED}${LANG[ERROR_CONFIGURE_UFW]}${COLOR_RESET}" >&2
        return 1
    fi

    # Unattended-upgrades
    host_state_capture "unattended" /etc/apt/apt.conf.d/50unattended-upgrades || return 1
    host_state_capture "auto-upgrades" /etc/apt/apt.conf.d/20auto-upgrades || return 1
    if ! grep -q 'Unattended-Upgrade::Mail' /etc/apt/apt.conf.d/50unattended-upgrades 2>/dev/null; then
        echo 'Unattended-Upgrade::Mail "root";' >> /etc/apt/apt.conf.d/50unattended-upgrades
    fi
    echo unattended-upgrades unattended-upgrades/enable_auto_updates boolean true | debconf-set-selections
    if ! dpkg-reconfigure -f noninteractive unattended-upgrades || ! systemctl restart unattended-upgrades; then
        echo -e "${COLOR_YELLOW}${LANG[UPGRADES_CONFIG_WARN]}${COLOR_RESET}" >&2
    fi
    if ! host_state_mark_after "unattended" /etc/apt/apt.conf.d/50unattended-upgrades || \
       ! host_state_mark_after "auto-upgrades" /etc/apt/apt.conf.d/20auto-upgrades; then
        echo -e "${COLOR_YELLOW}${LANG[HOST_STATE_CAPTURE_FAILED]}${COLOR_RESET}" >&2
    fi
    if ! mark_host_install_state_after; then
        echo -e "${COLOR_YELLOW}${LANG[HOST_STATE_CAPTURE_FAILED]}${COLOR_RESET}" >&2
    fi

    touch "${DIR_REMNANODE}install_packages"
    echo -e "${COLOR_GREEN}${LANG[SUCCESS_INSTALL]}${COLOR_RESET}"
    clear
}

# Verify that the selfsteal hostname resolves directly to this node before
# Caddy requests a TLS-ALPN-01 certificate. DNS API automation is intentionally
# omitted: the record must be configured manually and must not be proxied.
check_domain() {
    local domain="$1"
    local show_warning="${2:-true}"
    local domain_a_ips domain_aaaa_ips server_ipv4 server_ipv6 domain_ip dns_matches=true ip

    resolve_public_dns_records() {
        local query_domain="$1" record_type="$2" record_pattern="$3"
        local resolver resolver_answer answers=""

        # Ask public resolvers directly instead of trusting the VPS's local
        # resolver, which may return a split-horizon or loopback address.
        for resolver in 1.1.1.1 8.8.8.8; do
            resolver_answer=$(dig +time=2 +tries=1 +short "@$resolver" "$query_domain" "$record_type" 2>/dev/null \
                | grep -E "$record_pattern" || true)
            [ -n "$resolver_answer" ] && answers+="${resolver_answer}"$'\n'
        done

        printf '%s' "$answers" | awk 'NF' | sort -u
    }

    if [[ "$domain" =~ ^[[:space:]]*$ ]]; then
        echo -e "${COLOR_RED}${LANG[DOMAIN_EMPTY]}${COLOR_RESET}"
        return 2
    fi

    domain_a_ips=$(resolve_public_dns_records "$domain" A '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$')
    domain_aaaa_ips=$(resolve_public_dns_records "$domain" AAAA '^[0-9A-Fa-f:]+$')
    domain_ip=$(printf '%s\n' "$domain_a_ips" | head -n 1)
    server_ipv4=$(curl -fsS -4 --connect-timeout 5 --max-time 10 https://api.ipify.org 2>/dev/null || \
        curl -fsS -4 --connect-timeout 5 --max-time 10 https://ifconfig.me 2>/dev/null || true)
    server_ipv6=$(curl -fsS -6 --connect-timeout 5 --max-time 10 https://api64.ipify.org 2>/dev/null || true)

    [ -n "$domain_a_ips" ] || [ -n "$domain_aaaa_ips" ] || dns_matches=false
    if [ -n "$domain_a_ips" ]; then
        [ -n "$server_ipv4" ] || dns_matches=false
        while IFS= read -r ip; do
            [ -z "$ip" ] && continue
            [ "$ip" = "$server_ipv4" ] || dns_matches=false
        done <<< "$domain_a_ips"
    fi
    if [ -n "$domain_aaaa_ips" ]; then
        [ -n "$server_ipv6" ] || dns_matches=false
        while IFS= read -r ip; do
            [ -z "$ip" ] && continue
            [ "$ip" = "$server_ipv6" ] || dns_matches=false
        done <<< "$domain_aaaa_ips"
    fi

    if [ "$dns_matches" = true ]; then
        return 0
    fi
    [ "$show_warning" = true ] || return 1

    echo -e "${COLOR_YELLOW}${LANG[WARNING_LABEL]}${COLOR_RESET}"
    if [ -z "$server_ipv4" ] && [ -z "$server_ipv6" ]; then
        echo -e "${COLOR_RED}${LANG[CHECK_DOMAIN_IP_FAIL]}${COLOR_RESET}"
        printf "${COLOR_YELLOW}${LANG[CHECK_DOMAIN_IP_FAIL_INSTRUCTION]}${COLOR_RESET}\n" "$domain" "—"
    else
        printf "${COLOR_RED}${LANG[CHECK_DOMAIN_MISMATCH]}${COLOR_RESET}\n" "$domain" "${domain_ip:-${domain_aaaa_ips%%$'\n'*}}" "${server_ipv4:-${server_ipv6:-—}}"
        echo -e "${COLOR_YELLOW}${LANG[DOMAIN_DNS_TLSALPN_HINT]}${COLOR_RESET}"
    fi
    reading_yn "${LANG[CONFIRM_PROMPT]}" confirm || return 2
    return 1
}

# Module loader
load_module() {
    local module_name="$1" module_type="${2:-modules}" module_file source_root
    case "${module_type}/${module_name}" in
        caddy/install|modules/templates|modules/node) ;;
        *)
            printf "${COLOR_RED}${LANG[MODULE_DISABLED]}${COLOR_RESET}\n" "${module_type}/${module_name}"
            return 1
            ;;
    esac

    source_root="$LOCAL_SRC_DIR"
    [ -n "$source_root" ] || source_root="${DIR_REMNANODE}src"
    module_file="${source_root}/${module_type}/${module_name}.sh"
    if [ ! -f "$module_file" ]; then
        printf "${COLOR_RED}${LANG[MODULE_LOAD_FAILED]}${COLOR_RESET}\n" "$module_name"
        return 1
    fi
    source "$module_file"
}

load_install_module() { load_module "install" "caddy"; }
load_templates_module() { load_module "templates" "modules"; }
load_node_module() { load_module "node" "modules"; }

detect_broken_ipv6
check_root
check_os

if ! load_language; then
    show_arrow_menu "${LANG[CHOOSE_LANG]}" "${LANG[LANG_EN]}" "${LANG[LANG_RU]}"
    LANG_OPTION=$?
    case $LANG_OPTION in
        0) set_language en; echo "1" > "$LANG_FILE" ;;
        1) set_language ru; echo "2" > "$LANG_FILE" ;;
        *) exit 0 ;;
    esac
fi

install_script_if_missing

node_install() {
    if ! load_install_module; then
        return 1
    fi
    if [ ! -f "${DIR_REMNANODE}install_packages" ] || ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
        if ! install_packages; then
            echo -e "${COLOR_RED}${LANG[ERROR_INSTALL_DOCKER]}${COLOR_RESET}"
            return 1
        fi
    fi
    installation_node
}

node_compose_file() {
    local candidate
    for candidate in /opt/remnanode/compose.yaml /opt/remnanode/docker-compose.yml; do
        if [ -f "$candidate" ] && grep -Eq '^[[:space:]]*remnanode:[[:space:]]*$' "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

node_installation_needs_resume() {
    local compose_file="$1" domain cert_dir caddy_state node_state
    domain=$(sed -n 's/^[[:space:]]*ACME_DOMAIN:[[:space:]]*"\([^"]*\)".*/\1/p' "$compose_file" | head -n 1)
    [[ "$domain" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]] || return 1

    cert_dir="/opt/remnanode/caddy/data/certificates/acme-v02.api.letsencrypt.org-directory/$domain"
    if [ ! -s "$cert_dir/$domain.crt" ] || [ ! -s "$cert_dir/$domain.key" ]; then
        return 0
    fi
    caddy_state=$(docker inspect --format '{{.State.Status}}' caddy 2>/dev/null || true)
    [ "$caddy_state" = running ] || return 0
    node_state=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' remnanode 2>/dev/null || true)
    [ "$node_state" = healthy ] || return 0
    return 1
}

other_container_uses_webroot() {
    local container_id
    command -v docker >/dev/null 2>&1 || return 1
    while IFS= read -r container_id; do
        [ -n "$container_id" ] || continue
        docker inspect --format '{{.Name}} {{range .Mounts}}{{.Source}} {{end}}' "$container_id" 2>/dev/null \
            | awk '$1 != "/caddy" && $1 != "/remnanode" && index($0, "/var/www/html") { found=1 } END { exit !found }' \
            && return 0
    done < <(docker ps -aq)
    return 1
}

restore_webroot_state() {
    local state_file="${INSTALL_STATE_DIR}/webroot-before-state"
    local webroot_state=""
    if mountpoint -q /var/www/html 2>/dev/null; then
        echo -e "${COLOR_YELLOW}${LANG[NODE_REMOVE_WEBROOT_IN_USE]}${COLOR_RESET}" >&2
        return 0
    fi
    if other_container_uses_webroot; then
        echo -e "${COLOR_YELLOW}${LANG[NODE_REMOVE_WEBROOT_IN_USE]}${COLOR_RESET}" >&2
        return 0
    fi

    rm -rf -- /var/www/html || return 1
    [ -f "$state_file" ] && webroot_state=$(cat "$state_file")
    if [ "$webroot_state" = present ] || { [ -z "$webroot_state" ] && [ -d "${INSTALL_STATE_DIR}/webroot.before" ]; }; then
        cp -a -- "${INSTALL_STATE_DIR}/webroot.before" /var/www/html || return 1
    fi
    find /var/www -maxdepth 1 -mindepth 1 -type d \
        \( -name 'html.remnanode-stage.*' -o -name 'html.remnanode-backup.*' \) \
        -exec rm -rf -- {} + 2>/dev/null || true
}

node_remove() {
    local compose_file="$1"

    show_arrow_menu "${LANG[NODE_REMOVE_CONFIRM]}" "${LANG[NO]}" "${LANG[YES]}"
    if [ "$?" -ne 1 ]; then
        return 0
    fi

    if ! (cd /opt/remnanode && docker compose -f "$compose_file" down --remove-orphans); then
        echo -e "${COLOR_RED}${LANG[NODE_REMOVE_STOP_FAILED]}${COLOR_RESET}" >&2
        return 1
    fi

    if ! restore_webroot_state; then
        echo -e "${COLOR_RED}${LANG[NODE_REMOVE_WEBROOT_FAILED]}${COLOR_RESET}" >&2
        return 1
    fi

    restore_host_install_state
    rm -rf -- /var/log/remnanode
    find /opt -maxdepth 1 -mindepth 1 -type d \
        \( -name 'remnanode-template.*' -o -name 'site-clone-*' \) \
        -exec rm -rf -- {} + 2>/dev/null || true

    if ! rm -rf -- /opt/remnanode; then
        echo -e "${COLOR_RED}${LANG[NODE_REMOVE_DELETE_FAILED]}${COLOR_RESET}" >&2
        return 1
    fi

    local image image_remains=false
    for image in caddy:2 remnawave/node:latest; do
        docker image rm "$image" >/dev/null 2>&1 || true
        docker image inspect "$image" >/dev/null 2>&1 && image_remains=true
    done
    [ "$image_remains" = false ] || echo -e "${COLOR_YELLOW}${LANG[NODE_REMOVE_SHARED_IMAGE_WARNING]}${COLOR_RESET}" >&2
    restore_docker_service_state

    local rn_target remnanode_target
    rn_target=$(readlink -f /usr/local/bin/rn 2>/dev/null || true)
    remnanode_target=$(readlink -f /usr/local/bin/remnanode 2>/dev/null || true)
    [ "$rn_target" = "${DIR_REMNANODE}remnanode" ] && rm -f /usr/local/bin/rn
    [ "$remnanode_target" = "${DIR_REMNANODE}remnanode" ] && rm -f /usr/local/bin/remnanode
    sed -i "\\|^alias rn='remnanode'$|d" /etc/bash.bashrc 2>/dev/null || true
    if ! rm -rf -- "$DIR_REMNANODE"; then
        echo -e "${COLOR_RED}${LANG[NODE_REMOVE_MANAGER_FAILED]}${COLOR_RESET}" >&2
        return 1
    fi

    echo -e "${COLOR_GREEN}${LANG[NODE_REMOVE_SUCCESS]}${COLOR_RESET}"
}

node_manage() {
    local option title compose_file action
    local -a menu_items actions
    compose_file=$(node_compose_file) || {
        echo -e "${COLOR_YELLOW}${LANG[NODE_MENU_NOT_INSTALLED]}${COLOR_RESET}"
        return 0
    }

    title="${LANG[NODE_MENU_MANAGE]}"
    menu_items=(
        "${LANG[NODE_MENU_STATUS]}"
        "${LANG[NODE_MENU_RESTART]}"
        "${LANG[NODE_MENU_LOGS]}"
        "${LANG[NODE_MENU_XRAY]}"
        "${LANG[NODE_MENU_TEMPLATES]}"
    )
    actions=(status restart logs xray templates)
    if node_installation_needs_resume "$compose_file"; then
        menu_items+=("${LANG[NODE_MENU_RESUME]}")
        actions+=(resume)
    fi
    menu_items+=("${LANG[NODE_MENU_REMOVE]}" "${LANG[EXIT]}")
    actions+=(remove back)
    show_arrow_menu "$title" "${menu_items[@]}"
    option=$?
    action="${actions[$option]:-back}"
    case "$action" in
        status) (cd /opt/remnanode && docker compose -f "$compose_file" ps) ;;
        restart) (cd /opt/remnanode && docker compose -f "$compose_file" restart) ;;
        logs) (cd /opt/remnanode && docker compose -f "$compose_file" logs -f --tail=100) ;;
        xray)
            if load_node_module; then
                manage_xray_core
            fi
            ;;
        templates)
            if load_templates_module; then
                manage_selfsteal_templates
            fi
            ;;
        resume)
            if load_install_module; then
                resume_node_installation "$compose_file"
            fi
            ;;
        remove)
            node_remove "$compose_file"
            [ -d "$DIR_REMNANODE" ] || exit 0
            ;;
        *) return 0 ;;
    esac
}

while true; do
    title="${LANG[MENU_TITLE]}"$'\n'"$(printf "${LANG[VERSION_LABEL]}" "$SCRIPT_VERSION")"
    if node_compose_file >/dev/null 2>&1; then
        node_action="${LANG[NODE_MENU_MANAGE]}"
        node_action_type=manage
    else
        node_action="${LANG[NODE_MENU_INSTALL]}"
        node_action_type=install
    fi
    show_arrow_menu "$title" \
        "$node_action" \
        "${LANG[NODE_MENU_UPDATE]}" \
        "${LANG[EXIT]}"
    OPTION=$?
    case "$OPTION" in
        0)
            if [ "$node_action_type" = manage ]; then
                node_manage
            else
                node_install
            fi
            ;;
        1) check_remnanode_update ;;
        *) echo -e "${COLOR_YELLOW}${LANG[EXIT]}${COLOR_RESET}"; exit 0 ;;
    esac
done
