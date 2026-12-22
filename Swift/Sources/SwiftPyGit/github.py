"""GitHub sign-in, for pygit2 and requests.

`sign_in()` saves the account's token in the keychain as `GITHUB_TOKEN`, so
it works wherever a ``keychain.Secret`` does, and its value never reaches
Python. Without signing in, a token saved under that name works the same.

```python
import github, pygit2

github.sign_in()
callbacks = pygit2.RemoteCallbacks(credentials=github.credentials())
repo = pygit2.clone_repository("https://github.com/owner/project", "project", callbacks=callbacks)
```"""

import json
import os
import re
import time
from dataclasses import dataclass
from typing import Callable

import _github
import keychain
from _github import account, sign_out

__all__ = [
    "account", "create_repository", "credentials", "organizations", "sign_out", "signature", "token",
    "run_workflow", "workflow_run", "WorkflowRun", "WorkflowJob", "WorkflowStep",
]

# Bound only where signing in is offered.
if hasattr(_github, "sign_in"):
    from _github import sign_in

    __all__ += ["sign_in"]


def create_repository(name: str, private: bool = True, owner: str | None = None) -> str:
    """Creates an empty repository on the signed-in account and returns its
    HTTPS URL, to add as a remote and push to.

    name: The repository's name.
    private: Whether only you, and those you invite, can see it. Defaults to True.
    owner: An organization to create it in, one of `organizations()`. Defaults
        to your own account.
    """
    return _github.create_repository(name, private, owner)


def organizations() -> list[str]:
    """The organizations of the signed-in account, by login.

    An organization that restricts third-party apps lists only once its owner
    approves PyPrompt; signing in again may be needed to list any.
    """
    return _github.organizations()


def signature() -> "pygit2.Signature | None":
    """The signed-in account as a commit's author: its name, else its login,
    and its no-reply email, so GitHub shows the commit as the account's.
    None when signed out.

    ```python
    import github, pygit2

    repo = pygit2.Repository(".")
    me = github.signature() or repo.default_signature
    ```
    """
    identity = _github.signature()
    if identity is None:
        return None
    import pygit2

    return pygit2.Signature(*identity)


def token() -> keychain.Secret:
    """The GitHub token, as the keychain secret `GITHUB_TOKEN`.

    ```python
    import github, requests

    response = requests.get(
        "https://api.github.com/user/repos",
        headers={"Authorization": github.token().bearer()},
    )
    ```
    """
    return keychain.Secret("GITHUB_TOKEN")


def credentials():
    """HTTPS credentials for pygit2's remote callbacks, with the GitHub token."""
    import pygit2

    return pygit2.UserPass("x-access-token", token())


# MARK: Actions


@dataclass
class WorkflowStep:
    """A step of a `WorkflowJob`."""

    number: int
    name: str
    status: str
    conclusion: str | None


@dataclass
class WorkflowJob:
    """A job of a `WorkflowRun`, with its steps."""

    name: str
    status: str
    conclusion: str | None
    steps: list[WorkflowStep]


