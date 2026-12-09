#!/usr/bin/env pwsh
<#
.SYNOPSIS
    Creates a branch protection ruleset for the main branch in the current repository.

.DESCRIPTION
    This script uses the GitHub CLI (gh) to create a repository ruleset that protects
    the main branch with pull request requirements, required status checks, security
    scanning rules and a code-quality gate.
    Run this locally after creating a new repo from the template.
    
    The script will prompt you to choose between single-developer or multi-developer 
    repository settings:
    - Single Developer: No PR approvals required (you can merge your own PRs)
    - Multi-Developer: Requires 1+ approval and code owner review
    
    The ruleset includes:
    - Pull request reviews with configurable approval requirements
    - Required status checks (tests, security scans)
    - Force push and deletion protection

    After the ruleset it creates the Actions policy that allows pull_request_target for the
    protected-files guard (see -PullRequestTargetPolicyOnly).

.PARAMETER Repository
    The repository in owner/repo format. If not provided, uses the current repository.

.PARAMETER BranchName
    The branch to protect. Default is "main".

.PARAMETER ForceCodeScanningRule
    Add the CodeQL "code_scanning" rule even when the branch has no CodeQL analysis yet. By default the
    rule is added only when at least one CodeQL analysis exists for the branch: a code_scanning rule
    with no analysis behind it blocks every pull request with "Waiting for Code Scanning results".
    codeql.yaml analyses the workflow files ('actions' language) on every repository, so the first
    push to the branch after the repository is created produces that analysis; on a brand-new
    repository run this script after that first CodeQL run (or re-run it with just this rule to add).

.PARAMETER AllowMergeCommits
    Leave out the "required_linear_history" rule and keep merge commits as an allowed merge method.
    By default the ruleset requires linear history and allows only squash and rebase merges
    (baseline item 9); stacked PRs then need scripts/restack.ps1 after each merge, see
    docs/STACKED-PRS.md. Use this switch only for a declared deviation.

.PARAMETER Emit
    Print the ruleset JSON this script would create and exit without calling GitHub: no
    authentication check, no prompt, no POST, no self-delete. The output is the canonical
    "Protect main branch" definition, so a live ruleset can be diffed against it. Emits the
    single-developer variant unless -MultiDeveloper is given, and always includes the
    code_scanning rule.

.PARAMETER MultiDeveloper
    With -Emit, emit the multi-developer variant (1 approving review, code owner review).

.PARAMETER PullRequestTargetPolicyOnly
    Create only the Actions policy that allows pull_request_target for
    .github/workflows/protected-files.yaml (baseline item 25), then exit: no ruleset, no prompt,
    no self-delete. Use it on a repository whose ruleset already exists. Without this switch the
    policy is created right after the ruleset. GitHub's default Actions policy blocks
    pull_request_target in public repositories from 2026-12-02, so without the policy the required
    "Protected Files Guard" check never reports. The policy is created on private repositories
    too, so it is in place when the repository goes public. Skipped (success) when the guard
    workflow does not exist; an existing policy that already allows the event is left alone.

.EXAMPLE
    .\Setup-BranchRuleset.ps1
    Creates the ruleset for the current repository with interactive prompts

.EXAMPLE
    .\Setup-BranchRuleset.ps1 -Repository "Chris-Wolfgang/my-repo"
    Creates the ruleset for a specific repository

.EXAMPLE
    .\Setup-BranchRuleset.ps1 -PullRequestTargetPolicyOnly
    Creates only the pull_request_target policy for the protected-files guard

.EXAMPLE
    .\Setup-BranchRuleset.ps1 -Emit > canonical-ruleset.json
    Writes the canonical ruleset definition without touching GitHub

.NOTES
    Requires: GitHub CLI (gh) authenticated with sufficient permissions
    Install gh: https://cli.github.com/
    
    Required Permissions:
    - Admin access to the repository, OR
    - Write access with "Administration" permission enabled
    
    These permissions are necessary to create and modify repository rulesets.
