# Bash completion for openemr-cmd (including macOS Bash 3.2).
# Source this file, or install it as bash-completion's completions/openemr-cmd.
# No bash-completion package is required when sourcing it directly.
# Basic completion supports Bash 3.2+; described display needs Bash 4+ and
# the default Emacs-mode Tab binding. Restore native display in this session:
#   bind '"\C-i": complete'
# Tests: bats tests/bats/openemr-cmd/completion.bats
# shellcheck shell=bash

_openemr_cmd_reply() {
    local candidate
    while IFS= read -r candidate; do
        if [[ -n "${candidate}" && "${candidate}" == "$2"* ]]; then
            COMPREPLY+=("${candidate}")
            _OPENEMR_CMD_DESCRIPTIONS+=("${3:-}")
        fi
    done <<< "$1"
}

_openemr_cmd_commands() {
    local candidates candidate description
    candidates=$("$1" --completion-data command-descriptions 2>/dev/null) || return 0
    while IFS=$'\t' read -r candidate description; do
        # These commands dispatch on the host, before -d is parsed.
        if [[ "$3" == container ]]; then
            case "${candidate}" in
                worktree|wt|pi|prek-install|pu|prek-uninstall|-d|-h|--help|-v|--version) continue ;;
                *) ;;
            esac
        fi
        _openemr_cmd_reply "${candidate}" "$2" "${description}"
    done <<< "${candidates}"
}

_openemr_cmd_worktree() {
    local executable=$1 index=$2 cur=$3
    local action=${COMP_WORDS[index]:-} word expect="" branch="" new_branch=false
    local candidates="" i
    if (( COMP_CWORD == index )); then
        candidates=$("${executable}" --completion-data worktree-descriptions 2>/dev/null) || return 0
        local name description
        while IFS=$'\t' read -r name description; do
            _openemr_cmd_reply "${name}" "${cur}" "${description}"
        done <<< "${candidates}"
        return 0
    fi

    for (( i = index + 1; i < COMP_CWORD; i++ )); do
        word=${COMP_WORDS[i]}
        if [[ -n "${expect}" ]]; then
            expect=""
            continue
        fi
        case "${word}" in
            --env|--base) expect=${word} ;;
            -b|--new-branch) new_branch=true ;;
            -*) ;;
            *) branch=${word} ;;
        esac
    done

    if [[ "${action}" == add ]]; then
        case "${expect}" in
            --env) candidates=$("${executable}" --completion-data environments 2>/dev/null) || return 0 ;;
            --base) candidates=$("${executable}" --completion-data refs 2>/dev/null) || return 0 ;;
            *)
                candidates=$'--env\n--base\n--start\n-b\n--new-branch'
                if [[ -z "${branch}" && "${new_branch}" == false ]]; then
                    local branches
                    branches=$("${executable}" --completion-data branches 2>/dev/null) || return 0
                    candidates+=$'\n'${branches}
                fi
                ;;
        esac
    elif [[ "${action}" == prune ]]; then
        candidates=--dry-run
    elif [[ "${action}" != list ]]; then
        if [[ -z "${branch}" ]]; then
            candidates=$("${executable}" --completion-data worktrees 2>/dev/null) || return 0
        elif [[ "${action}" == set-env ]]; then
            candidates=$("${executable}" --completion-data environments 2>/dev/null) || return 0
        fi
        case "${action}" in
            remove|down) candidates+=$'\n--keep-volumes' ;;
            *) ;;
        esac
    fi
    _openemr_cmd_reply "${candidates}" "${cur}"
}

