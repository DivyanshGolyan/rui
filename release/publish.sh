
rui_publish() {
    _rui_link=$1/bin/rui
    _rui_had=0
    if [ -e "$_rui_link" ] || [ -L "$_rui_link" ]; then _rui_had=1; fi
    _rui_old_bin=$(_rui_target "$_rui_link")
    _rui_old=$(_rui_label "$_rui_link" "${_rui_old_bin%/bin/rui}")
    _rui_receipt=$("$2/bin/rui" --publish-install "$HOME" "$2" "${3:-intentional-source}") || return 1
    _rui_publication=unknown
    case $_rui_receipt in
        *'"outcome":"installed"'*) _rui_publication=installed ;;
        *'"outcome":"unchanged"'*) _rui_publication=unchanged ;;
    esac
    (
        set +eu
        _rui_after=$(_rui_target "$_rui_link")
        if [ -n "$_rui_after" ]; then
            _rui_observe "${_rui_after%/bin/rui}"
            _rui_render "$1"
            _rui_path "$1" "$2" "${3:-intentional-source}"
        else
            printf 'Publication completed, but the selected command could not be inspected. Check %s.\n' "$_rui_link" >&2
        fi
    ) || :
}

_rui_path() {
    if [ "$3" = released-install ] && [ -n "${GITHUB_PATH:-}" ]; then
        printf '%s\n' "$1/bin" >>"$GITHUB_PATH" 2>/dev/null || :
    fi
    _rui_state=$("$2/bin/rui" --installation-path-state </dev/null 2>/dev/null) || _rui_state=
    if [ "$_rui_state" = missing ] && [ "$3" = released-install ] && [ "$1" = "$HOME/.local" ] \
        && [ -z "${RUI_NO_MODIFY_PATH:-}" ] && _rui_configure_path; then
        printf 'Added ~/.local/bin to your PATH in %s. Open a new terminal to use it.\n' "$(_rui_show "$_rui_rc")"
        return 0
    fi
    "$2/bin/rui" --installation-path </dev/null || :
}

_rui_configure_path() {
    _rui_line='export PATH="$HOME/.local/bin:$PATH"'
    if [ "${SHELL##*/}" = fish ]; then
        case ${XDG_CONFIG_HOME:-} in
            /*) _rui_config=$XDG_CONFIG_HOME ;;
            *) _rui_config=$HOME/.config ;;
        esac
        _rui_rc=$_rui_config/fish/config.fish
        mkdir -p "${_rui_rc%/*}" 2>/dev/null || return
        _rui_line='fish_add_path --path --move "$HOME/.local/bin"'
    else
        _rui_rc=$(_rui_profile) || return
    fi
    _rui_add_path "$_rui_rc" "$_rui_line"
}

# Bash: a login shell, as macOS starts one, reads only the first existing startup file.
_rui_profile() {
    case ${SHELL##*/} in
        zsh) printf '%s/.zshrc' "${ZDOTDIR:-$HOME}" ;;
        bash)
            if [ "$(uname -s)" != Darwin ]; then printf '%s/.bashrc' "$HOME"; return 0; fi
            for _rui_f in .bash_profile .bash_login .profile; do
                if [ -e "$HOME/$_rui_f" ]; then printf '%s/%s' "$HOME" "$_rui_f"; return 0; fi
            done
            printf '%s/.bash_profile' "$HOME" ;;
        *) printf '%s/.profile' "$HOME" ;;
    esac
}

_rui_add_path() {
    if [ -f "$1" ]; then
        if grep -qxF "$2" "$1" 2>/dev/null; then return 0
        elif [ "$?" -ne 1 ]; then return 1
        fi
    fi
    {
        if [ -s "$1" ]; then
            if [ -n "$(tail -c 1 "$1")" ]; then printf '\n'; fi
            printf '\n'
        fi
        printf '# Added by the Rui installer\n%s\n' "$2"
    } 2>/dev/null >>"$1"
}