#>

[CmdletBinding()]
param(
    [Parameter()]
    [string]$Repository = "{{GITHUB_OWNER}}/{{REPO_NAME}}",
    
    [Parameter()]
    [string]$BranchName = "main",

    [Parameter()]
    [switch]$AllowMergeCommits,

    [Parameter()]
    [switch]$ForceCodeScanningRule,

    [Parameter()]
    [switch]$Emit,

    [Parameter()]
    [switch]$MultiDeveloper,

    [Parameter()]
    [switch]$PullRequestTargetPolicyOnly
)

function Set-PullRequestTargetPolicy {
    # Creates the Actions policy that allows pull_request_target for the protected-files guard
    # (baseline item 25). Returns $true when the policy exists afterwards or is not needed.
    param([string]$Repository)

    $apiVersion = 'X-GitHub-Api-Version: 2026-03-10'
    $guard = '.github/workflows/protected-files.yaml'
    $policyName = 'Allow pull_request_target for the protected-files guard'

    Write-Host "`n🔍 Checking the Actions policy for pull_request_target ($guard)..." -ForegroundColor Yellow
    $null = gh api "/repos/$Repository/contents/$guard" --jq '.path' 2>$null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "ℹ️  $guard not found on the default branch - no pull_request_target policy needed." -ForegroundColor Gray
        return $true
    }

    $listing = gh api -H $apiVersion "/repos/$Repository/actions/policies" 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "⚠️  Could not list Actions policies: $listing"
        Write-Host "   Create it later with: pwsh ./scripts/Setup-BranchRuleset.ps1 -PullRequestTargetPolicyOnly" -ForegroundColor Yellow
        return $false
    }
    foreach ($p in @(($listing | ConvertFrom-Json).policies)) {
        $full = gh api -H $apiVersion "/repos/$Repository/actions/policies/$($p.id)" | ConvertFrom-Json
        $rule = @($full.rules) | Where-Object type -eq 'restrict_action_events'
        $include = @($full.conditions.workflow_path.include)
        if ($full.enforcement -eq 'active' -and $rule -and
            @($rule.parameters.allowed_events) -contains 'pull_request_target' -and
            ($include -contains $guard -or $include -contains '~ALL')) {
            Write-Host "✅ pull_request_target already allowed by policy #$($full.id) '$($full.name)'" -ForegroundColor Green
            return $true
        }
    }

    # Scoped to the guard: an unscoped allow-list of one event would block every other event.
    $policy = [ordered]@{
        name        = $policyName
        enforcement = 'active'
        conditions  = [ordered]@{ workflow_path = [ordered]@{ include = @($guard); exclude = @() } }
        rules       = @([ordered]@{ type = 'restrict_action_events'; parameters = [ordered]@{ allowed_events = @('pull_request_target') } })
    }
    $policyFile = [System.IO.Path]::GetTempFileName()
    try {
        $policy | ConvertTo-Json -Depth 6 | Out-File -FilePath $policyFile -Encoding utf8NoBOM
        $created = gh api --method POST -H $apiVersion "/repos/$Repository/actions/policies" --input $policyFile 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "⚠️  Could not create the pull_request_target policy: $created"
            Write-Host "   Create it later with: pwsh ./scripts/Setup-BranchRuleset.ps1 -PullRequestTargetPolicyOnly" -ForegroundColor Yellow
            return $false
        }
        $id = ($created | ConvertFrom-Json).id
        $back = gh api -H $apiVersion "/repos/$Repository/actions/policies/$id" | ConvertFrom-Json
        $rule = @($back.rules) | Where-Object type -eq 'restrict_action_events'
        if ($back.enforcement -eq 'active' -and $rule -and
            @($rule.parameters.allowed_events) -contains 'pull_request_target' -and
            @($back.conditions.workflow_path.include) -contains $guard) {
            Write-Host "✅ Created policy #$id '$policyName' (pull_request_target for $guard only)" -ForegroundColor Green
            return $true
        }
        Write-Warning "⚠️  Policy #$id was created but reads back differently: $($back | ConvertTo-Json -Depth 6 -Compress)"
        return $false
    } finally {
        Remove-Item -LiteralPath $policyFile -Force -ErrorAction SilentlyContinue
    }
}

