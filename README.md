# Docs From Commits

Turn raw git history into ready-to-use release docs in minutes.

When you need to explain what changed without spending an hour reading commit logs, this project takes a commit range and generates four focused markdown artifacts: PR summary, detailed engineering notes, customer-facing release notes, and merge messaging. It is useful for release managers, developers shipping frequently, and anyone who wants consistent, high-signal changelog content from real repository data.

## What It Generates

For each run, the generator writes a folder named `<startShortSha>_<endShortSha>` under your output directory with:

- `pr-summary.md`
- `detailed-changes.md`
- `customer-facing-summary.md`
- `merge-messaging.md`

It can also optionally write JSON metadata describing the run and output file paths.

## Repository Layout

- `tools/generate-change-summaries.ps1`: Main script for a specific commit range.
- `tools/run-release-notes.ps1`: Wrapper script that auto-selects range from last merge commit to `HEAD`.
- `tools/cache/git-snapshots.json`: Optional cache of git snapshot data.
- `tools/output/`: Generated markdown output.

## Prerequisites

- Git available in `PATH`
- PowerShell (`pwsh`)
- GitHub Copilot CLI available as `copilot` and authenticated

If your Copilot CLI executable is named differently, pass `-CopilotExecutable`.

## Quick Start

### 1) Generate docs for an explicit commit range

```powershell
pwsh ./tools/generate-change-summaries.ps1 \
  -StartCommit 1b8f848 \
  -EndCommit 39f20f8
```

### 2) Generate docs from last merge commit to `HEAD`

```powershell
pwsh ./tools/run-release-notes.ps1
```

### 3) Preview auto-selected range without generating files

```powershell
pwsh ./tools/run-release-notes.ps1 -Preview
```

## Common Options

### `generate-change-summaries.ps1`

- `-StartCommit` (required): Start ref/SHA.
- `-EndCommit` (required): End ref/SHA.
- `-OutputDir` (default `tools/output`): Base output directory.
- `-CopilotExecutable` (default `copilot`): Copilot CLI command name.
- `-Model` (default `gpt-5.3-codex`): Model passed to Copilot CLI.
- `-MaxPromptChars` (default `14000`): Prompt context size cap.
- `-JsonMetadataOut`: Optional path for metadata JSON.
- `-UseCache` (default `$true`): Reuse cached git snapshot data.
- `-RefreshCache`: Force fresh git data for this run.
- `-CacheDir` (default `tools/cache`): Cache location.
- `-VerboseMode`: Print detailed command logging.

### `run-release-notes.ps1`

- Auto-detects range as: latest merge commit `..HEAD`.
- Supports `-Preview`, `-OutputDir`, `-Model`, `-JsonMetadataOut`, `-CopilotExecutable`, `-UseCache`, `-RefreshCache`, `-CacheDir`, `-VerboseMode`.

## Example With Metadata Output

```powershell
pwsh ./tools/generate-change-summaries.ps1 \
  -StartCommit main~20 \
  -EndCommit HEAD \
  -JsonMetadataOut ./tools/output/last-run.json \
  -VerboseMode
```

## Notes

- Customer-facing output is constrained to avoid internal implementation details.
- If cache is enabled, git data is reused by branch + commit-range key for faster reruns.
- Output files are validated to avoid empty artifacts.

## Troubleshooting

- `Current directory is not inside a git repository.`
  - Run the script from inside a git repo.
- `Copilot CLI executable 'copilot' was not found in PATH.`
  - Install Copilot CLI or pass `-CopilotExecutable` with the correct command.
- `No merge commit found` from `run-release-notes.ps1`.
  - Use `generate-change-summaries.ps1` with explicit `-StartCommit` and `-EndCommit`.
