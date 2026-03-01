[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$StartCommit,

    [Parameter(Mandatory = $true)]
    [string]$EndCommit,

    [Parameter(Mandatory = $false)]
    [string]$OutputDir = "tools/output",

    [Parameter(Mandatory = $false)]
    [string]$CopilotExecutable = "copilot",

    [Parameter(Mandatory = $false)]
    [string]$Model = "gpt-5.3-codex",

    [Parameter(Mandatory = $false)]
    [int]$MaxPromptChars = 14000,

    [Parameter(Mandatory = $false)]
    [string]$JsonMetadataOut,

    [Parameter(Mandatory = $false)]
    [switch]$VerboseMode,

    [Parameter(Mandatory = $false)]
    [bool]$UseCache = $true,

    [Parameter(Mandatory = $false)]
    [switch]$RefreshCache,

    [Parameter(Mandatory = $false)]
    [string]$CacheDir = "tools/cache"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Fail {
    param([string]$Message)
    Write-Error $Message
    exit 1
}

function Format-CommandForLog {
    param(
        [string]$Executable,
        [string[]]$Arguments
    )

    $parts = @($Executable)
    foreach ($arg in $Arguments) {
        if ($null -eq $arg) {
            $parts += "''"
            continue
        }

        if ($arg -match '[\s"'']') {
            $escaped = $arg.Replace("'", "''")
            $parts += "'$escaped'"
        }
        else {
            $parts += $arg
        }
    }

    return ($parts -join ' ')
}

function Write-VerboseMode {
    param([string]$Message)

    if ($VerboseMode) {
        Write-Host "[verbose] $Message"
    }
}

function Invoke-Git {
    param(
        [string[]]$Arguments,
        [switch]$AllowEmpty
    )

    Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable "git" -Arguments $Arguments))
    $result = & git @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        $errorText = ($result | Out-String).Trim()
        Fail "git command failed: git $($Arguments -join ' ')`n$errorText"
    }

    $text = ($result | Out-String).TrimEnd()
    if (-not $AllowEmpty -and [string]::IsNullOrWhiteSpace($text)) {
        return ""
    }

    return $text
}

function Resolve-OutputPath {
    param([string]$Path)
    if ([System.IO.Path]::IsPathRooted($Path)) {
        return $Path
    }
    return Join-Path (Get-Location).Path $Path
}

function Get-ShortCommit {
    param([string]$Sha)

    if ([string]::IsNullOrWhiteSpace($Sha)) {
        return "unknown"
    }

    $length = [Math]::Min(7, $Sha.Length)
    return $Sha.Substring(0, $length)
}

function Get-CacheData {
    param(
        [string]$CachePath,
        [string]$CacheKey,
        [string]$RepoRoot
    )

    if (-not (Test-Path -Path $CachePath)) {
        return $null
    }

    try {
        $raw = Get-Content -Path $CachePath -Raw
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return $null
        }

        $parsed = ConvertFrom-Json -InputObject $raw -AsHashtable
    }
    catch {
        Write-Warning "Cache file is unreadable and will be ignored: $CachePath"
        return $null
    }

    if ($null -eq $parsed -or -not $parsed.ContainsKey("snapshots")) {
        return $null
    }

    $snapshots = $parsed["snapshots"]
    if ($null -eq $snapshots) {
        return $null
    }

    if (-not $snapshots.ContainsKey($CacheKey)) {
        return $null
    }

    $snapshot = $snapshots[$CacheKey]
    if ($null -eq $snapshot) {
        return $null
    }

    $cachedRepoRoot = if ($snapshot.ContainsKey("repoRoot")) { [string]$snapshot["repoRoot"] } else { "" }
    if (-not [string]::IsNullOrWhiteSpace($cachedRepoRoot) -and $cachedRepoRoot -ne $RepoRoot) {
        return $null
    }

    return $snapshot
}

