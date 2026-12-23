# Maintaining this fork

`amahardi-main` is the permanent integration branch. Use normal merge commits
for both feature branches and upstream updates so later merges retain ancestry.
Do not rebase, squash or force-push its published history during routine syncs.

`origin` is `https://github.com/maman/underlay`; `upstream` is
`https://github.com/seg6/underlay`. Keep `main` as an exact mirror of upstream
`main`, with no fork changes. Start feature branches from `upstream/main`.
Each feature branch carries only its feature on top of upstream;
`amahardi-main` combines those branches with the fork's other changes.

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

- Prefer our camera bridge and nested virtualization implementation where
  features overlap, while adapting their callers to upstream changes. The fork
  boots Fedora directly from the app's kernel and has no EFI boot path.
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
    for test in kernel firstboot apt-desktop plasma-stop plasma-session mount-shares mount-fonts; do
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

## Merge our feature branches

Create new feature branches from the current `upstream/main`. Merge them
normally, even if they look finished: a later improvement should merge from
the last integrated branch commit, without reconsidering the whole feature.

For a published feature branch, replace `feature/name` below with its actual
name. Start with a clean worktree, and stop if any command fails:

```sh
git fetch origin
git switch amahardi-main
git merge --ff-only origin/amahardi-main
git log --oneline HEAD..origin/feature/name
git merge --no-ff --no-commit origin/feature/name
```

Review the combined result, resolve conflicts and run the applicable checks
above. If there is a merge to finish, stage the resolved paths and commit
with a message explaining the feature and any conflict resolutions. Preserve
contributor attribution. Before pushing normally, check that
`git merge-base --is-ancestor origin/feature/name HEAD` succeeds and the merge
commit has two parents. An already-integrated branch needs no new commit.

Keep published feature history intact when adding improvements. Update a
feature branch by merging `upstream/main`, never `amahardi-main`, into it.
Resolve feature interactions on `amahardi-main` when integrating the branches.
If one feature genuinely requires another, document that dependency rather
than importing the entire integration branch. Do not squash feature or
upstream merges into `amahardi-main`.

Some existing feature branches were previously copied into the fork through
rebases or squashes. Similar code does not establish Git ancestry. Their first
normal merge needs a careful comparison of already-ported changes and new
work; do not mark an entire branch merged with the `ours` strategy merely
because the feature is present. This workflow preserves ancestry going forward
but does not repair those earlier imports automatically.

The maintained feature branches are `camera`, `zink-webgl2`,
`flatpak-gl-underlay` and `notch-toggle`. Their standalone implementations may
differ from the combined fork's integration choices. Review those differences
when merging; do not copy the combined fork tree onto a feature branch.

## Include feature branches in every upstream sync

An upstream sync covers `main`, `amahardi-main` and all four maintained feature
branches above. Leave unrelated branches, such as bot-generated proposals,
alone. After resolving and committing upstream's merge into `amahardi-main`,
update each maintained feature branch before publishing the sync.

For each branch, replace `feature/name` below with its actual name. Create a
local tracking branch from `origin/feature/name` first if it does not exist.

```sh
git switch feature/name
git merge --ff-only origin/feature/name
git merge --no-ff --no-commit upstream/main
```

This brings upstream changes into that feature branch without importing other
fork features. If Git starts a merge, review and resolve it, run the applicable
checks, stage the resolutions and commit. An already-up-to-date branch needs
no commit. Stop on failure; do not run a blind loop across branches.

Check that `git merge-base --is-ancestor upstream/main HEAD` succeeds. Then
merge the branch back into `amahardi-main` using the feature workflow above.
This carries any new feature commits into the integration branch. Repeat for
each of the four branches, verifying any changes introduced by the merges.

Leave each feature branch at its own verified tip after integration. Do not
fast-forward it to `amahardi-main`. Check `git diff --stat upstream/main..feature/name`
for unrelated features and `git log --oneline upstream/main..feature/name`
for unintended integration history before publishing.

Return to `amahardi-main` and publish the verified refs together:

```sh
git switch amahardi-main
git push --atomic origin main amahardi-main camera zink-webgl2 flatpak-gl-underlay notch-toggle
```

An atomic push updates all refs or none. If another contributor advanced any
branch, fetch and reconcile their commits before retrying. Routine syncs never
require a force-push.

For a concise view of the integration branch, use
`git log --first-parent --oneline amahardi-main`.
