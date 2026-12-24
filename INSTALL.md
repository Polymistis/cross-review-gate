# INSTALL — cross-review-gate

The gate is installed once per machine as a central runtime and reached by each
project through the central launcher. The operator procedure, with every
command and parameter, is [Central deployment v1](docs/central-deployment-v1.md);
this guide summarises it and adds the reviewer configuration a machine needs.

## Prerequisites

- Windows PowerShell 5.1 (`powershell.exe`).
- Git for Windows 2.41 or later. Source publication probes Git's global
  `--attr-source=<tree>` option, with `check-attr` and with
  `hash-object --path --stdin`, and refuses when either probe fails.
  Landing a reviewed change on a branch that another change moved during the
  review needs Git 2.45 or later (`git merge-tree` with trees).
- The reviewer CLIs: Codex CLI and Claude Code 2.1.354 or later, each
  installed and authenticated. Each reviews the changes of the other, and a
  review whose reviewer's CLI is absent fails closed (configuration of both
  below). The Antigravity `agy` CLI 1.5.21 or later is needed only while Gemini
  is switched on ("Backends" in README.md); the Gemini wrapper opens `agy` as
  `agy\bin\agy.exe` below the Windows local application data folder.
- An absolute machine-local runtime store outside source repositories, project
  Git metadata and extracted release input, whose parent folder exists.

## Installation outline

Each step names the section of `docs/central-deployment-v1.md` that holds the
procedure.

1. **Prepare the operator session** ("Prepare the operator session"): clear the
   Git selector variables `bootstrap.ps1` refuses. For source publication,
   extract the bootstrap from the reviewed Git object into a private working
   folder and verify the copy against that object. For portable import, copy the
   archive into a private working folder before checking the copy's approved
   hash.
2. **Publish or import one approved release** ("Publish a normally reviewed
   source revision", or "Import a portable package without source Git
   metadata"). `bootstrap.ps1 -PublishRuntime` stores the release under
   `releases/<release-id>` in the store and reports the release ID; it does not
   activate the release or change any project.
3. **Install the stable launcher once, then activate** ("Install the stable
   launcher once, then activate"): `-InstallRuntimeLauncher`, then
   `-ActivateRuntime -ExpectedActiveReleaseId absent` for first activation.
   Later rollouts supply the ID of the release selected for replacement.
4. **Attach each project** ("Prepare the first project attachment"): prepare
   `.crg-project/project.conf`, `CROSS-REVIEW-VALUES.md`, the discovery section
   in `AGENTS.md` and `CLAUDE.md`, the private plan that section names, and
   `PROJECT-MODE.md` as that section describes, then run the launcher's
   `-Attach`, which performs the first complete review.
5. **Work through the launcher** ("Ordinary work and interrupted publication"):
   `-Open`, `-Stage`, `-Commit` and `-Resume`. Native `git commit` is refused.

Sandboxed agent sessions need no permission
exception ("Agent sessions and sandboxes").

Record the completion evidence that the "Completion evidence" section lists.

## Configure Codex (if a project uses the Codex reviewer)

Authenticate the Codex CLI with access to
[GPT-6.3 Astra](https://learn.chatgpt.com/docs/models). Codex CLI 0.179.0
supports the model and effort of the gate. The minimum version is unverified.

The gate requests `--model gpt-6.3-astra` for every Codex review pass, at the
reasoning effort given in "Review schedule" in
`docs/paired-review-input-v1.md`. The wrapper also supplies
`-s read-only -c approval_policy="never"`.
These settings apply to the review process. Interactive Codex defaults in
`~/.codex/config.toml` can stay unchanged.

## Configure Claude auth (if a project uses the Claude reviewer)

Install Claude Code 2.1.354 or later and use an account with access to
Opus 5.6 (`claude-opus-5-6`). The wrapper parses `claude --version` and stops
before review launch when the executable is absent, older, or returns an
unsupported version format.

**Default path (recommended)**: log in to Claude Code interactively
once on the machine:

```powershell
claude
```

Complete the login flow. The wrapper then picks up your credentials
via keychain on subsequent runs. No further configuration needed.

**API-key fallback (NOT recommended — significantly more expensive)**:
Claude Code takes the key from `ANTHROPIC_API_KEY`, or the wrapper passes
Claude Code the settings JSON named by `CLAUDE_REVIEW_SETTINGS`, whose
`apiKeyHelper` command prints the key. Reviews run in the installed launcher
host, which accepts no environment from the calling session, so set either
variable in the user environment the host starts with.