_rui_target() {
    [ -L "$1" ] || return 0
    _rui_t=$(readlink "$1") || return 0
    case $_rui_t in /*) ;; *) _rui_t=${1%/*}/$_rui_t ;; esac
    if [ -f "$_rui_t" ] && [ -x "$_rui_t" ]; then printf '%s' "$_rui_t"; fi
}

_rui_label() {
    _rui_v=
    if [ -n "$1" ] && [ -x "$1" ]; then
        # curl: under `curl | sh` the script is the shell's stdin.
        _rui_v=$("$1" --version </dev/null 2>/dev/null) || _rui_v=
    fi
    case $_rui_v in
        "rui unreleased ("*) _rui_v= ;;
        "rui "*" ("*")") _rui_v=${_rui_v#rui }; _rui_v=${_rui_v%% (*} ;;
        *) _rui_v= ;;
    esac
    if [ -z "$_rui_v" ] && [ -n "$2" ] && [ -f "$2/revision" ]; then
        _rui_v=$(cat "$2/revision" 2>/dev/null) || _rui_v=
    fi
    printf '%s' "$_rui_v"
}

_rui_selected() {
    _rui_j=$("$1" defaults inspect </dev/null 2>/dev/null) || _rui_j=
    case $_rui_j in
        *'"store":"'*) _rui_s=${_rui_j#*'"store":"'}; _rui_s=${_rui_s%%\"*} ;;
        *) _rui_s= ;;
    esac
    case $_rui_s in *\\*) _rui_s= ;; esac
    printf '%s' "$_rui_s"
}

_rui_wal_clear() {
    [ ! -L "$1" ] || return 1
    [ -e "$1" ] || return 0
    [ -f "$1" ] && [ -r "$1" ] && [ ! -s "$1" ]
}

_rui_saved_format() {
    [ -n "$1" ] && [ -f "$1/rui.sqlite3" ] || return 0
    _rui_fallback=${2:-unknown}
    _rui_wal=$1/rui.sqlite3-wal
    if [ ! -s "$1/rui.sqlite3" ] || ! _rui_wal_clear "$_rui_wal"; then
        printf '%s' "$_rui_fallback"
        return 0
    fi
    set -f
    set -- $(od -v -An -tu1 -N64 "$1/rui.sqlite3" 2>/dev/null)
    set +f
    if ! _rui_wal_clear "$_rui_wal" || [ $# != 64 ] || [ "$1 $2 $3 $4 $5 $6" != "83 81 76 105 116 101" ]; then
        printf unknown
        return 0
    fi
    _rui_n=$(( (${61} << 24) + (${62} << 16) + (${63} << 8) + ${64} ))
    if [ "$_rui_n" = 0 ]; then printf '%s' "$_rui_fallback"; else printf '%s' "$_rui_n"; fi
}

_rui_show() {
    case $1 in
        "$HOME"/*) [ -n "$HOME" ] && printf '~/%s' "${1#"$HOME"/}" && return 0 ;;
    esac
    printf '%s' "$1"
}

_rui_observe() {
    _rui_new=$(_rui_label "$1/bin/rui" "$1")
    if [ "$_rui_publication" = unchanged ]; then
        _rui_kind=current
    elif [ "$_rui_had" = 0 ]; then
        _rui_kind=first
    elif [ -n "$_rui_old" ] && [ "$_rui_old" = "$_rui_new" ]; then
        _rui_kind=reinstall
    else
        _rui_kind=update
    fi
    _rui_facts=$("$1/bin/rui" --installation-facts </dev/null 2>/dev/null) || _rui_facts=
    _rui_minimum=$(printf '%s' "$_rui_facts" | sed -n 's/.*"minimum_schema_version":\([0-9][0-9]*\).*/\1/p')
    _rui_target_format=$(printf '%s' "$_rui_facts" | sed -n 's/.*"schema_version":\([0-9][0-9]*\).*/\1/p')
    _rui_compat=unknown
    _rui_store=$(_rui_selected "$1/bin/rui")
    _rui_saved=$(_rui_saved_format "$_rui_store" unknown)
    case $_rui_saved:$_rui_minimum:$_rui_target_format in
        *[!0-9:]*|:*|*:|*::*) ;;
        *)
            if [ "$_rui_minimum" -gt "$_rui_target_format" ]; then _rui_compat=unknown
            elif [ "$_rui_saved" = "$_rui_target_format" ]; then _rui_compat=unchanged
            elif [ "$_rui_saved" -ge "$_rui_minimum" ] && [ "$_rui_saved" -lt "$_rui_target_format" ]; then _rui_compat=migration
            else _rui_compat=unsupported
            fi ;;
    esac
}

_rui_render() {
    printf '\n'
    case $_rui_kind in
        current) printf 'Rui %s is already selected. No installation changed.\n' "$_rui_new" ;;
        first) printf 'Installed Rui %s at %s.\n' "$_rui_new" "$(_rui_show "$1/bin/rui")" ;;
        reinstall) printf 'Reinstalled Rui %s. Saved work and sign-in were kept.\n' "$_rui_new" ;;
        *)
            if [ -n "$_rui_old" ]; then
                printf 'Updated Rui from %s to %s. Saved work and sign-in were kept.\n' "$_rui_old" "$_rui_new"
            else
                printf 'Updated Rui to %s. Saved work and sign-in were kept.\n' "$_rui_new"
            fi ;;
    esac
    case $_rui_compat in
        migration)
            printf 'Your defaults-selected SQLite Store uses format %s. Host startup can back it up and migrate it to format %s; installing alone does not migrate it. MySQL schema changes remain operator-owned.\n' "$_rui_saved" "$_rui_target_format" ;;
        unsupported)
            printf 'Your defaults-selected Store uses format %s; this build supports SQLite formats %s through %s. Installing did not change the Store. Use a compatible build or follow the Store recovery guidance.\n' "$_rui_saved" "$_rui_minimum" "$_rui_target_format" ;;
        unknown)
            if [ -n "$_rui_saved" ]; then
                printf 'Could not establish compatibility for the defaults-selected Store. Host startup performs the authoritative check; installing did not migrate or reset saved work. MySQL schema changes remain operator-owned.\n'
            fi ;;
    esac
    if [ "$_rui_kind" = first ]; then
        printf 'Next: run rui in your project directory. It signs you in first (setup steps: https://github.com/DivyanshGolyan/rui#start-a-conversation).\n'
    fi
}
