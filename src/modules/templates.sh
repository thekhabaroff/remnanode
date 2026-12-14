#!/bin/bash
# Module: SelfSteal Templates

SITE_CLONE_UA="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
SELFSTEAL_WORK_DIR=""
SELFSTEAL_TEMPLATE_TREE_URL="https://api.github.com/repos/thekhabaroff/templates/git/trees/master?recursive=1"
SELFSTEAL_TEMPLATE_RAW_BASE="https://raw.githubusercontent.com/thekhabaroff/templates/master"

manage_selfsteal_templates() {
    if [[ ! -d "/opt/remnanode" ]]; then
        echo -e "${COLOR_YELLOW}${LANG[NODE_MENU_NOT_INSTALLED]}${COLOR_RESET}"
        sleep 2
        return 0
    fi

    local option title="${LANG[CHOOSE_TEMPLATE_SOURCE]}"
    while true; do
        show_arrow_menu "$title" \
            "${LANG[GITHUB_RANDOM_TEMPLATE]}" \
            "${LANG[SITE_CLONE_TEMPLATES]}" \
            "${LANG[EXIT]}"
        option=$?
        case "$option" in
            0) randomhtml_choose ;;
            1) randomhtml_clone ;;
            *) echo -e "${COLOR_YELLOW}${LANG[EXIT]}${COLOR_RESET}"; return 0 ;;
        esac
        sleep 2
    done
}

randomhtml_start_spinner() {
    echo -e "${COLOR_YELLOW}${1:-${LANG[RANDOM_TEMPLATE]}}${COLOR_RESET}"
    sleep 1
    spinner $$ "${LANG[WAITING]}" &
    spinner_pid=$!
}

randomhtml_stop_spinner() {
    if [ -n "${spinner_pid:-}" ]; then
        kill "${spinner_pid}" 2>/dev/null
        wait "${spinner_pid}" 2>/dev/null
        spinner_pid=""
    fi
    printf "\r\033[K" 2>/dev/null > /dev/tty || printf "\r\033[K"
}

randomhtml_cleanup_work_dir() {
    [ -n "${SELFSTEAL_WORK_DIR:-}" ] || return 0

    local work_dir="$SELFSTEAL_WORK_DIR"
    SELFSTEAL_WORK_DIR=""
    cd /opt/ 2>/dev/null || true

    case "$work_dir" in
        /opt/remnanode-template.*|/opt/site-clone-*) rm -rf -- "$work_dir" 2>/dev/null ;;
    esac
}

randomhtml_fail() {
    local message="$1"

    randomhtml_stop_spinner
    echo "$message"
    if [ -n "${SELFSTEAL_WORK_DIR:-}" ]; then
        randomhtml_cleanup_work_dir
    fi

    return 1
}