class WorkflowRun:
    """A run of a GitHub Actions workflow, as of its last `refresh()`.

    `status` is "queued", "in_progress", "waiting" or "completed", and once
    completed `conclusion` is "success", "failure", "cancelled" or another of
    GitHub's. A "waiting" run waits for a reviewer of its environment: approve
    it on github.com at `url`.
    """

    # Seconds between checks in `wait()`; three times longer while waiting for approval.
    _interval = 5.0

    def __init__(self, id: int, repository: str) -> None:
        self.id = id
        self.repository = repository
        self.url = ""
        self.status = ""
        self.conclusion: str | None = None
        self.jobs: list[WorkflowJob] = []
        self.refresh()

    @property
    def is_waiting_for_approval(self) -> bool:
        """Whether an environment's reviewer must approve it at `url`."""
        return self.status == "waiting"

    def refresh(self) -> None:
        """Reads the run's status, jobs and steps from GitHub again."""
        run = json.loads(_github.workflow_run(self.repository, self.id))
        jobs = json.loads(_github.workflow_jobs(self.repository, self.id))["jobs"]
        self.url = run["html_url"]
        self.status = run["status"]
        self.conclusion = run["conclusion"]
        self.jobs = [
            WorkflowJob(job["name"], job["status"], job["conclusion"], [
                WorkflowStep(step["number"], step["name"], step["status"], step["conclusion"])
                for step in job.get("steps") or []
            ])
            for job in jobs
        ]

    def wait(self, timeout: float | None = None,
             on_update: "Callable[[WorkflowRun], None] | None" = None) -> str:
        """Checks the run every few seconds until it completes and returns its
        conclusion. A run waiting for approval goes on once it's approved at `url`.

        timeout: Seconds to wait before raising `TimeoutError`; no limit by default.
        on_update: Called with the run at the start and whenever its status,
            a job or a step changed.
        """
        deadline = None if timeout is None else time.monotonic() + timeout
        last = None
        while True:
            state = (self.status, self.conclusion, self.jobs)
            if on_update is not None and state != last:
                on_update(self)
            last = state
            if self.status == "completed":
                return self.conclusion or ""
            delay = self._interval * (3 if self.is_waiting_for_approval else 1)
            if deadline is not None and time.monotonic() + delay > deadline:
                raise TimeoutError(f"workflow run {self.id} is still {self.status}: {self.url}")
            time.sleep(delay)
            self.refresh()

    def cancel(self) -> None:
        """Asks GitHub to cancel the run; `refresh()` shows when it has."""
        _github.cancel_workflow_run(self.repository, self.id)

    def __repr__(self) -> str:
        state = self.conclusion if self.status == "completed" else self.status
        step = next((f"{job.name}: {step.name}" for job in self.jobs for step in job.steps
                     if step.status == "in_progress"), None)
        return f"<WorkflowRun {self.id} {state}{f' ({step})' if step else ''} {self.url}>"


def _origin() -> tuple[str, str | None]:
    """The working directory's repository: its `origin` on GitHub, as
    owner/name, and its current branch, None when detached."""
    import pygit2

    repo = pygit2.Repository(os.getcwd())
    url = repo.remotes["origin"].url if "origin" in repo.remotes else ""
    match = re.search(r"github\.com[/:]([^/]+)/([^/]+?)(?:\.git)?/?$", url)
    if match is None:
        raise ValueError(f"{repo.workdir or repo.path} has no GitHub remote named origin; pass repository='owner/name'")
    branch = None if repo.head_is_detached or repo.head_is_unborn else repo.head.shorthand
    return f"{match[1]}/{match[2]}", branch


def run_workflow(workflow: str, *, ref: str | None = None, repository: str | None = None,
                 **inputs: str | bool | int) -> WorkflowRun:
    """Starts a GitHub Actions workflow that has a `workflow_dispatch` trigger
    and returns its run.

    ```python
    import github

    run = github.run_workflow("release.yml", upload=True)
    print(run.wait(on_update=print))
    ```

    A run that waits for an environment's reviewer has the status "waiting":
    approve it on github.com at `run.url`.

    workflow: The workflow's file name in `.github/workflows`, or its id.
    ref: The branch or tag to run it on. Defaults to the current branch.
    repository: owner/name on GitHub. Defaults to the `origin` of the
        repository of the working directory.
    inputs: The workflow's inputs; booleans are sent as "true" or "false".
    """
    if repository is None or ref is None:
        origin, branch = _origin()
        repository = repository or origin
        if ref is None:
            if branch is None:
                raise ValueError("HEAD isn't on a branch; pass ref")
            ref = branch
    values = {name: ("true" if value else "false") if isinstance(value, bool) else str(value)
              for name, value in inputs.items()}
    return WorkflowRun(_github.dispatch_workflow(repository, workflow, ref, json.dumps(values)), repository)


def workflow_run(id: int, repository: str | None = None) -> WorkflowRun:
    """A workflow run by its id, to follow one started earlier.

    repository: owner/name on GitHub. Defaults to the `origin` of the
        repository of the working directory.
    """
    return WorkflowRun(id, repository or _origin()[0])
