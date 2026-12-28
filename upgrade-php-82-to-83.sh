#!/usr/bin/env bash

# Upgrades PHP on a server that was deployed with install-blesta.sh.
# Safe to re-run: every step checks or re-applies its own result.
#
# The whole script runs inside main(), called on the last line, so that bash
# parses all of it before running anything (see install-blesta.sh; this is
# what makes curl | bash safe).
main() {

# PHP versions, as used in Remi's package names and paths (82 = PHP 8.2)
OLD_VER=82
NEW_VER=83

# Oldest Blesta major version known to support the new PHP version
MIN_BLESTA_MAJOR=6

# Everything below is derived from the versions above
OLD_NAME="PHP ${OLD_VER:0:1}.${OLD_VER:1}"
NEW_NAME="PHP ${NEW_VER:0:1}.${NEW_VER:1}"
OLD_BIN=/usr/bin/php${OLD_VER}
NEW_BIN=/usr/bin/php${NEW_VER}
OLD_ETC=/etc/opt/remi/php${OLD_VER}
NEW_ETC=/etc/opt/remi/php${NEW_VER}
OLD_SOCK=/var/opt/remi/php${OLD_VER}/run/php-fpm/www.sock
NEW_SOCK=/var/opt/remi/php${NEW_VER}/run/php-fpm/www.sock
OLD_FPM=php${OLD_VER}-php-fpm
NEW_FPM=php${NEW_VER}-php-fpm
PHP_LINK=/usr/local/bin/php
BLESTA_DIR=/home/blesta/public_html
# Backups go in a directory named after this, plus a timestamp. The .latest file
# holds the name of the one that belongs to the most recent upgrade.
BACKUP_PREFIX=/root/php-upgrade-${OLD_VER}-to-${NEW_VER}
# Regular expressions: the PHP binaries, and the start of a line up to anything
# that is not in a comment line
OLD_BIN_RE="${OLD_BIN//./\\.}([^0-9]|\$)"
NEW_BIN_RE="${NEW_BIN//./\\.}([^0-9]|\$)"
ACTIVE_RE='^[[:space:]]*([^#[:space:]].*)?'

usage() {
    echo "Usage: upgrade-php-${OLD_VER}-to-${NEW_VER}.sh [options]"
    echo
    echo "Upgrades a server deployed with install-blesta.sh from $OLD_NAME to $NEW_NAME."
    echo "If it was interrupted, run it again to continue."
    echo
    echo "  -y, --yes                Do not prompt; required when there is no terminal"
    echo "  --ignore-blesta-version  Continue even if Blesta is older than $MIN_BLESTA_MAJOR.0, or its"
    echo "                           version cannot be determined"
    echo "  --remove-old             Remove the $OLD_NAME packages once the upgrade has"
    echo "                           succeeded (they are kept by default, for rollback)"
    echo "  --rollback               Go back to $OLD_NAME: restore the Apache configuration, $PHP_LINK"
    echo "                           and the cron job as they were before the upgrade"
    echo "  -h, --help               Show this help"
}

warn() {
    echo -e "\e[1;33mWARNING: $*\e[0m" >&2
}

die() {
    echo -e "\e[1;31mERROR: $*\e[0m" >&2
    exit 1
}

# Ask for a 'y'; always succeeds with --yes
confirm() {
    local response
    [ "$assume_yes" = 1 ] && return 0
    echo -e "\e[1;31m"
    echo "$1 (Type 'y' to proceed)"
    echo -e "\e[0m"
    read response || return 1
    [ "${response,,}" = "y" ]
}

assume_yes=0
ignore_blesta_version=0
remove_old=0
rollback=0
while [ $# -gt 0 ]; do
    case "$1" in
        -y|--yes) assume_yes=1 ;;
        --ignore-blesta-version) ignore_blesta_version=1 ;;
        --remove-old) remove_old=1 ;;
        --rollback) rollback=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "Unknown option: $1" ;;
    esac
    shift
done
[ "$rollback" = 1 ] && [ "$remove_old" = 1 ] && die "--rollback and --remove-old cannot be combined."

# When piped (curl | bash), stdin is the script itself: reattach to the
# terminal for the prompts, or detach completely if there won't be any.
if [ "$assume_yes" = 1 ]; then
    exec < /dev/null
elif [ ! -t 0 ]; then
    if (exec < /dev/tty) 2>/dev/null; then
        exec < /dev/tty
    else
        die "No terminal is available for prompts. Re-run with --yes to continue without prompting."
    fi
fi

## Helpers

# Runs on every exit: never leave a probe file in a web root
cleanup() {
    local file
    for file in "${probe_files[@]}"; do
        rm -f -- "$file"
    done
    [ -n "$work_dir" ] && rm -rf -- "$work_dir"
}

