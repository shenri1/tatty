# tatty shell integration for fish.
#
# Load it from ~/.config/fish/config.fish:
#   test "$TERM_PROGRAM" = tatty; and source /path/to/tatty.fish
#
# fish 4 already sends most of these marks by itself; sending them again
# does no harm, and older versions need them.

status is-interactive; or exit 0
set -q __tatty_loaded; and exit 0
set -g __tatty_loaded 1

function __tatty_prompt --on-event fish_prompt
    printf '\e]7;file://%s%s\a' $hostname (string escape --style=url -- $PWD)
    printf '\e]133;A\a'
end

function __tatty_preexec --on-event fish_preexec
    printf '\e]133;C\a'
end

function __tatty_postexec --on-event fish_postexec
    printf '\e]133;D;%s\a' $status
end