randomhtml_fetch_random() {
    local tree_file template_root template_path remote_path relative_path encoded_path
    local -a template_paths=() remote_files=() curl_ip_args=()

    if ! command -v jq >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
        randomhtml_fail "${LANG[TEMPLATE_REPO_TOOLS_MISSING]}"
        return 1
    fi

    SELFSTEAL_WORK_DIR="$(mktemp -d /opt/remnanode-template.XXXXXX)" || {
        randomhtml_fail "${LANG[UNPACK_ERROR]}"
        return 1
    }
    tree_file="$SELFSTEAL_WORK_DIR/repository-tree.json"
    template_root="$SELFSTEAL_WORK_DIR/site"

    if [ -n "${CURL_IP_FLAGS:-}" ]; then
        read -r -a curl_ip_args <<< "$CURL_IP_FLAGS"
    fi

    randomhtml_start_spinner "${LANG[TEMPLATE_REPO_DOWNLOADING]}"
    if ! curl --silent --show-error --fail --location "${curl_ip_args[@]}" \
        --connect-timeout 10 --max-time 60 --retry 2 --retry-delay 1 \
        -H "Accept: application/vnd.github+json" \
        -o "$tree_file" "$SELFSTEAL_TEMPLATE_TREE_URL"; then
        randomhtml_fail "${LANG[TEMPLATE_REPO_UNAVAILABLE]}"
        return 1
    fi
    if ! jq -e '.tree | type == "array"' "$tree_file" >/dev/null 2>&1; then
        randomhtml_fail "${LANG[TEMPLATE_REPO_UNAVAILABLE]}"
        return 1
    fi

    mapfile -t template_paths < <(
        jq -r '.tree[] | select(.type == "blob" and (.path | endswith("/index.html"))) | .path | sub("/index.html$"; "")' "$tree_file" \
            | sort -u
    )
    if (( ${#template_paths[@]} == 0 )); then
        randomhtml_fail "${LANG[TEMPLATE_REPO_EMPTY]}"
        return 1
    fi

    template_path="${template_paths[$((RANDOM % ${#template_paths[@]}))]}"
    mapfile -t remote_files < <(
        jq -r --arg prefix "${template_path}/" \
            '.tree[] | select(.type == "blob" and (.path | startswith($prefix))) | .path' "$tree_file"
    )
    if (( ${#remote_files[@]} == 0 )); then
        randomhtml_fail "${LANG[TEMPLATE_REPO_EMPTY]}"
        return 1
    fi

    mkdir -p "$template_root" || {
        randomhtml_fail "${LANG[UNPACK_ERROR]}"
        return 1
    }
    for remote_path in "${remote_files[@]}"; do
        [[ "$remote_path" == "$template_path/"* ]] || {
            randomhtml_fail "${LANG[TEMPLATE_REPO_INVALID_PATH]}"
            return 1
        }
        relative_path="${remote_path#"$template_path"/}"
        case "$relative_path" in
            ""|/*)
                randomhtml_fail "${LANG[TEMPLATE_REPO_INVALID_PATH]}"
                return 1
                ;;
        esac
        case "/$relative_path/" in
            */../*)
                randomhtml_fail "${LANG[TEMPLATE_REPO_INVALID_PATH]}"
                return 1
                ;;
        esac
        [ "$relative_path" = "README.md" ] && continue

        if ! encoded_path=$(jq -rn --arg path "$remote_path" '$path | split("/") | map(@uri) | join("/")'); then
            randomhtml_fail "${LANG[TEMPLATE_REPO_INVALID_PATH]}"
            return 1
        fi
        mkdir -p "$template_root/$(dirname -- "$relative_path")" || {
            randomhtml_fail "${LANG[UNPACK_ERROR]}"
            return 1
        }
        if ! curl --silent --show-error --fail --location "${curl_ip_args[@]}" \
            --connect-timeout 10 --max-time 120 --retry 2 --retry-delay 1 \
            -o "$template_root/$relative_path" "${SELFSTEAL_TEMPLATE_RAW_BASE}/${encoded_path}"; then
            randomhtml_fail "$(printf "${LANG[TEMPLATE_FILE_DOWNLOAD_FAILED]}" "$relative_path")"
            return 1
        fi
    done

    if [ ! -s "$template_root/index.html" ]; then
        randomhtml_fail "${LANG[TEMPLATE_REPO_EMPTY]}"
        return 1
    fi

    randomhtml_stop_spinner
    RandomHTML="$template_root"
    TEMPLATE_DISPLAY_NAME="$template_path"
}

randomhtml_apply() {
    local source_path="${1:-$RandomHTML}"
    local dest="${2:-/var/www/html}"
    local display_name="${3:-${TEMPLATE_DISPLAY_NAME:-$source_path}}"
    local stage backup state_dir webroot_state snapshot_tmp size_kb avail_kb need_kb avail_mb need_mb

    if [ ! -d "$source_path" ]; then
        randomhtml_fail "${LANG[UNPACK_ERROR]}: $source_path"
        return 1
    fi

    echo "${LANG[SELECT_TEMPLATE]}" "$display_name"
    mkdir -p "$(dirname -- "$dest")" || { randomhtml_fail "Failed to create destination parent"; return 1; }
    stage=$(mktemp -d "${dest%/}.remnanode-stage.XXXXXX") || { randomhtml_fail "Failed to create staging directory"; return 1; }
    backup=$(mktemp -d "${dest%/}.remnanode-backup.XXXXXX") || {
        rm -rf -- "$stage"
        randomhtml_fail "Failed to create backup directory"
        return 1
    }
    cp -a "$source_path"/. "$stage/" || {
        rm -rf -- "$stage" "$backup"
        randomhtml_fail "${LANG[UNPACK_ERROR]}"
        return 1
    }

    if [ "$dest" = /var/www/html ]; then
        state_dir="${DIR_REMNANODE:-/usr/local/remnanode/}uninstall-state"
        webroot_state="$state_dir/webroot-before-state"
        if [ ! -f "$webroot_state" ]; then
            (umask 077; mkdir -p "$state_dir") || {
                rm -rf -- "$stage" "$backup"
                randomhtml_fail "${LANG[UNPACK_ERROR]}"
                return 1
            }
            chmod 700 "$state_dir" || {
                rm -rf -- "$stage" "$backup"
                randomhtml_fail "${LANG[UNPACK_ERROR]}"
                return 1
            }
            if [ -e "$dest" ]; then
                size_kb=$(du -sk "$dest" 2>/dev/null | awk '{print $1}')
                avail_kb=$(df -kP "$state_dir" 2>/dev/null | awk 'NR==2 {print $4}')
                if [[ "$size_kb" =~ ^[0-9]+$ && "$avail_kb" =~ ^[0-9]+$ ]]; then
                    need_kb=$((size_kb + size_kb / 10 + 10240))
                    if [ "$avail_kb" -lt "$need_kb" ]; then
                        avail_mb=$((avail_kb / 1024))
                        need_mb=$((need_kb / 1024))
                        rm -rf -- "$stage" "$backup"
                        echo -e "${COLOR_RED}$(printf "${LANG[SITE_NO_SPACE]}" "$state_dir" "${avail_mb}M" "${need_mb}M")${COLOR_RESET}"
                        return 1
                    fi
                fi
                snapshot_tmp="$state_dir/webroot.before.tmp.$$"
                if [ -e "$state_dir/webroot.before" ]; then
                    rm -rf -- "$stage" "$backup"
                    randomhtml_fail "${LANG[UNPACK_ERROR]}"
                    return 1
                fi
                cp -a -- "$dest" "$snapshot_tmp" || {
                    rm -rf -- "$snapshot_tmp" "$stage" "$backup"
                    randomhtml_fail "${LANG[UNPACK_ERROR]}"
                    return 1
                }
                mv -T -- "$snapshot_tmp" "$state_dir/webroot.before" || {
                    rm -rf -- "$snapshot_tmp" "$stage" "$backup"
                    randomhtml_fail "${LANG[UNPACK_ERROR]}"
                    return 1
                }
                printf 'present\n' > "$webroot_state"
            else
                printf 'absent\n' > "$webroot_state"
            fi
        fi
    fi

    mkdir -p "$dest/" || {
        rm -rf -- "$stage" "$backup"
        randomhtml_fail "Failed to create $dest/"
        return 1
    }
    if ! find "$dest" -mindepth 1 -maxdepth 1 -exec mv -t "$backup/" -- {} +; then
        if find "$backup" -mindepth 1 -maxdepth 1 -exec mv -t "$dest/" -- {} +; then
            rm -rf -- "$stage" "$backup"
            randomhtml_fail "${LANG[UNPACK_ERROR]}; previous site restored"
        else
            rm -rf -- "$stage"
            randomhtml_fail "${LANG[UNPACK_ERROR]}; previous site files remain in $backup"
        fi
        return 1
    fi
    if ! find "$stage" -mindepth 1 -maxdepth 1 -exec mv -t "$dest/" -- {} +; then
        rm -rf -- "${dest:?}"/* "$dest"/.[!.]* "$dest"/..?* 2>/dev/null
        if find "$backup" -mindepth 1 -maxdepth 1 -exec mv -t "$dest/" -- {} +; then
            rm -rf -- "$stage" "$backup"
            randomhtml_fail "${LANG[UNPACK_ERROR]}; previous site restored"
        else
            rm -rf -- "$stage"
            randomhtml_fail "${LANG[UNPACK_ERROR]}; previous site files remain in $backup"
        fi
        return 1
    fi
    rm -rf -- "$stage" "$backup"
    printf "${LANG[TEMPLATE_COPY]}\n" "$dest"
    return 0
}

randomhtml() {
    randomhtml_choose
}

randomhtml_choose() {
    local apply_rc
    randomhtml_fetch_random || return 1
    if randomhtml_apply "$RandomHTML" "/var/www/html" "$TEMPLATE_DISPLAY_NAME"; then
        apply_rc=0
    else
        apply_rc=$?
    fi
    randomhtml_cleanup_work_dir
    return "$apply_rc"
}

randomhtml_check_free_space() {
    local need_bytes="$1"
    local path avail_kb avail_mb need_mb

    for path in /opt /var/www/html; do
        avail_kb=$(df -kP "$path" 2>/dev/null | awk 'NR==2{print $4}')
        [ -z "$avail_kb" ] && continue
        if [ "$((avail_kb * 1024))" -lt "$need_bytes" ]; then
            avail_mb=$(awk -v b="$((avail_kb * 1024))" 'BEGIN{printf "%.0f", b/1048576}')
            need_mb=$(awk -v b="$need_bytes" 'BEGIN{printf "%.0f", b/1048576}')
            echo -e "${COLOR_RED}$(printf "${LANG[SITE_NO_SPACE]}" "$path" "${avail_mb}M" "${need_mb}M")${COLOR_RESET}"
            return 1
        fi
    done
    return 0
}

randomhtml_clone() {
    local max_bytes=$(( ${SITE_CLONE_MAX_MB:-20} * 1024 * 1024 ))
    local site_url clone_root host_root base_dir
    local asset_url len total_bytes total_mb html_size main_html
    local confirmed asset_count=0

    reading "${LANG[ENTER_SITE_URL]}" site_url || return 1
    [[ "$site_url" =~ ^https?:// ]] || site_url="https://$site_url"

    clone_root="/opt/site-clone-$(openssl rand -hex 4)"
    mkdir -p "$clone_root" || { echo "${LANG[UNPACK_ERROR]}"; return 1; }
    SELFSTEAL_WORK_DIR="$clone_root"
    cd "$clone_root" || { randomhtml_fail "${LANG[UNPACK_ERROR]}"; return 1; }

    randomhtml_start_spinner "${LANG[SITE_CLONE_DOWNLOADING]}"

    # Browser-like headers: bare curl/wget get rejected outright by
    # some anti-bot setups
    local curl_headers=(
        -A "$SITE_CLONE_UA"
        -H "Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
        -H "Accept-Language: en-US,en;q=0.9"
        -H "Sec-Fetch-Site: none"
        -H "Sec-Fetch-Mode: navigate"
        -H "Sec-Fetch-Dest: document"
        -H "Upgrade-Insecure-Requests: 1"
    )

    # The final URL after redirects is what relative asset paths resolve
    # against (example.com -> https://www.example.com/en/).
    local page_url
    if ! page_url=$(curl -fsSL "${curl_headers[@]}" --connect-timeout 10 --max-time 60 -o page.html -w '%{url_effective}' "$site_url" 2>/dev/null); then
        local http_code probe_rc net_reason
        http_code=$(curl -s -o /dev/null -w "%{http_code}" "${curl_headers[@]}" --connect-timeout 10 --max-time 30 "$site_url" 2>/dev/null)
        probe_rc=$?
        case "$http_code" in
            403|503|429)
                randomhtml_fail "$(printf "${LANG[SITE_ANTIBOT]}" "$http_code")"
                ;;
            000|"")
                # Distinguish the network failure: DNS, refused, timeout
                # (often a geo-block on foreign IPs), SSL, other
                case "$probe_rc" in
                    6) net_reason="${LANG[SITE_NET_DNS]}" ;;
                    7) net_reason="${LANG[SITE_NET_REFUSED]}" ;;
                    28) net_reason="${LANG[SITE_NET_TIMEOUT]}" ;;
                    35|53|54|56|60) net_reason="${LANG[SITE_NET_SSL]}" ;;
                    *) net_reason="$(printf "${LANG[SITE_NET_UNKNOWN]}" "$probe_rc")" ;;
                esac
                randomhtml_fail "${LANG[SITE_UNREACHABLE]}: $net_reason"
                ;;
            *)
                randomhtml_fail "$(printf "${LANG[SITE_HTTP_STATUS]}" "$http_code")"
                ;;
        esac
        return 1
    fi
    if grep -qiE 'cdn-cgi/challenge-platform|_cf_chl_opt|<title>Just a moment' page.html; then
        randomhtml_fail "${LANG[SITE_ANTIBOT_200]}"
        return 1
    fi
    html_size=$(stat -c %s page.html 2>/dev/null || echo 0)
    if [ "$html_size" -eq 0 ]; then
        randomhtml_fail "${LANG[SITE_UNREACHABLE]}"
        return 1
    fi

    # Query and fragment are not part of the path; a bare origin
    # (https://example.com) is its own directory — cutting at the last
    # slash would leave "https://" and lose every relative asset.
    [[ "$page_url" =~ ^https?:// ]] || page_url="$site_url"
    page_url="${page_url%%[?#]*}"
    host_root=$(printf '%s' "$page_url" | sed -E 's#^(https?://[^/]+).*#\1#')
    if [[ "$page_url" =~ ^https?://[^/]+$ ]]; then
        base_dir="$page_url/"
    else
        case "$page_url" in
            */) base_dir="$page_url" ;;
            *) base_dir="${page_url%/*}/" ;;
        esac
    fi

    total_bytes=$html_size
    while IFS= read -r asset_url; do
        [ -z "$asset_url" ] && continue
        len=$(curl -sIL -A "$SITE_CLONE_UA" --connect-timeout 8 --max-time 15 "$asset_url" 2>/dev/null \
            | tr -d '\r' | grep -i '^content-length:' | tail -n 1 | awk '{print $2}')
        if [ -n "$len" ]; then
            total_bytes=$((total_bytes + len))
            asset_count=$((asset_count + 1))
        fi
    done < <(grep -oE '(src|href|data-src|srcset)="[^"]+"' page.html \
        | sed -E 's/^[a-z-]+="([^"]+)"$/\1/' \
        | grep -Ei '\.(css|js|mjs|png|jpe?g|gif|svg|webp|avif|ico|woff2?|ttf|otf|eot|mp4|webm)([?#]|$)' \
        | grep -vE '^(#|javascript:|mailto:|tel:|data:)' \
        | sort -u \
        | while IFS= read -r u; do
            case "$u" in
                http://*|https://*) printf '%s\n' "$u" ;;
                //*) printf '%s\n' "${page_url%%://*}:$u" ;;
                /*) printf '%s\n' "$host_root$u" ;;
                *) printf '%s\n' "$base_dir$u" ;;
            esac
        done)

    total_mb=$(awk -v b="$total_bytes" 'BEGIN{printf "%.1f", b/1048576}')
    randomhtml_stop_spinner
    printf "${COLOR_YELLOW}${LANG[SITE_SIZE_ESTIMATE]}${COLOR_RESET}\n" "$asset_count" "${total_mb}M"

    if [ "$total_bytes" -gt "$max_bytes" ]; then
        read_yn confirmed "$(printf "${LANG[SITE_TOO_LARGE]}" "${total_mb}M")" \
            || { randomhtml_fail "${LANG[EXIT]}"; return 1; }
    fi

    rm -f page.html
    local clone_sections="n"
    read_yn clone_sections "${LANG[SITE_CLONE_SECTIONS]}" || true

    local need_bytes=$total_bytes
    if [ "$clone_sections" = "y" ]; then
        local quota_bytes=$(( ${SITE_CLONE_QUOTA_MB:-100} * 1024 * 1024 ))
        [ "$quota_bytes" -gt "$need_bytes" ] && need_bytes=$quota_bytes
    fi
    need_bytes=$(( need_bytes + need_bytes / 10 ))
    if ! randomhtml_check_free_space "$need_bytes"; then
        cd /opt/ 2>/dev/null || true
        rm -rf "$clone_root" 2>/dev/null
        SELFSTEAL_WORK_DIR=""
        return 1
    fi

    local wget_args=(--page-requisites --convert-links --adjust-extension
        --no-host-directories --directory-prefix="$clone_root"
        -e robots=off -U "$SITE_CLONE_UA"
        --header="Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
        --header="Accept-Language: en-US,en;q=0.9"
        --connect-timeout=15 --timeout=60 --tries=2 -q)
    if [ "$clone_sections" = "y" ]; then
        wget_args+=(--recursive --level=2 "-Q${SITE_CLONE_QUOTA_MB:-100}m")
    fi
    randomhtml_start_spinner "${LANG[SITE_CLONE_DOWNLOADING_FULL]}"
    wget "${wget_args[@]}" "$site_url"
    local wget_rc=$?
    randomhtml_stop_spinner

    # In recursive mode individual resources routinely fail (404/429, the
    # quota cutting the run short) — that must not discard the main page,
    # so judge by the downloaded files, not by the exit code
    if [ ! -f index.html ]; then
        main_html=$(find . -type f -name "*.html" | sort | head -n 1)
        if [ -n "$main_html" ] && [ "$main_html" != "./index.html" ]; then
            cp "$main_html" index.html
        fi
    fi
    if [ ! -s index.html ]; then
        randomhtml_fail "${LANG[SITE_CLONE_EMPTY]}"
        return 1
    fi
    if [ "$wget_rc" -ne 0 ]; then
        printf "${COLOR_YELLOW}${LANG[SITE_CLONE_PARTIAL]}${COLOR_RESET}\n" "$wget_rc"
    fi

    local downloaded_mb
    downloaded_mb=$(du -sk . 2>/dev/null | cut -f1 | awk '{printf "%.1f", $1/1024}')
    printf "${COLOR_GREEN}${LANG[SITE_CLONE_ACTUAL]}${COLOR_RESET}\n" "${downloaded_mb}M"

    # Local: randomhtml_apply still sees it (dynamic scope), and a template
    # installed later in the same session no longer shows under this URL.
    local TEMPLATE_DISPLAY_NAME="$site_url"
    RandomHTML="."
    randomhtml_apply
    local apply_rc=$?

    cd /opt/ 2>/dev/null || true
    rm -rf "$clone_root" 2>/dev/null
    SELFSTEAL_WORK_DIR=""
    return "$apply_rc"
}
