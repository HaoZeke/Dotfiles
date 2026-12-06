# Generic PATH additions (prepend git shim ahead of ~/.local/bin)
fish_add_path --move --prepend "$HOME/.local/bin"
if command -q pixi
   fish_add_path "$HOME/.pixi/bin"
end
if test -d "$HOME/.local/libexec/rg-git-shim"
   fish_add_path --move --prepend "$HOME/.local/libexec/rg-git-shim"
end
