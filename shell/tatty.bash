# tatty shell integration for bash (4.4 or newer).
#
# Load it at the END of ~/.bashrc, after oh-my-posh, starship and the like:
#   [ "$TERM_PROGRAM" = tatty ] && . /path/to/tatty.bash
#
# It tells the terminal where prompts start, where command output starts,
# how each command ended (OSC 133) and which directory you are in (OSC 7).

[[ $- == *i* ]] || return 0           # only interactive shells
[[ -n $__tatty_loaded ]] && return 0  # only once
__tatty_loaded=1

# file:// addresses need spaces and other bytes written as %XX.
__tatty_urlencode() {
    local LC_ALL=C s=$1 out= c i
    for (( i = 0; i < ${#s}; i++ )); do
        c=${s:i:1}
        case $c in
            [a-zA-Z0-9/._~-]) out+=$c ;;
            *) printf -v c '%%%02X' "'$c"; out+=$c ;;
        esac
    done
    printf '%s' "$out"
}

# Runs before each prompt: the end of the previous command, the current
# directory, the start of a new prompt. It returns the same status it got,
# so prompt tools that run after it still see the real $?.
__tatty_precmd() {
    local ret=$?
    printf '\e]133;D;%s\a' "$ret"
    printf '\e]7;file://%s%s\a' "$HOSTNAME" "$(__tatty_urlencode "$PWD")"
    printf '\e]133;A\a'
    return $ret
}

# First in the list, so it sees the exit status before anything else runs.
if [[ $(declare -p PROMPT_COMMAND 2>/dev/null) == "declare -a"* ]]; then
    PROMPT_COMMAND=(__tatty_precmd "${PROMPT_COMMAND[@]}")
else
    PROMPT_COMMAND="__tatty_precmd${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
fi

# PS0 is printed after Enter, right before the command runs.
PS0=$'\e]133;C\a'"$PS0"
