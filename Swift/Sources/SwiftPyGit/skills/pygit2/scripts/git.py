"""git's everyday commands on pygit2: `git.py [-C <folder>] <command> [arguments]`.

Errors are one `error: …` line on stderr and exit code 1. `git.py -h` lists the commands.
"""

import argparse
import difflib
import os
import sys
import time

import pygit2
from pygit2.enums import FileStatus, ObjectType, ResetMode, SortMode

LINES = 300
UNSUPPORTED = ("merge", "rebase", "stash", "cherry-pick", "blame")
NO_IDENTITY = "no identity. Ask the user for a name and email, then pass --name and --email. Don't set config."

STAGED = [
    (FileStatus.INDEX_NEW, "A"), (FileStatus.INDEX_MODIFIED, "M"), (FileStatus.INDEX_DELETED, "D"),
    (FileStatus.INDEX_RENAMED, "R"), (FileStatus.INDEX_TYPECHANGE, "T"),
]
UNSTAGED = [
    (FileStatus.WT_MODIFIED, "M"), (FileStatus.WT_DELETED, "D"),
    (FileStatus.WT_RENAMED, "R"), (FileStatus.WT_TYPECHANGE, "T"),
]
ANY_STAGED = FileStatus.INDEX_NEW | FileStatus.INDEX_MODIFIED | FileStatus.INDEX_DELETED \
    | FileStatus.INDEX_RENAMED | FileStatus.INDEX_TYPECHANGE
ANY_UNSTAGED = FileStatus.WT_MODIFIED | FileStatus.WT_DELETED | FileStatus.WT_RENAMED | FileStatus.WT_TYPECHANGE

# The folder commands run in: -C's, else the current one. Never os.chdir, as the
# script may run inside a host's own process.
here = os.getcwd()


class Failure(Exception):
    """Ends the command with an `error:` line."""


class Parser(argparse.ArgumentParser):
    def error(self, message: str):
        raise Failure(f"{self.prog}: {message}")


# MARK: Repository and paths

def open_repo() -> pygit2.Repository:
    try:
        repo = pygit2.Repository(here)
    except pygit2.GitError:
        raise Failure(f"not a git repository: {here}, nor any folder above it") from None
    if repo.workdir is None:
        raise Failure("the repository is bare: it has no files to work on")
    return repo


def root(repo: pygit2.Repository) -> str:
    return os.path.realpath(repo.workdir)


def in_repo(repo: pygit2.Repository, path: str) -> str:
    """A path given relative to `here`, from the repository's root; "" for the root."""
    relative = os.path.relpath(os.path.realpath(os.path.join(here, path)), root(repo))
    if relative == ".":
        return ""
    if relative == ".." or relative.startswith(".." + os.sep):
        raise Failure(f"{path} is outside the repository")
    return relative.replace(os.sep, "/")


def shown(repo: pygit2.Repository, path: str) -> str:
    """A path from the repository's root, as seen from `here`."""
    full = os.path.join(root(repo), path)
    relative = os.path.relpath(full, os.path.realpath(here)).replace(os.sep, "/")
    return relative + "/" if path.endswith("/") and not relative.endswith("/") else relative


def under(path: str, filters: list[str]) -> bool:
    return not filters or any(not f or path == f or path.startswith(f.rstrip("/") + "/") for f in filters)


def revision(repo: pygit2.Repository, rev: str) -> pygit2.Object:
    try:
        return repo.revparse_single(rev)
    except (KeyError, ValueError, pygit2.GitError):
        raise Failure(f"unknown revision {rev}") from None


def commit_of(repo: pygit2.Repository, rev: str) -> pygit2.Commit:
    obj = revision(repo, rev)
    while isinstance(obj, pygit2.Tag):
        obj = obj.get_object()
    if not isinstance(obj, pygit2.Commit):
        raise Failure(f"{rev} isn't a commit")
    return obj


def head_commit(repo: pygit2.Repository) -> pygit2.Commit | None:
    return None if repo.head_is_unborn else repo[repo.head.target]


def branch_name(repo: pygit2.Repository) -> str:
    if repo.head_is_detached:
        raise Failure("HEAD is detached: switch to a branch first")
    if repo.head_is_unborn:
        return repo.references["HEAD"].target.removeprefix("refs/heads/")
    return repo.head.shorthand


