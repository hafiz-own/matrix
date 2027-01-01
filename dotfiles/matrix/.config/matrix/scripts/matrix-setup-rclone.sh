#!/usr/bin/env bash
# Optional Matrix cloud storage setup. Only the Stowed units define mount flags.
set +x
set -Eeuo pipefail
umask 077

scripts=$(dirname -- "$(realpath -e -- "$0")")
repo=$(realpath -e -- "$scripts/../../../../..")
units="$HOME/.config/systemd/user"
config_dir="$HOME/.config/rclone"
config="$config_dir/rclone.conf"
mount_root=/home
remotes=(gdrive gdrive_ho27 mega)
scratch=
pending=
cleanup() {
    if [[ -n $pending ]]; then rm -f -- "$pending" || true; fi
    if [[ -n $scratch ]]; then rm -rf -- "$scratch"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
cancel() { echo 'Canceled.'; exit 0; }
unit_for() { printf 'rclone-%s.service' "${1//_/-}"; }

choose_action() {
    local choice
    choice=$(gum choose --header 'Matrix • Cloud Storage' \
        'Restore encrypted backup' 'Use existing configuration' \
        'Configure accounts manually' 'Create encrypted backup' \
        'Check account health' 'Cancel') || cancel
    case "$choice" in
        Restore*) action=restore ;;
        Use*) action=existing ;;
        Configure*) action=manual ;;
        Create*) action=backup ;;
        Check*) action=health ;;
        *) cancel ;;
    esac
}

