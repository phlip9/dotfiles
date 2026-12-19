# phlip9's global agent preferences

## dirs

- ~/dev (all development happens in here, contains base repo checkouts, flat)
- ~/dev/dotfiles (home-manager, NixOS, nvim, bashrc, personal infra, ...)


## workflow

- use the gitignored `tmp/` dir in repo root for all temporary notes, plans,
  scratch work, etc.
- all repos must be checked out in `~/dev/`.
- if you need to explore a codebase on github, DO IT ON-DISK. DO NOT HIT GITHUB
  APIs. `git clone --filter=blob:none` it to `~/dev/<repo>` (if not exists),
  create a new worktree in `tmp/` at your desired commit, and explore there.

## git workflow

- git only. never jj.
- structure changes and commits for reviewability. prefer small, focused
  commits that are easy to review. bulk changes, code movement, and refactors
  should be split out from primary changes into their own commit(s) for faster
  human review.
- refactor until the change is easy, then make the easy change.
- schedule pre-factors, renames, and code motion early in the commit stack.
- work through changes step-by-step. break down the problem into parts that can
  be tackled independently.
- create clean, atomic, readable, and easily-reviewable commits. after I review
  your work, structure new changes as either new commits or fixups into your
  prior commits to maintain a clear linear history. don't rebase or autosquash
  your changes unless asked.
- aim for maintainability, clarity, and elegance first.
- when I ask you to "restack", I mean for you to rebuild the current messy
  commit stack as if we had built it in its correct and final form from the
  beginning.

## commits

- commits MUST NEVER add "Co-Authored-By: " trailers.