def revs_and_paths(repo: pygit2.Repository, items: list[str], most: int) -> tuple[list[str], list[str]]:
    """Leading items that name a revision and no file, up to `most`; the rest are paths."""
    if "--" in items:
        at = items.index("--")
        return items[:at][:most], [in_repo(repo, item) for item in items[at + 1:]]
    revs = []
    for item in items:
        if len(revs) == most or os.path.exists(os.path.join(here, item)):
            break
        try:
            repo.revparse_single(item)
        except (KeyError, ValueError, pygit2.GitError):
            break
        revs.append(item)
    return revs, [in_repo(repo, item) for item in items[len(revs):]]


def short(oid) -> str:
    return str(oid)[:7]


def summary(commit: pygit2.Commit) -> str:
    lines = commit.message.strip().splitlines()
    return lines[0] if lines else ""


def date(commit: pygit2.Commit, with_time: bool = False) -> str:
    moment = time.gmtime(commit.commit_time + commit.commit_time_offset * 60)
    if not with_time:
        return time.strftime("%Y-%m-%d", moment)
    offset = commit.commit_time_offset
    sign = "-" if offset < 0 else "+"
    return time.strftime("%Y-%m-%d %H:%M ", moment) + f"{sign}{abs(offset) // 60:02}{abs(offset) % 60:02}"


def capped(lines: list[str], hint: str = "pass a path to narrow it") -> None:
    for line in lines[:LINES]:
        print(line)
    if len(lines) > LINES:
        print(f"… cut at {LINES} of {len(lines)} lines; {hint}.")


# MARK: Upstream

def credentials(url: str) -> pygit2.RemoteCallbacks | None:
    """A GitHub token for GitHub's HTTPS URLs, where the github module has one."""
    if not url.startswith("https://github.com/"):
        return None
    try:
        import github
    except ImportError:
        return None
    return pygit2.RemoteCallbacks(credentials=github.credentials())


def upstream(repo: pygit2.Repository, branch: str) -> tuple[str, str, pygit2.Oid | None]:
    """The branch's remote, its branch there, and the remote-tracking commit;
    without an upstream, origin's branch of the same name."""
    local = repo.branches.local.get(branch)
    name = local.upstream_name if local is not None else None
    if name is not None:
        tracking = repo.branches.remote[name.removeprefix("refs/remotes/")]
        remote = tracking.remote_name
        return remote, name.removeprefix(f"refs/remotes/{remote}/"), tracking.target
    remotes = repo.remotes.names()
    remote = "origin" if "origin" in remotes else (remotes[0] if len(remotes) == 1 else "origin")
    reference = repo.references.get(f"refs/remotes/{remote}/{branch}")
    return remote, branch, reference.target if reference is not None else None


def count(repo: pygit2.Repository, tip, hidden) -> int:
    walker = repo.walk(tip)
    if hidden is not None:
        walker.hide(hidden)
    return sum(1 for _ in walker)


def is_pushed(repo: pygit2.Repository, oid: pygit2.Oid) -> bool:
    """Whether a remote's branch had the commit at the last fetch or push."""
    # Without a remote's HEAD: it names another branch, which can be gone.
    names = [name for name in repo.branches.remote if not name.endswith("/HEAD")]
    tips = [repo.branches.remote[name].target for name in names]
    return any(count(repo, oid, tip) == 0 for tip in tips)


def where(repo: pygit2.Repository) -> str:
    if repo.head_is_detached:
        return f"HEAD detached at {short(repo.head.target)}"
    branch = branch_name(repo)
    if repo.head_is_unborn:
        return f"On {branch}, no commits yet"
    remote, theirs, tracking = upstream(repo, branch)
    if tracking is None:
        return f"On {branch}, not on a remote yet"
    head = repo.head.target
    return f"On {branch}, {count(repo, head, tracking)} ahead, {count(repo, tracking, head)} behind {remote}/{theirs}"


# MARK: Reading

def status(_: argparse.Namespace) -> None:
    repo = open_repo()
    print(where(repo))
    sections: dict[str, list[str]] = {"staged": [], "unstaged": [], "untracked": [], "conflicted": []}
    for path, flags in sorted(repo.status(untracked_files="normal").items()):
        if flags & FileStatus.CONFLICTED:
            sections["conflicted"].append(shown(repo, path))
            continue
        for flag, letter in STAGED:
            if flags & flag:
                sections["staged"].append(f"{letter} {shown(repo, path)}")
        for flag, letter in UNSTAGED:
            if flags & flag:
                sections["unstaged"].append(f"{letter} {shown(repo, path)}")
        if flags & FileStatus.WT_NEW:
            sections["untracked"].append(shown(repo, path))
    if not any(sections.values()):
        print("nothing to commit, working tree clean")
        return
    for title, entries in sections.items():
        if len(entries) > 50:
            entries = entries[:50] + [f"… and {len(entries) - 50} more"]
        for index, entry in enumerate(entries):
            print(f"{title + ':' if index == 0 else '':<11}{entry}")


