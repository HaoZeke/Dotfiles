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
        set -l _fish_cache (set -q XDG_CACHE_HOME; and echo "$XDG_CACHE_HOME"; or echo "$HOME/.cache")/shell-init
        for _prog in starship zoxide atuin direnv
            set -l _bin (command -s $_prog 2>/dev/null)
            test -n "$_bin"; or continue
            set -l _cf "$_fish_cache/$_prog.fish"
            if not test -s "$_cf"; or test "$_bin" -nt "$_cf"; or test "$HOME/.config/fish/config.fish" -nt "$_cf"
                mkdir -p "$_fish_cache"
                switch $_prog
                    case starship
                        $_bin init fish --print-full-init >"$_cf"
                    case zoxide
                        $_bin init fish --cmd Z >"$_cf"
                    case atuin
                        $_bin init fish \
                            | string replace -r -a 'bind (-M \S+ )?-k up' 'bind $1up' \
                            | string replace 'set -gx ATUIN_SESSION (atuin uuid)' 'if test -r /proc/sys/kernel/random/uuid; read -l _atuin_u </proc/sys/kernel/random/uuid; set -gx ATUIN_SESSION (string replace -a "-" "" -- $_atuin_u); else; set -gx ATUIN_SESSION (atuin uuid); end' \
                            >"$_cf"
                    case direnv
                        $_bin hook fish >"$_cf"
                end
            end
            source "$_cf"
        end
    end
end
