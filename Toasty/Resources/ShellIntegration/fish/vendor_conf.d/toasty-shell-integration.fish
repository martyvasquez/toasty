# Toasty's shell integration for fish. Toasty adds this folder's parent to
# XDG_DATA_DIRS so fish loads this file; it takes the folder back out, then
# adds invisible OSC 133 marks for where prompts and commands begin and end.
# Turn it off in Toasty ▸ Settings ▸ Terminal ▸ Shell Integration.

if set -q TOASTY_FISH_XDG_DIR
    set -l dirs (string join : -- $XDG_DATA_DIRS | string split -n :)
    set -l kept (string match -v -- $TOASTY_FISH_XDG_DIR $dirs)
    if set -q TOASTY_FISH_XDG_UNSET; or test (count $kept) -eq 0
        set -e XDG_DATA_DIRS
    else
        set -gx XDG_DATA_DIRS (string join : -- $kept)
    end
    set -e TOASTY_FISH_XDG_DIR
    set -e TOASTY_FISH_XDG_UNSET
end

status is-interactive; or exit 0

function __toasty_mark_prompt --on-event fish_prompt
    printf '\e]133;A\a\e]133;B\a'
end

function __toasty_mark_preexec --on-event fish_preexec
    printf '\e]133;C\a'
end

function __toasty_mark_postexec --on-event fish_postexec
    printf '\e]133;D;%s\a' $status
end
