# Source in an integrated zsh, locally or over SSH. Set URXVT_AI_COMMANDS=0
# before sourcing to send only prompt metadata, even while recording.
[[ -o interactive ]] || return 0
autoload -Uz add-zsh-hook

if (( ! ${+_urxvt_ai_platform} )); then
    typeset -ga _urxvt_ai_platform=( ${(s: :)"$(command uname -sm 2>/dev/null)"} )
fi

_urxvt_ai_preexec() {
    emulate -L zsh
    # $1 is the submitted command, without alias expansion. Never use $2/$3
    # (expanded commands) or read from the terminal, even for hidden input.
    if [[ -t 1 && ${URXVT_AI_COMMANDS:-1} != 0 && -n ${1-} ]]; then
        local LC_ALL=C line="$1" hex
        local -a bytes
        local i
        unsetopt multibyte
        case ${line:l} in
            *(apikey|api-key|api_key|password|passwd|token|secret|secret_access_key|authorization)[:=]*|\
            *--(api-key|password|token|secret)[[:space:]]*|*://*:*@*|*'sshpass -p'*|\
            *'bearer '*|*sk-ant-*|*sk-proj-*|*github_pat_*|*gh[pousr]_*|*'private key-----'*)
                line='[redacted]' ;;
        esac
        # Encode bytes rather than characters. Each OSC carries at most
        # 256 original bytes, including embedded newlines and delimiters.
        for ((i = 1; i <= ${#line}; i += 256)); do
            bytes=( "${(@s::)line[i,i+255]}" )
            builtin printf -v hex '%02x' "'${^bytes[@]}"
            builtin printf '\033]777;ai-assistant;command;%s\a' "$hex"
        done
    fi
    builtin printf '\033]777;ai-assistant;busy\a'
}

_urxvt_ai_precmd() {
    local rc=$?
    emulate -L zsh
    setopt multibyte
    local LC_ALL=C.UTF-8
    local scope=local
    [[ -n ${SSH_CONNECTION-}${SSH_CLIENT-}${SSH_TTY-} ]] && scope=ssh
    # Keep the existing prompt and its formatting. Reapply after theme
    # changes without accumulating badges at each prompt.
    if [[ -t 1 ]]; then
        PROMPT=${PROMPT#"${_urxvt_ai_prefix-}"}
        typeset -g _urxvt_ai_prefix=''
        if [[ ${URXVT_AI_PROMPT:-1} != 0 ]]; then
            _urxvt_ai_prefix='[local] '
            [[ $scope == ssh ]] && _urxvt_ai_prefix='[SSH] '
        fi
        PROMPT="$_urxvt_ai_prefix$PROMPT"
    fi
    local -a fields=(
        "${_urxvt_ai_platform[1]:-$OSTYPE}" "${_urxvt_ai_platform[2]:-$CPUTYPE}"
        "$HOST" "${USER:-$USERNAME}" "$PWD"
    )
    # A field must not add another separator or terminate the OSC sequence.
    fields=( "${(@)fields//([;]|[^[:print:]])/?}" )
    builtin printf '\033]777;ai-assistant;ready;%d;%s;%s\a' "$rc" "${(j:;:)fields}" "$scope"
}

add-zsh-hook preexec _urxvt_ai_preexec
add-zsh-hook precmd _urxvt_ai_precmd
