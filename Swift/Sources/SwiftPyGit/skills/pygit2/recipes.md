# pygit2 recipes

For what `scripts/git.py` doesn't do. This pygit2 has no diff, merge, merge base, ahead/behind, stash, blame, cherry-pick, revert, rebase or checkout of single files: build them from trees, blobs, walks and `difflib`. SSH remotes aren't available; use HTTPS.

## Commit

`create_commit(reference, author, committer, message, tree, parents)`: the tree is the Oid `index.write_tree()` returns, `parents` is empty for the first commit, and `"HEAD"` moves the current branch. The index changes in memory until `index.write()`, and `add_all()` leaves deleted files in it. `default_signature` raises `KeyError` without `user.name`: ask the user, don't set config.

```python
import pygit2

repo = pygit2.Repository(".")
index = repo.index
index.add_all()
for path, flags in repo.status().items():
    if flags & pygit2.enums.FileStatus.WT_DELETED:
        index.remove(path)
index.write()
tree = index.write_tree()
author = repo.default_signature
parents = [] if repo.head_is_unborn else [repo.head.target]
oid = repo.create_commit("HEAD", author, author, "Describe the change", tree, parents)
print(str(oid)[:7])
```

## History and old files

```python
for commit in repo.walk(repo.head.target, pygit2.enums.SortMode.TIME):
    print(commit.short_id, commit.author.name, commit.message.splitlines()[0])

old = repo.revparse_single("HEAD~1").tree["README.md"].data.decode()
```

## Diff

```python
import difflib

before = repo.revparse_single("HEAD").tree["README.md"].data.decode().splitlines()
with open("README.md") as file:
    after = file.read().splitlines()
print("\n".join(difflib.unified_diff(before, after, "a/README.md", "b/README.md", lineterm="")))
```

## Put a file back

`checkout` takes a reference name, such as `"refs/heads/main"`, not a path: write the blob instead.

```python
blob = repo.revparse_single("HEAD").tree["README.md"]
with open("README.md", "wb") as file:
    file.write(blob.data)
repo.index.add("README.md")
repo.index.write()
```

## Ahead and behind

```python
def count(tip, hidden) -> int:
    walker = repo.walk(tip)
    walker.hide(hidden)
    return sum(1 for _ in walker)

tracking = repo.branches.local[repo.head.shorthand].upstream
if tracking is not None:
    print(count(repo.head.target, tracking.target), "ahead,", count(tracking.target, repo.head.target), "behind")
```

## Push

`push` takes refspecs, and an HTTPS remote needs credentials: in PyPrompt, `github.credentials()` for GitHub; elsewhere `pygit2.UserPass(user, token)`. A rejected push raises `GitError`.

```python
remote = repo.remotes["origin"]
callbacks = None
if remote.url.startswith("https://github.com/"):
    import github
    callbacks = pygit2.RemoteCallbacks(credentials=github.credentials())
remote.push([f"refs/heads/{repo.head.shorthand}"], callbacks=callbacks)
```

## Force push

Only when the user asks. First show what it replaces, the remote commits the branch doesn't have (`count(tracking.target, repo.head.target)` above, and their messages from a walk), and wait for a yes. [examples/force_push.py](examples/force_push.py) refuses if the remote branch moved since the last fetch, then pushes a `+` refspec: run it with `run` from the repository's folder.
