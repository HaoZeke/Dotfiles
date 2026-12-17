# Generic PATH additions (prepend git shim ahead of ~/.local/bin).
# Uses builtin `set -gx PATH` instead of repeated `fish_add_path` calls to
# avoid autoloading `fish_add_path` and writing universal vars (~70ms/shell).
for _p in \
    "$HOME/.x-cmd.root/local/data/pkg/sphere/X/l/j/h/bin" \
    "$HOME/.x-cmd.root/bin" \
    "$HOME/.pixi/bin"
    if test -d "$_p"; and not contains -- "$_p" $PATH
        set -gx PATH $_p $PATH
    end
end
for _p in "$HOME/.bun/bin" "$HOME/.local/bin" "$HOME/.local/libexec/rg-git-shim"
    if test -d "$_p"
        if set -l _idx (contains -i -- "$_p" $PATH)
            set -e PATH[$_idx]
        end
        set -gx PATH $_p $PATH
    end
end
set -e _p _idx
