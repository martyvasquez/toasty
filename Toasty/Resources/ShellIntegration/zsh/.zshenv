# Toasty's shell integration for zsh.
#
# Toasty starts zsh with ZDOTDIR pointing at this folder so this file runs
# first. It puts ZDOTDIR back right away (so zsh reads the rest of your
# startup files, .zprofile, .zshrc, .zlogin, from where they always are),
# reads your own .zshenv, and then, in an interactive shell, adds the hooks
# that tell Toasty where prompts and commands begin and end (OSC 133).
# Turn it off in Toasty ▸ Settings ▸ Terminal ▸ Shell Integration.
# (The same approach as Ghostty's and kitty's shell integration.)

if [[ -n "${TOASTY_ZSH_ZDOTDIR+X}" ]]; then
    'builtin' 'export' ZDOTDIR="$TOASTY_ZSH_ZDOTDIR"
    'builtin' 'unset' 'TOASTY_ZSH_ZDOTDIR'
else
    'builtin' 'unset' 'ZDOTDIR'
fi

{
    'builtin' 'typeset' _toasty_file="${ZDOTDIR-$HOME}/.zshenv"
    [[ ! -r "$_toasty_file" ]] || 'builtin' 'source' '--' "$_toasty_file"
} always {
    if [[ -o 'interactive' ]]; then
        # ${(%):-%x} is this file's path.
        'builtin' 'typeset' _toasty_file="${${(%):-%x}:A:h}/toasty-integration.zsh"
        [[ ! -r "$_toasty_file" ]] || 'builtin' 'source' '--' "$_toasty_file"
    fi
    'builtin' 'unset' '_toasty_file'
}