_openemr_cmd_unquote() {
    # Readline passes shell quoting back on subsequent Tabs. Decode characters
    # without eval, command substitution, or expansion of user input.
    local text=$1 quote="" char result=""
    while [[ -n "${text}" ]]; do
        char=${text:0:1}
        text=${text:1}
        if [[ "${char}" == "${quote}" ]]; then
            quote=""
        elif [[ "${quote}" == "'" ]]; then
            result+=${char}
        elif [[ "${char}" == \\ && -n "${text}" ]]; then
            if [[ "${quote}" != '"' || "${text:0:1}" == [\$\`\"\\] ]]; then
                char=${text:0:1}
                text=${text:1}
            fi
            result+=${char}
        elif [[ -z "${quote}" && ( "${char}" == "'" || "${char}" == '"' ) ]]; then
            quote=${char}
        else
            result+=${char}
        fi
    done
    printf '%s' "${result}"
}

_openemr_cmd_complete() {
    # Completion must not source the executable: it enables strict shell
    # options and has host/container side effects during normal dispatch.
    # shellcheck disable=SC2154 # COMP_* are provided by Bash/Readline.
    local cur=${COMP_WORDS[COMP_CWORD]:-} executable=${COMP_WORDS[0]}
    local index=1 mode=host command candidates=""
    COMPREPLY=()
    # Bash 3.2 needs the registration's filenames option to quote spaces.
    # Newer Bash can limit that behavior to actual filename arguments.
    if type compopt &>/dev/null; then compopt +o filenames +o nospace 2>/dev/null || true; fi

    if (( COMP_CWORD == 1 )); then
        _openemr_cmd_commands "${executable}" "${cur}" host
        return 0
    fi

    if [[ "${COMP_WORDS[1]:-}" == -d ]]; then
        if (( COMP_CWORD == 2 )); then
            # All other candidates come from local help, refs or existing state.
            candidates=$(docker ps --format '{{.Names}}' 2>/dev/null) || return 0
            _openemr_cmd_reply "${candidates}" "${cur}"
            return 0
        fi
        index=3
        mode=container
    fi

    # worktree exec <branch> exposes the same container commands as -d.
    if [[ "${mode}" == host ]] && [[ "${COMP_WORDS[index]:-}" == worktree || "${COMP_WORDS[index]:-}" == wt ]]; then
        if [[ "${COMP_WORDS[index+1]:-}" == exec ]] && (( COMP_CWORD > index + 2 )); then
            index=$((index + 3))
            mode=container
        else
            _openemr_cmd_worktree "${executable}" "$((index + 1))" "${cur}"
            return 0
        fi
    fi

    if (( COMP_CWORD == index )); then
        _openemr_cmd_commands "${executable}" "${cur}" "${mode}"
        return 0
    fi

    command=${COMP_WORDS[index]:-}
    case "${command}" in
        pi|prek-install) _openemr_cmd_reply --force "${cur}" ;;
        pc|put-capsule)
            # Filenames are read a line at a time to preserve spaces.
            (( COMP_CWORD == index + 1 )) || return 0
            cur=$(_openemr_cmd_unquote "${cur}")
            candidates=$(compgen -f -- "${cur}") || true
            _openemr_cmd_reply "${candidates}" "${cur}"
            if type compopt &>/dev/null; then compopt -o filenames 2>/dev/null || true; fi
            ;;
        *) ;;
    esac
    return 0
}

# Keep descriptions out of COMPREPLY: Readline must only insert command text.
_openemr_cmd() {
    _OPENEMR_CMD_DESCRIPTIONS=()
    _OPENEMR_CMD_PENDING=0
    _openemr_cmd_complete "$@"
    _openemr_cmd_prepare_display
}

_openemr_cmd_prepare_display() {
    [[ "${_OPENEMR_CMD_DISPLAY_READY:-0}" == 1 ]] || return 0
    [[ "${_OPENEMR_CMD_IN_TAB:-0}" == 1 ]] || return 0
    (( ${#COMPREPLY[@]} > 1 )) || return 0
    local bindings prefix candidate
    bindings=$(bind -s)
    # A later user binding must restore native completion, including spacing.
    [[ "${bindings}" == *'"\C-i": "\e[99;0~\e[99;1~\e[99;2~"'* ]] || return 0
    _OPENEMR_CMD_MATCHES=("${COMPREPLY[@]}")
    prefix=${COMPREPLY[0]}
    for candidate in "${COMPREPLY[@]}"; do
        while [[ "${candidate}" != "${prefix}"* ]]; do prefix=${prefix%?}; done
    done
    # Let native completion insert/quote the common prefix without a space.
    compopt -o nospace
    COMPREPLY=("${prefix}")
    _OPENEMR_CMD_PENDING=1
}

_openemr_cmd_print_matches() {
    # Shorten display rows only; native completion still receives full text.
    local columns=${COLUMNS:-80} width=0 i label description available
    [[ "${columns}" =~ ^[1-9][0-9]*$ ]] || columns=80
    for label in "${_OPENEMR_CMD_MATCHES[@]}"; do
        printf -v label '%q' "${label}"
        if (( ${#label} > width )); then width=${#label}; fi
    done
    if (( width > columns / 2 )); then width=$((columns / 2)); fi
    # bind -x clears Readline's current line before calling this function.
    # Reprint the command above the candidates, as native completion does.
    if [[ "${_OPENEMR_CMD_IN_TAB:-0}" == 1 ]]; then
        if (( BASH_VERSINFO[0] > 4 || ( BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4 ) )); then
            local visible_prompt=${PS1@P}
            visible_prompt=${visible_prompt//$'\001'/}
            visible_prompt=${visible_prompt//$'\002'/}
            printf '%s%s\n' "${visible_prompt}" "${READLINE_LINE:-}"
        else
            printf '%s\n' "${READLINE_LINE:-}"
        fi
    else
        printf '\n'
    fi
    for (( i = 0; i < ${#_OPENEMR_CMD_MATCHES[@]}; i++ )); do
        printf -v label '%q' "${_OPENEMR_CMD_MATCHES[i]}"
        description=${_OPENEMR_CMD_DESCRIPTIONS[i]:-}
        if [[ -n "${description}" ]] && (( columns > width + 5 )); then
            if (( ${#label} > width )); then label=${label:0:width-1}~; fi
            available=$((columns - width - 3))
            if (( ${#description} > available )); then description=${description:0:available-1}~; fi
            printf '%-*s  %s\n' "${width}" "${label}" "${description}"
        else
            if (( ${#label} >= columns )); then label=${label:0:columns-2}~; fi
            printf '%s\n' "${label}"
        fi
    done
}

_openemr_cmd_before_complete() {
    # The post-Tab shell callback changes Readline's last-function tracking.
    # Explicitly request native listing on a repeated Tab for OTHER commands.
    _OPENEMR_CMD_REPEAT=0
    if [[ "${_OPENEMR_CMD_LAST_LINE:-}" == "${READLINE_LINE:-}" &&
          "${_OPENEMR_CMD_LAST_POINT:-}" == "${READLINE_POINT:-}" &&
          "${_OPENEMR_CMD_LAST_HISTORY:-}" == "${HISTCMD:-}" ]]; then
        _OPENEMR_CMD_REPEAT=1
    fi
    if [[ "${_OPENEMR_CMD_REPEAT}" == 1 && "${_OPENEMR_CMD_LAST_CUSTOM:-0}" != 1 ]]; then
        bind '"\e[99;1~": possible-completions'
    else
        bind '"\e[99;1~": complete'
    fi
    _OPENEMR_CMD_PENDING=0
    _OPENEMR_CMD_IN_TAB=1
}

_openemr_cmd_display() {
    # bind -x redisplays the original prompt, input and cursor after printing.
    # READLINE_* are supplied by Bash 4+, not available in Bash 3.2.
    if [[ "${_OPENEMR_CMD_PENDING:-0}" == 1 && "${_OPENEMR_CMD_REPEAT:-0}" == 1 ]]; then
        _openemr_cmd_print_matches
    fi
    _OPENEMR_CMD_LAST_LINE=${READLINE_LINE:-}
    _OPENEMR_CMD_LAST_POINT=${READLINE_POINT:-}
    _OPENEMR_CMD_LAST_HISTORY=${HISTCMD:-}
    _OPENEMR_CMD_LAST_CUSTOM=${_OPENEMR_CMD_PENDING:-0}
    _OPENEMR_CMD_PENDING=0
    _OPENEMR_CMD_IN_TAB=0
}

_openemr_cmd_prompt_reset() {
    # A new prompt may contain the same text as the previous command line.
    # Reset at that boundary so the next double Tab works.
    _OPENEMR_CMD_LAST_LINE=""
    _OPENEMR_CMD_LAST_POINT=""
    _OPENEMR_CMD_LAST_HISTORY=""
}

_openemr_cmd_install_prompt_reset() {
    local declaration
    declaration=$(declare -p PROMPT_COMMAND 2>/dev/null || true)
    if [[ "${declaration}" == declare\ -a* ]]; then
        [[ "${PROMPT_COMMAND[0]:-}" == _openemr_cmd_prompt_reset ]] ||
            PROMPT_COMMAND=(_openemr_cmd_prompt_reset "${PROMPT_COMMAND[@]}")
    elif [[ "${PROMPT_COMMAND:-}" != _openemr_cmd_prompt_reset* ]]; then
        # shellcheck disable=SC2178,SC2128 # Preserve the scalar prompt hook.
        PROMPT_COMMAND="_openemr_cmd_prompt_reset${PROMPT_COMMAND:+; ${PROMPT_COMMAND}}"
    fi
}

_openemr_cmd_enable_display() {
    [[ $- == *i* && ${BASH_VERSINFO[0]} -ge 4 && -o emacs ]] || return 0
    local bindings string_bindings
    string_bindings=$(bind -s)
    # Re-sourcing a newer version in the same shell updates its callbacks.
    if [[ "${string_bindings}" == *'"\C-i": "\e[99;0~\e[99;1~\e[99;2~"'* ]]; then
        _OPENEMR_CMD_DISPLAY_READY=1
        _openemr_cmd_install_prompt_reset
        return 0
    fi
    bindings=$(bind -p)
    # Preserve custom Tab bindings and Vi mode.
    [[ "${bindings}" == *'"\C-i": complete'* ]] || return 0
    bindings+=${string_bindings}
    bindings+=$(bind -X 2>/dev/null) || true
    [[ "${bindings}" != *'\e[99;0~'* && "${bindings}" != *'\e[99;1~'* && "${bindings}" != *'\e[99;2~'* ]] || return 0
    bind -x '"\e[99;0~": _openemr_cmd_before_complete'
    bind '"\e[99;1~": complete'
    bind -x '"\e[99;2~": _openemr_cmd_display'
    bind '"\C-i": "\e[99;0~\e[99;1~\e[99;2~"'
    _openemr_cmd_install_prompt_reset
    _OPENEMR_CMD_DISPLAY_READY=1
}

complete -o filenames -F _openemr_cmd openemr-cmd
_openemr_cmd_enable_display