$requireLinearHistory = -not $AllowMergeCommits.IsPresent

if ($Emit) {
    # Canonical definition only: no GitHub calls, no prompts, no side effects.
    $addCodeScanningRule = $true
    $requireApprovals = if ($MultiDeveloper) { 1 } else { 0 }
    $requireCodeOwnerReview = $MultiDeveloper.IsPresent
} else {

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
# The sentinel is assembled from pieces so setup.ps1's placeholder replacement, which rewrites
# the -Repository default in this file, cannot rewrite the comparison too. A rewritten
# comparison matches the real repository name and forces auto-detection even when that name
# is passed explicitly.
$templatePlaceholder = '{{' + 'GITHUB_OWNER}}/{{' + 'REPO_NAME}}'
if ($Repository -eq $templatePlaceholder -or -not $Repository) {
    # Placeholders not replaced or no repository specified - auto-detect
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
        if ($Repository -eq $templatePlaceholder) {
            Write-Error "❌ Could not detect repository. Please run the setup script (pwsh ./scripts/setup.ps1) first to replace placeholders, or specify -Repository parameter."
        } else {
            Write-Error "❌ Could not detect repository. Please run from within a git repository or specify -Repository parameter."
        }
        exit 1
    }
} else {
    Write-Host "✅ Using specified repository: $Repository" -ForegroundColor Green
}

if ($PullRequestTargetPolicyOnly) {
    # Policy only: for a repository whose ruleset already exists. The script is not self-deleted.
    if (Set-PullRequestTargetPolicy -Repository $Repository) { exit 0 } else { exit 1 }
}

Write-Host "`n🛡️  Setting up branch protection ruleset for: $Repository" -ForegroundColor Cyan
Write-Host "📌 Protected branch: $BranchName`n" -ForegroundColor Cyan

# The CodeQL code_scanning rule needs at least one CodeQL analysis on the branch or it blocks
# every PR. codeql.yaml's 'actions' leg analyses every repository (C# or not), so the analysis
# exists once the workflow has run on the branch - check for it rather than guessing from the tree.
$addCodeScanningRule = $ForceCodeScanningRule.IsPresent
if (-not $addCodeScanningRule) {
    Write-Host "🔍 Checking $BranchName for a CodeQL analysis (code_scanning rule)..." -ForegroundColor Yellow
    $analyses = gh api "/repos/$Repository/code-scanning/analyses?ref=refs/heads/$BranchName&tool_name=CodeQL&per_page=1" --jq 'length' 2>$null
    if ($LASTEXITCODE -ne 0) {
        # 404 = code scanning not enabled / no analyses yet; anything else is worth seeing.
        Write-Host "ℹ️  Could not list CodeQL analyses for $BranchName (code scanning not enabled yet?)" -ForegroundColor Yellow
        $analyses = 0
    }
    $addCodeScanningRule = ([int]"$analyses" -gt 0)
    if ($addCodeScanningRule) {
        Write-Host "✅ CodeQL analysis found on $BranchName - the code_scanning rule will be added" -ForegroundColor Green
    } else {
        Write-Host "ℹ️  No CodeQL analysis on $BranchName yet - skipping the code_scanning rule (it would block every PR with 'Waiting for Code Scanning results'). Let codeql.yaml run once on $BranchName, then add the rule in Settings > Rules, or re-run with -ForceCodeScanningRule." -ForegroundColor Yellow
    }
}

