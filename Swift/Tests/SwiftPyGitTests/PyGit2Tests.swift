//
//  PyGit2Tests.swift
//  SwiftPyGit
//

import Foundation
import Testing
import SwiftPy
import SwiftPyGit

@Suite(.serialized) @MainActor
struct PyGit2Tests {
    let directory: String

    init() throws {
        SwiftPyGit.initialize()
        directory = FileManager.default.temporaryDirectory
            .appending(path: "pygit2-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    /// Runs `code` with `root` bound to the test's folder and returns
    /// `repr(_result)`, or the traceback when it raised.
    private func run(_ code: String) async -> String? {
        await Interpreter.run("import pygit2, os, traceback\nroot = \(repr(directory))\n_result = None\ntry:\n" + code.split(separator: "\n", omittingEmptySubsequences: false).map { "    " + $0 }.joined(separator: "\n") + "\nexcept BaseException:\n    _result = traceback.format_exc()")
        let result: String? = Interpreter.evaluate("_result if isinstance(_result, str) and _result.startswith('Traceback') else repr(_result)")
        return result
    }

    private func repr(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    /// A repository with two commits on main, as `repo`.
    private let twoCommits = """
    repo = pygit2.init_repository(os.path.join(root, "work"), initial_head="main")
    me = pygit2.Signature("Ada", "ada@example.com", 1_700_000_000, 60)
    def commit(path, text, message):
        with open(os.path.join(repo.workdir, path), "w") as file:
            file.write(text)
        repo.index.add(path)
        repo.index.write()
        tree = repo.index.write_tree()
        parents = [] if repo.head_is_unborn else [repo.head.target]
        return repo.create_commit("HEAD", me, me, message, tree, parents)
    first = commit("hello.txt", "hello\\n", "First")
    second = commit("hello.txt", "hello, world\\n", "Second")
    """

    @Test func commitsReadBackWithTheirHistoryAndContents() async {
        let result = await run(twoCommits + "\n" + """
        head = repo[repo.head.target]
        log = [c.message for c in repo.walk(repo.head.target, pygit2.enums.SortMode.TIME)]
        blob = head.tree["hello.txt"]
        _result = (
            repo.head.shorthand, log, head.parents[0].id == first,
            head.author.name, head.author.offset, blob.data, blob.name, isinstance(blob, pygit2.Blob),
            head.tree_id == head.tree.id, repo.revparse_single("HEAD~1").id == first,
        )
        """)
        #expect(result == "('main', ['Second', 'First'], True, 'Ada', 60, b'hello, world\\n', 'hello.txt', True, True, True)")
    }

    @Test func statusBranchesCheckoutAndReset() async {
        let result = await run(twoCommits + "\n" + """
        with open(os.path.join(repo.workdir, "new.txt"), "w") as file:
            file.write("x")
        status = repo.status()
        branch = repo.branches.local.create("feature", repo[first])
        repo.checkout(branch)
        on_feature = (repo.head.shorthand, open(os.path.join(repo.workdir, "hello.txt")).read())
        repo.checkout("refs/heads/main")
        repo.reset(first, pygit2.enums.ResetMode.HARD)
        _result = (
            status["new.txt"] == pygit2.enums.FileStatus.WT_NEW, sorted(repo.branches.local),
            on_feature, repo[repo.head.target].message, "feature" in repo.branches,
            branch.branch_name, repo.references["refs/heads/feature"].target == first,
        )
        """)
        #expect(result == "(True, ['feature', 'main'], ('feature', 'hello\\n'), 'First', True, 'feature', True)")
    }

    @Test func missingThingsRaisePygit2sErrors() async {
        let result = await run(twoCommits + "\n" + """
        errors = []
        for attempt in (
            lambda: repo.references["refs/heads/nope"],
            lambda: repo["0" * 40],
            lambda: repo.config["no.such-key"],
            lambda: pygit2.Repository(os.path.join(root, "missing")),
            lambda: repo.remotes["origin"],
        ):
            try:
                attempt()
                errors.append(None)
            except Exception as error:
                errors.append(type(error).__name__)
        _result = errors
        """)
        #expect(result == "['KeyError', 'KeyError', 'KeyError', 'GitError', 'KeyError']")
    }

    @Test func clonesFetchesAndPushesOverFileURLs() async {
        let result = await run(twoCommits + "\n" + """
        bare = pygit2.clone_repository("file://" + repo.path, os.path.join(root, "bare.git"), bare=True)
        copy = pygit2.clone_repository("file://" + bare.path, os.path.join(root, "copy"))
        third = commit("other.txt", "more", "Third")
        repo.remotes.create("origin", "file://" + bare.path)
        repo.remotes["origin"].push(["refs/heads/main"])
        progress = []
        class Callbacks(pygit2.RemoteCallbacks):
            def transfer_progress(self, stats):
                progress.append(stats.received_objects)
        stats = copy.remotes["origin"].fetch(callbacks=Callbacks())
        _result = (
            bare.is_bare, copy[copy.head.target].message, copy.remotes["origin"].url.startswith("file://"),
            copy.references["refs/remotes/origin/main"].target == third, stats.received_objects > 0,
            bool(progress),
        )
        """)
        #expect(result == "(True, 'Second', True, True, True, True)")
    }

    @Test func sshIsRefusedWithAHint() async {
        let result = await run("""
        messages = []
        for url in ("git@github.com:owner/project.git", "ssh://git@github.com/owner/project.git"):
            try:
                pygit2.clone_repository(url, os.path.join(root, "ssh"))
            except pygit2.GitError as error:
                messages.append("HTTPS" in str(error))
        _result = messages
        """)
        #expect(result == "[True, True]")
    }

    @Test func credentialsFollowPygit2sCallbacks() async {
        let result = await run("""
        allowed = pygit2.enums.CredentialType.USERPASS_PLAINTEXT
        given = pygit2.RemoteCallbacks(credentials=pygit2.UserPass("me", "token"))
        class Asked(pygit2.RemoteCallbacks):
            def credentials(self, url, username_from_url, allowed_types):
                return pygit2.UserPass(username_from_url or "x", url)
        _result = (
            given._git_credentials("https://host/repo", None, int(allowed)),
            Asked()._git_credentials("https://host/repo", "git", int(allowed)),
            pygit2.RemoteCallbacks()._git_credentials("https://host/repo", None, int(allowed)),
        )
        """)
        #expect(result == "([1, 'me', 'token'], [1, 'git', 'https://host/repo'], None)")
    }

    @Test func aWrongCheckoutNameChangesNothing() async {
        let result = await run(twoCommits + "\n" + """
        repo.branches.local.create("feature", repo[first])
        try:
            repo.checkout("feature")
            raised = None
        except Exception as error:
            raised = type(error).__name__
        text = open(os.path.join(repo.workdir, "hello.txt")).read()
        _result = (raised, text, repo.status(), repo.head.shorthand)
        """)
        #expect(result == "('InvalidSpecError', 'hello, world\\n', {}, 'main')")
    }

    @Test func statusFollowsItsArguments() async {
        let result = await run(twoCommits + "\n" + """
        os.makedirs(os.path.join(repo.workdir, "build"))
        open(os.path.join(repo.workdir, "build", "out.o"), "w").close()
        os.makedirs(os.path.join(repo.workdir, "docs"))
        open(os.path.join(repo.workdir, "docs", "a.md"), "w").close()
        with open(os.path.join(repo.workdir, ".gitignore"), "w") as file:
            file.write("build/\\n")
        _result = (
            sorted(repo.status()), sorted(repo.status(untracked_files="normal")),
            sorted(repo.status(untracked_files="no")), sorted(repo.status(ignored=True)),
            repo.path_is_ignored("build/out.o"), repo.path_is_ignored("docs/a.md"),
        )
        """)
        #expect(result == "(['.gitignore', 'docs/a.md'], ['.gitignore', 'docs/'], [], ['.gitignore', 'build/', 'docs/a.md'], True, False)")
    }

    @Test func fetchPrunesAndNetworkErrorsKeepTheirMessage() async {
        let result = await run(twoCommits + "\n" + """
        bare = pygit2.clone_repository("file://" + repo.path, os.path.join(root, "bare.git"), bare=True)
        bare.branches.local.create("gone", bare[bare.head.target])
        copy = pygit2.clone_repository("file://" + bare.path, os.path.join(root, "copy"))
        had = "origin/gone" in copy.branches.remote
        bare.branches.local.delete("gone")
        copy.remotes["origin"].fetch(prune=pygit2.enums.FetchPrune.PRUNE)
        try:
            pygit2.clone_repository("file://" + os.path.join(root, "nowhere"), os.path.join(root, "x"))
            message = None
        except pygit2.GitError as error:
            message = str(error)
        _result = (
            had, "origin/gone" in copy.branches.remote, bool(message) and message != "no error",
            copy.remotes["origin"].fetch_refspecs, copy.branches.remote["origin/main"].remote_name,
        )
        """)
        #expect(result == "(True, False, True, ['+refs/heads/*:refs/remotes/origin/*'], 'origin')")
    }

    @Test func behavesAsPygit2InTheDetails() async {
        let result = await run("""
        empty = pygit2.init_repository(os.path.join(root, "empty"), initial_head="main")
        try:
            empty.head
            unborn = None
        except pygit2.GitError as error:
            unborn = str(error)
        """ + "\n" + twoCommits + "\n" + """
        errors = []
        for attempt in (
            lambda: repo.branches.local.create("main", repo[first]),
            lambda: repo.references.create("refs/heads/bad..name", first),
            lambda: repo.branches.local["main"].remote_name,
        ):
            try:
                attempt()
                errors.append(None)
            except Exception as error:
                errors.append(type(error).__name__)
        tag = repo.create_tag("v1", second, pygit2.enums.ObjectType.COMMIT, me, "First release")
        peeled = repo.references["refs/tags/v1"].peel()
        repo.branches.local.create("old", repo[first])
        now = pygit2.Signature("Ada", "ada@example.com")
        _result = (
            unborn, errors, type(peeled).__name__, peeled.id == second,
            repo[second].read_raw().startswith(b"tree "), now.time > 1_700_000_000,
            repo.descendant_of(second, first), sorted(repo.branches.with_commit(second)),
            repo.listall_branches(), [r.name for r in repo.references.objects if r.name.startswith("refs/tags")],
        )
        """)
        #expect(result == "(\"reference 'refs/heads/main' not found\", ['AlreadyExistsError', 'InvalidSpecError', 'GitError'], 'Commit', True, True, True, True, ['main'], ['main', 'old'], ['refs/tags/v1'])")
    }

    /// Hidden by a global identity, as on a Mac with git set up.
    @Test func aMissingIdentitySaysHowToSetIt() async {
        let result = await run("""
        repo = pygit2.init_repository(os.path.join(root, "work"))
        try:
            _result = repo.config["user.name"] and "global identity"
        except KeyError:
            try:
                repo.default_signature
            except KeyError as error:
                _result = error.args[0]
        """)
        #expect(result == "'global identity'" || result == #""user.name and user.email aren't set: set them with repo.config['user.name'] = 'Your Name' and repo.config['user.email'] = 'you@example.com'""#)
    }

    /// pygit2's own recipes, as its documentation writes them.
    @Test func pygit2RecipesRunUnchanged() async {
        let result = await run(twoCommits + "\n" + """
        from pygit2.enums import SortMode
        from pygit2 import GIT_SORT_TOPOLOGICAL
        last = repo[repo.head.target]
        messages = [commit.message for commit in repo.walk(last.id, SortMode.TOPOLOGICAL | SortMode.REVERSE)]
        repo.config["user.name"] = "Grace"
        repo.config["user.email"] = "grace@example.com"
        signature = repo.default_signature
        _result = (messages, signature.name, GIT_SORT_TOPOLOGICAL, pygit2.GIT_OBJECT_COMMIT)
        """)
        #expect(result == "(['First', 'Second'], 'Grace', 1, 1)")
    }
    @Test func workflowRunsDefaultToOriginAndWaitForCompletion() async {
        let result = await run(twoCommits + "\n" + """
        import github, json
        repo.checkout(repo.branches.local.create("feature", repo[first]))
        repo.remotes.create("origin", "https://github.com/pyprompt/solarsystem.git")
        here = os.getcwd()
        os.chdir(repo.workdir)
        try:
            origin = github._origin()
        finally:
            os.chdir(here)
        step = lambda status, conclusion=None: {"number": 1, "name": "Build", "status": status, "conclusion": conclusion}
        job = lambda status, conclusion=None: {"name": "testflight", "status": status, "conclusion": conclusion, "steps": [step(status, conclusion)]}
        states = [("waiting", None, []), ("waiting", None, []), ("in_progress", None, [job("in_progress")]), ("completed", "success", [job("completed", "success")])]
        calls = []
        class FakeGitHub:
            def dispatch_workflow(self, repository, workflow, ref, inputs):
                calls.append((repository, workflow, ref, json.loads(inputs)))
                return 7
            def workflow_run(self, repository, id):
                status, conclusion, _ = states[0]
                return json.dumps({"id": id, "html_url": "https://github.com/run/7", "status": status, "conclusion": conclusion})
            def workflow_jobs(self, repository, id):
                return json.dumps({"jobs": states.pop(0)[2]})
        real = github._github
        github._github = FakeGitHub()
        github.WorkflowRun._interval = 0
        try:
            run = github.run_workflow("testflight.yml", ref="main", repository="pyprompt/solarsystem", upload=True, build=3)
            waiting = run.is_waiting_for_approval
            seen = []
            conclusion = run.wait(on_update=lambda r: seen.append((r.status, [s.status for j in r.jobs for s in j.steps])))
        finally:
            github._github = real
            github.WorkflowRun._interval = 5.0
        _result = (origin, calls, waiting, seen, conclusion, run.url)
        """)
        #expect(result == "(('pyprompt/solarsystem', 'feature'), [('pyprompt/solarsystem', 'testflight.yml', 'main', {'upload': 'true', 'build': '3'})], True, [('waiting', []), ('in_progress', ['in_progress']), ('completed', ['completed'])], 'success', 'https://github.com/run/7')")
    }
}
