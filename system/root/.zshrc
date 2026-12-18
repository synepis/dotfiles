# Installed to /root/.zshrc by sys-sync. Root's shell: `chsh -s /bin/zsh root`.
# If this file ever breaks the shell: `doas bash` still gets a root shell.

HISTSIZE=5000
SAVEHIST=5000
HISTFILE=~/.zsh_history
setopt share_history hist_ignore_dups

# Prompt: red user@host, so a root shell is never mistaken for a user one
PROMPT='%F{red}%n@%m%f %F{blue}%~%f %# '

# Basic auto/tab complete
autoload -U compinit
zstyle ':completion:*' menu select
zmodload zsh/complist
compinit
_comp_options+=(globdots)		# Include hidden files.

# Case-insensitive completion unless you type a capital letter;
# partial completion with '-' (e.g. 'u-b' -> 'usr-bin')
zstyle ':completion:*' matcher-list 'm:{a-z}={A-Z}' 'r:|[._-]=* r:|=*' 'l:|=* r:|=*'

# Editor
export EDITOR=nvim
autoload -Uz edit-command-line
zle -N edit-command-line
bindkey '^E' edit-command-line

# --- VI mode ---
bindkey -v
KEYTIMEOUT=20

bindkey -M viins 'jk' vi-cmd-mode
bindkey -M vicmd 'H' beginning-of-line
bindkey -M vicmd 'L' end-of-line

# Fix backspace in insert mode
bindkey -M viins "^?" backward-delete-char

# Vim keys in the tab complete menu
bindkey -M menuselect 'h' vi-backward-char
bindkey -M menuselect 'k' vi-up-line-or-history
bindkey -M menuselect 'l' vi-forward-char
bindkey -M menuselect 'j' vi-down-line-or-history

# Cursor shape per vi mode (block in command mode, beam in insert mode).
# Skipped on the Linux console, which doesn't understand these escape codes.
if [[ $TERM != linux ]]; then
  function zle-keymap-select {
    if [[ ${KEYMAP} == vicmd ]] || [[ $1 = 'block' ]]; then
      echo -ne '\e[1 q'
    elif [[ ${KEYMAP} == main ]] || [[ ${KEYMAP} == viins ]] ||
         [[ ${KEYMAP} = '' ]] || [[ $1 = 'beam' ]]; then
      echo -ne '\e[5 q'
    fi
  }
  zle -N zle-keymap-select
  zle-line-init() {
    zle -K viins
    echo -ne '\e[5 q'
  }
  zle -N zle-line-init
  echo -ne '\e[5 q'
  preexec() { echo -ne '\e[5 q' ;}
fi

# Aliases
alias ls='ls --color=auto'
alias ll='ls -lah'
alias vim='nvim'

mkcd() {
    mkdir -p "$1" && cd "$1"
}