# Check if ruleset already exists
Write-Host "🔍 Checking for existing rulesets..." -ForegroundColor Yellow
try {
    # Use a jq array wrapper ('[ .[] | select(...) ]') so the output is always
    # a single valid JSON value (an array) even when multiple rulesets match —
    # bare '.[] | select(...)' emits one JSON object per match, which is not
    # valid JSON and breaks ConvertFrom-Json. Redirect stderr to a temp file
    # so gh's progress/warnings can't poison the JSON stream on stdout.
    $rulesetErr = [System.IO.Path]::GetTempFileName()
    $rulesetErrText = $null
    try {
        $rulesetOutput = gh api `
            -H "Accept: application/vnd.github+json" `
            -H "X-GitHub-Api-Version: 2022-11-28" `
            "/repos/$Repository/rulesets" `
            --paginate `
            --jq '[ .[] | select(.name == "Protect main branch") ]' 2> $rulesetErr
    } finally {
        if (Test-Path -LiteralPath $rulesetErr) {
            # Capture stderr before deletion so the warning below has
            # diagnostic content. Mirrors Fix-BranchRuleset.ps1 (~line 115).
            $rulesetErrText = (Get-Content -LiteralPath $rulesetErr -Raw -ErrorAction SilentlyContinue)
            Remove-Item -LiteralPath $rulesetErr -Force
        }
    }

    if ($LASTEXITCODE -ne 0) {
        $errSuffix = if ([string]::IsNullOrWhiteSpace($rulesetErrText)) { '' } else { " gh stderr: $($rulesetErrText.Trim())" }
        Write-Warning "⚠️  Could not check for existing rulesets (API returned exit code $LASTEXITCODE).$errSuffix Continuing..."
    } elseif ($rulesetOutput) {
        $matchingRulesets = $rulesetOutput | ConvertFrom-Json
        $existingRuleset = @($matchingRulesets) | Select-Object -First 1

        if ($existingRuleset) {
            Write-Host "✅ Ruleset 'Protect main branch' already exists!" -ForegroundColor Green
            Write-Host "   View it at: https://github.com/$Repository/settings/rules" -ForegroundColor Cyan
            $response = Read-Host "`nDo you want to continue anyway? This may fail. (y/N)"
            if ($response -ne 'y' -and $response -ne 'Y') {
                Write-Host "Exiting." -ForegroundColor Yellow
                exit 0
            }
        }
    } else {
        Write-Host "ℹ️  Ruleset 'Protect main branch' does not exist yet." -ForegroundColor Gray
    }
} catch {
    Write-Warning "⚠️  Could not check for existing rulesets: $($_.Exception.Message). Continuing..."
}

# Prompt for repository type
Write-Host "`n👥 Repository Type Configuration" -ForegroundColor Cyan
Write-Host ""
Write-Host "Is this a single-developer or multi-developer repository?" -ForegroundColor Yellow
Write-Host ""
Write-Host "  [1] Single Developer  - No PR approvals required (you can merge your own PRs)" -ForegroundColor Gray
Write-Host "  [2] Multi-Developer   - Requires 1+ approval and code owner review" -ForegroundColor Gray
Write-Host ""
$repoTypeChoice = Read-Host "Enter your choice (1 or 2) [default: 1]"

# Set defaults based on choice
$requireApprovals = 0
$requireCodeOwnerReview = $false

if ($repoTypeChoice -eq "2") {
    $requireApprovals = 1
    $requireCodeOwnerReview = $true
    Write-Host "✅ Configured for multi-developer repository (1 approval required)" -ForegroundColor Green
} else {
    Write-Host "✅ Configured for single-developer repository (no approvals required)" -ForegroundColor Green
}

Write-Host "`n📝 Creating ruleset configuration..." -ForegroundColor Cyan
} # end of the non-Emit path (gh checks, repository detection, prompts)

# Create ruleset configuration. This block is the canonical "Protect main branch" definition;
# -Emit prints it so a live ruleset can be diffed against it.