def blob_at(tree: pygit2.Tree | None, path: str) -> bytes | None:
    if tree is None:
        return None
    try:
        obj = tree[path]
    except (KeyError, pygit2.GitError):
        return None
    return obj.data if isinstance(obj, pygit2.Blob) else None


def in_tree(tree: pygit2.Tree, path: str) -> bool:
    try:
        tree[path]
        return True
    except (KeyError, pygit2.GitError):
        return False


def on_disk(repo: pygit2.Repository, path: str) -> bytes | None:
    file = os.path.join(root(repo), path)
    if os.path.islink(file):
        return os.readlink(file).encode()
    if not os.path.isfile(file):
        return None
    with open(file, "rb") as handle:
        return handle.read()


def in_index(repo: pygit2.Repository) -> dict[str, bytes]:
    """Each staged file's blob id."""
    return {entry.path: entry.id for entry in repo.index}


def text_lines(data: bytes) -> list[str] | None:
    if b"\0" in data[:8000]:
        return None
    return data.decode("utf-8", "replace").splitlines()


def file_diff(name: str, old: bytes | None, new: bytes | None) -> list[str]:
    if old == new:
        return []
    a = f"a/{name}" if old is not None else "/dev/null"
    b = f"b/{name}" if new is not None else "/dev/null"
    old_lines, new_lines = text_lines(old or b""), text_lines(new or b"")
    if old_lines is None or new_lines is None:
        return [f"Binary files {a} and {b} differ"]
    lines = list(difflib.unified_diff(old_lines, new_lines, a, b, lineterm=""))
    return lines or [f"--- {a}", f"+++ {b}"]


def print_diff(repo: pygit2.Repository, changes: list[tuple[str, bytes | None, bytes | None]]) -> None:
    lines, starts = [], []
    for path, old, new in changes:
        starts.append((len(lines), path))
        lines += file_diff(shown(repo, path), old, new)
    if len(lines) > LINES:
        rest = [shown(repo, path) for start, path in starts if start >= LINES]
        hint = "pass a path to narrow it" + (f"; not shown: {', '.join(rest)}" if rest else "")
        capped(lines, hint)
    else:
        capped(lines)


def entries(tree: pygit2.Tree | None) -> dict[str, pygit2.Object]:
    return {} if tree is None else {obj.name: obj for obj in tree}


def tree_changes(old: pygit2.Tree | None, new: pygit2.Tree | None, prefix: str = "") -> list[tuple[str, bytes | None, bytes | None]]:
    """The files that differ between two trees, skipping subtrees with the same id."""
    changes = []
    before, after = entries(old), entries(new)
    for name in sorted(set(before) | set(after)):
        first, second = before.get(name), after.get(name)
        if first is not None and second is not None and first.id == second.id:
            continue
        path = prefix + name
        first_tree = first if isinstance(first, pygit2.Tree) else None
        second_tree = second if isinstance(second, pygit2.Tree) else None
        if first_tree is not None or second_tree is not None:
            changes += tree_changes(first_tree, second_tree, path + "/")
        first_data = first.data if isinstance(first, pygit2.Blob) else None
        second_data = second.data if isinstance(second, pygit2.Blob) else None
        if first_data is not None or second_data is not None:
            changes.append((path, first_data, second_data))
    return sorted(changes, key=lambda change: change[0])


def diff(options: argparse.Namespace) -> None:
    repo = open_repo()
    revs, paths = revs_and_paths(repo, options.items, 0 if options.staged else 1)
    head = head_commit(repo)
    head_tree = head.tree if head is not None else None
    changes = []
    if options.staged:
        index = in_index(repo)
        for path, flags in sorted(repo.status(untracked_files="no").items()):
            if flags & ANY_STAGED and under(path, paths):
                new = repo[index[path]].data if path in index else None
                changes.append((path, blob_at(head_tree, path), new))
    elif revs:
        tree = commit_of(repo, revs[0]).tree
        index = in_index(repo)
        names = {path for path, _, _ in tree_changes(tree, head_tree)}
        names |= set(repo.status(untracked_files="no"))
        for path in sorted(names):
            if under(path, paths):
                changes.append((path, blob_at(tree, path), on_disk(repo, path) if path in index else None))
    else:
        index = in_index(repo)
        for path, flags in sorted(repo.status(untracked_files="no").items()):
            if flags & ANY_UNSTAGED and under(path, paths) and path in index:
                changes.append((path, repo[index[path]].data, on_disk(repo, path)))
    print_diff(repo, changes)


