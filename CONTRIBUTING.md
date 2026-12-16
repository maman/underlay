# Maintaining this fork

`amahardi-main` is the permanent integration branch. Squash our feature
branches into it, but merge upstream updates with a normal merge commit.
Do not rebase, squash or force-push its published history during routine syncs.

`origin` is `https://github.com/maman/underlay`; `upstream` is
`https://github.com/seg6/underlay`. Keep `main` as an exact mirror of upstream
`main`, with no fork changes. Start our feature branches from `amahardi-main`.

## Configure each checkout

These settings live in `.git/config`; a fresh clone does not inherit them.
Check `git remote -v` first. If `upstream` is missing, add it with
`git remote add upstream https://github.com/seg6/underlay`.

```sh
git config --local pull.ff only
git config --local pull.rebase false
git config --local branch.amahardi-main.rebase false
git config --local rerere.enabled true
git config --local rerere.autoupdate false
```

A plain pull now refuses divergent histories instead of silently creating a
merge or rewriting commits. Use the explicit upstream merge below.
`rerere` records conflict resolutions and can reuse them when a conflict
recurs. Its cache is local, too. Reused resolutions remain unstaged so they
can be reviewed before acceptance; reuse does not establish correctness.

## Merge upstream without rewriting the fork

Start with a clean worktree (`git status --short` should print nothing).
Commit current work on its own feature branch or stash it first. Run these
steps in order and stop if any command fails.

Fetch both remotes and fast-forward the mirror:

```sh
git fetch origin
git fetch upstream
git switch main
git merge --ff-only origin/main
git merge --ff-only upstream/main
test "$(git rev-parse HEAD)" = "$(git rev-parse upstream/main)"
git push origin main
```

If `main` diverged or contains commits absent from upstream, investigate
instead of resetting it or force-pushing. The equality check prevents
publishing an ahead-of-upstream branch as the mirror.

Update the fork from its published branch, then begin the upstream merge:

```sh
git switch amahardi-main
git merge --ff-only origin/amahardi-main
git log --oneline HEAD..upstream/main
git merge --no-ff --no-commit upstream/main
```

If Git reports "Already up to date", there is no merge to commit. Otherwise,
resolve conflicts and inspect the complete merge before committing. Use
`git status`, `git diff`, `git diff --cached` and `git rerere diff` to review
both new and reused resolutions. Stage resolved paths explicitly. To abandon
an uncommitted merge, use `git merge --abort`.

Port our changes onto upstream's current interfaces. Do not use a blanket
`ours` strategy or `-Xours`: either can discard upstream behavior we need.

- Prefer our camera bridge and nested virtualization/EFI implementation where
  features overlap, while adapting their callers to upstream changes.
- Compare overlapping fixes before retaining both. A fix already supplied by
  upstream may need no fork-specific code anymore.
- Preserve upstream input recovery, gamepads, USB forwarding and live shares.
  If those change, check their requirements against our slim kernel. USB/IP
  import needs VHCI and the device-class drivers; GameController forwarding
  needs uinput. Physical USB controller drivers are a separate concern.
- When upstream changes vendored revisions or patches, verify our patch series
  against the pinned sources, then rebuild the affected dependency.

## Verify before publishing a merge

Run the Linux checks:

```sh
(
    set -e
    cargo test --locked -p underlay-proto -p underlay-agent
    for test in kernel firstboot arch-desktop plasma-stop plasma-session mount-shares; do
        bash "guest/tests/$test.sh"
    done
    python3 guest/tests/plasma-scale.py
)
```

On a Mac with the real vendored libraries built, run:

```sh
swift test --package-path host
cargo check --locked --workspace --tests
dist/dev-build.sh
```

Also exercise the changed behavior. UI changes need rendered inspection;
camera, USB, gamepad and nested-virtualization changes may need a real VM and
physical devices. Kernel changes need configuration resolution and the
recipe's option checks after `olddefconfig`. See [Building](docs/building.md)
and [Patches](docs/patches.md). Record any checks that could not run.

Once verification passes and all resolutions are staged:

```sh
git diff --cached --check
git commit
git merge-base --is-ancestor upstream/main HEAD
git show --no-patch --format='%h %p %s' HEAD
git push origin amahardi-main
```

The merge commit must have two parents. Its message should also explain
meaningful conflict resolutions and preserve contributor attribution. Before
committing, review staged content for secrets. Patch files can contain
intentional whitespace; inspect warnings rather than rewriting their contents
just to silence `--check`.

A rejected push means the remote moved. Fetch and inspect the new commits;
do not force-push over them. Upstream merge ancestry lets the next sync start
from the previously integrated upstream commit, without replaying our stack.

The current build workflow runs manually or on `v*` tags, not on branch pushes.
A successful push with no checks is not CI verification. A manual build is a
separate action; do not create a release tag just to get CI.

## Squash our feature branches

Create each feature branch from the current `amahardi-main`. Before landing
it, update `amahardi-main` from `origin/amahardi-main` with `--ff-only` and
review the feature's combined diff. Then run `git merge --squash feature/name`
on `amahardi-main`, replacing `feature/name` with the actual branch name.
Resolve conflicts, verify the result, and commit it with a feature-specific
message and contributor attribution. Push normally.

Squashing is appropriate for a completed feature branch that will not be
repeatedly merged. Never squash `upstream/main` into `amahardi-main`: that
would omit the upstream parent and lose the ancestry needed for future syncs.

For a concise view of the integration branch, use
`git log --first-parent --oneline amahardi-main`.