$rulesetConfig = @{
    name = "Protect main branch"
    target = "branch"
    enforcement = "active"
    conditions = @{
        ref_name = @{
            include = @("refs/heads/$BranchName")
            exclude = @()
        }
    }
    # No bypass actors allowed - all users (including admins) must follow branch protection rules
    bypass_actors = @()
    rules = @(
        @{
            type = "pull_request"
            parameters = @{
                required_approving_review_count = $requireApprovals
                dismiss_stale_reviews_on_push = $true
                require_code_owner_review = $requireCodeOwnerReview
                require_last_push_approval = $false
                required_review_thread_resolution = $true
                # With linear history only squash/rebase can satisfy the rule; hide "merge commit" so the
                # button cannot pick a method the ruleset would reject.
                allowed_merge_methods = $(if ($requireLinearHistory) { @("squash", "rebase") } else { @("merge", "squash", "rebase") })
            }
        },
        @{
            type = "required_status_checks"
            parameters = @{
                strict_required_status_checks_policy = $true
                # IMPORTANT: Workflows providing these required checks (specifically .github/workflows/pr.yaml)
                # must NOT have path filters (paths/paths-ignore). If a workflow is path-filtered
                # and doesn't run for a PR, GitHub will treat the required check as missing and
                # block the merge. All required status checks must run on every PR.
                # A context names WHAT is checked, never how: no TFM ranges, OS or tool versions.
                # Renaming a job changes its context and blocks every PR until the ruleset is
                # edited, so the TFMs each stage ran go in the job's step summary instead.
                required_status_checks = @(
                    @{ context = "Protected Files Guard" },
                    @{ context = "Detect .NET Projects" },
                    @{ context = "Stage 1: Linux Tests + Coverage Gate" },
                    @{ context = "Stage 2: Windows Tests" },
                    @{ context = "Stage 3: macOS Tests" },
                    # Stage 4, Stage 5 and the arm64 AOT leg: a repository requires each one only after it has
                    # passed on that repository's own main HEAD. A required check that never reports blocks every
                    # PR, so leave an entry out of that repository's ruleset until its check is green there.
                    @{ context = "Stage 4: Linux ARM64 Tests" },
                    @{ context = "Stage 5: Windows ARM64 Tests" },
                    @{ context = "AOT smoke (linux-arm64)" },
                    @{ context = "Security Scan (DevSkim)" },
                    @{ context = "Security Scan (CodeQL) (csharp)" },
                    @{ context = "Secrets Scan (gitleaks)" },
                    @{ context = "Changelog Fragment Check" }
                )
            }
        },
        @{
            type = "non_fast_forward"
        },
        @{
            type = "deletion"
        },
        # Baseline item 9: no merge commits on the protected branch (squash/rebase only).
        # Left out only with -AllowMergeCommits; see docs/STACKED-PRS.md for the stacked-PR workflow.
        $(if ($requireLinearHistory) { @{ type = "required_linear_history" } }),
        # The CodeQL alerts-dashboard gate. Only blocks merges when the alerts
        # threshold is exceeded; the underlying CodeQL workflow already runs as
        # a required status check above, so this is the second-tier "results"
        # gate. Without at least one CodeQL analysis on the branch it blocks
        # every PR ("Waiting for Code Scanning results") - hence the
        # $addCodeScanningRule check above (override with -ForceCodeScanningRule).
        $(if ($addCodeScanningRule) { @{
            type = "code_scanning"
            parameters = @{
                code_scanning_tools = @(
                    @{
                        alerts_threshold          = "errors"
                        security_alerts_threshold = "high_or_higher"
                        tool                      = "CodeQL"
                    }
                )
            }
        } }),
        # No copilot_code_review rule: automatic Copilot review is a repository Copilot setting,
        # not a merge gate, and auto-requesting it on every PR spends the account's review allowance.
        # Block merges when the code-quality check (analyzer / formatter) emits
        # errors. Severity matches the canonical libraries (errors only — warnings
        # don't block, the build itself already promotes them in Release mode).
        @{
            type = "code_quality"
            parameters = @{
                severity = "errors"
            }
        }
    )
}

