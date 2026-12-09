#!/usr/bin/env pwsh
<#
.SYNOPSIS
    Creates custom GitHub labels for the repository.

.DESCRIPTION
    This script uses the GitHub CLI (gh) to create labels used by Dependabot and
    other workflows. Run this locally once after creating a new repo from the template.
    
    Labels created (existing ones are updated to the canonical colour and description):
    - bug, needs-triage        — applied by the bug-report issue form
    - enhancement, feature-request — applied by the feature-request issue form
    - dependencies             (blue)   — applied automatically by Dependabot to every update PR
    - no-changelog             (yellow) — waives the changelog-fragment PR check for src/ changes with no user-visible effect
    - maintenance              (steel)  — kind label, applied to the per-repo parent Maintenance issue
    - maintenance-task         (steel)  — kind label, applied to every Maintenance sub-issue
    - maintenance - security   (red)    — category: scans, finding fixes, dependency vuln audit
    - maintenance - performance (green) — category: profile, benchmark, optimize, validate
    - maintenance - testing    (gold)   — category: coverage, integration/smoke/mutation tests
    - maintenance - cleanup    (brown)  — category: refactor for reuse / quality / efficiency
    - maintenance - docs       (blue)   — category: XML docs, README, CHANGELOG, samples
    - maintenance - API        (orange) — category: public/internal surface audit
    - maintenance - CI/CD      (pink)   — category: Docker, CI workflow, build/publish pipeline
    - evergreen                (green)  — perpetual tracker: rolling scope, never closes, never in a release
    - blocked                  (red)    — waiting on something external (billing reset, upstream)
    - security                 (blue)   — security finding, advisory or hardening
    - in progress              (mint)   — being worked on now
    - PR created               (green)  — a pull request is open for this issue
    - process                  (lilac)  — process or hygiene
    - baseline                 (green)  — repository hardening baseline gap
    - thorough-review          (purple) — deferred deep-review tier
    - kind:mutation-survives   (pale)   — a mutant survived; filed by stryker.yaml, so it must exist

.PARAMETER Repository
    The repository in owner/repo format. If not provided, uses the current repository.

.EXAMPLE
    .\Setup-Labels.ps1
    Creates the labels for the current repository

.EXAMPLE
    .\Setup-Labels.ps1 -Repository "Chris-Wolfgang/my-repo"
    Creates the labels for a specific repository

.NOTES
    Requires: GitHub CLI (gh) authenticated with sufficient permissions
    Install gh: https://cli.github.com/
#>

[CmdletBinding()]
param(
    [Parameter()]
    # Accept empty (auto-detect from `gh repo view`), the template placeholder
    # (replaced by setup.ps1), or a strict owner/repo format. Rejecting URLs
    # and malformed inputs here surfaces the problem at parameter binding
    # instead of as a confusing 404 from gh api downstream.
    [ValidatePattern('^$|^\{\{GITHUB_(USERNAME|OWNER)\}\}/\{\{REPO_NAME\}\}$|^[^/@\s]+/[^/@\s]+$')]
    [string]$Repository
)

# Check if gh CLI is installed
try {
    $null = gh --version
} catch {
    Write-Error "❌ GitHub CLI (gh) is not installed or not in PATH."
    Write-Host "Install from: https://cli.github.com/" -ForegroundColor Yellow
    exit 1
}

# Check if authenticated
try {
    $null = gh auth status 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Error "❌ Not authenticated with GitHub CLI."
        Write-Host "Run: gh auth login" -ForegroundColor Yellow
        exit 1
    }
} catch {
    Write-Error "❌ Failed to check GitHub CLI authentication status."
    exit 1
}

# Determine repository
if (-not $Repository) {
    Write-Host "🔍 Detecting current repository..." -ForegroundColor Cyan
    try {
        # gh exits non-zero without throwing outside a git repository; treat that, or an empty
        # answer, as a failure rather than carrying on with a blank name (/repos//... is a 404).
        $repoInfo = gh repo view --json nameWithOwner | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0 -or -not $repoInfo -or -not $repoInfo.nameWithOwner) {
            throw "gh repo view did not return a repository."
        }
        $Repository = $repoInfo.nameWithOwner
        Write-Host "✅ Using repository: $Repository" -ForegroundColor Green
    } catch {
        Write-Error "❌ Could not detect repository. Please run from within a git repository or specify -Repository parameter."
        exit 1
    }
} else {
    Write-Host "✅ Using specified repository: $Repository" -ForegroundColor Green
}

Write-Host "`n🏷️  Creating labels for: $Repository`n" -ForegroundColor Cyan

