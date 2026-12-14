"""Force-pushes the current branch, only if the remote branch is where the last fetch left it.

Run with `run` once the user has asked for it and seen which remote commits it replaces.
"""

import pygit2

repo = pygit2.Repository(".")
branch = repo.head.shorthand
remote = repo.remotes["origin"]
tracking = f"refs/remotes/{remote.name}/{branch}"

callbacks = None
if remote.url.startswith("https://github.com/"):
    import github
    callbacks = pygit2.RemoteCallbacks(credentials=github.credentials())

# Read before fetching: the fetch moves the tracking ref.
seen = repo.references[tracking].target if tracking in repo.references else None
remote.fetch(callbacks=callbacks)
now = repo.references[tracking].target if tracking in repo.references else None
if now != seen:
    raise SystemExit(f"{remote.name}/{branch} moved since the last fetch: look at its log before forcing.")

remote.push([f"+refs/heads/{branch}:refs/heads/{branch}"], callbacks=callbacks)
repo.references.create(tracking, repo.head.target, force=True)
old = str(seen)[:7] if seen else "nothing"
print(f"Force-pushed {branch} to {remote.name}: {old} → {str(repo.head.target)[:7]}")
