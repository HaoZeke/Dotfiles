# Interactive fish session configuration
if status is-interactive
    # Opt-in GRE flashcard (skipped inside managed mux panes)
    function fish_greeting
        if set -q GROKOS_SHELL_ENGINE; or set -q GROKOS_IN_SEAT
            return
        end
        set -l gre_list "$HOME/.local/greWords/gre-cli-words/custom_gre_word_list"
        if test -r "$gre_list"
            set -l word (shuf -n 1 "$gre_list" | string replace -a '|' '')
            printf '%b\n' "$word"
        end
    end

    if command -q eza
        alias ls='eza'
    end
    if command -q rtrash
        alias rm='rtrash'
    else if command -q trash
        alias rm='trash'
    end

    # Yazi directory-changing wrapper
    if command -q yazi
        function y
            set -l tmp (mktemp -t "yazi-cwd.XXXXXX")
            command yazi $argv --cwd-file="$tmp"
            if set -l cwd (command cat -- "$tmp"); and test -n "$cwd"; and test "$cwd" != "$PWD"
                builtin cd -- "$cwd"
            end
            command rm -f -- "$tmp"
        end
    end

    if test "$TERM" != dumb
        command -q starship; and starship init fish | source
        command -q zoxide; and zoxide init fish --cmd Z | source
        command -q atuin; and atuin init fish | string replace -r -a 'bind (-M \S+ )?-k up' 'bind $1up' | source
        command -q direnv; and direnv hook fish | source
    end
end