function Save-CacheData {
    param(
        [string]$CachePath,
        [string]$CacheKey,
        [hashtable]$Snapshot
    )

    $cacheDirectory = Split-Path -Path $CachePath -Parent
    if (-not [string]::IsNullOrWhiteSpace($cacheDirectory)) {
        Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable "New-Item" -Arguments @("-Path", $cacheDirectory, "-ItemType", "Directory", "-Force")))
        New-Item -Path $cacheDirectory -ItemType Directory -Force | Out-Null
    }

    $store = @{ snapshots = @{} }
    if (Test-Path -Path $CachePath) {
        try {
            $raw = Get-Content -Path $CachePath -Raw
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $parsed = ConvertFrom-Json -InputObject $raw -AsHashtable
                if ($null -ne $parsed) {
                    $store = $parsed
                }
            }
        }
        catch {
            Write-Warning "Cache file is unreadable and will be replaced: $CachePath"
        }
    }

    if (-not $store.ContainsKey("snapshots") -or $null -eq $store["snapshots"]) {
        $store["snapshots"] = @{}
    }

    $store["snapshots"][$CacheKey] = $Snapshot

    $tmpPath = "$CachePath.tmp.$([Guid]::NewGuid().ToString('N'))"
    $json = $store | ConvertTo-Json -Depth 10

    Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable "Set-Content" -Arguments @("-Path", $tmpPath, "-Encoding", "utf8")))
    Set-Content -Path $tmpPath -Value $json -Encoding utf8
    Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable "Move-Item" -Arguments @("-Path", $tmpPath, "-Destination", $CachePath, "-Force")))
    Move-Item -Path $tmpPath -Destination $CachePath -Force
}

function Truncate-Text {
    param(
        [string]$Text,
        [int]$Limit,
        [string]$Label
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return ""
    }

    if ($Text.Length -le $Limit) {
        return $Text
    }

    return $Text.Substring(0, $Limit) + "`n`n[truncated $Label to $Limit chars]"
}

function Invoke-Copilot {
    param([string]$Prompt)

    $cmd = Get-Command $CopilotExecutable -ErrorAction SilentlyContinue
    if (-not $cmd) {
        Fail "Copilot CLI executable '$CopilotExecutable' was not found in PATH. Install/login Copilot CLI and retry."
    }

    $args = @("-p", $Prompt, "--silent", "--allow-all-tools", "--no-color")
    if (-not [string]::IsNullOrWhiteSpace($Model)) {
        $args += @("--model", $Model)
    }

    Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable $CopilotExecutable -Arguments $args))
    $response = & $CopilotExecutable @args 2>&1
    if ($LASTEXITCODE -ne 0) {
        $errorText = ($response | Out-String).Trim()
        Fail "Copilot CLI invocation failed. Ensure you are authenticated (copilot login).`n$errorText"
    }

    $text = ($response | Out-String).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) {
        Fail "Copilot CLI returned empty output."
    }

    return $text
}

function Has-Headings {
    param(
        [string]$Text,
        [string[]]$RequiredHeadings
    )

    foreach ($heading in $RequiredHeadings) {
        if ($Text -notmatch [regex]::Escape("## $heading")) {
            return $false
        }
    }
    return $true
}

function Contains-CustomerLeakTerms {
    param([string]$Text)
    $terms = @(".github", "workflow", "CI", "test harness", "clasp", "refactor", "internal")
    foreach ($term in $terms) {
        if ($Text -match [regex]::Escape($term)) {
            return $true
        }
    }
    return $false
}

function Build-PromptContext {
    param([hashtable]$Data)

    $context = @"
Repository: $($Data.RepositoryName)
Branch: $($Data.Branch)
Commit range: $($Data.StartSha)..$($Data.EndSha)
Commit count: $($Data.CommitCount)

Contributors in range:
$($Data.Shortlog)

Diff shortstat:
$($Data.ShortStat)

Top changed files by line impact:
$($Data.TopFiles)

Changed files (name-status):
$($Data.FileStatus)

Commits (oldest first):
$($Data.CommitLog)
"@

    return Truncate-Text -Text $context -Limit $MaxPromptChars -Label "prompt context"
}

function Generate-WithRetry {
    param(
        [string]$Prompt,
        [string[]]$RequiredHeadings,
        [switch]$CustomerSafe
    )

    $attempt = 1
    $maxAttempts = 2
    $activePrompt = $Prompt

    $lastOutput = ""

    while ($attempt -le $maxAttempts) {
        $output = Invoke-Copilot -Prompt $activePrompt
        $lastOutput = $output
        $hasHeadings = Has-Headings -Text $output -RequiredHeadings $RequiredHeadings
        $leakTermsFound = $false

        if ($CustomerSafe) {
            $leakTermsFound = Contains-CustomerLeakTerms -Text $output
        }

        if ($hasHeadings -and -not $leakTermsFound) {
            return $output
        }

        $activePrompt = $Prompt + "`n`nFormatting correction required: include ALL required headings exactly and keep customer content free of internal implementation details."
        $attempt++
    }

    Write-Warning "Copilot output did not fully satisfy heading/quality constraints after retries; using best-effort output."
    return $lastOutput
}