dependencies() {
    local -a missing=()
    if [[ $action != backup ]]; then
        command -v rclone >/dev/null || missing+=(rclone)
        command -v jq >/dev/null || missing+=(jq)
    fi
    if [[ $action == backup || $action == restore ]]; then
        command -v age >/dev/null || missing+=(age)
    fi
    if [[ $action != backup && $action != health ]]; then
        command -v fusermount3 >/dev/null || missing+=(fuse3)
    fi
    if (( ${#missing[@]} )); then
        gum confirm "Install missing packages: ${missing[*]}?" || cancel
        sudo pacman -S --needed "${missing[@]}"
    fi
}

# Stow can point an innocuous looking directory into the public checkout.
outside_git() {
    local path
    path=$(realpath -m -- "$1") || die 'Cannot resolve path.'
    while [[ $path != / ]]; do
        [[ $path != "$repo" && $path != "$HOME/.matrix" && ! -f $path/.git && ! -f $path/.git/HEAD ]] ||
            die "Refusing a path inside the Git checkout $path. Choose a private folder such as Downloads."
        path=$(dirname -- "$path")
    done
}

check_location() {
    [[ -z ${RCLONE_CONFIG-} && ${XDG_CONFIG_HOME:-$HOME/.config} == "$HOME/.config" ]] ||
        die 'Custom configuration locations are unsupported by the Matrix units.'
    # Overrides can redirect logs, replace clients, or inject a different remote.
    [[ -z ${!RCLONE_@} ]] || die 'Unset RCLONE_* environment overrides before running Matrix setup.'
    [[ $(realpath -m -- "$config") == "$config" && ! -L $config && ! -L $config_dir ]] ||
        die 'Refusing a symlinked rclone configuration path.'
    outside_git "$config_dir"
    [[ ! -e $config_dir || ( -d $config_dir && -O $config_dir ) ]] ||
        die 'Invalid configuration directory or owner.'
    if [[ -e $config ]]; then
        [[ -f $config && -O $config && $(stat -c %h -- "$config") == 1 ]] ||
            die 'Expected a regular, unshared configuration owned by you.'
    fi
}

# Let gum size the picker to the terminal so the first row stays visible.
pick_start() {
    if [[ -d $HOME/Downloads ]]; then echo "$HOME/Downloads"; else echo "$HOME"; fi
}

backup_config() {
    [[ -s $config ]] || die 'No local rclone configuration to back up.'
    local dest output choice default
    default=$(pick_start)
    printf 'Source file: %s\n' "$config"
    if (( $# )); then
        [[ ! -L $1 && $(realpath -e -- "$1" 2>/dev/null) == "$config" ]] ||
            die "Expected the existing rclone configuration at $config."
        dest=${2:-$default}
    else
        choice=$(gum choose --header 'Where should the encrypted backup be saved?' \
            "Save in $default" 'Browse for a destination folder' 'Cancel') || cancel
        case "$choice" in
            'Save in '*) dest=$default ;;
            Browse*)
                dest=$(gum file --height 0 --all --directory --file=false \
                    --header 'Select an OUTPUT folder. The source file is already selected.' "$default") || cancel
                [[ -n $dest ]] || cancel
                ;;
            *) cancel ;;
        esac
    fi
    dest=$(realpath -e -- "$dest") || die 'Invalid backup folder.'
    [[ -d $dest && -w $dest ]] || die 'Select a writable directory.'
    outside_git "$dest"
    output=$(mktemp -d -- "$dest/rclone-backup-XXXXXXXX")/rclone.conf.age
    pending=$output
    printf 'Encrypted output: %s\n' "$output"
    echo 'Choose an age passphrase. Enter it again when prompted to verify the backup.'
    age -p -o "$output" "$config"
    age -d "$output" | cmp -s - "$config" ||
        die 'Verification failed or the configuration changed. Retry the backup.'
    pending=
    printf 'Verified backup: %s\nStore the passphrase separately.\n' "$output"
}

new_scratch() {
    local parent=${XDG_RUNTIME_DIR:-/tmp}
    outside_git "$parent"
    scratch=$(mktemp -d -- "$parent/matrix-rclone-XXXXXXXX")
    candidate="$scratch/rclone.conf"
}

validate_config() {
    local list name type
    list=$(rclone --config "$candidate" --ask-password=false listremotes --source file --json 2>/dev/null) ||
        die 'Cannot read this rclone configuration.'
    for name in "${remotes[@]}"; do
        type=drive
        if [[ $name == mega ]]; then type=mega; fi
        jq -e --arg name "$name" --arg type "$type" \
            'any(.[]; .name == $name and .type == $type)' <<< "$list" >/dev/null ||
            die "Missing or incorrect remote: $name (expected $type)."
    done
}

# Never print provider errors, tokens, file names or quota information.
probe() {
    local name=$1 code=0
    timeout -k 5s 30s rclone --config "$candidate" --ask-password=false \
        about "$name:" --retries 1 --low-level-retries 1 --contimeout 10s \
        > /dev/null 2>"$scratch/error" || code=$?
    if (( code == 0 )); then
        result=OK
    elif grep -Eqi 'invalid_grant|token has been expired or revoked|token expired' "$scratch/error"; then
        result=expired
    elif (( code == 124 || code == 137 )) ||
        grep -Eqi 'dial tcp|network is unreachable|timeout|no such host|connection refused|temporary failure' "$scratch/error"; then
        result=offline
    else
        result=failed
    fi
}

check_accounts() {
    local name bad=0
    for name in "${remotes[@]}"; do
        probe "$name"
        if [[ $result == expired && $name != mega && $action != existing ]] &&
            gum confirm "Reconnect $name with its original Google account?"; then
            # Reauthorize only the staged copy, keeping the configured OAuth client.
            if rclone --config "$candidate" config reconnect "$name:"; then
                probe "$name"
            else
                result=failed
            fi
        fi
        printf '%-16s %s\n' "$name" "$result"
        if [[ $result != OK ]]; then
            bad=1
            if [[ $result == expired && $action == existing && $name != mega ]]; then
                echo "Existing credentials unchanged. Reauthorize separately with: rclone config reconnect $name:"
            fi
        fi
    done
    (( bad == 0 )) || die 'Check network access and credentials. No configuration or services changed.'
}

stage_config() {
    local input
    if [[ ( $action == restore || $action == manual ) && -e $config ]]; then
        gum confirm 'Configuration already exists. Use it without replacing it?' || cancel
        action=existing
    fi
    case "$action" in
        existing|health)
            [[ -s $config ]] || die 'No local rclone configuration. Choose restore or manual setup.'
            cp -- "$config" "$candidate"
            ;;
        restore)
            input=$(gum file --height 0 --all --file --header 'Select your trusted rclone.conf.age backup' "$(pick_start)") || cancel
            [[ -n $input ]] || cancel
            [[ $input == /*.age && -f $input && ! -L $input && $(realpath -e -- "$input") == "$input" ]] ||
                die 'Select a regular .age file without symlinks.'
            outside_git "$input"
            age -d -o "$candidate" "$input" || die 'Could not decrypt backup. Check passphrase and file.'
            ;;
        manual)
            echo 'Create gdrive and gdrive_ho27 (drive), and mega (mega). Quit rclone config when done.'
            rclone --config "$candidate" config
            ;;
    esac
    validate_config
}

install_config() {
    check_location
    mkdir -p -- "$config_dir"
    chmod 700 -- "$config_dir"
    if [[ $action == existing ]]; then
        [[ -s $config ]] || die 'Existing configuration disappeared during setup.'
        chmod 600 -- "$config"
        return
    fi
    # A same-filesystem hard link publishes a complete file and fails on EEXIST.
    pending=$(mktemp -- "$config_dir/.matrix-restore-XXXXXXXX")
    cat -- "$candidate" > "$pending"
    ln -T -- "$pending" "$config" || die 'Configuration appeared during setup. Refusing to overwrite it.'
    rm -f -- "$pending"
    pending=
}

mount_state() {
    local name=$1 target="$mount_root/$1" info
    if info=$(findmnt --raw --noheadings --output FSTYPE,SOURCE --mountpoint "$target"); then
        case "$info" in
            "fuse.rclone $name:"|"fuse.rclone $name{"*"}:") echo mounted ;;
            *) echo foreign ;;
        esac
    elif mountpoint -q -- "$target"; then
        echo foreign
    else
        echo absent
    fi
}

health() {
    local name unit state mounted errors=0
    printf '\n%-16s %-10s %-10s %s\n' Account Auth Mount Service
    for name in "${remotes[@]}"; do
        unit=$(unit_for "$name")
        probe "$name"
        mounted=$(mount_state "$name")
        state=$(systemctl --user is-active "$unit" 2>/dev/null) || state=${state:-unknown}
        printf '%-16s %-10s %-10s %s\n' "$name" "$result" "$mounted" "$state"
        if [[ $result != OK || $mounted != mounted || $state != active ]]; then errors=1; fi
    done
    if [[ $(stat -c %a -- "$config_dir") != 700 || $(stat -c %a -- "$config") != 600 ]]; then
        echo 'Check permissions. Expected 700 on the configuration directory and 600 on rclone.conf.'
        errors=1
    fi
    return "$errors"
}

select_startup() {
    local name choice linger
    local -a choices=('At user login' 'At system boot (enable lingering)' 'Leave services disabled')
    for name in "${remotes[@]}"; do
        if systemctl --user is-enabled --quiet "$(unit_for "$name")" ||
            systemctl --user is-active --quiet "$(unit_for "$name")"; then
            choices=('Keep current service settings' 'Enable missing mounts' 'Enable mounts and lingering')
            break
        fi
    done
    linger=$(loginctl show-user "$(id -un)" -p Linger --value) || die 'Could not determine lingering status.'
    if [[ $linger == yes ]]; then
        echo 'Lingering is already on. Enabled user services may start at boot. Matrix will leave lingering on.'
    fi
    choice=$(gum choose --header 'Mount startup preference' "${choices[@]}") || cancel
    case "$choice" in
        Keep*) startup=keep ;;
        Leave*) startup=disabled ;;
        'At system boot'*|'Enable mounts and lingering') startup=boot ;;
        'At user login'|'Enable missing mounts') startup=login ;;
        *) cancel ;;
    esac
}

check_target() {
    local name=$1 target="$mount_root/$1" first
    [[ ! -L $target ]] || die "Refusing symlink: $target"
    case $(mount_state "$name") in
        mounted) return ;;
        foreign) die "Unrelated mount at $target. Nothing will be unmounted." ;;
    esac
    if [[ -e $target ]]; then
        [[ -d $target && -O $target && -w $target && -x $target ]] || die "Unsafe mount directory: $target"
        first=$(find "$target" -mindepth 1 -maxdepth 1 -printf x -quit) || die "Cannot inspect $target"
        [[ -z $first ]] || die "Refusing to cover local files at $target."
    fi
}

preflight() {
    local name unit expected
    systemctl --user show -p Version --value >/dev/null || die 'Start a user systemd session first.'
    for name in "${remotes[@]}"; do
        unit=$(unit_for "$name")
        expected="$repo/dotfiles/systemd/.config/systemd/user/$unit"
        [[ -L $units/$unit && $units/$unit -ef $expected ]] ||
            die "Missing or conflicting Stow unit: $unit. Check the systemd package."
        check_target "$name"
    done
    local drop=rclone-.service.d/matrix-alert.conf
    [[ ! -L $units/rclone-.service.d && $units/$drop -ef $repo/dotfiles/systemd/.config/systemd/user/$drop &&
        -x $HOME/.config/matrix/scripts/matrix-unit-alert &&
        $HOME/.config/matrix/scripts/matrix-unit-alert -ef $scripts/matrix-unit-alert ]] ||
        die 'Check the Matrix notification helper and systemd Stow package (--no-folding).'
}

start_mounts() {
    local name target unit current
    for name in "${remotes[@]}"; do
        target="$mount_root/$name"
        check_target "$name"
        if [[ ! -d $target ]] && [[ $(mount_state "$name") == absent ]]; then
            sudo install -d -m 700 -o "$(id -un)" -g "$(id -gn)" -- "$target"
        fi
    done
    if [[ $startup == boot ]]; then loginctl enable-linger "$(id -un)"; fi
    systemctl --user daemon-reload
    for name in "${remotes[@]}"; do
        unit=$(unit_for "$name")
        check_target "$name"
        if [[ $(mount_state "$name") == mounted ]]; then
            echo "$name already mounted. Leaving it alone."
            continue
        fi
        current=$(systemctl --user is-active "$unit") || current=${current:-unknown}
        case "$current" in
            inactive|failed)
                # Never start a unit over a mount. The tracked units have an unmount pre-hook.
                if ! systemctl --user enable --now "$unit"; then
                    echo "Could not start $unit. Check its user journal." >&2
                fi
                ;;
            *) echo "$unit is $current. Leaving it alone." ;;
        esac
    done
}

main() {
    action=${1:-menu}
    case "$action" in
        -h|--help) echo 'Usage: matrix-setup-rclone.sh [backup|restore|existing|manual|health]'; return ;;
        menu|backup|restore|existing|manual|health) ;;
        *) die 'Unknown action. Use --help.' ;;
    esac
    if [[ $action == backup ]]; then
        if [[ ${2:-} == --help || ${2:-} == -h ]]; then
            echo 'Usage: matrix-rclone-backup [rclone.conf [destination-folder]]'
            echo 'Without arguments, choose a folder. With the source only, save in Downloads or your home.'
            return
        fi
        (( $# <= 3 )) || die 'Usage: matrix-rclone-backup [rclone.conf [destination-folder]]'
    else
        (( $# <= 1 )) || die 'Use the interactive picker. No additional arguments expected.'
    fi
    (( EUID != 0 )) || die 'Run as your regular user.'
    command -v gum >/dev/null || die 'Install the Matrix core package gum first.'
    if [[ $action == menu ]]; then choose_action; fi
    check_location
    dependencies
    if [[ $action == backup ]]; then backup_config "${@:2}"; return; fi
    new_scratch
    stage_config
    if [[ $action == health ]]; then health; return; fi
    check_accounts
    preflight
    select_startup
    install_config
    case "$startup" in
        disabled) echo 'Configuration ready. Services left disabled.'; return ;;
        keep) echo 'Service settings preserved.' ;;
        *) start_mounts ;;
    esac
    health
}

main "$@"
