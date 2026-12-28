---
name: git
description: "Git in the project: status, diff, commit, branches, pull, push."
---

# git

Run `scripts/git.py <command> [arguments]` in the repository's folder, or with `-C <folder>` before the command. It takes git's own words; arguments are a list, so nothing needs quoting. An error is one `error: …` line.

## Commands

Reading:
- `status`: the branch, how far ahead and behind its remote, and the changed files
- `diff [--staged] [<rev>] [<path>…]`: a unified diff, cut at 300 lines
- `log [-n 10] [<rev>] [<path>]`
- `show [<rev>] [<path>]`: a commit and its diff; `show <rev>:<path>` prints a file as it was
- `branches`, `remotes`, `tags`

Changing:
- `add <path>…`, `add -A`
- `restore [--staged] <path>…`: files back as HEAD has them; with `--staged`, only unstaged
- `commit -m <message> [-a] [--as-github] [--name <name> --email <email>]`
- `commit --amend [-m <message>] [-a] [--as-github] [--name <name> --email <email>]`: replaces the last commit, with what's staged added; its message, author and files stay unless given
- `branch <name> [<rev>]`, `branch -d <name>`
- `switch <name>`, `switch -c <name>`
- `fetch [<remote>]`, `pull` (fast-forward only), `push [-u]` (never forced)
- `tag <name> [<rev>] [-m <message>]`, `tag -d <name>`
- `remote add <name> <url>`, `remote remove <name>`, `remote set-url <name> <url>`
- `clone <url> [<folder>]`, `init`

## Rules

- Commit, push, tag, restore and delete branches only when the user asks.
- Before a commit, run `status`; after it, say the short id and message.
- A commit's author and committer are the repository's identity, `repo.default_signature`. Pass `--as-github` only when the user asks to commit as their GitHub account.
- To change the last commit's message or author, use `commit --amend`, never a new empty commit or your own pygit2 code. If `status` shows it isn't ahead of its remote, it's pushed already: say that changing it needs a force push, and wait for a yes first.
- On `error: no identity`, ask the user for a name and email, then pass `--name` and `--email`. PyPrompt's own identity is `--name PyPrompt --email support@pyprompt.app`: offer it when asking. Never set `user.name` or `user.email` in config.
- Before a push, say what goes where: the branch, the remote, and how many commits (`status` shows ahead and behind).
- Pushes, pulls and fetches to GitHub use the GitHub account signed in to PyPrompt. If one fails to authenticate, ask the user to sign in with **Sign In** in the project's History, then try again.
- `git.py` doesn't merge, rebase, stash, cherry-pick, blame or force-push. When the user asks for one, do it with pygit2 in `run`, which they allow: [recipes.md](recipes.md) shows how. SSH remotes aren't available; use HTTPS.

## Anything else

Use pygit2 from Python: [recipes.md](recipes.md) has its pitfalls.
