# Recording options belong only to the terminal that started this shell.
unset URXVT_AI_SESSION URXVT_AI_LOG
# Restore the normal startup directory before zsh reads the user's rc files.
if [[ -n $URXVT_AI_ZDOTDIR ]]; then
    export ZDOTDIR=$URXVT_AI_ZDOTDIR
else
    unset ZDOTDIR
fi
unset URXVT_AI_ZDOTDIR
[[ ! -r ${ZDOTDIR:-$HOME}/.zshenv ]] || source "${ZDOTDIR:-$HOME}/.zshenv"
source "$HOME/.config/urxvt-ai/shell.zsh"
