# Generic PATH additions (prepend git shim ahead of ~/.local/bin)
if test -d "$HOME/.x-cmd.root/local/data/pkg/sphere/X/l/j/h/bin"
   fish_add_path "$HOME/.x-cmd.root/local/data/pkg/sphere/X/l/j/h/bin"
end
if test -d "$HOME/.x-cmd.root/bin"
   fish_add_path "$HOME/.x-cmd.root/bin"
end
fish_add_path --move --prepend "$HOME/.local/bin"
if command -q pixi
   fish_add_path "$HOME/.pixi/bin"
end
if test -d "$HOME/.local/libexec/rg-git-shim"
   fish_add_path --move --prepend "$HOME/.local/libexec/rg-git-shim"
end