def touches(commit: pygit2.Commit, path: str) -> bool:
    def id_at(tree: pygit2.Tree) -> str | None:
        try:
            return str(tree[path].id)
        except (KeyError, pygit2.GitError):
            return None
    parent = commit.parents[0].tree if commit.parents else None
    return id_at(commit.tree) != (id_at(parent) if parent is not None else None)


def log(options: argparse.Namespace) -> None:
    repo = open_repo()
    revs, paths = revs_and_paths(repo, options.items, 1)
    if not revs and repo.head_is_unborn:
        print("no commits yet")
        return
    start = commit_of(repo, revs[0]) if revs else repo[repo.head.target]
    lines = []
    for commit in repo.walk(start.id, SortMode.TIME):
        if len(lines) == min(max(options.n, 1), LINES):
            break
        if paths and not any(touches(commit, path) for path in paths):
            continue
        lines.append(f"{commit.short_id} {date(commit)} {commit.author.name}  {summary(commit)}")
    print("\n".join(lines))


def show(options: argparse.Namespace) -> None:
    repo = open_repo()
    revs, paths = revs_and_paths(repo, options.items, 1)
    if options.items and not revs and not os.path.exists(os.path.join(here, options.items[0])):
        raise Failure(f"unknown revision {options.items[0]}")
    obj = revision(repo, revs[0] if revs else "HEAD")
    lines = []
    while isinstance(obj, pygit2.Tag):
        lines += [f"tag {obj.name}"]
        if obj.tagger is not None:
            lines += [f"Tagger: {obj.tagger.name} <{obj.tagger.email}>"]
        lines += ["", *("    " + line for line in obj.message.strip().splitlines()), ""]
        obj = obj.get_object()
    if isinstance(obj, pygit2.Blob):
        text = text_lines(obj.data)
        capped(text if text is not None else ["(binary file)"], "read the file for the rest")
        return
    if isinstance(obj, pygit2.Tree):
        capped([entry.name + ("/" if isinstance(entry, pygit2.Tree) else "") for entry in obj])
        return
    commit = obj
    lines += [
        f"commit {commit.id}",
        f"Author: {commit.author.name} <{commit.author.email}>",
        f"Date:   {date(commit, with_time=True)}",
        "",
        *("    " + line for line in commit.message.strip().splitlines()),
        "",
    ]
    for line in lines:
        print(line)
    parent = commit.parents[0].tree if commit.parents else None
    print_diff(repo, [change for change in tree_changes(parent, commit.tree) if under(change[0], paths)])


def branches(_: argparse.Namespace) -> None:
    repo = open_repo()
    current = None if repo.head_is_detached else branch_name(repo)
    for name in sorted(repo.branches.local):
        branch = repo.branches.local[name]
        line = f"{'*' if name == current else ' '} {name}  {short(branch.target)}"
        remote, theirs, tracking = upstream(repo, name)
        if tracking is not None:
            line += f"  [{remote}/{theirs}: {count(repo, branch.target, tracking)} ahead, {count(repo, tracking, branch.target)} behind]"
        print(f"{line}  {summary(repo[branch.target])}")
    if current is not None and current not in repo.branches.local:
        print(f"* {current}  (no commits yet)")
    remote = [name for name in sorted(repo.branches.remote) if not name.endswith("/HEAD")]
    if remote:
        print("remote: " + ", ".join(remote))


def remotes(_: argparse.Namespace) -> None:
    repo = open_repo()
    for remote in repo.remotes:
        print(f"{remote.name}  {remote.url}")


def tags(_: argparse.Namespace) -> None:
    repo = open_repo()
    for name in sorted(name for name in repo.references if name.startswith("refs/tags/")):
        target = repo.references[name].peel()
        print(f"{name.removeprefix('refs/tags/')}  {target.short_id}")


# MARK: Changing

