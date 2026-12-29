# tatty shell integration for zsh.
#
# Load it at the END of ~/.zshrc, after oh-my-zsh, oh-my-posh and the like:
#   [[ $TERM_PROGRAM == tatty ]] && source /path/to/tatty.zsh
#
# It tells the terminal where prompts start, where command output starts,
# how each command ended (OSC 133) and which directory you are in (OSC 7).

[[ -o interactive ]] || return 0
(( ${+__tatty_loaded} )) && return 0
typeset -g __tatty_loaded=1

__tatty_urlencode() {
    emulate -L zsh
    local LC_ALL=C s=$1 out= c i
    for (( i = 1; i <= ${#s}; i++ )); do
        c=${s[i]}
        case $c in
            [a-zA-Z0-9/._~-]) out+=$c ;;
            *) out+=$(printf '%%%02X' "'$c") ;;
        esac
    done
    print -rn -- $out
}

__tatty_precmd() {
    local ret=$?
    print -n "\e]133;D;$ret\a"
    print -n "\e]7;file://$HOST$(__tatty_urlencode $PWD)\a"
    print -n "\e]133;A\a"
    return $ret
}

__tatty_preexec() {
    print -n "\e]133;C\a"
}

# First in the lists, so they see the exit status before other hooks.
precmd_functions=(__tatty_precmd $precmd_functions)
preexec_functions=(__tatty_preexec $preexec_functions)
