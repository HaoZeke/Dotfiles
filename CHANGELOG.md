# Changelog

Notable changes to this repository appear in this file.

- - -

## [1.0.0] - 2027-01-01

Version 1.0.0 carries the first tag.
The commit history lists earlier changes.

#### Bug fixes

- An outdated checkout can no longer put old files back.
  The configuration refuses `apply`, `edit`, `init` and `update` in a checkout that lacks commits of the default branch.
  To install this rule, run `chezmoi init` once on each machine.
- After a restart, each session window shows the same chat as before.
- A machine that unseals its private files by hand now deletes the retired ones.

#### Tests

- The suite passes with the private files and without them.