# Convert to JSON (drop any empty placeholder left by an unset optional rule)
$rulesetConfig.rules = @($rulesetConfig.rules | Where-Object { $_ -is [hashtable] })
$jsonConfig = $rulesetConfig | ConvertTo-Json -Depth 10

if ($Emit) {
    Write-Output $jsonConfig
    exit 0
}

# Save to temporary file
$tempFile = [System.IO.Path]::GetTempFileName()
$jsonConfig | Out-File -FilePath $tempFile -Encoding utf8NoBOM

try {
    Write-Host "🚀 Creating branch ruleset..." -ForegroundColor Cyan
    
    # Create the ruleset
    $response = gh api `
        --method POST `
        -H "Accept: application/vnd.github+json" `
        -H "X-GitHub-Api-Version: 2022-11-28" `
        "/repos/$Repository/rulesets" `
        --input $tempFile 2>&1
    
    if ($LASTEXITCODE -eq 0) {
        Write-Host "`n✅ Successfully created branch ruleset 'Protect main branch'!" -ForegroundColor Green
        Write-Host "`n🛡️  Protection Rules Enabled:" -ForegroundColor Cyan
        Write-Host "   ✅ Pull requests required before merging" -ForegroundColor Gray
        if ($requireApprovals -gt 0) {
            Write-Host "   ✅ Required approvals: $requireApprovals" -ForegroundColor Gray
            Write-Host "   ✅ Code owner review required" -ForegroundColor Gray
        } else {
            Write-Host "   ✅ No approvals required (single-developer mode)" -ForegroundColor Gray
        }
        Write-Host "   ✅ Required status checks (must pass before merging):" -ForegroundColor Gray
        Write-Host "      - Protected Files Guard" -ForegroundColor DarkGray
        Write-Host "      - Detect .NET Projects" -ForegroundColor DarkGray
        Write-Host "      - Stage 1: Linux Tests + Coverage Gate" -ForegroundColor DarkGray
        Write-Host "      - Stage 2: Windows Tests" -ForegroundColor DarkGray
        Write-Host "      - Stage 3: macOS Tests" -ForegroundColor DarkGray
        Write-Host "      - Stage 4: Linux ARM64 Tests" -ForegroundColor DarkGray
        Write-Host "      - Stage 5: Windows ARM64 Tests" -ForegroundColor DarkGray
        Write-Host "      - AOT smoke (linux-arm64)" -ForegroundColor DarkGray
        Write-Host "      - Security Scan (DevSkim)" -ForegroundColor DarkGray
        Write-Host "      - Security Scan (CodeQL) (csharp)" -ForegroundColor DarkGray
        Write-Host "      - Secrets Scan (gitleaks)" -ForegroundColor DarkGray
        Write-Host "      - Changelog Fragment Check" -ForegroundColor DarkGray
        Write-Host "   ✅ Branches must be up to date before merging" -ForegroundColor Gray
        Write-Host "   ✅ Conversation resolution required before merging" -ForegroundColor Gray
        Write-Host "   ✅ Stale reviews dismissed when new commits are pushed" -ForegroundColor Gray
        Write-Host "   ✅ Force pushes blocked on $BranchName branch" -ForegroundColor Gray
        Write-Host "   ✅ Branch deletion prevented for $BranchName" -ForegroundColor Gray
        if ($requireLinearHistory) {
            Write-Host "   ✅ Linear history required; merges limited to squash and rebase" -ForegroundColor Gray
        } else {
            Write-Host "   ⏭️  Linear history NOT required (-AllowMergeCommits); merge commits allowed" -ForegroundColor Yellow
        }
        if ($addCodeScanningRule) {
            Write-Host "   ✅ Code scanning: CodeQL alerts gate (errors / high+)" -ForegroundColor Gray
        } else {
            Write-Host "   ⏭️  Code scanning: CodeQL alerts gate NOT added (no CodeQL analysis on $BranchName yet)" -ForegroundColor Yellow
        }
        Write-Host "   ✅ Code quality gate: blocks on analyzer / formatter errors" -ForegroundColor Gray
        Write-Host "   ✅ No bypass allowed - all users must follow these rules" -ForegroundColor Gray
        
        Write-Host "`n🔗 View ruleset at:" -ForegroundColor Cyan
        Write-Host "   https://github.com/$Repository/settings/rules" -ForegroundColor Blue

        # Baseline item 25: the required "Protected Files Guard" check runs on pull_request_target,
        # which GitHub's default Actions policy blocks in public repositories from 2026-12-02. The
        # policy is a repository setting (not copied with the template), so create it here, scoped
        # to the guard file only. Created on private repositories too, so it is already in place
        # when the repository goes public.
        $policyOk = Set-PullRequestTargetPolicy -Repository $Repository

        # Self-delete: this is a one-time bootstrap script. After a successful
        # ruleset creation, remove the script. Re-run by restoring it from the
        # template if you need to re-create the ruleset later. Kept when the
        # pull_request_target policy step failed, so the script can be re-run.
        $selfPath = $PSCommandPath
        if (-not $policyOk) {
            Write-Host "`nKept $selfPath : the pull_request_target policy still needs creating (see above)." -ForegroundColor Yellow
        } elseif ($selfPath -and (Test-Path -LiteralPath $selfPath)) {
            try {
                Remove-Item -LiteralPath $selfPath -Force
                Write-Host ""
                Write-Host "Self-deleted: $selfPath (one-time bootstrap script)" -ForegroundColor DarkGray
                Write-Host "   Restore from the template to re-run." -ForegroundColor DarkGray
            } catch {
                Write-Warning "Could not self-delete $selfPath - remove manually."
            }
        }
    } else {
        Write-Error "❌ Failed to create ruleset"
        Write-Host $response -ForegroundColor Red
        
        if ($response -like "*403*" -or $response -like "*Resource not accessible*") {
            Write-Host "`n💡 This error usually means:" -ForegroundColor Yellow
            Write-Host "   1. You don't have admin access to this repository, OR" -ForegroundColor Yellow
            Write-Host "   2. Your GitHub authentication doesn't have the required scopes" -ForegroundColor Yellow
            Write-Host "`n🔧 Try re-authenticating with:" -ForegroundColor Cyan
            Write-Host "   gh auth login" -ForegroundColor Gray
            Write-Host "   For more information about required scopes, see: https://cli.github.com/manual/gh_auth_login" -ForegroundColor Gray
        }
        
        if ($response -like "*422*" -or $response -like "*Validation Failed*") {
            Write-Host "`n💡 This validation error usually means:" -ForegroundColor Yellow
            Write-Host "   1. The repository doesn't meet the requirements for rulesets (e.g., needs to be a GitHub Pro/Team/Enterprise repo)" -ForegroundColor Yellow
            Write-Host "   2. Some configuration in the ruleset is invalid for this repository type" -ForegroundColor Yellow
            Write-Host "   3. Required workflows or status checks might not exist yet" -ForegroundColor Yellow
            Write-Host "`n🔧 Possible solutions:" -ForegroundColor Cyan
            Write-Host "   - Verify this is a GitHub Pro, Team, or Enterprise repository" -ForegroundColor Gray
            Write-Host "   - Check that the required workflows exist in .github/workflows/" -ForegroundColor Gray
            Write-Host "   - Ensure you have admin permissions on the repository" -ForegroundColor Gray
        }
        
        exit 1
    }
} catch {
    Write-Error "❌ An error occurred: $_"
    exit 1
} finally {
    # Clean up temp file
    if (Test-Path $tempFile) {
        Remove-Item $tempFile -Force
    }
}

Write-Host "`n🎉 Setup complete!" -ForegroundColor Green