Write-Host "Validating git repository and commit range..."
$insideWorkTree = Invoke-Git -Arguments @("rev-parse", "--is-inside-work-tree")
if ($insideWorkTree -ne "true") {
    Fail "Current directory is not inside a git repository."
}

$startSha = Invoke-Git -Arguments @("rev-parse", "--verify", "$StartCommit^{commit}")
$endSha = Invoke-Git -Arguments @("rev-parse", "--verify", "$EndCommit^{commit}")
$range = "$startSha..$endSha"
$repoRoot = Invoke-Git -Arguments @("rev-parse", "--show-toplevel")
$branch = Invoke-Git -Arguments @("rev-parse", "--abbrev-ref", "HEAD")
$repoName = Split-Path $repoRoot -Leaf

$cachePath = Resolve-OutputPath -Path (Join-Path $CacheDir "git-snapshots.json")
$cacheKey = "${branch}:$range"
$cacheUsed = $false
$cacheRefreshed = $false

$commitCount = 0
$commitLog = ""
$fileStatus = ""
$shortStat = ""
$shortlog = ""
$numstat = ""

if ($UseCache -and -not $RefreshCache) {
    $cachedData = Get-CacheData -CachePath $cachePath -CacheKey $cacheKey -RepoRoot $repoRoot
    if ($null -ne $cachedData) {
        $cacheUsed = $true
        Write-Host "Using cached git data for $cacheKey"

        $commitCount = [int]$cachedData["commitCount"]
        $commitLog = [string]$cachedData["commitLog"]
        $fileStatus = [string]$cachedData["fileStatus"]
        $shortStat = [string]$cachedData["shortStat"]
        $shortlog = [string]$cachedData["shortlog"]
        $numstat = [string]$cachedData["numstat"]
    }
}

if (-not $cacheUsed) {
    if ($RefreshCache) {
        Write-Host "Refresh cache requested; collecting fresh git data..."
        $cacheRefreshed = $true
    }
    else {
        Write-Host "No cached git data found for $cacheKey; collecting fresh git data..."
    }

    Write-Host "Collecting commit and diff data..."
    $commitCountRaw = Invoke-Git -Arguments @("rev-list", "--count", $range)
    $commitCount = [int]$commitCountRaw
    $commitLog = Invoke-Git -Arguments @("log", "--reverse", "--date=short", "--pretty=format:%H%x09%ad%x09%an%x09%s", $range)
    $fileStatus = Invoke-Git -Arguments @("diff", "--name-status", $startSha, $endSha) -AllowEmpty
    $shortStat = Invoke-Git -Arguments @("diff", "--shortstat", $startSha, $endSha) -AllowEmpty
    $shortlog = Invoke-Git -Arguments @("shortlog", "-sne", $range) -AllowEmpty
    $numstat = Invoke-Git -Arguments @("diff", "--numstat", $startSha, $endSha) -AllowEmpty

    if ($UseCache) {
        $snapshot = [ordered]@{
            repoRoot = $repoRoot
            repository = $repoName
            branch = $branch
            startSha = $startSha
            endSha = $endSha
            range = $range
            commitCount = $commitCount
            commitLog = $commitLog
            fileStatus = $fileStatus
            shortStat = $shortStat
            shortlog = $shortlog
            numstat = $numstat
            cachedAt = (Get-Date).ToString("o")
        }

        Save-CacheData -CachePath $cachePath -CacheKey $cacheKey -Snapshot $snapshot
    }
}

if ($commitCount -le 0) {
    Fail "No commits found in range $range. Ensure StartCommit is older than EndCommit and both are in the same history."
}

$topFiles = @()
if (-not [string]::IsNullOrWhiteSpace($numstat)) {
    $numstatLines = $numstat -split "`r?`n"
    foreach ($line in $numstatLines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $parts = $line -split "`t"
        if ($parts.Count -lt 3) { continue }

        $added = if ($parts[0] -eq "-") { 0 } else { [int]$parts[0] }
        $deleted = if ($parts[1] -eq "-") { 0 } else { [int]$parts[1] }
        $path = $parts[2]
        $impact = $added + $deleted

        $topFiles += [PSCustomObject]@{
            Path = $path
            Added = $added
            Deleted = $deleted
            Impact = $impact
        }
    }
}

