# Changelog

Notable changes to this repository appear in this file.

- - -
## [v1.0.3](https://github.com/HaoZeke/Dotfiles/compare/f948056edb98a69ed8ffb95e0c608350ec2c9fc6..v1.0.3) - 2027-01-01
#### Bug fixes
- (**apply**) close the gaps that a review of the guard found - ([f948056](https://github.com/HaoZeke/Dotfiles/commit/f948056edb98a69ed8ffb95e0c608350ec2c9fc6)) - [@HaoZeke](https://github.com/HaoZeke)
#### Documentation
- (**readme**) say which checkouts are refused - ([3905f72](https://github.com/HaoZeke/Dotfiles/commit/3905f726e42d5f4d72973accd6871b37a3e16440)) - [@HaoZeke](https://github.com/HaoZeke)

- - -

## [v1.0.2](https://github.com/HaoZeke/Dotfiles/compare/e38238eac6ba2795ed5f7d6d12a17fba88068950..v1.0.2) - 2027-01-01
#### Bug fixes
- (**permissions**) give the folder of the seat tool one source again - ([e38238e](https://github.com/HaoZeke/Dotfiles/commit/e38238eac6ba2795ed5f7d6d12a17fba88068950)) - [@HaoZeke](https://github.com/HaoZeke)

- - -

## [v1.0.1](https://github.com/HaoZeke/Dotfiles/compare/2fff9c0ad127c292426d7d94526d38a840032754..v1.0.1) - 2027-01-01
#### Bug fixes
- (**permissions**) keep the calendar settings closed and the slurm installer runnable - ([6eb3a3c](https://github.com/HaoZeke/Dotfiles/commit/6eb3a3c8a37af966ec8b406f403b0c8bf01f0730)) - [@HaoZeke](https://github.com/HaoZeke)
- (**permissions**) keep the folder of the seat tool closed - ([2fff9c0](https://github.com/HaoZeke/Dotfiles/commit/2fff9c0ad127c292426d7d94526d38a840032754)) - [@HaoZeke](https://github.com/HaoZeke)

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