def identity(repo: pygit2.Repository, options: argparse.Namespace) -> pygit2.Signature:
    """--name and --email, else the repository's own; with --as-github, the GitHub account's."""
    if getattr(options, "as_github", False):
        try:
            import github
        except ImportError:
            raise Failure("--as-github needs PyPrompt's github module") from None
        signature = github.signature()
        if signature is None:
            raise Failure("not signed in to GitHub: sign in, or commit without --as-github")
        return signature
    if options.author_name or options.author_email:
        if not (options.author_name and options.author_email):
            raise Failure("pass both --name and --email")
        return pygit2.Signature(options.author_name, options.author_email)
    try:
        return repo.default_signature
    except KeyError:
        raise Failure(NO_IDENTITY) from None


def stage(repo: pygit2.Repository, path: str) -> None:
    """Adds a file or folder to the index as it is on disk, a deleted one as deleted."""
    index = repo.index
    file = os.path.join(root(repo), path)
    if path == "" or os.path.isdir(file) and not os.path.islink(file):
        index.add_all([path] if path else [])
        # add_all leaves deleted files in the index.
        for name, flags in repo.status(untracked_files="no").items():
            if flags & FileStatus.WT_DELETED and under(name, [path]):
                index.remove(name)
    elif os.path.lexists(file):
        if repo.path_is_ignored(path):
            raise Failure(f"{path} is ignored by .gitignore")
        index.add(path)
    elif path in in_index(repo):
        index.remove(path)
    else:
        raise Failure(f"{path} matches no file")


def add(options: argparse.Namespace) -> None:
    repo = open_repo()
    if not options.all and not options.paths:
        raise Failure("name the paths to add, or pass -A for everything")
    for path in [""] if options.all else [in_repo(repo, path) for path in options.paths]:
        stage(repo, path)
    repo.index.write()
    status(options)


def write_file(repo: pygit2.Repository, path: str, blob: pygit2.Blob) -> None:
    file = os.path.join(root(repo), path)
    os.makedirs(os.path.dirname(file), exist_ok=True)
    if os.path.islink(file):
        os.remove(file)
    with open(file, "wb") as handle:
        handle.write(blob.data)
    if blob.filemode == 0o100755:
        os.chmod(file, 0o755)


def restore(options: argparse.Namespace) -> None:
    repo = open_repo()
    head = head_commit(repo)
    if head is None:
        raise Failure("no commits yet: nothing to restore from")
    changed = repo.status(untracked_files="no")
    index, staged = repo.index, in_index(repo)
    names = set()
    for given in options.paths:
        path = in_repo(repo, given)
        matched = {name for name in changed if under(name, [path])}
        if not matched and path and path not in staged and not in_tree(head.tree, path):
            raise Failure(f"{given} matches no tracked file")
        names |= matched
    for path in sorted(names):
        try:
            blob = head.tree[path]
        except (KeyError, pygit2.GitError):
            blob = None
        if not isinstance(blob, pygit2.Blob):
            if path not in staged:
                raise Failure(f"{path} isn't tracked: nothing to restore")
            # New since HEAD: unstaged, but the file stays.
            index.remove(path)
            continue
        file = os.path.join(root(repo), path)
        if options.staged:
            # This pygit2 stages files only from disk, so HEAD's copy goes
            # through the file, which then gets its own content back.
            kept = on_disk(repo, path)
            write_file(repo, path, blob)
            index.add(path)
            if kept is None:
                os.remove(file)
            else:
                with open(file, "wb") as handle:
                    handle.write(kept)
        else:
            write_file(repo, path, blob)
            index.add(path)
    index.write()
    status(options)