$topFilesText = ""
if ($topFiles.Count -gt 0) {
    $topFilesText = ($topFiles |
        Sort-Object Impact -Descending |
        Select-Object -First 120 |
        ForEach-Object { "- $($_.Path) (+$($_.Added) / -$($_.Deleted), total $($_.Impact))" }) -join "`n"
}

$contextData = @{
    RepositoryName = $repoName
    Branch = $branch
    StartSha = $startSha
    EndSha = $endSha
    CommitCount = $commitCount
    CommitLog = Truncate-Text -Text $commitLog -Limit ([Math]::Floor($MaxPromptChars * 0.45)) -Label "commit log"
    FileStatus = Truncate-Text -Text $fileStatus -Limit ([Math]::Floor($MaxPromptChars * 0.25)) -Label "file status"
    ShortStat = if ([string]::IsNullOrWhiteSpace($shortStat)) { "No diff stats available." } else { $shortStat }
    Shortlog = if ([string]::IsNullOrWhiteSpace($shortlog)) { "No contributor summary available." } else { $shortlog }
    TopFiles = Truncate-Text -Text $topFilesText -Limit ([Math]::Floor($MaxPromptChars * 0.25)) -Label "top files"
}

$context = Build-PromptContext -Data $contextData

$prPrompt = @"
You are generating a pull request summary from commit metadata and diffs.

Return markdown only.
Required headings (exact):
## Summary
## Key Changes
## Risk & Rollout Notes
## Testing Signals

Rules:
- Keep concise but specific.
- Mention potential risks and rollback considerations.
- Include "None" where data is missing.

Source context:
$context
"@

$detailedPrompt = @"
You are generating an internal detailed change list from commit metadata and diffs.

Return markdown only.
Required headings (exact):
## Scope
## Commit Breakdown
## File-Level Changes
## Notable Technical Details

Rules:
- Group related commits and files by subsystem/theme.
- Be explicit about what changed and why it matters technically.
- Include "None" where data is missing.

Source context:
$context
"@

$customerPrompt = @"
You are generating a customer-facing release summary from technical commit metadata.

Return markdown only.
Required headings (exact):
## What's New
## Improvements
## Fixes
## Action Needed

Rules:
- Plain language only; no internal file names, CI/workflow details, or implementation internals.
- Keep tone customer-facing and benefit-oriented.
- If no customer-visible impact in a section, write "None".

Source context:
$context
"@

$mergeMessagingPrompt = @"
You are generating PR merge messaging from commit metadata and diffs.

Return markdown only.
Required headings (exact):
## PR Title
## Merge Message
## Merge Detail Description

Rules:
- Keep each section concise and specific.
- PR title: a single line, present tense, <= 90 characters.
- Merge message: a single line suitable as a merge commit title to target branch.
- Merge detail description: 3-6 bullet points highlighting what was merged and why.
- Include "None" where data is missing.

Source context:
$context
"@

Write-Host "Generating AI summaries with Copilot CLI..."
$prSummaryBody = Generate-WithRetry -Prompt $prPrompt -RequiredHeadings @("Summary", "Key Changes", "Risk & Rollout Notes", "Testing Signals")
$detailedBody = Generate-WithRetry -Prompt $detailedPrompt -RequiredHeadings @("Scope", "Commit Breakdown", "File-Level Changes", "Notable Technical Details")
$customerBody = Generate-WithRetry -Prompt $customerPrompt -RequiredHeadings @("What's New", "Improvements", "Fixes", "Action Needed") -CustomerSafe
$mergeMessagingBody = Generate-WithRetry -Prompt $mergeMessagingPrompt -RequiredHeadings @("PR Title", "Merge Message", "Merge Detail Description")

$outputBaseRoot = Resolve-OutputPath -Path $OutputDir
$rangeFolder = "$(Get-ShortCommit -Sha $startSha)_$(Get-ShortCommit -Sha $endSha)"
$outputRoot = Join-Path $outputBaseRoot $rangeFolder
Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable "New-Item" -Arguments @("-Path", $outputRoot, "-ItemType", "Directory", "-Force")))
New-Item -Path $outputRoot -ItemType Directory -Force | Out-Null

