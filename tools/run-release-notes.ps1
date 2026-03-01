[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$OutputDir = "tools/output",

    [Parameter(Mandatory = $false)]
    [string]$Model = "gpt-5.3-codex",

    [Parameter(Mandatory = $false)]
    [string]$JsonMetadataOut,

    [Parameter(Mandatory = $false)]
    [string]$CopilotExecutable = "copilot",

    [Parameter(Mandatory = $false)]
    [switch]$Preview,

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
    param([string[]]$Arguments)

    Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable "git" -Arguments $Arguments))
    $result = & git @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        $errorText = ($result | Out-String).Trim()
        Fail "git command failed: git $($Arguments -join ' ')`n$errorText"
    }

    return ($result | Out-String).Trim()
}

function Get-LastMergeCommit {
    Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable "git" -Arguments @("log", "--merges", "-n", "1", "--pretty=format:%H")))
    $mergeCommit = & git log --merges -n 1 --pretty=format:%H 2>$null
    if ($LASTEXITCODE -ne 0) {
        Fail "Unable to detect last merge commit."
    }
    return ($mergeCommit | Out-String).Trim()
}

Write-Host "Resolving release notes commit range from last merge commit to HEAD..."
$insideWorkTree = Invoke-Git -Arguments @("rev-parse", "--is-inside-work-tree")
if ($insideWorkTree -ne "true") {
    Fail "Current directory is not inside a git repository."
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$generatorPath = Join-Path $scriptDir "generate-change-summaries.ps1"
if (-not (Test-Path $generatorPath)) {
    Fail "Could not find generator script at $generatorPath"
}

$endCommit = Invoke-Git -Arguments @("rev-parse", "HEAD")
$startCommit = Get-LastMergeCommit

if ([string]::IsNullOrWhiteSpace($startCommit)) {
    Fail "No merge commit found. Cannot auto-select start commit."
}

if ($startCommit -eq $endCommit) {
    Fail "Last merge commit is HEAD; there are no commits in range to summarize."
}

Write-Host "Selected range: $startCommit..$endCommit"

$commandArgs = @(
    "-StartCommit", $startCommit,
    "-EndCommit", $endCommit,
    "-OutputDir", $OutputDir,
    "-CopilotExecutable", $CopilotExecutable,
    "-Model", $Model,
    "-UseCache", $UseCache,
    "-CacheDir", $CacheDir
)

if (-not [string]::IsNullOrWhiteSpace($JsonMetadataOut)) {
    $commandArgs += @("-JsonMetadataOut", $JsonMetadataOut)
}
if ($RefreshCache) {
    $commandArgs += "-RefreshCache"
}
if ($VerboseMode) {
    $commandArgs += "-VerboseMode"
}

if ($Preview) {
    Write-Host "Preview mode enabled. Command that would run:"
    Write-Host "pwsh $generatorPath $($commandArgs -join ' ')"
    exit 0
}

Write-Host "Generating release notes..."
Write-VerboseMode -Message ("exec: {0}" -f (Format-CommandForLog -Executable $generatorPath -Arguments $commandArgs))
& $generatorPath @commandArgs
if ($LASTEXITCODE -ne 0) {
    Fail "Generator failed."
}

Write-Host "Release notes generation completed."