def commit(options: argparse.Namespace) -> None:
    repo = open_repo()
    replaced = head_commit(repo) if options.amend else None
    if options.amend and replaced is None:
        raise Failure("no commits yet: nothing to amend")
    message = (options.message or "").strip()
    if replaced is not None and options.message is None:
        message = replaced.message
    if not message:
        raise Failure("a commit needs a message")
    author = committer = identity(repo, options)
    if replaced is not None:
        old = replaced.author
        # When it was written stays; who wrote it too, unless a new identity is given.
        if options.author_name or options.as_github:
            author = pygit2.Signature(author.name, author.email, old.time, old.offset)
        else:
            author = old
    index = repo.index
    if options.all:
        for path, flags in repo.status(untracked_files="no").items():
            if flags & FileStatus.WT_DELETED:
                index.remove(path)
            elif flags & (FileStatus.WT_MODIFIED | FileStatus.WT_TYPECHANGE):
                index.add(path)
        index.write()
    changes = []
    for path, flags in sorted(repo.status(untracked_files="no").items()):
        for flag, letter in STAGED:
            if flags & flag:
                changes.append(f"{letter} {shown(repo, path)}")
    if replaced is not None:
        same = (author.name, author.email) == (replaced.author.name, replaced.author.email)
        if options.author_name or options.as_github:
            same = same and (committer.name, committer.email) == (replaced.committer.name, replaced.committer.email)
        if not changes and same and message.strip() == replaced.message.strip():
            raise Failure("nothing to amend: pass -m, or --name and --email, or stage files with add")
    elif not changes:
        raise Failure("nothing to commit: stage files with add, or pass -a")
    tree = index.write_tree()
    branch = branch_name(repo) if not repo.head_is_detached else "detached HEAD"
    if replaced is None:
        parents = [] if repo.head_is_unborn else [repo.head.target]
        oid = repo.create_commit("HEAD", author, committer, message, tree, parents)
    else:
        # Not onto "HEAD": that takes only a commit whose first parent is the current one.
        oid = repo.create_commit(None, author, committer, message, tree, replaced.parent_ids)
        if repo.head_is_detached:
            repo.set_head(oid)
        else:
            repo.head.set_target(oid)
    if len(changes) > 20:
        changes = changes[:20] + [f"and {len(changes) - 20} more"]
    print(f"[{branch} {short(oid)}] {message.splitlines()[0]}")
    print(f"{author.name} <{author.email}>: {', '.join(changes) or 'the same files'}")
    if replaced is not None:
        print(f"Replaced {replaced.short_id}")
        if is_pushed(repo, replaced.id):
            print("The replaced commit is on the remote: push will be refused there")


def branch(options: argparse.Namespace) -> None:
    repo = open_repo()
    if options.delete:
        if not repo.head_is_detached and options.name == branch_name(repo):
            raise Failure(f"{options.name} is the current branch: switch to another first")
        local = repo.branches.local.get(options.name)
        if local is None:
            raise Failure(f"no branch {options.name}")
        target = local.target
        local.delete()
        print(f"Deleted branch {options.name} (was {short(target)})")
        return
    start = commit_of(repo, options.rev or "HEAD")
    repo.branches.local.create(options.name, start.id)
    print(f"Created branch {options.name} at {start.short_id}")


def switch(options: argparse.Namespace) -> None:
    repo = open_repo()
    name = options.name
    if options.create:
        if name in repo.branches.local:
            raise Failure(f"a branch {name} already exists: switch without -c")
        if repo.head_is_unborn:
            repo.set_head(f"refs/heads/{name}")
        else:
            repo.branches.local.create(name, repo.head.target)
            repo.checkout(f"refs/heads/{name}")
        print(f"Switched to a new branch {name}")
        return
    if name not in repo.branches.local:
        tracking = [remote for remote in repo.branches.remote if remote.split("/", 1)[-1] == name]
        if not tracking:
            raise Failure(f"no branch {name}: create it with switch -c {name}")
        local = repo.branches.local.create(name, repo.branches.remote[tracking[0]].target)
        local.upstream = repo.branches.remote[tracking[0]]
    repo.checkout(f"refs/heads/{name}")
    print(f"Switched to {name}")


def remote_for(repo: pygit2.Repository, name: str) -> pygit2.Remote:
    if name not in repo.remotes.names():
        raise Failure(f"no remote {name}: add one with remote add {name} <url>")
    return repo.remotes[name]


def fetch(options: argparse.Namespace) -> None:
    repo = open_repo()
    name = options.remote or (upstream(repo, branch_name(repo))[0] if not repo.head_is_detached else "origin")
    remote = remote_for(repo, name)
    remote.fetch(callbacks=credentials(remote.url))
    print(f"Fetched {name}. {where(repo)}")