$generatedAt = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss K")
$metaHeader = @"
Commit range: $startSha..$endSha
Start ref: $StartCommit
End ref: $EndCommit
Branch: $branch
Generated at: $generatedAt
Model: $Model
Cache used: $cacheUsed
Cache key: $cacheKey
"@

$prOutput = "# PR Summary`n`n$metaHeader`n$prSummaryBody`n"
$detailedOutput = "# Detailed Change List`n`n$metaHeader`n$detailedBody`n"
$customerOutput = "# Customer-Facing Summary`n`n$metaHeader`n$customerBody`n"
$mergeMessagingOutput = "# Merge Messaging`n`n$metaHeader`n$mergeMessagingBody`n"

$prPath = Join-Path $outputRoot "pr-summary.md"
$detailedPath = Join-Path $outputRoot "detailed-changes.md"
$customerPath = Join-Path $outputRoot "customer-facing-summary.md"
$mergeMessagingPath = Join-Path $outputRoot "merge-messaging.md"

Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable "Set-Content" -Arguments @("-Path", $prPath, "-Encoding", "utf8")))
Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable "Set-Content" -Arguments @("-Path", $detailedPath, "-Encoding", "utf8")))
Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable "Set-Content" -Arguments @("-Path", $customerPath, "-Encoding", "utf8")))
Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable "Set-Content" -Arguments @("-Path", $mergeMessagingPath, "-Encoding", "utf8")))
Set-Content -Path $prPath -Value $prOutput -Encoding utf8
Set-Content -Path $detailedPath -Value $detailedOutput -Encoding utf8
Set-Content -Path $customerPath -Value $customerOutput -Encoding utf8
Set-Content -Path $mergeMessagingPath -Value $mergeMessagingOutput -Encoding utf8

if ([string]::IsNullOrWhiteSpace((Get-Content -Path $prPath -Raw).Trim())) {
    Fail "Generated file is empty: $prPath"
}
if ([string]::IsNullOrWhiteSpace((Get-Content -Path $detailedPath -Raw).Trim())) {
    Fail "Generated file is empty: $detailedPath"
}
if ([string]::IsNullOrWhiteSpace((Get-Content -Path $customerPath -Raw).Trim())) {
    Fail "Generated file is empty: $customerPath"
}
if ([string]::IsNullOrWhiteSpace((Get-Content -Path $mergeMessagingPath -Raw).Trim())) {
    Fail "Generated file is empty: $mergeMessagingPath"
}

if (-not [string]::IsNullOrWhiteSpace($JsonMetadataOut)) {
    $jsonPath = Resolve-OutputPath -Path $JsonMetadataOut
    $jsonDir = Split-Path -Path $jsonPath -Parent
    if (-not [string]::IsNullOrWhiteSpace($jsonDir)) {
        Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable "New-Item" -Arguments @("-Path", $jsonDir, "-ItemType", "Directory", "-Force")))
        New-Item -Path $jsonDir -ItemType Directory -Force | Out-Null
    }

    $metadata = [ordered]@{
        repository = $repoName
        branch = $branch
        startRef = $StartCommit
        endRef = $EndCommit
        startSha = $startSha
        endSha = $endSha
        outputSubfolder = $rangeFolder
        commitCount = $commitCount
        cacheUsed = $cacheUsed
        cacheRefreshed = $cacheRefreshed
        cachePath = $cachePath
        cacheKey = $cacheKey
        outputFiles = [ordered]@{
            prSummary = $prPath
            detailedChanges = $detailedPath
            customerFacing = $customerPath
            mergeMessaging = $mergeMessagingPath
        }
        generatedAt = $generatedAt
        model = $Model
    }

    Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable "Set-Content" -Arguments @("-Path", $jsonPath, "-Encoding", "utf8")))
    ($metadata | ConvertTo-Json -Depth 6) | Set-Content -Path $jsonPath -Encoding utf8
}

Write-Host "Generated files:"
Write-Host "- $prPath"
Write-Host "- $detailedPath"
Write-Host "- $customerPath"
Write-Host "- $mergeMessagingPath"
Write-Host "Output folder: $outputRoot"
if (-not [string]::IsNullOrWhiteSpace($JsonMetadataOut)) {
    Write-Host "- $(Resolve-OutputPath -Path $JsonMetadataOut)"
}

Write-Host "Done."