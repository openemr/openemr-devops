# Bash completion for openemr-cmd (including macOS Bash 3.2).
# Source this file, or install it as bash-completion's completions/openemr-cmd.
# No bash-completion package is required when sourcing it directly.
# Supports Bash 3.2 and newer.
# Tests: bats tests/bats/openemr-cmd/completion.bats
# shellcheck shell=bash

_openemr_cmd_reply() {
    local candidate
    while IFS= read -r candidate; do
        if [[ -n "${candidate}" && "${candidate}" == "$2"* ]]; then
            COMPREPLY+=("${candidate}")
        fi
    done <<< "$1"
}

_openemr_cmd_commands() {
    local candidates candidate
    candidates=$("$1" --completion-data commands 2>/dev/null) || return 0
    while IFS= read -r candidate; do
        # These commands dispatch on the host, before -d is parsed.
        if [[ "$3" == container ]]; then
            case "${candidate}" in
                worktree|wt|pi|prek-install|pu|prek-uninstall|-d|-h|--help|-v|--version) continue ;;
                *) ;;
            esac
        fi
        _openemr_cmd_reply "${candidate}" "$2"
    done <<< "${candidates}"
}

_openemr_cmd_worktree() {
    local executable=$1 index=$2 cur=$3
    local action=${COMP_WORDS[index]:-} word expect="" branch="" new_branch=false
    local candidates="" quote_mode="" i
    if (( COMP_CWORD == index )); then
        candidates=$("${executable}" --completion-data worktree-commands 2>/dev/null) || return 0
        _openemr_cmd_reply "${candidates}" "${cur}"
        return 0
    fi
    quote_mode=$(_openemr_cmd_unquote "${cur}" quote)
    cur=$(_openemr_cmd_unquote "${cur}")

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
    # Quote refs here: on Bash 5.3, Readline's filename mode leaves '$' and '`'
    # live inside double quotes.
    # Bash 3.2 uses the registration's filenames option instead.
    if type compopt &>/dev/null; then
        for (( i = 0; i < ${#COMPREPLY[@]}; i++ )); do
            word=${COMPREPLY[i]}
            case "${quote_mode}" in
                "'") word=${word//\'/"'\\''"} ;;
                '"')
                    word=${word//\\/"\\\\"}
                    word=${word//\$/"\\\$"}
                    word=${word//\`/"\\\`"}
                    word=${word//\"/"\\\""}
                    ;;
                *) printf -v word '%q' "${word}" ;;
            esac
            COMPREPLY[i]=${word}
        done
        compopt +o filenames 2>/dev/null || true
    fi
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
    if [[ "${2:-}" == quote ]]; then
        printf '%s' "${quote}"
    else
        printf '%s' "${result}"
    fi
}

_openemr_cmd() {
    # Completion must not source the executable: it enables strict shell
    # options and has host/container side effects during normal dispatch.
    # shellcheck disable=SC2154 # COMP_* are provided by Bash/Readline.
    local cur=${COMP_WORDS[COMP_CWORD]:-} executable=${COMP_WORDS[0]}
    local index=1 mode=host command candidates=""
    COMPREPLY=()
    # Bash 3.2 needs the registration's filenames option for shell quoting.
    # Newer Bash enables it only for files, branches, worktrees and refs.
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

complete -o filenames -F _openemr_cmd openemr-cmd