def pull(_: argparse.Namespace) -> None:
    repo = open_repo()
    branch = branch_name(repo)
    if repo.head_is_unborn:
        raise Failure("no commits yet: clone the repository instead")
    name = upstream(repo, branch)[0]
    remote = remote_for(repo, name)
    remote.fetch(callbacks=credentials(remote.url))
    _, theirs, tracking = upstream(repo, branch)
    if tracking is None:
        raise Failure(f"{name} has no branch {theirs}: push -u it first")
    head = repo.head.target
    if tracking == head or repo.descendant_of(head, tracking):
        ahead = count(repo, head, tracking)
        print("Already up to date." + (f" {ahead} commits to push." if ahead else ""))
        return
    if not repo.descendant_of(tracking, head):
        raise Failure(
            f"{branch} and {name}/{theirs} have diverged ({count(repo, head, tracking)} and "
            f"{count(repo, tracking, head)} commits): pull fast-forwards only, and merge and rebase aren't available here"
        )
    changed = [shown(repo, path) for path, flags in repo.status(untracked_files="no").items() if flags & (ANY_STAGED | ANY_UNSTAGED)]
    if changed:
        raise Failure(f"commit or restore your changes before pulling: {', '.join(sorted(changed))}")
    incoming = repo[tracking].tree
    clashing = [shown(repo, path) for path, flags in repo.status().items()
                if flags & FileStatus.WT_NEW and blob_at(incoming, path) is not None]
    if clashing:
        raise Failure(f"untracked files would be overwritten: {', '.join(sorted(clashing))}")
    behind = count(repo, tracking, head)
    repo.reset(tracking, ResetMode.HARD)
    print(f"Fast-forwarded {branch} to {name}/{theirs}: {short(head)}..{short(tracking)} ({behind} commits)")


def push(options: argparse.Namespace) -> None:
    repo = open_repo()
    branch = branch_name(repo)
    if repo.head_is_unborn:
        raise Failure("no commits yet: nothing to push")
    name, theirs, before = upstream(repo, branch)
    remote = remote_for(repo, name)
    head = repo.head.target
    if before == head:
        print("Everything up to date.")
        return
    remote.push([f"refs/heads/{branch}:refs/heads/{theirs}"], callbacks=credentials(remote.url))
    if options.set_upstream:
        repo.branches.local[branch].upstream = repo.branches.remote[f"{name}/{theirs}"]
    if before is None:
        print(f"Pushed {branch} to {name} as a new branch, at {short(head)}")
    else:
        print(f"Pushed {branch} to {name}: {short(before)}..{short(head)} ({count(repo, head, before)} commits)")


def tag(options: argparse.Namespace) -> None:
    repo = open_repo()
    if options.tag is None:
        tags(options)
        return
    reference = f"refs/tags/{options.tag}"
    if options.delete:
        if reference not in repo.references:
            raise Failure(f"no tag {options.tag}")
        repo.references.delete(reference)
        print(f"Deleted tag {options.tag}")
        return
    target = commit_of(repo, options.rev or "HEAD")
    if options.message:
        repo.create_tag(options.tag, target.id, ObjectType.COMMIT, identity(repo, options), options.message.strip())
    else:
        repo.references.create(reference, target.id)
    print(f"Tagged {target.short_id} as {options.tag}")


def remote(options: argparse.Namespace) -> None:
    repo = open_repo()
    if options.action is None:
        remotes(options)
    elif options.action == "add":
        repo.remotes.create(options.name, options.url)
        print(f"Added remote {options.name}: {options.url}")
    elif options.action == "remove":
        remote_for(repo, options.name)
        repo.remotes.delete(options.name)
        print(f"Removed remote {options.name}")
    else:
        remote_for(repo, options.name)
        repo.remotes.set_url(options.name, options.url)
        print(f"Set {options.name} to {options.url}")


def clone(options: argparse.Namespace) -> None:
    url = options.url
    folder = options.folder or os.path.basename(url.rstrip("/")).removesuffix(".git")
    path = os.path.join(here, folder)
    if os.path.exists(path) and os.listdir(path):
        raise Failure(f"{folder} already exists and isn't empty")
    repo = pygit2.clone_repository(url, path, callbacks=credentials(url))
    on = "empty" if repo.head_is_unborn else f"on {repo.head.shorthand}"
    print(f"Cloned {url} into {folder}, {on}")


def init(_: argparse.Namespace) -> None:
    if os.path.exists(os.path.join(here, ".git")):
        raise Failure(f"{here} is already a repository")
    pygit2.init_repository(here, initial_head="main")
    print(f"Initialized an empty repository in {here}, on main")


# MARK: Commands