$labels = @(
    # Issue forms (.github/ISSUE_TEMPLATE/*.yaml) apply these; GitHub silently drops a
    # label that does not exist, so they must be created here.
    @{ name = "bug";                      color = "d73a4a"; description = "Something isn't working" },
    @{ name = "needs-triage";             color = "ededed"; description = "New bug report awaiting maintainer triage" },
    @{ name = "enhancement";              color = "a2eeef"; description = "New feature or request" },
    @{ name = "feature-request";          color = "0e8a16"; description = "Feature request filed through the issue form" },
    @{ name = "upstream-gap";             color = "bfd4f2"; description = "Gap in an upstream dependency that this library works around" },

    # Dependabot — applies `dependencies` automatically per .github/dependabot.yml
    @{ name = "dependencies";             color = "0366d6"; description = "Pull requests that update a dependency file" },

    # Changelog fragments — waives the changelog-check job for PRs with no user-visible effect
    @{ name = "no-changelog";             color = "e4e669"; description = "PR touches src/ but needs no changelog fragment" },

    # Maintenance framework — kind labels (neutral steel: the meta is colorless)
    @{ name = "maintenance";              color = "9aa7b3"; description = "Per-repo parent Maintenance issue (living improvement menu)" },
    @{ name = "maintenance-task";         color = "5a6c7d"; description = "A Maintenance sub-issue — actionable improvement work" },

    # Maintenance framework — category labels (applied to sub-issues)
    @{ name = "maintenance - security";    color = "c4161c"; description = "Maintenance: scans, finding fixes, dependency vulnerability audit" },
    @{ name = "maintenance - performance"; color = "2cbe4e"; description = "Maintenance: profile, benchmark, optimize, validate gains" },
    @{ name = "maintenance - testing";     color = "f9c513"; description = "Maintenance: coverage %, integration/smoke/mutation tests, fixtures" },
    @{ name = "maintenance - cleanup";     color = "a2845e"; description = "Maintenance: refactor for reuse, quality, efficiency" },
    @{ name = "maintenance - docs";        color = "0075ca"; description = "Maintenance: XML doc coverage, README, CHANGELOG, samples" },
    @{ name = "maintenance - API";         color = "ed7d31"; description = "Maintenance: public/internal surface audit, breaking-change vigilance" },
    @{ name = "maintenance - CI/CD";       color = "ec6cb9"; description = "Maintenance: Docker, CI workflow, build/publish pipeline" },
    @{ name = "evergreen";                color = "2E7D32"; description = "Perpetual tracker - rolling scope, never closes, never scheduled into a release" },
    @{ name = "blocked";                  color = "B60205"; description = "Waiting on something external (billing reset, upstream)" },
    @{ name = "security";                 color = "1d76db"; description = "Security finding, advisory or hardening" },
    @{ name = "in progress";              color = "86EFAC"; description = "Being worked on now" },
    @{ name = "PR created";               color = "2ECC71"; description = "A pull request is open for this issue" },
    @{ name = "process";                  color = "c5def5"; description = "Process or hygiene" },
    @{ name = "baseline";                 color = "0e8a16"; description = "Repository hardening baseline gap" },
    @{ name = "thorough-review";          color = "5319e7"; description = "Deferred deep-review tier - work on canonical Tier-1 issues first" },
    @{ name = "kind:mutation-survives";   color = "BFD4F2"; description = "A mutant survived - a test gap to close (filed by stryker.yaml)" }
)

$created = 0
$updated = 0
$failed  = 0

foreach ($label in $labels) {
    $response = gh api `
        --method POST `
        -H "Accept: application/vnd.github+json" `
        -H "X-GitHub-Api-Version: 2022-11-28" `
        "/repos/$Repository/labels" `
        -f "name=$($label.name)" `
        -f "color=$($label.color)" `
        -f "description=$($label.description)" 2>&1

    if ($LASTEXITCODE -eq 0) {
        Write-Host "   ✅ Created label: $($label.name)" -ForegroundColor Green
        $created++
    } elseif ($response -like "*already_exists*") {
        # Bring an existing label to the canonical colour/description instead of
        # leaving drift in place. The name segment is URL-encoded (labels such as
        # "maintenance - CI/CD" contain spaces and a slash).
        $encoded = [System.Uri]::EscapeDataString($label.name)
        $response = gh api `
            --method PATCH `
            -H "Accept: application/vnd.github+json" `
            -H "X-GitHub-Api-Version: 2022-11-28" `
            "/repos/$Repository/labels/$encoded" `
            -f "color=$($label.color)" `
            -f "description=$($label.description)" 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Host "   🔄 Updated existing label: $($label.name)" -ForegroundColor Gray
            $updated++
        } else {
            Write-Host "   ❌ Failed to update label: $($label.name)" -ForegroundColor Red
            Write-Host "      $response" -ForegroundColor Red
            $failed++
        }
    } else {
        Write-Host "   ❌ Failed to create label: $($label.name)" -ForegroundColor Red
        Write-Host "      $response" -ForegroundColor Red
        $failed++
    }
}

Write-Host ""
if ($failed -eq 0) {
    Write-Host "🎉 Done! Created: $created, Updated (already existed): $updated" -ForegroundColor Green
} else {
    Write-Host "⚠️  Done with errors. Created: $created, Updated: $updated, Failed: $failed" -ForegroundColor Yellow
    exit 1
}
