#!/usr/bin/env bash

set -e

usage() {
    echo "Usage: $0"
    echo "Changes the git configuration for the current repository."
    exit 1
}

if [ "$#" -ne 0 ]; then
    usage
fi

if ! git rev-parse --is-inside-work-tree > /dev/null 2>&1; then
    echo "Error: Not inside a Git repository"
    exit 1
fi

# Print current user details
echo "Current Git Configuration:"
echo "User Name: $(git config --get user.name)"
echo "User Email: $(git config --get user.email)"

# List SSH keys from ~/.ssh and ask user to choose one
echo "Available SSH keys in ~/.ssh:"
select SSH_KEY in ~/.ssh/*_rsa ~/.ssh/*_ed25519; do
    case "$SSH_KEY" in
        *_rsa|*_ed25519 )
            break;;
        * )
            echo "Invalid choice";;
    esac
done

# Ask user for new name and email
read -r -p "Enter new Git user name: " NEW_NAME
read -r -p "Enter new Git user email: " NEW_EMAIL

# core.sshCommand is executed by a shell. Quote the path so a key filename
# cannot append commands, and reject a glob that matched nothing.
if [ ! -f "$SSH_KEY" ]; then
    echo "Error: selected SSH key is not a regular file"
    exit 1
fi
quoted_key=$(printf '%q' "$SSH_KEY")
git config core.SshCommand "ssh -i $quoted_key -F /dev/null"
git config user.name "$NEW_NAME"
git config user.email "$NEW_EMAIL"
git config commit.gpgsign false

echo "Git configuration updated for this repository."