# Set "found" to the files among the arguments that contain an uncommented or
# commented match of a pattern. "$1" is a grep option: -F or -E. Files that
# belong to Remi's PHP packages are skipped: they only describe that package's
# own version, and rpm manages them.
find_matches() {
    local option=$1 pattern=$2 matches file
    shift 2
    found=()
    [ $# -gt 0 ] || return 0
    matches=$(grep -l "$option" -e "$pattern" -- "$@")
    [ $? -le 1 ] || die "Could not search the configuration files (see above)."
    [ -n "$matches" ] || return 0
    while IFS= read -r file; do
        rpm -qf --qf '%{NAME}\n' -- "$file" 2>/dev/null | grep -qE '^php[0-9]+-' || found+=("$file")
    done <<< "$matches"
}

# Set "apache_confs" to every file that Apache really loads, with symlinks
# resolved. Fails if the configuration is not valid.
list_apache_confs() {
    local list
    list=$(httpd -t -D DUMP_INCLUDES 2>/dev/null) || return 1
    mapfile -t apache_confs < <(sed -nE 's/^ *\(([0-9]+|\*)\) (\/.*)$/\2/p' <<< "$list" | xargs -r -d '\n' realpath | sort -u)
    [ "${#apache_confs[@]}" -gt 0 ]
}

# Set "found" to the loaded Apache files that contain a string
apache_files_with() {
    list_apache_confs || die "The Apache configuration cannot be read. Check: httpd -t"
    find_matches -F "$1" "${apache_confs[@]}"
}

# Set "refs" to the lines, other than comments, that still mention the old PHP version,
# in the Apache configuration or (with "system") in cron and systemd files
old_refs() {
    local files=() paths=() path
    if [ "$1" = system ]; then
        for path in /etc/crontab /etc/cron.d /var/spool/cron /etc/systemd/system; do
            [ -e "$path" ] && paths+=("$path")
        done
        # Overrides for the old service itself don't matter to anything else
        path=$(find -L "${paths[@]}" -type f -not -path "*/$OLD_FPM.service.d/*") \
            || die "Could not list the cron and systemd files."
        [ -n "$path" ] && mapfile -t files < <(xargs -d '\n' realpath <<< "$path" | sort -u)
    else
        list_apache_confs || die "The Apache configuration cannot be read. Check: httpd -t"
        files=("${apache_confs[@]}")
    fi
    refs=
    find_matches -E "${ACTIVE_RE}php${OLD_VER}([^0-9]|\$)" "${files[@]}"
    [ "${#found[@]}" -gt 0 ] && refs=$(grep -HE "${ACTIVE_RE}php${OLD_VER}([^0-9]|\$)" -- "${found[@]}")
    return 0
}

# Write the crontab of user blesta to a file. Returns 1 if there is none.
read_crontab() {
    LC_ALL=C crontab -u blesta -l > "$1" 2> "$work_dir/crontab-error" && return 0
    grep -q 'no crontab for' "$work_dir/crontab-error" && return 1
    cat "$work_dir/crontab-error" >&2
    die "Could not read the crontab of user blesta."
}

# Install a crontab for user blesta and check that it really was installed
write_crontab() {
    [ -s "$1" ] || return 1
    crontab -u blesta - < "$1" && read_crontab "$work_dir/crontab-check" && cmp -s "$1" "$work_dir/crontab-check"
}

# Replace a file in one step, so an interruption can't leave half of it
install_file() {
    local temp=$2.php-upgrade-tmp
    cp --preserve=all -- "$1" "$temp" && mv -f -- "$temp" "$2" && cmp -s -- "$1" "$2"
}

# Write standard input to a file in one step
write_file() {
    cat > "$1.tmp" && mv -f -- "$1.tmp" "$1"
}

# Set "last_dir" and "last_state" to the backup directory of the most recent
# upgrade and how far it got: in-progress, complete or rolled-back
find_last_backup() {
    last_dir=
    last_state=
    [ -f "$BACKUP_PREFIX.latest" ] || return 0
    last_dir=$(< "$BACKUP_PREFIX.latest")
    [ -f "$last_dir/state" ] || die "$BACKUP_PREFIX.latest does not point to a usable backup. Remove it to start over; rolling back is then only possible by hand."
    last_state=$(< "$last_dir/state")
}

new_backup_dir() {
    BACKUP_DIR=$(mktemp -d "$BACKUP_PREFIX-$(date +%Y%m%d-%H%M%S)-XXXXXX") || die "Could not create a backup directory in /root."
}

set_state() {
    echo "$1" | write_file "$BACKUP_DIR/state" || die "Could not write to $BACKUP_DIR."
}

# set_value FILE KEY VALUE [DEFAULT]
# Set "KEY = VALUE", uncommenting or appending the line if necessary. If
# DEFAULT is given, a value that is neither DEFAULT nor VALUE was chosen by an
# admin (e.g. between two runs of this script) and is left alone.
set_value() {
    local file=$1 key=$2 value=$3 default=$4 current
    local re=${key//./\\.}
    re=${re//\[/\\[}
    re=${re//\]/\\]}
    current=$(sed -n "s|^$re *= *||p" "$file" | sed 's/[[:space:]]*$//' | tail -n 1)
    [ "$current" = "$value" ] && return 0

    if [ -n "$current" ] && [ -n "$default" ] && [ "$current" != "$default" ]; then
        echo "Keeping existing $key = $current in $file (the installer uses $value)."
        return 0
    elif grep -q "^$re *=" "$file"; then
        sed -i --follow-symlinks "s|^$re *=.*|$key = $value|" "$file"
    elif grep -q "^;$re *=" "$file"; then
        sed -i --follow-symlinks "0,/^;$re *=/s|^;$re *=.*|$key = $value|" "$file"
    else
        echo "$key = $value" >> "$file"
    fi
    grep -qxF "$key = $value" "$file" || die "Could not set $key in $file. $switch_status"
}

# Write the loaded modules of a PHP binary to a file, one per line, without
# the section headings
php_modules() {
    "$1" -m > "$work_dir/modules" 2>/dev/null || return 1
    grep -vE '^(\[.*|[[:space:]]*)$' "$work_dir/modules" | LC_ALL=C sort -u > "$2"
    [ -s "$2" ]
}

# Write every uncommented setting under a PHP config directory to a file, as
# "file:setting", with the version masked so that only real differences show up
effective_settings() {
    (cd "$1" && grep -RHvE --include='*.ini' --include='*.conf' '^[[:space:]]*([;#]|$)' .) > "$work_dir/settings" \
        || warn "Not every file in $1 could be read, so the list of differences may be incomplete."
    sed -E "s/php$2([^0-9]|\$)/phpNN\1/g; s/[[:space:]]+\$//" "$work_dir/settings" | LC_ALL=C sort > "$3"
}

## Helpers that test what Apache is really serving

# Set "targets" to the virtual hosts, in the given files, that use the
# given FPM socket, as "scheme|name|port|address|document root"
find_targets() {
    local socket=$1 addr name root ssl port scheme
    shift
    targets=()
    [ $# -gt 0 ] || return 0
    while IFS='|' read -r addr name root ssl; do
        port=80
        [[ $addr =~ :([0-9]+)$ ]] && port=${BASH_REMATCH[1]} && addr=${addr%:*}
        scheme=http
        if [ "$ssl" = 1 ] || [ "$port" = 443 ]; then
            scheme=https
        fi
        [[ $addr = '*' || $addr = _default_ ]] && addr=127.0.0.1
        root=$(realpath -- "$root" 2>/dev/null) || continue
        targets+=("$scheme|${name:-localhost}|$port|$addr|$root")
    done < <(awk -v socket="$socket" '
        /^[[:space:]]*#/ { next }
        { sub(/\r$/, ""); directive = tolower($1); value = $0
          sub(/^[[:space:]]*[^[:space:]]+[[:space:]]*/, "", value); sub(/[[:space:]]+$/, "", value) }
        directive == "<virtualhost" { addr = $2; sub(/>.*/, "", addr); name = root = ""; ssl = used = 0 }
        directive == "servername" { name = value; gsub(/"/, "", name); sub(/^https?:\/\//, "", name); sub(/:[0-9]+$/, "", name) }
        directive == "documentroot" { root = value; gsub(/"/, "", root) }
        directive == "sslengine" { ssl = (tolower($2) == "on") }
        index($0, socket) { used = 1 }
        directive == "</virtualhost>" && used { print addr "|" name "|" root "|" ssl }
    ' "$@" | sort -u)
}

# Request a path from a target, on this server and without falling back to
# anything else. Prints the HTTP status; fails if there was no full response.
fetch() {
    local scheme name port addr root
    IFS='|' read -r scheme name port addr root <<< "$1"
    curl -sk --noproxy '*' -m 30 -o "$work_dir/body" -w '%{http_code}' \
        --resolve "$name:$port:$addr" "$scheme://$name:$port$2"
}

# Put a small PHP file with a random name in the web root of the given targets.
# It is written as the owner of that directory, never as root.
create_probes() {
    local target root
    for target in "$@"; do
        root=${target##*|}
        [ -n "${probe_files[$root]}" ] && continue
        # In case an earlier run was killed
        rm -f -- "$root"/php-upgrade-probe-????????????????.php
        # Register it first, so that cleanup can't miss it. noclobber: never
        # write to something that is already there.
        probe_files[$root]=$root/php-upgrade-probe-$probe_token.php
        printf '%s' "<?php echo '$probe_token:' . PHP_MAJOR_VERSION . PHP_MINOR_VERSION . ':' . (int) extension_loaded('ionCube Loader');" \
            | runuser -u "$(stat -c %U -- "$root")" -- bash -c 'set -o noclobber; umask 022; cat > "$1"' bash "${probe_files[$root]}" \
            || warn "Could not create a test file in $root."
    done
}

# Print the PHP version that a target runs (e.g. 83), or "redirect", or a
# description of what went wrong
probe() {
    local root=${1##*|} status body
    status=$(fetch "$1" "/${probe_files[$root]##*/}") || { echo "no response"; return; }
    body=$(tr -d '\0' < "$work_dir/body" | head -c 200)
    if [[ $status = 200 && $body =~ ^$probe_token:([0-9]+):1$ ]]; then
        echo "${BASH_REMATCH[1]}"
    elif [[ $status = 200 && $body =~ ^$probe_token:([0-9]+):0$ ]]; then
        echo "PHP ${BASH_REMATCH[1]} without ionCube Loader"
    elif [[ $status = 30[1278] ]]; then
        echo "redirect"
    else
        echo "HTTP $status, not the output of the test file"
    fi
}

# Set "working" to the targets that run a given PHP version. Fails unless at
# least one of them is a virtual host of Blesta.
find_working() {
    local want=$1 target result blesta=1
    working=()
    create_probes "${targets[@]}"
    for target in "${targets[@]}"; do
        result=$(probe "$target")
        if [ "$result" = "$want" ]; then
            working+=("$target")
            [ "${target##*|}" = "$BLESTA_DIR" ] && blesta=0
        else
            echo "  $(target_url "$target") $result"
        fi
    done
    return $blesta
}

has_blesta_target() {
    local target
    for target in "${targets[@]}"; do
        [ "${target##*|}" = "$BLESTA_DIR" ] && return 0
    done
    return 1
}

# Check that everything that worked before the upgrade runs a given PHP version
# and that Blesta responds as it did then. Uses "working" and the baseline.
# Retries, because old Apache processes may still be finishing.
verify_site() {
    local want=$1 try target result failed
    create_probes "${working[@]}"
    for try in 1 2 3 4 5 6; do
        [ "$try" = 1 ] || sleep 2
        failed=
        for target in "${working[@]}"; do
            result=$(probe "$target")
            [ "$result" = "$want" ] || failed+="  $(target_url "$target") should run PHP ${want:0:1}.${want:1}, but: $result"$'\n'
        done
        if [[ $baseline_status =~ ^[234] ]]; then
            result=$(fetch "$baseline_target" /) || result="no response"
            [ "$result" = "$baseline_status" ] || failed+="  $(target_url "$baseline_target") should answer with HTTP $baseline_status, but: $result"$'\n'
        fi
        [ -z "$failed" ] && return 0
    done
    echo "$failed"
    return 1
}

target_url() {
    local scheme name port addr root
    IFS='|' read -r scheme name port addr root <<< "$1"
    echo "$scheme://$name:$port/"
}

# Record how the Blesta site answers, preferring https
measure_baseline() {
    local scheme target
    for scheme in https http; do
        for target in "${working[@]}"; do
            [[ $target = "$scheme|"* && ${target##*|} = "$BLESTA_DIR" ]] || continue
            baseline_target=$target
            baseline_status=$(fetch "$target" /)
            return
        done
    done
}

# The baseline file is written just before the first Apache file is changed, so
# it also tells whether this script switched Apache at all
load_baseline() {
    { read -r baseline_target; read -r baseline_status; mapfile -t working; } < "$1/baseline"
    [ "${#working[@]}" -gt 0 ] || die "$1/baseline is not usable."
}

## Going back to the old version

# Restore the Apache files that were switched and prove that everything works
# on the old PHP version as it did before. Files that were edited since are only
# overwritten if "$1" is "overwrite".
restore_apache() {
    local original file failed=0
    while IFS= read -r original; do
        file=${original#"$BACKUP_DIR/apache-original"}
        if cmp -s -- "$original" "$file"; then
            continue
        elif [ "$1" = overwrite ] || cmp -s -- "$BACKUP_DIR/apache-switched$file" "$file"; then
            echo "  $file"
            install_file "$original" "$file" || { warn "Could not restore $file"; failed=1; }
        else
            warn "$file was edited in the meantime and was not restored."
            failed=1
        fi
    done < <(find "$BACKUP_DIR/apache-original" -type f | sort)
    [ "$failed" = 0 ] || return 1

    systemctl unmask "$OLD_FPM" && systemctl enable "$OLD_FPM" && systemctl start "$OLD_FPM" && [ -S "$OLD_SOCK" ] \
        || { warn "$OLD_FPM is not running. Check: journalctl -u $OLD_FPM"; return 1; }
    apachectl configtest || { warn "The restored Apache configuration is not valid."; return 1; }
    systemctl reload-or-restart httpd && systemctl is-active --quiet httpd \
        || { warn "Apache did not reload. Check: systemctl status httpd"; return 1; }

    verify_site "$OLD_VER" || { warn "The Apache configuration was restored, but the site does not work as it did before the upgrade."; return 1; }
}

# Leave the new FPM alone if it was in use before the upgrade, or still is
stop_new_fpm() {
    apache_files_with "$NEW_SOCK"
    if [ "${#found[@]}" -gt 0 ] || [ -f "$BACKUP_DIR/new-fpm-was-enabled" ]; then
        echo "$NEW_FPM was left running, because it is used by something other than this upgrade."
    else
        systemctl disable --now "$NEW_FPM" || warn "Could not stop $NEW_FPM."
    fi
}

# Used when the cut-over fails
restore_apache_and_die() {
    echo "Restoring the Apache configuration..."
    if restore_apache; then
        stop_new_fpm
        set_state rolled-back
        die "$1 The Apache configuration was restored and the site runs on $OLD_NAME again. $NEW_NAME is installed but not in use."
    fi
    die "$1 GOING BACK TO $OLD_NAME DID NOT FULLY SUCCEED EITHER (see above), so the site may be down. $OLD_NAME was not removed. The original files are in $BACKUP_DIR/apache-original; restore them by hand, or fix the problem and run this script with --rollback."
}

do_rollback() {
    local original file link link_before switched=0 edited=()
    find_last_backup
    [ -n "$last_dir" ] || die "There is no upgrade to roll back: $BACKUP_PREFIX.latest does not exist."
    BACKUP_DIR=$last_dir
    [ -x "$OLD_BIN" ] && rpm -q "$OLD_FPM" > /dev/null 2>&1 || die "The $OLD_NAME packages were removed, so a rollback is not possible. Reinstall them first."

    if [ -f "$BACKUP_DIR/baseline" ]; then
        switched=1
        load_baseline "$BACKUP_DIR"
    else
        # Stopped before the cut-over. Don't assume what is being served now.
        apache_files_with "$OLD_SOCK"
        find_targets "$OLD_SOCK" "${found[@]}"
        find_working "$OLD_VER" || die "The upgrade in $BACKUP_DIR never switched Apache, so there is nothing to restore, but Blesta does not run on $OLD_NAME now. If Apache was changed by hand, change it back by hand. Nothing has been changed."
    fi

    # Look for later edits before changing anything
    if [ "$switched" = 1 ]; then
        while IFS= read -r original; do
            file=${original#"$BACKUP_DIR/apache-original"}
            cmp -s -- "$original" "$file" || cmp -s -- "$BACKUP_DIR/apache-switched$file" "$file" || edited+=("$file")
        done < <(find "$BACKUP_DIR/apache-original" -type f | sort)
    fi
    if [ -f "$BACKUP_DIR/crontab-original" ]; then
        read_crontab "$work_dir/crontab"
        cmp -s "$BACKUP_DIR/crontab-original" "$work_dir/crontab" || cmp -s "$BACKUP_DIR/crontab-switched" "$work_dir/crontab" \
            || edited+=("the crontab of user blesta")
    fi

    echo "This will go back to $OLD_NAME, using the backup in $BACKUP_DIR."
    if [ "${#edited[@]}" -gt 0 ]; then
        echo "These were edited after the upgrade:"
        printf '  %s\n' "${edited[@]}"
        [ "$assume_yes" = 1 ] && die "Rolling back would undo those edits. Run --rollback without --yes to confirm that. Nothing has been changed."
        confirm "Undo those edits too? The current versions will be saved in $BACKUP_DIR/before-rollback." || die "Not confirmed. Nothing has been changed."
        mkdir -p "$BACKUP_DIR/before-rollback" || die "Could not write to $BACKUP_DIR."
        for file in "${edited[@]}"; do
            if [ -f "$file" ]; then
                cp --preserve=all --parents -- "$file" "$BACKUP_DIR/before-rollback/" || die "Could not save $file. Nothing has been changed."
            fi
        done
        if [ -f "$work_dir/crontab" ]; then
            cp "$work_dir/crontab" "$BACKUP_DIR/before-rollback/crontab" || die "Could not save the crontab. Nothing has been changed."
        fi
    else
        confirm "Roll back to $OLD_NAME?" || die "Not confirmed. Nothing has been changed."
    fi

    if [ "$switched" = 1 ]; then
        echo "Restoring the Apache configuration..."
        restore_apache overwrite || die "The rollback did not succeed (see above). $NEW_FPM was left running. The original files are in $BACKUP_DIR/apache-original."
    fi

    if [ -f "$BACKUP_DIR/php-link-original" ]; then
        link=$(readlink "$PHP_LINK")
        link_before=$(< "$BACKUP_DIR/php-link-original")
        if [ "$link" != "$NEW_BIN" ]; then
            [ "$link" = "$link_before" ] || warn "$PHP_LINK was changed after the upgrade. Leaving it alone."
        elif [ -n "$link_before" ]; then
            echo "Pointing $PHP_LINK back to $link_before..."
            ln -sfn "$link_before" "$PHP_LINK" || die "Could not restore $PHP_LINK. Apache already runs $OLD_NAME; fix the problem and run --rollback again."
        else
            echo "Removing $PHP_LINK, which did not exist before the upgrade..."
            rm -f "$PHP_LINK" || die "Could not remove $PHP_LINK. Apache already runs $OLD_NAME; fix the problem and run --rollback again."
        fi
    fi

    if [ -f "$BACKUP_DIR/crontab-original" ] && ! cmp -s "$BACKUP_DIR/crontab-original" "$work_dir/crontab"; then
        echo "Restoring the crontab of user blesta..."
        write_crontab "$BACKUP_DIR/crontab-original" || die "Could not restore the crontab from $BACKUP_DIR/crontab-original. Apache already runs $OLD_NAME; fix the problem and run --rollback again."
    fi

    stop_new_fpm
    set_state rolled-back
    if [ "$switched" = 1 ]; then
        echo -e "\e[32mRolled back: the site runs on $OLD_NAME again.\e[0m"
    else
        echo -e "\e[32mUpgrade cancelled: it had not switched Apache yet, and the site still runs on $OLD_NAME.\e[0m"
    fi
    echo "The $NEW_NAME packages and their configuration are still installed."
}

## Finishing an upgrade

# Stop the old FPM for good, unless another virtual host still uses it
retire_old_fpm() {
    rpm -q "$OLD_FPM" > /dev/null 2>&1 || return 0
    old_refs apache
    if [ -n "$refs" ]; then
        echo "$refs"
        warn "The Apache settings above still use $OLD_NAME, so $OLD_FPM was left running."
        return 0
    fi
    if systemctl is-active --quiet "$OLD_FPM"; then
        echo "Stopping $OLD_FPM..."
        # Let requests that were already running on the old version finish
        sleep 5
    fi
    # Remi's package makes httpd.service want this service, so disabling it is
    # not enough: every Apache restart would start it again. Mask it as well.
    systemctl disable --now "$OLD_FPM" && systemctl mask "$OLD_FPM" && ! systemctl is-active --quiet "$OLD_FPM" \
        || die "Could not stop and mask $OLD_FPM. $NEW_NAME is in use; fix the problem and re-run this script."
}

remove_old_packages() {
    local all_refs
    if ! rpm -qa "php${OLD_VER}*" | grep -q .; then
        echo "The $OLD_NAME packages are already removed."
        return 0
    fi
    old_refs apache
    all_refs=$refs
    old_refs system
    all_refs+=${all_refs:+${refs:+$'\n'}}$refs
    if [ -n "$all_refs" ]; then
        echo "$all_refs"
        warn "The lines above still use $OLD_NAME, so its packages were NOT removed. Update them and re-run with --remove-old."
        return 1
    fi
    echo "Removing the $OLD_NAME packages..."
    [ -n "$BACKUP_DIR" ] || new_backup_dir
    cp -a --parents "$OLD_ETC" "$BACKUP_DIR/" || die "Could not back up $OLD_ETC; $OLD_NAME was not removed."
    # Don't leave the mask behind for a service that no longer exists
    systemctl unmask "$OLD_FPM"
    if ! dnf remove -y "php${OLD_VER}" "php${OLD_VER}-*" 9>&-; then
        systemctl mask "$OLD_FPM"
        die "Could not remove the $OLD_NAME packages. The upgrade itself is complete."
    fi
    echo "$OLD_NAME removed. Its configuration was saved in $BACKUP_DIR$OLD_ETC."
}

## Pre-flight checks: nothing is changed until all of these pass

[ "$EUID" -eq 0 ] || die "Please run as root."

for command in curl flock runuser; do
    command -v "$command" > /dev/null || die "$command is required. Install it first (dnf install curl util-linux)."
done

# One run at a time. The lock is released when this script exits (dnf gets
# 9>&- below, so that nothing it starts can keep holding it).
exec 9> /run/upgrade-php.lock && flock -n 9 || die "Another run of this script is still in progress."

# -g: these must still exist when cleanup runs, after main() has exited
declare -gA probe_files=()
probe_token=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
trap cleanup EXIT
trap 'echo "Interrupted. Run this script again to continue, or with --rollback to go back." >&2; exit 130' INT TERM HUP
work_dir=$(mktemp -d) || die "Could not create a temporary directory."

almarelease=$(cat /etc/almalinux-release 2>/dev/null)
[[ $almarelease =~ release\ (8|9|10)(\.|\ |$) ]] || die "Not running AlmaLinux 8, 9, or 10."
echo "Running AlmaLinux ${BASH_REMATCH[1]}"

id blesta > /dev/null 2>&1 && [ -e "$BLESTA_DIR/config/blesta.php" ] \
    || die "No Blesta installation found in $BLESTA_DIR."
# /home may be a symlink; document roots are compared as real paths
BLESTA_DIR=$(realpath "$BLESTA_DIR") || die "Could not resolve $BLESTA_DIR."

if [ "$rollback" = 1 ]; then
    do_rollback
    exit 0
fi

apachectl configtest \
    || die "The current Apache configuration is not valid. Fix that first, or use --rollback if this happened during an upgrade."

find_last_backup
read_crontab "$work_dir/crontab"
apache_files_with "$OLD_SOCK"
old_files=("${found[@]}")
find_targets "$OLD_SOCK" "${old_files[@]}"
resume=0
[ "$last_state" = in-progress ] && [ -f "$last_dir/baseline" ] && resume=1

# Blesta was already switched, and not by an unfinished run: only check that
# all of it is in order
if [ "$resume" = 0 ] && ! has_blesta_target; then
    apache_files_with "$NEW_SOCK"
    find_targets "$NEW_SOCK" "${found[@]}"
    has_blesta_target \
        || die "No Apache virtual host for $BLESTA_DIR uses $OLD_SOCK, so this server was not set up by install-blesta.sh or has been changed since."
    problems=()
    "$NEW_BIN" -r 'exit(0);' > /dev/null 2>&1 || problems+=("$NEW_BIN does not run")
    systemctl is-active --quiet httpd || problems+=("httpd is not running")
    systemctl is-active --quiet "$NEW_FPM" && systemctl is-enabled --quiet "$NEW_FPM" || problems+=("$NEW_FPM is not running and enabled")
    [ -e "$PHP_LINK" ] && [ "$(readlink "$PHP_LINK")" != "$OLD_BIN" ] || problems+=("$PHP_LINK is missing or still points to $OLD_BIN")
    grep -qE "$ACTIVE_RE$OLD_BIN_RE" "$work_dir/crontab" && problems+=("the crontab of user blesta still uses $OLD_BIN")
    grep -qE "$ACTIVE_RE$NEW_BIN_RE.*index\.php" "$work_dir/crontab" || problems+=("the crontab of user blesta has no Blesta cron job that uses $NEW_BIN")
    find_working "$NEW_VER" || problems+=("Apache could not be shown to run Blesta's files with $NEW_NAME")
    if [ "${#problems[@]}" -gt 0 ]; then
        echo "Apache is configured to run Blesta on $NEW_NAME, but:"
        printf '  %s\n' "${problems[@]}"
        die "Fix this by hand and re-run this script, or use --rollback if this script did the upgrade. Nothing has been changed."
    fi
    # Finish this if it was undone or never completed
    if [ "$(systemctl is-enabled "$OLD_FPM" 2>/dev/null)" != masked ]; then
        retire_old_fpm
    fi
    echo -e "\e[32mThis server already runs $NEW_NAME ($("$NEW_BIN" -r 'echo PHP_VERSION;')). Nothing to upgrade.\e[0m"
    if [ "$remove_old" = 1 ]; then
        remove_old_packages || exit 1
    fi
    exit 0
fi

[ -x "$OLD_BIN" ] && [ -f "$OLD_ETC/php.ini" ] && [ -f "$OLD_ETC/php-fpm.d/www.conf" ] \
    && rpm -q "$OLD_FPM" > /dev/null 2>&1 \
    || die "No $OLD_NAME deployment made by install-blesta.sh was found ($OLD_BIN, $OLD_ETC, $OLD_FPM)."

# What to say about the state of the server if something fails from here on
switch_status="Nothing has been switched."
if [ "$resume" = 1 ]; then
    echo "Continuing the earlier upgrade in $last_dir."
    switch_status="Apache may already be configured for $NEW_NAME; re-run this script to finish, or use --rollback to go back."
fi

# Blesta version. The define() in Blesta's own code is in an encoded file, so
# use two plain ones: manifest.json has the exact release, and the upgrade
# mappings list every release that changed the database. Neither can be newer
# than the installed files (the last mapping may be a little older, and so
# would a manifest be that was not updated), so the highest one is right.
blesta_version=$({
    head -c 500 "$BLESTA_DIR/manifest.json" | grep -oE '"version"[[:space:]]*:[[:space:]]*"[0-9][^"]*"' | head -n 1
    grep -oE "^[[:space:]]*'[0-9][^']*'[[:space:]]*=>[[:space:]]*'[0-9][^']*'" "$BLESTA_DIR/components/upgrades/tasks/mappings.php"
    } 2>/dev/null | sed -E "s/.*[\"']([0-9][^\"']*)[\"']\$/\1/" | sort -V | tail -n 1)
if [[ $blesta_version =~ ^([0-9]+)\.[0-9] ]]; then
    echo "Blesta version: $blesta_version"
    if [ "${BASH_REMATCH[1]}" -lt "$MIN_BLESTA_MAJOR" ]; then
        if [ "$ignore_blesta_version" != 1 ]; then
            die "Blesta $blesta_version is not known to support $NEW_NAME. Upgrade Blesta to $MIN_BLESTA_MAJOR.0 or later first, or override with --ignore-blesta-version."
        fi
        warn "Blesta $blesta_version is not known to support $NEW_NAME. Continuing because of --ignore-blesta-version."
    fi
else
    warn "Could not determine the Blesta version. $NEW_NAME needs Blesta $MIN_BLESTA_MAJOR.0 or later; the installed version is shown in the Blesta staff area."
    if [ "$ignore_blesta_version" != 1 ]; then
        [ "$assume_yes" = 1 ] && die "Check the version, then re-run with --ignore-blesta-version."
        confirm "Are you sure that this is Blesta $MIN_BLESTA_MAJOR.0 or later?" || die "Not confirmed. Nothing has been changed."
    fi
fi

echo
echo "This will install $NEW_NAME next to $OLD_NAME, switch Apache, the command line and"
echo "Blesta's cron job over to it, and then stop $OLD_NAME."
echo "Back up your server (or take a snapshot) before continuing."
confirm "Upgrade from $OLD_NAME to $NEW_NAME?" || die "Not confirmed. Nothing has been changed."

# Record what works now, to compare with after the switch. If this can't be
# tested, neither can the result or a rollback, so stop here. An unfinished run
# must still meet what was recorded when it started.
if [ "$resume" = 1 ]; then
    load_baseline "$last_dir"
else
    echo "Testing the site on $OLD_NAME. Virtual hosts that do not run PHP themselves are listed here:"
    find_working "$OLD_VER" \
        || die "No virtual host of Blesta could be shown to run $OLD_NAME, so the upgrade could not be verified. This server must be able to reach its own Blesta site (see the reasons above). Nothing has been changed."
    measure_baseline
    [[ $baseline_status =~ ^[234] ]] \
        || warn "Blesta does not work properly now (HTTP $baseline_status), so its response cannot be compared after the switch. Check the site yourself."
fi

# Continue in the directory of an unfinished run, so that --rollback finds the
# original of everything in one place. Other backups are never changed.
if [ "$last_state" = in-progress ]; then
    BACKUP_DIR=$last_dir
else
    new_backup_dir
    # Something else may already use the new version; a rollback must not stop
    # it. Checked before the packages are installed, as they may enable it.
    systemctl is-enabled --quiet "$NEW_FPM" 2>/dev/null && touch "$BACKUP_DIR/new-fpm-was-enabled"
    set_state in-progress
    echo "$BACKUP_DIR" | write_file "$BACKUP_PREFIX.latest" || die "Could not write to $BACKUP_PREFIX.latest."
fi

## Install and configure the new version. The site stays on the old one.

echo "Installing $NEW_NAME..."
# Same extensions as install-blesta.sh
dnf install php${NEW_VER}-php-{cli,pdo,fpm,zip,gd,xml,mysqlnd,opcache,mbstring,bcmath,pear,gmp,intl,imap,pecl-mailparse,ioncube-loader,soap,pecl-redis6} -y 9>&- \
    || die "Could not install the $NEW_NAME packages. $switch_status"

echo "Configuring $NEW_NAME..."
PHP_INI_PATH=$NEW_ETC/php.ini
PHP_WWW_PATH=$NEW_ETC/php-fpm.d/www.conf
for file in "$PHP_INI_PATH" "$PHP_WWW_PATH"; do
    if [ ! -e "$BACKUP_DIR$file" ]; then
        cp -L --preserve=all --parents "$file" "$BACKUP_DIR/" || die "Could not back up $file to $BACKUP_DIR. $switch_status"
    fi
done

# Same php.ini settings as install-blesta.sh
set_value "$PHP_INI_PATH" memory_limit 512M 128M
set_value "$PHP_INI_PATH" max_execution_time 120 30
set_value "$PHP_INI_PATH" max_input_vars 8000 1000
set_value "$PHP_INI_PATH" expose_php Off On
set_value "$PHP_INI_PATH" upload_max_filesize 100M 2M
set_value "$PHP_INI_PATH" post_max_size 100M 8M
set_value "$PHP_INI_PATH" register_argc_argv On Off

# Same www.conf settings as install-blesta.sh. acl_users must be commented
# out: while it is set, FPM ignores listen.owner and listen.group.
sed -i --follow-symlinks 's/^listen\.acl_users *=/;&/' "$PHP_WWW_PATH"
set_value "$PHP_WWW_PATH" user blesta
set_value "$PHP_WWW_PATH" group blesta
set_value "$PHP_WWW_PATH" listen.owner blesta
set_value "$PHP_WWW_PATH" listen.group blesta
set_value "$PHP_WWW_PATH" 'env[PATH]' /usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin /usr/local/bin:/usr/bin:/bin

echo "Verifying $NEW_NAME..."
"$NEW_BIN" -r 'exit(extension_loaded("ionCube Loader") ? 0 : 1);' \
    || die "ionCube Loader is not loaded in $NEW_NAME. $switch_status"
ioncube_version=$("$NEW_BIN" -r 'echo function_exists("ioncube_loader_version") ? ioncube_loader_version() : "unknown";')
[[ $ioncube_version =~ ^([0-9]+)(\.|$) ]] || die "Could not determine the ionCube Loader version of $NEW_NAME (got: $ioncube_version). $switch_status"
[ "${BASH_REMATCH[1]}" -ge 15 ] || die "Blesta 6 needs ionCube Loader 15 or later, but $NEW_NAME has $ioncube_version. $switch_status"
echo "ionCube Loader $ioncube_version is loaded."

php_modules "$OLD_BIN" "$work_dir/old-modules" || die "Could not list the modules of $OLD_NAME. $switch_status"
php_modules "$NEW_BIN" "$work_dir/new-modules" || die "Could not list the modules of $NEW_NAME. $switch_status"
missing=$(LC_ALL=C comm -23 "$work_dir/old-modules" "$work_dir/new-modules") || die "Could not compare the PHP modules. $switch_status"
if [ -n "$missing" ]; then
    echo "Modules loaded in $OLD_NAME but not in $NEW_NAME:"
    echo "$missing" | sed 's/^/  /'
    echo "$OLD_NAME packages without an installed $NEW_NAME counterpart:"
    for package in $(rpm -qa --qf '%{NAME}\n' "php${OLD_VER}-php-*" | sort); do
        rpm -q "php${NEW_VER}-${package#*-}" > /dev/null 2>&1 || echo "  $package"
    done
    die "Install the missing $NEW_NAME packages (or remove the modules from $OLD_NAME if unused) and re-run. $switch_status"
fi
echo "Every module loaded in $OLD_NAME is also loaded in $NEW_NAME."

# Custom settings are not migrated: show them, and let the admin act on them
# before the cut-over.
effective_settings "$OLD_ETC" "$OLD_VER" "$work_dir/old-settings"
effective_settings "$NEW_ETC" "$NEW_VER" "$work_dir/new-settings"
diff "$work_dir/old-settings" "$work_dir/new-settings" | grep '^[<>]' > "$BACKUP_DIR/config-differences.txt"
settings_differ=0
if [ -s "$BACKUP_DIR/config-differences.txt" ]; then
    settings_differ=1
    echo
    echo "Settings that differ between $OLD_ETC (<) and $NEW_ETC (>):"
    cat "$BACKUP_DIR/config-differences.txt"
    echo
    echo "Some may just be different defaults, but settings you customized yourself are NOT"
    echo "migrated. If you need any of them, add them to the files in $NEW_ETC."
fi

# install-blesta.sh leaves the ownership of these directories as packaged, so
# this script does too; just point it out if that was changed by hand.
for dir in session wsdlcache opcache; do
    old_mode=$(stat -c '%U:%G %a' "/var/opt/remi/php${OLD_VER}/lib/php/$dir" 2>/dev/null)
    new_mode=$(stat -c '%U:%G %a' "/var/opt/remi/php${NEW_VER}/lib/php/$dir" 2>/dev/null)
    if [ -n "$old_mode" ] && [ "$old_mode" != "$new_mode" ]; then
        settings_differ=1
        warn "/var/opt/remi/php${OLD_VER}/lib/php/$dir is '$old_mode' but its php${NEW_VER} counterpart is '${new_mode:-missing}'. Change the new one to match if that was intentional."
    fi
done

if [ "$settings_differ" = 1 ]; then
    confirm "Continue and switch to $NEW_NAME now? If not, edit the settings and re-run this script." \
        || die "Stopped. $switch_status Re-run this script when ready."
fi

## Cut over

# The new FPM listens on its own socket, so both versions can run side by side
echo "Starting $NEW_FPM..."
systemctl unmask "$NEW_FPM" && systemctl enable "$NEW_FPM" && systemctl reload-or-restart "$NEW_FPM" \
    && systemctl is-active --quiet "$NEW_FPM" \
    || die "$NEW_FPM did not start. Check: journalctl -u $NEW_FPM. $switch_status"
[ -S "$NEW_SOCK" ] || die "$NEW_FPM is running but is not listening on $NEW_SOCK. $switch_status"

echo "Switching Apache to $NEW_NAME..."
# First write every original and its new version to the backup directory; only
# then touch the live files
for file in "${old_files[@]}"; do
    mkdir -p "$BACKUP_DIR/apache-original${file%/*}" "$BACKUP_DIR/apache-switched${file%/*}" \
        && cp --preserve=all -- "$file" "$BACKUP_DIR/apache-original$file" \
        && cp --preserve=all -- "$file" "$BACKUP_DIR/apache-switched$file" \
        && sed -i "s|${OLD_SOCK//./\\.}|$NEW_SOCK|g" "$BACKUP_DIR/apache-switched$file" \
        && [ -s "$BACKUP_DIR/apache-switched$file" ] \
        || die "Could not back up $file to $BACKUP_DIR. $switch_status"
done
printf '%s\n' "$baseline_target" "$baseline_status" "${working[@]}" | write_file "$BACKUP_DIR/baseline" \
    || die "Could not write to $BACKUP_DIR. $switch_status"
for file in "${old_files[@]}"; do
    echo "  $file"
    install_file "$BACKUP_DIR/apache-switched$file" "$file" || restore_apache_and_die "Could not update $file."
done

# Always do this, even if there was nothing to edit: an earlier run may have
# stopped between editing the files and reloading Apache
apachectl configtest || restore_apache_and_die "The new Apache configuration is not valid."
systemctl reload-or-restart httpd && systemctl is-active --quiet httpd || restore_apache_and_die "Apache did not reload."

verify_site "$NEW_VER" || restore_apache_and_die "The site does not work on $NEW_NAME as it did on $OLD_NAME."
echo "Apache runs Blesta on $NEW_NAME with ionCube Loader ($(target_url "$baseline_target"), HTTP $baseline_status)."

echo "Pointing $PHP_LINK to $NEW_BIN..."
link_target=$(readlink "$PHP_LINK")
if [ "$link_target" = "$NEW_BIN" ]; then
    echo "It already does."
elif [ -e "$PHP_LINK" ] && [ ! -L "$PHP_LINK" ]; then
    warn "$PHP_LINK is not a symlink, so install-blesta.sh did not create it. Leaving it alone."
elif [ -n "$link_target" ] && [ "$link_target" != "$OLD_BIN" ]; then
    warn "$PHP_LINK points to $link_target, which install-blesta.sh did not set. Leaving it alone."
else
    # Empty if there was no symlink
    echo "$link_target" > "$BACKUP_DIR/php-link-original" && ln -sfn "$NEW_BIN" "$PHP_LINK" \
        || die "Could not update $PHP_LINK. Apache already uses $NEW_NAME; fix the problem and re-run."
fi

echo "Updating the cron job..."
if grep -qE "$OLD_BIN_RE" "$work_dir/crontab"; then
    # Read it again: it may have been edited since the script started
    read_crontab "$BACKUP_DIR/crontab-original" \
        && sed -E "s~$OLD_BIN_RE~$NEW_BIN\1~g" "$BACKUP_DIR/crontab-original" > "$BACKUP_DIR/crontab-switched" \
        && [ -s "$BACKUP_DIR/crontab-switched" ] \
        && [ "$(wc -l < "$BACKUP_DIR/crontab-original")" = "$(wc -l < "$BACKUP_DIR/crontab-switched")" ] \
        || die "Could not prepare the new crontab of user blesta; the current one was not changed. Apache already uses $NEW_NAME; fix the problem and re-run."
    if ! write_crontab "$BACKUP_DIR/crontab-switched"; then
        write_crontab "$BACKUP_DIR/crontab-original" || warn "The crontab could not be put back either. Restore it from $BACKUP_DIR/crontab-original."
        die "Could not update the crontab of user blesta. Apache already uses $NEW_NAME; fix the problem and re-run."
    fi
elif grep -qE "$NEW_BIN_RE" "$work_dir/crontab"; then
    echo "The cron job already uses $NEW_NAME."
else
    warn "The crontab of user blesta does not use $OLD_BIN. Check that Blesta's cron job runs with $NEW_NAME."
fi

retire_old_fpm
set_state complete

exit_code=0
if [ "$remove_old" = 1 ]; then
    remove_old_packages || exit_code=1
fi

## Summary

systemctl is-active --quiet "$NEW_FPM" && systemctl is-active --quiet httpd \
    || die "The upgrade finished, but $NEW_FPM or httpd is not running. Check: systemctl status $NEW_FPM httpd"

echo
echo -e "\e[32mUpgrade complete.\e[0m"
echo "PHP version:    $("$NEW_BIN" -r 'echo PHP_VERSION;')"
echo "ionCube Loader: $ioncube_version"
echo "$NEW_FPM:  $(systemctl is-active "$NEW_FPM"), $(systemctl is-enabled "$NEW_FPM")"
echo "$OLD_FPM:  $(systemctl is-active "$OLD_FPM" 2>/dev/null)"
echo "httpd:          $(systemctl is-active httpd)"
echo "Backups:        $BACKUP_DIR"

if rpm -q "$OLD_FPM" > /dev/null 2>&1; then
    old_refs system
    if grep -rqE '^[^#;]' "/etc/systemd/system/$OLD_FPM.service.d" 2>/dev/null; then
        refs+=$'\n'"/etc/systemd/system/$OLD_FPM.service.d (service overrides, not migrated)"
    fi
    if [ -n "$refs" ]; then
        echo
        echo "These still refer to $OLD_NAME and may need updating by hand:"
        echo "$refs" | grep .
    fi
    echo
    echo "The $OLD_NAME packages are still installed. To go back to $OLD_NAME, run this script"
    echo "again with --rollback. Once you are happy with $NEW_NAME, run it with --remove-old."
fi

exit $exit_code

}

# Call and exit on one line: after stdin is redirected, bash must never come
# back to stdin looking for more script to run.
main "$@"; exit $?