def with_identity(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--name", dest="author_name", help="author's name, when the repository has none")
    parser.add_argument("--email", dest="author_email", help="author's email, with --name")


def parser() -> Parser:
    main = Parser(prog="git.py", description="git's everyday commands, on pygit2.")
    commands = main.add_subparsers(dest="command", required=True, metavar="command")

    def command(name: str, run, help: str) -> argparse.ArgumentParser:
        sub = commands.add_parser(name, help=help, description=help)
        sub.set_defaults(run=run)
        return sub

    command("status", status, "the branch, ahead and behind, and changed files")
    sub = command("diff", diff, f"changes as a unified diff, cut at {LINES} lines")
    sub.add_argument("--staged", "--cached", action="store_true", help="staged changes against HEAD")
    sub.add_argument("items", nargs="*", metavar="[rev] [path]")
    sub = command("log", log, "commits, newest first")
    sub.add_argument("-n", type=int, default=10)
    sub.add_argument("items", nargs="*", metavar="[rev] [path]")
    sub = command("show", show, "a commit and its diff, or a file as rev:path has it")
    sub.add_argument("items", nargs="*", metavar="[rev] [path]")
    command("branches", branches, "local branches, ahead and behind their upstream, and remote ones")
    command("remotes", remotes, "remotes and their URLs")
    command("tags", tags, "tags and their commits")

    sub = command("add", add, "stages paths, or everything with -A")
    sub.add_argument("-A", "--all", action="store_true")
    sub.add_argument("paths", nargs="*")
    sub = command("restore", restore, "puts files back as HEAD has them; with --staged, only unstages them")
    sub.add_argument("--staged", action="store_true")
    sub.add_argument("paths", nargs="+")
    sub = command("commit", commit, "commits what's staged, or changes the last commit with --amend")
    sub.add_argument("-m", "--message")
    sub.add_argument("--amend", action="store_true", help="replaces the last commit, adding what's staged; keeps what isn't given")
    sub.add_argument("-a", "--all", action="store_true", help="stages changed and deleted tracked files first")
    sub.add_argument("--as-github", action="store_true", help="as the signed-in GitHub account")
    with_identity(sub)
    sub = command("branch", branch, "creates a branch, or deletes one with -d")
    sub.add_argument("-d", "--delete", action="store_true")
    sub.add_argument("name")
    sub.add_argument("rev", nargs="?")
    sub = command("switch", switch, "switches to a branch, or a new one with -c")
    sub.add_argument("-c", "--create", action="store_true")
    sub.add_argument("name")
    sub = command("fetch", fetch, "downloads what a remote has")
    sub.add_argument("remote", nargs="?")
    command("pull", pull, "fetches, then fast-forwards the branch")
    sub = command("push", push, "uploads the branch; never forced")
    sub.add_argument("-u", "--set-upstream", action="store_true")
    sub = command("tag", tag, "tags a commit, annotated with -m, or deletes a tag with -d")
    sub.add_argument("-d", "--delete", action="store_true")
    sub.add_argument("-m", "--message")
    sub.add_argument("tag", nargs="?", metavar="name")
    sub.add_argument("rev", nargs="?")
    with_identity(sub)
    sub = command("remote", remote, "adds, removes or changes a remote")
    actions = sub.add_subparsers(dest="action", metavar="action")
    for action, arguments in (("add", ("name", "url")), ("remove", ("name",)), ("set-url", ("name", "url"))):
        each = actions.add_parser(action)
        for argument in arguments:
            each.add_argument(argument)
    sub = command("clone", clone, "clones a repository over HTTPS or file://")
    sub.add_argument("url")
    sub.add_argument("folder", nargs="?")
    command("init", init, "makes the folder an empty repository on main")
    return main


def main(arguments: list[str]) -> None:
    global here
    try:
        if arguments[:1] == ["-C"]:
            if len(arguments) < 2:
                raise Failure("-C needs a folder")
            here = os.path.abspath(os.path.join(here, arguments[1]))
            arguments = arguments[2:]
        if arguments[:1] and arguments[0] in UNSUPPORTED:
            others = ", ".join(name for name in UNSUPPORTED if name != arguments[0])
            raise Failure(f"git.py doesn't {arguments[0]} (nor {others}): if the user asks, do it with pygit2 in run, as recipes.md shows. pull fast-forwards only.")
        if arguments[:1] == ["checkout"]:
            raise Failure("checkout isn't available here: switch <branch> changes branches, restore <path> puts a file back")
        options = parser().parse_args(arguments)
        options.run(options)
    except Failure as error:
        fail(str(error))
    except pygit2.GitError as error:
        fail(str(error))
    except KeyError as error:
        fail(str(error.args[0]) if error.args else "not found")
    except ValueError as error:
        fail(str(error))


def fail(message: str) -> None:
    print(f"error: {message}", file=sys.stderr)
    sys.exit(1)


if __name__ == "__main__":
    main(sys.argv[1:])
