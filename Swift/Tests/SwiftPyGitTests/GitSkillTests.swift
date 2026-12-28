//
//  GitSkillTests.swift
//  SwiftPyGit
//

import Foundation
import Testing
import SwiftPy
import SwiftPyGit

/// The `git` skill's `scripts/git.py`, run as a program over a temporary
/// repository, with a bare one as its `file://` remote.
@Suite(.serialized) @MainActor
struct GitSkillTests {
    let directory: String
    let skill: URL

    init() throws {
        SwiftPyGit.initialize()
        skill = try #require(Interpreter.moduleSkills["pygit2"])
        directory = FileManager.default.temporaryDirectory
            .appending(path: "git-skill-\(UUID().uuidString)").resolvingSymlinksInPath().path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    /// libgit2 reads `~/.gitconfig`: run with `HOME` at an empty folder for the test that needs no identity.
    nonisolated static var hasNoGlobalIdentity: Bool {
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"] ?? "\(home)/.config"
        return !["\(home)/.gitconfig", "\(xdg)/git/config", "/etc/gitconfig"].contains {
            (try? String(contentsOfFile: $0, encoding: .utf8))?.contains("name") == true
        }
    }

    /// `git(...)` runs the script with `cwd` as its folder, returning what it
    /// printed and its exit code; `ok` and `error` also check those.
    /// `work` is a repository with one commit, as Ada, and `remote_url` an empty bare one.
    private var prelude: String {
        """
        import contextlib, io, os, runpy, sys, pygit2
        root = \(repr(directory))
        script = \(repr(skill.appending(path: "scripts/git.py").path))
        work = os.path.join(root, "work")

        def git(*arguments, cwd=None):
            out = io.StringIO()
            argv, folder = sys.argv, os.getcwd()
            sys.argv = [script, *arguments]
            os.chdir(cwd or work)
            code = 0
            try:
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
                    runpy.run_path(script, run_name="__main__")
            except SystemExit as exit:
                code = exit.code or 0
            finally:
                sys.argv = argv
                os.chdir(folder)
            return out.getvalue().rstrip("\\n"), code

        def ok(*arguments, cwd=None):
            text, code = git(*arguments, cwd=cwd)
            assert code == 0, (arguments, text)
            return text

        def error(*arguments, cwd=None):
            text, code = git(*arguments, cwd=cwd)
            assert code == 1 and text.startswith("error: ") and "\\n" not in text, (arguments, code, text)
            return text

        def write(path, text, base=None):
            path = os.path.join(base or work, path)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as file:
                file.write(text)

        def read(path, base=None):
            with open(os.path.join(base or work, path)) as file:
                return file.read()

        def identify(repo):
            repo.config["user.name"] = "Ada"
            repo.config["user.email"] = "ada@example.com"

        repo = pygit2.init_repository(work, initial_head="main")
        identify(repo)
        write("README.md", "# Shapes\\n")
        write("shapes.py", "print('circle')\\n")
        ok("add", "-A")
        ok("commit", "-m", "First")
        remote_url = "file://" + pygit2.init_repository(os.path.join(root, "remote.git"), bare=True, initial_head="main").path
        """
    }

    /// Runs `code` after the prelude: nil when it passed, else its traceback.
    private func failure(of code: String) async -> String? {
        let namespace = "git-skill-tests"
        defer { Interpreter.removeNamespace(namespace) }
        do throws(PythonError) {
            try await Interpreter.execute(Interpreter.compile(prelude + "\n" + code), namespace: namespace)
            return nil
        } catch {
            return error.traceback ?? String(describing: error)
        }
    }

    private func repr(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    @Test func registeringPygit2RecordsTheSkill() throws {
        let text = try String(contentsOf: skill.appending(path: "SKILL.md"), encoding: .utf8)
        #expect(text.hasPrefix("---\nname: git\ndescription: \"Git in the project: status, diff, commit, branches, pull, push.\"\n---\n"))
        #expect(FileManager.default.fileExists(atPath: skill.appending(path: "recipes.md").path))
    }

    @Test func namesPyPromptsIdentityAndTheGitHubSignIn() throws {
        let text = try String(contentsOf: skill.appending(path: "SKILL.md"), encoding: .utf8)
        #expect(text.contains("PyPrompt's own identity is `--name PyPrompt --email support@pyprompt.app`"))
        #expect(text.contains("use the GitHub account signed in to PyPrompt"))
    }

    @Test func readsAndCommitsChanges() async {
        let failed = await failure(of: """
        assert ok("status") == "On main, not on a remote yet\\nnothing to commit, working tree clean"
        write("README.md", "# Shapes\\n\\nCircles.\\n")
        os.remove(os.path.join(work, "shapes.py"))
        write("notes/todo.txt", "x")
        write("src/new.py", "pass\\n")
        ok("add", "src/new.py")
        status = ok("status")
        assert status == '''On main, not on a remote yet
        staged:    A src/new.py
        unstaged:  M README.md
                   D shapes.py
        untracked: notes/''', status

        diff = ok("diff")
        assert diff.splitlines()[:5] == ["--- a/README.md", "+++ b/README.md", "@@ -1 +1,3 @@", " # Shapes", "+"], diff
        assert "--- a/shapes.py\\n+++ /dev/null\\n@@ -1 +0,0 @@\\n-print('circle')" in diff, diff
        assert ok("diff", "README.md").count("+++") == 1
        assert ok("diff", "--staged") == "--- /dev/null\\n+++ b/src/new.py\\n@@ -0,0 +1 @@\\n+pass"
        # From a subfolder, paths are relative to it.
        assert ok("diff", "--staged", "new.py", cwd=os.path.join(work, "src")).startswith("--- /dev/null\\n+++ b/new.py")
        assert "A new.py" in ok("status", cwd=os.path.join(work, "src"))

        committed = ok("commit", "-a", "-m", "Second\\n\\nWith a body.")
        head = repo.head.target
        assert committed == f"[main {str(head)[:7]}] Second\\nAda <ada@example.com>: M README.md, D shapes.py, A src/new.py", committed
        assert repo[head].author == repo[head].committer
        assert ok("status") == "On main, not on a remote yet\\nuntracked: notes/"
        assert error("commit", "-m", "Again") == "error: nothing to commit: stage files with add, or pass -a"

        log = ok("log").splitlines()
        assert [line.split("  ", 1)[1] for line in log] == ["Second", "First"], log
        assert log[0].startswith(str(head)[:7] + " ") and " Ada  " in log[0], log
        assert len(ok("log", "-n", "1").splitlines()) == 1
        assert [line.split("  ")[-1] for line in ok("log", "shapes.py").splitlines()] == ["Second", "First"]
        assert [line.split("  ")[-1] for line in ok("log", "src").splitlines()] == ["Second"]
        assert [line.split("  ")[-1] for line in ok("log", "HEAD~1").splitlines()] == ["First"]

        shown = ok("show")
        assert shown.startswith(f"commit {head}\\nAuthor: Ada <ada@example.com>\\nDate:   "), shown
        assert "\\n    Second\\n    \\n    With a body.\\n\\n--- a/README.md" in shown, shown
        assert "+++ b/src/new.py" in ok("show", "HEAD", "src")
        assert "README" not in ok("show", "HEAD", "src")
        assert ok("show", "HEAD~1:shapes.py") == "print('circle')"
        assert ok("diff", "HEAD~1", "shapes.py") == "--- a/shapes.py\\n+++ /dev/null\\n@@ -1 +0,0 @@\\n-print('circle')"
        assert error("show", "nope") == "error: unknown revision nope"
        """)
        #expect(failed == nil)
    }

    @Test func aGivenIdentityIsntWrittenToConfig() async {
        let failed = await failure(of: """
        write("a.txt", "a")
        ok("add", "a.txt")
        assert error("commit", "-m", "A", "--name", "Bob") == "error: pass both --name and --email"
        assert ok("commit", "-m", "A", "--name", "Bob", "--email", "bob@example.com").endswith("\\nBob <bob@example.com>: A a.txt")
        commit = repo[repo.head.target]
        assert (commit.author.name, commit.committer.email) == ("Bob", "bob@example.com")
        assert "Bob" not in read(".git/config")
        """)
        #expect(failed == nil)
    }

    @Test func amendsTheLastCommitAndKeepsWhatIsntGiven() async {
        let failed = await failure(of: """
        def last():
            return repo[repo.head.target]

        first = last()
        assert error("commit") == "error: a commit needs a message"
        assert error("commit", "--amend").startswith("error: nothing to amend: ")
        assert error("commit", "--amend", "-m", " ") == "error: a commit needs a message"
        assert repo.head.target == first.id

        # The message alone: also of the first commit, which has no parent.
        write("later.txt", "not staged")
        text = ok("commit", "--amend", "-m", "Shapes")
        assert text == f"[main {last().short_id}] Shapes\\nAda <ada@example.com>: the same files\\nReplaced {first.short_id}", text
        assert last().message == "Shapes" and last().tree.id == first.tree.id and last().parent_ids == []
        assert (last().author.time, last().author.offset) == (first.author.time, first.author.offset)
        assert repo.head.name == "refs/heads/main"

        # The author alone, of a second commit written an hour ago, with git's newline at the end.
        ada = pygit2.Signature("Ada", "ada@example.com", first.author.time - 3600, 60)
        repo.create_commit("HEAD", ada, ada, "Second\\n\\nWith a body.\\n", first.tree.id, [last().id])
        second = last()
        assert error("commit", "--amend").startswith("error: nothing to amend: ")
        assert repo.head.target == second.id
        ok("commit", "--amend", "--name", "Bob", "--email", "bob@example.com")
        assert last().message == second.message and last().tree.id == second.tree.id
        assert last().parent_ids == second.parent_ids
        assert (last().author.name, last().author.time, last().author.offset) == ("Bob", ada.time, 60)
        assert last().committer.name == "Bob" and last().committer.time >= first.author.time

        # What's staged is added, and the author stays Bob.
        ok("add", "later.txt")
        assert "Bob <bob@example.com>: A later.txt" in ok("commit", "--amend")
        assert last().author.name == "Bob" and last().committer.name == "Ada"
        assert "later.txt" in last().tree and "shapes.py" in last().tree
        # The committer alone, too.
        ok("commit", "--amend", "--name", "Bob", "--email", "bob@example.com")
        assert last().committer.name == "Bob"
        assert error("commit", "--amend", "--name", "Bob", "--email", "bob@example.com").startswith("error: nothing to amend: ")
        assert ok("status").endswith("nothing to commit, working tree clean")
        assert ok("log").count("\\n") == 1

        # A detached HEAD moves, not the branch.
        main = repo.head.target
        repo.set_head(main)
        ok("commit", "--amend", "-m", "Aside")
        assert repo.head_is_detached and last().message == "Aside"
        assert repo.branches.local["main"].target == main
        """)
        #expect(failed == nil)
    }

    @Test func amendingAPushedCommitSaysSo() async {
        let failed = await failure(of: """
        ok("remote", "add", "origin", remote_url)
        ok("push", "-u")
        pushed = repo.head.target
        # As after the remote renamed its main branch, and a fetch with prune.
        with open(os.path.join(repo.path, "refs", "remotes", "origin", "HEAD"), "w") as file:
            file.write("ref: refs/remotes/origin/gone\\n")
        assert "on the remote" in ok("commit", "--amend", "-m", "Changed")
        assert "on the remote" not in ok("commit", "--amend", "-m", "Changed again")
        error("push")
        assert pygit2.Repository(remote_url[len("file://"):]).references["refs/heads/main"].target == pushed

        empty = pygit2.init_repository(os.path.join(root, "empty"), initial_head="main")
        identify(empty)
        assert error("commit", "--amend", "-m", "A", cwd=empty.workdir) == "error: no commits yet: nothing to amend"
        """)
        #expect(failed == nil)
    }

    @Test(.enabled(if: hasNoGlobalIdentity)) func withoutAnIdentityItAsksForOne() async {
        let failed = await failure(of: """
        bare = pygit2.init_repository(os.path.join(root, "anonymous"), initial_head="main")
        folder = bare.workdir
        write("a.txt", "a", folder)
        ok("add", "a.txt", cwd=folder)
        message = error("commit", "-m", "A", cwd=folder)
        assert message == "error: no identity. Ask the user for a name and email, then pass --name and --email. Don't set config.", message
        assert bare.head_is_unborn
        ok("commit", "-m", "A", "--name", "Bob", "--email", "bob@example.com", cwd=folder)
        assert bare.config.get("user.name") is None and bare.config.get("user.email") is None
        error("tag", "v1", "-m", "Release", cwd=folder)
        """)
        #expect(failed == nil)
    }

    @Test func pushesPullsAndRefusesWhatItCantDo() async {
        let failed = await failure(of: """
        assert error("push") == "error: no remote origin: add one with remote add origin <url>"
        assert ok("remote", "add", "origin", remote_url) == f"Added remote origin: {remote_url}"
        assert ok("remotes") == f"origin  {remote_url}"
        first = str(repo.head.target)[:7]
        assert ok("push", "-u") == f"Pushed main to origin as a new branch, at {first}"
        assert ok("status").startswith("On main, 0 ahead, 0 behind origin/main")
        assert ok("push") == "Everything up to date."

        assert ok("clone", remote_url, "copy", cwd=root) == f"Cloned {remote_url} into copy, on main"
        copy_dir = os.path.join(root, "copy")
        identify(pygit2.Repository(copy_dir))
        write("copy.txt", "from the copy\\n", copy_dir)
        ok("add", "copy.txt", cwd=copy_dir)
        ok("commit", "-m", "From the copy", cwd=copy_dir)
        second = str(pygit2.Repository(copy_dir).head.target)[:7]
        assert ok("push", cwd=copy_dir) == f"Pushed main to origin: {first}..{second} (1 commits)"

        # Behind, with a change in the way.
        write("README.md", "changed\\n")
        assert error("pull") == "error: commit or restore your changes before pulling: README.md"
        assert ok("status").startswith("On main, 0 ahead, 1 behind origin/main")
        ok("restore", "README.md")
        write("copy.txt", "mine\\n")
        assert error("pull") == "error: untracked files would be overwritten: copy.txt"
        os.remove(os.path.join(work, "copy.txt"))
        assert ok("pull") == f"Fast-forwarded main to origin/main: {first}..{second} (1 commits)"
        assert read("copy.txt") == "from the copy\\n"
        assert ok("pull") == "Already up to date."

        # Both moved on.
        write("copy.txt", "again\\n", copy_dir)
        ok("commit", "-a", "-m", "Again", cwd=copy_dir)
        ok("push", cwd=copy_dir)
        write("README.md", "mine\\n")
        ok("commit", "-a", "-m", "Mine")
        error("push")
        assert error("pull").startswith("error: main and origin/main have diverged (1 and 1 commits): pull fast-forwards only")
        assert ok("fetch").startswith("Fetched origin. On main, 1 ahead, 1 behind origin/main")
        assert ok("remote", "set-url", "origin", remote_url + "/") == f"Set origin to {remote_url}/"
        assert ok("remote", "remove", "origin") == "Removed remote origin"
        assert error("remote", "remove", "origin") == "error: no remote origin: add one with remote add origin <url>"

        for command in ("merge", "rebase", "stash", "cherry-pick", "blame"):
            message = error(command, "feature")
            assert message.startswith(f"error: git.py doesn't {command} (nor "), message
            assert message.endswith(". pull fast-forwards only."), message
        assert error("checkout", "main").startswith("error: checkout isn't available here")
        assert error("push", "--force").startswith("error: git.py: unrecognized arguments: --force")
        assert error("frobnicate").startswith("error: git.py: argument command: invalid choice: 'frobnicate'")
        assert error("status", cwd=root).startswith("error: not a git repository: ")
        """)
        #expect(failed == nil)
    }

    /// The recipes' force push: replaces an amended commit, and refuses once someone else pushed.
    @Test func theForcePushExampleChecksTheRemoteFirst() async {
        let example = skill.appending(path: "examples/force_push.py").path
        let failed = await failure(of: """
        def force(cwd=None):
            out = io.StringIO()
            folder = os.getcwd()
            os.chdir(cwd or work)
            code = 0
            try:
                with contextlib.redirect_stdout(out):
                    runpy.run_path(\(repr(example)), run_name="__main__")
            except SystemExit as exit:
                code, message = 1, str(exit)
                return message, code
            finally:
                os.chdir(folder)
            return out.getvalue().strip(), code

        ok("remote", "add", "origin", remote_url)
        ok("push", "-u")
        first = str(repo.head.target)[:7]
        write("shapes.py", "print('square')\\n")
        ok("add", "shapes.py")
        tree = repo.index.write_tree()
        head = repo[repo.head.target]
        amended = repo.create_commit(None, head.author, head.committer, "First, amended", tree, [])
        repo.references.create("refs/heads/main", amended, force=True)
        error("push")
        text, code = force()
        assert code == 0 and text == f"Force-pushed main to origin: {first} → {str(amended)[:7]}", text
        assert pygit2.Repository(remote_url[len("file://"):]).references["refs/heads/main"].target == amended

        ok("clone", remote_url, "copy", cwd=root)
        copy_dir = os.path.join(root, "copy")
        identify(pygit2.Repository(copy_dir))
        write("copy.txt", "from the copy\\n", copy_dir)
        ok("add", "copy.txt", cwd=copy_dir)
        ok("commit", "-m", "From the copy", cwd=copy_dir)
        ok("push", cwd=copy_dir)
        text, code = force()
        assert code == 1 and text == "origin/main moved since the last fetch: look at its log before forcing.", text
        """)
        #expect(failed == nil)
    }

    @Test func restoresFiles() async {
        let failed = await failure(of: """
        write("README.md", "changed\\n")
        os.remove(os.path.join(work, "shapes.py"))
        ok("restore", "README.md", "shapes.py")
        assert (read("README.md"), read("shapes.py")) == ("# Shapes\\n", "print('circle')\\n")
        assert ok("status").endswith("nothing to commit, working tree clean")

        # --staged unstages and keeps the change.
        write("README.md", "staged\\n")
        write("src/new.py", "pass\\n")
        ok("add", "-A")
        assert ok("restore", "--staged", "README.md", "src") == "On main, not on a remote yet\\nunstaged:  M README.md\\nuntracked: src/"
        assert (read("README.md"), read("src/new.py")) == ("staged\\n", "pass\\n")
        os.remove(os.path.join(work, "shapes.py"))
        ok("restore", ".")
        assert (read("README.md"), read("shapes.py")) == ("# Shapes\\n", "print('circle')\\n")
        assert error("restore", "nothing.txt") == "error: nothing.txt matches no tracked file"
        assert error("add", "missing.txt") == "error: missing.txt matches no file"
        write(".gitignore", "*.log\\n")
        write("out.log", "x")
        assert error("add", "out.log") == "error: out.log is ignored by .gitignore"
        """)
        #expect(failed == nil)
    }

    @Test func branchesAndTags() async {
        let failed = await failure(of: """
        first = str(repo.head.target)[:7]
        assert ok("branch", "feature") == f"Created branch feature at {first}"
        assert ok("switch", "feature") == "Switched to feature"
        write("feature.txt", "f\\n")
        ok("add", "feature.txt")
        ok("commit", "-m", "Feature")
        branches = ok("branches").splitlines()
        assert branches[0].startswith("* feature  ") and branches[0].endswith("  Feature"), branches
        assert branches[1] == f"  main  {first}  First", branches
        assert ok("switch", "main") == "Switched to main"
        assert not os.path.exists(os.path.join(work, "feature.txt"))
        assert error("branch", "-d", "main") == "error: main is the current branch: switch to another first"
        assert ok("branch", "-d", "feature").startswith("Deleted branch feature (was ")
        assert error("switch", "feature") == "error: no branch feature: create it with switch -c feature"
        assert ok("switch", "-c", "topic") == "Switched to a new branch topic"
        assert repo.head.shorthand == "topic"
        assert error("switch", "-c", "topic").startswith("error: a branch topic already exists")

        assert ok("tag", "v1") == f"Tagged {first} as v1"
        assert ok("tag", "v1.1", "HEAD", "-m", "Release") == f"Tagged {first} as v1.1"
        assert error("tag", "v1").startswith("error: ")
        assert ok("tags") == f"v1  {first}\\nv1.1  {first}"
        assert ok("show", "v1.1").startswith("tag v1.1\\nTagger: Ada <ada@example.com>\\n\\n    Release\\n\\ncommit ")
        assert ok("tag", "-d", "v1") == "Deleted tag v1"
        assert error("tag", "-d", "v1") == "error: no tag v1"

        # A branch only the remote has is switched to as a tracking one.
        ok("remote", "add", "origin", remote_url)
        ok("push", "-u")
        ok("switch", "main")
        ok("push", "-u")
        ok("switch", "topic")
        ok("branch", "-d", "main")
        assert "remote: origin/main, origin/topic" in ok("branches")
        assert ok("switch", "main") == "Switched to main"
        assert repo.branches.local["main"].upstream_name == "refs/remotes/origin/main"
        """)
        #expect(failed == nil)
    }

    @Test func capsLongOutput() async {
        let failed = await failure(of: """
        write("long.txt", "".join(f"line {n}\\n" for n in range(400)))
        ok("add", "long.txt")
        ok("commit", "-m", "Long")
        write("long.txt", "".join(f"changed {n}\\n" for n in range(400)))
        write("other.txt", "x\\n")
        ok("add", "other.txt")
        ok("commit", "-m", "Other")
        diff = ok("diff", "HEAD~1").splitlines()
        assert len(diff) == 301, len(diff)
        assert diff[-1] == "… cut at 300 of 807 lines; pass a path to narrow it; not shown: other.txt.", diff[-1]
        shown = ok("show", "HEAD~1:long.txt").splitlines()
        assert len(shown) == 301 and shown[-1] == "… cut at 300 of 400 lines; read the file for the rest.", shown[-1]
        for n in range(60):
            write(f"new/{n}.txt", "x")
        status = ok("status")
        assert "untracked: new/" in status
        ok("add", "new")
        staged = ok("status").splitlines()
        assert len(staged) == 53 and staged[-2:] == ["           … and 10 more", "unstaged:  M long.txt"], staged[-3:]
        """)
        #expect(failed == nil)
    }

    /// Each fenced python block of recipes.md, in order, in one namespace, run
    /// in a repository with a change to commit and a remote to push to.
    @Test func everyRecipeRuns() async throws {
        var blocks: [String] = []
        var block: [String]?
        for line in try String(contentsOf: skill.appending(path: "recipes.md"), encoding: .utf8).components(separatedBy: "\n") {
            if block == nil, line == "```python" {
                block = []
            } else if let lines = block, line == "```" {
                blocks.append(lines.joined(separator: "\n"))
                block = nil
            } else {
                block?.append(line)
            }
        }
        #expect(blocks.count == 6)

        let setUp = """
        ok("remote", "add", "origin", remote_url)
        ok("push", "-u")
        write("README.md", "# Shapes\\n\\nMore.\\n")
        os.remove(os.path.join(work, "shapes.py"))
        _folder = os.getcwd()
        os.chdir(work)
        try:
        """
        let recipes = blocks.joined(separator: "\n").split(separator: "\n", omittingEmptySubsequences: false)
            .map { "    " + $0 }.joined(separator: "\n")
        let failed = await failure(of: setUp + "\n" + recipes + """

            assert repo[repo.head.target].message == "Describe the change"
            assert "shapes.py" not in repo[repo.head.target].tree
            assert pygit2.Repository(remote_url[len("file://"):]).references["refs/heads/main"].target == repo.head.target
        finally:
            os.chdir(_folder)
        """)
        #expect(failed == nil)
    }
}
