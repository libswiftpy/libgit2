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

import _github
import keychain
from _github import account, sign_out

__all__ = ["account", "create_repository", "credentials", "organizations", "sign_out", "signature", "token"]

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
