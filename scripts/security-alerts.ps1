#!/usr/bin/env pwsh
#Requires -Version 7.0

<#
.SYNOPSIS
    Turns open GitHub security alerts into tracked issues, and closes those issues when the alert closes.
.DESCRIPTION
    Called nightly by .github/workflows/security-alerts.yml; runnable locally with a token that can read alerts.

    For every open code-scanning, secret-scanning, and Dependabot alert the script opens one issue
    (title "Alert: <tool> <rule> in <path>", label "security"). Each issue body carries a marker
    "<!-- security-alert: <kind>#<number> -->" that is used to deduplicate on later runs. When an alert
    is no longer open the matching issue is closed with a comment; if GitHub later reopens that alert
    (the finding came back) an issue this script closed is reopened, while one a maintainer closed by
    hand stays closed. Secret-scanning alerts whose push
    protection was bypassed get a second, separate issue so the bypass itself is reviewed.

    -WeeklySummary opens (or comments on) one summary issue listing alerts open longer than -StaleDays.
    -RequestAutofix asks GitHub for a Copilot Autofix on the listed code-scanning alerts (needs
    security-events: write) and records the outcome on the alert's issue.

    An alert listing that fails skips that alert kind for the run: nothing is closed on the strength of
    a listing that failed, and the weekly summary is never closed (and is marked incomplete) while a
    kind is unavailable. Only the two expected states are reported as a notice: a 404 (the feature is
    not enabled or has no analyses yet) and a 403 when no SECURITY_ALERTS_TOKEN is configured for that
    kind. Every other listing failure (401, a 403 while SECURITY_ALERTS_TOKEN is set, a rate limit, a
    5xx, a network error) is reported as an error and fails the run once the other kinds are processed.

    Tokens: GH_TOKEN (GITHUB_TOKEN in Actions) is used for everything except the secret-scanning and
    Dependabot listings, which use SECURITY_ALERTS_TOKEN when set (fine-grained PAT: Secret scanning alerts
    read + Dependabot alerts read + Metadata read). GITHUB_TOKEN cannot read secret-scanning alerts even with
    security-events: read; Dependabot readability varies by account, so both are routed through the PAT.
    Issue writes (create, close, reopen, comment) that fail with a 5xx or a dropped connection are retried
    twice before they count as failed; any other failure counts at once. The alert listings are retried
    the same way, and also on a rate limit (429, or a 403 that says rate limit) and on a failure with no
    HTTP status; a 401, any other 403, a 404 or another 4xx is not retried.
    Exit code is 1 if any alert listing failed unexpectedly or any issue create/close/comment failed,
    so a broken run is visible.
.PARAMETER Repository
    owner/name. Defaults to GITHUB_REPOSITORY.
.PARAMETER WeeklySummary
    Produce the "open longer than N days" summary issue.
.PARAMETER StaleDays
    Age threshold for the summary. Default 7.
.PARAMETER RequestAutofix
    Request Copilot Autofix for the code-scanning alert numbers in -AlertNumbers.
.PARAMETER AlertNumbers
    Comma-separated code-scanning alert numbers for -RequestAutofix.
.PARAMETER DryRun
    Print what would be created, closed, or commented without doing it.
#>

[CmdletBinding()]
param
(
    [string]$Repository = $env:GITHUB_REPOSITORY,
    [switch]$WeeklySummary,
    [int]$StaleDays = 7,
    [switch]$RequestAutofix,
    [string]$AlertNumbers = '',
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $Repository) { throw 'Repository is required (owner/name)' }

$label = 'security'
$summaryMarker = '<!-- security-alert-summary -->'



function Test-TransientGhFailure
{
    # True when gh's output looks like a transient failure: a 5xx from GitHub or a dropped connection.
    # Shared by Invoke-GhWrite and the retrying Invoke-Api so both judge "transient" the same way.
    param([string]$Text)

    return $Text -match 'HTTP 5\d\d|status code: 5\d\d|Gateway Timeout|Bad Gateway|Service Unavailable|error connecting|connection reset|unexpected EOF|timed out'
}



function Get-RetryDelay
{
    # Backoff before retry number $Attempt (1-based). A rate limit waits longer; every wait is capped at
    # 60 s so a run cannot hang. gh api does not print Retry-After / x-ratelimit-reset on a failure, so
    # the wait is a fixed schedule rather than the header value.
    param([int]$Attempt, [switch]$RateLimited)

    $delay = if ($RateLimited) { 30 * $Attempt } else { 5 * $Attempt }
    return [Math]::Min($delay, 60)
}



function Invoke-Api
{
    # Returns @{ ok; data; status; err } — never throws on HTTP errors so callers can degrade per alert kind.
    # -Attempts > 1 retries a transient failure (5xx, rate limit, no HTTP status / dropped connection);
    # a 401, any other 403, a 404 or another 4xx is returned at once.
    param([string]$Path, [string]$Method = 'GET', [switch]$Paginate, [string]$Token, [int]$Attempts = 1)

    $ghArgs = @('api', '-X', $Method, '-H', 'Accept: application/vnd.github+json', '-H', 'X-GitHub-Api-Version: 2022-11-28')
    if ($Paginate) { $ghArgs += @('--paginate', '--slurp') }
    $ghArgs += $Path
    for ($attempt = 1; $attempt -le $Attempts; $attempt++)
    {
        # Keep stdout (JSON) and stderr (gh diagnostics) apart: merging them can poison ConvertFrom-Json
        # even on a successful call. With 2>&1, stderr lines arrive as ErrorRecord objects.
        $saved = $env:GH_TOKEN
        if ($Token) { $env:GH_TOKEN = $Token }
        try { $raw = & gh @ghArgs 2>&1 } finally { if ($Token) { $env:GH_TOKEN = $saved } }
        $ok = $LASTEXITCODE -eq 0
        $stdout = ($raw | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | Out-String)
        $stderr = ($raw | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() } | Out-String)
        $status = if ($stderr -match '\(HTTP (\d{3})\)') { [int]$Matches[1] } elseif ($ok) { 200 } else { 0 }
        if ($ok -or $attempt -eq $Attempts) { break }
        $rateLimited = $status -eq 429 -or ($status -eq 403 -and $stderr -match 'rate limit')
        $transient = $rateLimited -or $status -ge 500 -or $status -eq 0 -or (Test-TransientGhFailure $stderr)
        if (-not $transient) { break }
        $delay = Get-RetryDelay $attempt -RateLimited:$rateLimited
        Write-Host "transient gh api failure on $Path (HTTP $status, attempt $attempt of $Attempts), retrying in ${delay}s"
        Start-Sleep -Seconds $delay
    }
    $data = $null
    if ($ok -and $stdout.Trim())
    {
        $data = $stdout | ConvertFrom-Json -Depth 20
        if ($Paginate) { $data = @($data | ForEach-Object { @($_) }) }   # --slurp gives one array per page; flatten
    }
    return @{ ok = $ok; status = $status; data = $data; err = $stderr.Trim() }
}



function Invoke-GhWrite
{
    # Runs one gh write (issue create/close/reopen/comment) and retries it when the failure looks
    # transient: a 5xx from GitHub or a dropped connection. Anything else is not repeated, so a bad
    # request fails once. Returns @{ ok; out } with the last attempt's combined output.
    param([string[]]$GhArgs, [int]$Attempts = 3)

    $out = ''
    for ($attempt = 1; $attempt -le $Attempts; $attempt++)
    {
        $out = (& gh @GhArgs 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -eq 0) { return @{ ok = $true; out = $out } }
        $transient = Test-TransientGhFailure $out
        if (-not $transient -or $attempt -eq $Attempts) { return @{ ok = $false; out = $out } }
        $delay = Get-RetryDelay $attempt
        Write-Host "transient gh failure (attempt $attempt of $Attempts), retrying in ${delay}s: $(($out -split "`n")[0])"
        Start-Sleep -Seconds $delay
    }
    return @{ ok = $false; out = $out }
}



function Get-AlertReadToken
{
    # The token used for READING alerts of a kind: SECURITY_ALERTS_TOKEN for secret-scanning and Dependabot
    # when it is set, otherwise $null (GH_TOKEN). Issue writes never use it.
    param([string]$Kind)

    if ($Kind -in @('secret-scanning', 'dependabot') -and $env:SECURITY_ALERTS_TOKEN) { return $env:SECURITY_ALERTS_TOKEN }
    return $null
}



function Get-Alerts
{
    # Normalises the three alert kinds to: kind, number, tool, rule, path, severity, url, created, extra
    param([string]$Kind)

    $path = switch ($Kind)
    {
        'code-scanning'   { "repos/$Repository/code-scanning/alerts?state=open&per_page=100" }
        'secret-scanning' { "repos/$Repository/secret-scanning/alerts?state=open&per_page=100" }
        'dependabot'      { "repos/$Repository/dependabot/alerts?state=open&per_page=100" }
    }
    # Secret-scanning (and, on some accounts, Dependabot) alerts are not readable with GITHUB_TOKEN;
    # every read of those kinds (listing, locations, detail) uses the same token. Writes stay on GH_TOKEN.
    $token = Get-AlertReadToken $Kind
    $r = Invoke-Api $path -Paginate -Token $token -Attempts 3
    if (-not $r.ok)
    {
        # Transient failures were already retried (Invoke-Api -Attempts 3); this is the final result.
        # Fail closed: only a 404 (feature off / no analyses) and a 403 with no PAT configured are expected
        # states and stay a notice. Anything else — an expired or revoked PAT (401), a PAT that is set but
        # denied (403), a rate limit, a 5xx, a network error — is an error that fails the run, after the
        # remaining kinds have still been processed.
        $perm = switch ($Kind)
        {
            'code-scanning'   { 'Code scanning alerts' }
            'secret-scanning' { 'Secret scanning alerts' }
            'dependabot'      { 'Dependabot alerts' }
        }
        $rateLimited = $r.status -eq 429 -or ($r.status -eq 403 -and $r.err -match 'rate limit')
        $detail = ($r.err -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
        $expected = $false
        $hint = if ($rateLimited) { "rate limited (HTTP $($r.status)) — re-run once the limit resets" }
        else
        {
            switch ($r.status)
            {
                401
                {
                    if ($token) { 'SECURITY_ALERTS_TOKEN was rejected (HTTP 401) — the PAT has expired or been revoked; create a new one and update the repository secret' }
                    else { 'GH_TOKEN was rejected (HTTP 401)' }
                }
                403
                {
                    if ($token) { "SECURITY_ALERTS_TOKEN is set but was denied — edit that PAT (Settings → Developer settings → Personal access tokens) and add '${perm}: Read-only', then re-run" }
                    elseif ($Kind -eq 'code-scanning') { $expected = $true; "token lacks permission — the workflow token needs '${perm}: Read-only' (security-events: read)" }
                    else { $expected = $true; "token lacks permission — set a SECURITY_ALERTS_TOKEN repository secret (fine-grained PAT with '${perm}: Read-only')" }
                }
                404 { $expected = $true; 'feature not enabled or no analyses yet' }
                0 { "request failed without an HTTP status (network or gh error)$(if ($detail) { ": $detail" })" }
                default { "HTTP $($r.status)$(if ($detail) { ": $detail" })" }
            }
        }
        if ($expected) { Write-Host "::notice::$Kind alerts skipped: $hint" }
        else
        {
            Write-Host "::error::$Kind alert listing failed, kind skipped for this run: $hint"
            $script:failures++
        }
        return $null
    }
    $list = @($r.data)
    $out = @()
    foreach ($a in $list)
    {
        switch ($Kind)
        {
            'code-scanning'
            {
                $sev = if ($a.rule.PSObject.Properties['security_severity_level'] -and $a.rule.security_severity_level) { $a.rule.security_severity_level } else { $a.rule.severity }
                $out += [pscustomobject]@{
                    kind = $Kind; number = $a.number; tool = $a.tool.name; rule = $a.rule.id
                    path = $a.most_recent_instance.location.path; severity = $sev; url = $a.html_url
                    created = [datetime]$a.created_at; extra = $a.rule.description; bypass = $false
                }
            }
            'secret-scanning'
            {
                $loc = Invoke-Api "repos/$Repository/secret-scanning/alerts/$($a.number)/locations" -Paginate -Token $token
                $p = 'unknown location'
                if (-not $loc.ok)
                {
                    Write-Host "::warning::secret-scanning alert #$($a.number): locations lookup failed (HTTP $($loc.status)); its issue uses '$p' as the path"
                }
                elseif (@($loc.data).Count -gt 0)
                {
                    $d = @($loc.data)[0].details
                    $p = if ($d.PSObject.Properties['path']) { $d.path } else { @($loc.data)[0].type }
                }
                $out += [pscustomobject]@{
                    kind = $Kind; number = $a.number; tool = 'Secret scanning'; rule = $a.secret_type_display_name
                    path = $p; severity = 'critical'; url = $a.html_url
                    created = [datetime]$a.created_at; extra = "validity: $($a.validity)"
                    bypass = [bool]$a.push_protection_bypassed
                }
            }
            'dependabot'
            {
                $out += [pscustomobject]@{
                    kind = $Kind; number = $a.number; tool = 'Dependabot'
                    rule = "$($a.security_advisory.ghsa_id) ($($a.dependency.package.name))"
                    path = $a.dependency.manifest_path; severity = $a.security_advisory.severity; url = $a.html_url
                    created = [datetime]$a.created_at; extra = $a.security_advisory.summary; bypass = $false
                }
            }
        }
    }
    return , $out
}



function Get-TrackedIssues
{
    # All issues (open and closed) carrying an alert marker, keyed by marker. Paginated through the
    # REST issues endpoint (no fixed cap) so the managed set can grow past any single-page limit.
    $r = Invoke-Api "repos/$Repository/issues?labels=$label&state=all&per_page=100" -Paginate
    if (-not $r.ok) { throw "listing $label issues failed (HTTP $($r.status))" }
    $map = @{}
    foreach ($i in @($r.data))
    {
        if ($i.PSObject.Properties['pull_request']) { continue }           # the issues endpoint also returns PRs
        $issue = [pscustomobject]@{ number = $i.number; title = $i.title; body = [string]$i.body; state = $i.state.ToUpper() }
        $key = $null
        if ($issue.body -match '<!-- security-alert: ([a-z-]+#\d+(?:-bypass)?) -->') { $key = $Matches[1] }
        elseif ($issue.body -match [regex]::Escape($summaryMarker)) { $key = 'summary' }
        if (-not $key) { continue }
        # Several issues can carry one marker: a closed summary and the open one that replaced it,
        # or an alert issue closed by hand and re-filed. Keep the OPEN one, and between two of the
        # same state the newest. The listing is newest first, so a plain last-wins kept the OLDEST
        # (a closed summary), and every weekly run filed a new summary instead of updating the
        # open one.
        $current = $map[$key]
        if (-not $current -or
            ($issue.state -eq 'OPEN' -and $current.state -ne 'OPEN') -or
            ($issue.state -eq $current.state -and $issue.number -gt $current.number))
        {
            $map[$key] = $issue
        }
    }
    return $map
}



function New-AlertIssue
{
    param([pscustomobject]$Alert, [switch]$Bypass)

    $marker = "$($Alert.kind)#$($Alert.number)$(if ($Bypass) { '-bypass' })"
    $title = if ($Bypass) { "Alert: Push protection bypassed for $($Alert.rule) in $($Alert.path)" }
             else { "Alert: $($Alert.tool) $($Alert.rule) in $($Alert.path)" }
    $body = @"
<!-- security-alert: $marker -->
| | |
|---|---|
| **Kind** | $($Alert.kind) |
| **Tool** | $($Alert.tool) |
| **Rule** | $($Alert.rule) |
| **Severity** | $($Alert.severity) |
| **Path** | ``$($Alert.path)`` |
| **Alert opened** | $($Alert.created.ToString('yyyy-MM-dd')) |
| **Link** | $($Alert.url) |

$(if ($Bypass) { "**Push protection was bypassed** for this secret. Review who bypassed it and why, rotate the secret if it is real, and dismiss the alert only after that.`n`n" })$($Alert.extra)

_Opened automatically by the security-alerts workflow. It closes when the alert is closed and reopens if the alert comes back._
"@
    if ($DryRun) { Write-Host "DRY-RUN create: $title"; return $null }
    $r = Invoke-GhWrite @('issue', 'create', '-R', $Repository, '--title', $title, '--body', $body, '--label', $label)
    if (-not $r.ok) { Write-Warning "create failed for ${title}: $($r.out)"; $script:failures++; return $null }
    $url = $r.out
    Write-Host "opened: $url  [$title]"
    return ($url | Select-String -Pattern '/issues/(\d+)' | ForEach-Object { [int]$_.Matches[0].Groups[1].Value })
}



function Close-AlertIssue
{
    param([pscustomobject]$Issue, [string]$Reason)

    if ($DryRun) { Write-Host "DRY-RUN close #$($Issue.number): $Reason"; return }
    $r = Invoke-GhWrite @('issue', 'close', "$($Issue.number)", '-R', $Repository, '--comment', "Closing: $Reason")
    if (-not $r.ok) { Write-Warning "close of #$($Issue.number) failed: $($r.out)"; $script:failures++; return }
    Write-Host "closed #$($Issue.number): $Reason"
}



function Test-ClosedByWorkflow
{
    # True when the issue's most recent comment is this script's own closing comment. A maintainer
    # who closed the issue by hand (or commented after the close) leaves it alone.
    param([pscustomobject]$Issue)

    $r = Invoke-Api "repos/$Repository/issues/$($Issue.number)/comments?per_page=100" -Paginate
    if (-not $r.ok) { return $false }
    $last = @($r.data) | Select-Object -Last 1
    return ($null -ne $last) -and ([string]$last.body).StartsWith('Closing: alert ')
}



function Restore-AlertIssue
{
    param([pscustomobject]$Issue, [string]$Reason)

    if ($DryRun) { Write-Host "DRY-RUN reopen #$($Issue.number): $Reason"; return }
    $r = Invoke-GhWrite @('issue', 'reopen', "$($Issue.number)", '-R', $Repository, '--comment', "Reopening: $Reason")
    if (-not $r.ok) { Write-Warning "reopen of #$($Issue.number) failed: $($r.out)"; $script:failures++; return }
    Write-Host "reopened #$($Issue.number): $Reason"
}



function Confirm-Label
{
    $existing = @(& gh label list -R $Repository --limit 200 --json name --jq '.[].name')
    if ($LASTEXITCODE -ne 0) { throw "gh label list failed for $Repository" }
    if ($label -notin $existing)
    {
        if ($DryRun) { Write-Host "DRY-RUN create label $label"; return }
        $out = & gh label create $label -R $Repository --color 'd93f0b' --description 'Security-related' 2>&1
        if ($LASTEXITCODE -ne 0) { throw "gh label create $label failed: $out" }
    }
}

# ---------------------------------------------------------------------------
# Autofix mode: a separate, narrower invocation from the workflow's autofix job.
# ---------------------------------------------------------------------------
if ($RequestAutofix)
{
    $numbers = @($AlertNumbers -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+$' })
    if ($numbers.Count -eq 0) { Write-Host 'no code-scanning alert numbers given'; exit 0 }
    $autofixFailures = 0
    $tracked = Get-TrackedIssues
    foreach ($n in $numbers)
    {
        $existing = Invoke-Api "repos/$Repository/code-scanning/alerts/$n/autofix"
        $result = if ($existing.ok) { "Autofix already exists (status: $($existing.data.status))" }
        else
        {
            if ($DryRun) { "DRY-RUN would request autofix for alert $n" }
            else
            {
                $req = Invoke-Api "repos/$Repository/code-scanning/alerts/$n/autofix" -Method POST
                if ($req.ok) { "Copilot Autofix requested (status: $($req.data.status))" } else { $autofixFailures++; "Autofix not available (HTTP $($req.status))" }
            }
        }
        Write-Host "alert ${n}: $result"
        $issue = $tracked["code-scanning#$n"]
        if ($issue -and -not $DryRun)
        {
            $r = Invoke-GhWrite @('issue', 'comment', "$($issue.number)", '-R', $Repository, '--body', $result)
            if (-not $r.ok) { Write-Warning "comment on #$($issue.number) failed: $($r.out)"; $autofixFailures++ }
        }
    }
    if ($autofixFailures -gt 0) { Write-Host "done with $autofixFailures failure(s)"; exit 1 }
    exit 0
}

# ---------------------------------------------------------------------------
# Triage mode
# ---------------------------------------------------------------------------
$script:failures = 0
Confirm-Label
$tracked = Get-TrackedIssues
$openByKind = @{}
$allOpen = @()
$unavailable = @()
foreach ($kind in @('code-scanning', 'secret-scanning', 'dependabot'))
{
    $alerts = Get-Alerts $kind
    if ($null -eq $alerts) { $unavailable += $kind; continue }          # listing failed → do not touch this kind (unexpected failures already counted)
    $openByKind[$kind] = @($alerts)
    $allOpen += @($alerts)
    Write-Host "${kind}: $(@($alerts).Count) open alert(s)"
}

$newCodeAlerts = @()
foreach ($a in $allOpen)
{
    $marker = "$($a.kind)#$($a.number)"
    if (-not $tracked.ContainsKey($marker))
    {
        $num = New-AlertIssue $a
        if ($a.kind -eq 'code-scanning' -and $num) { $newCodeAlerts += $a.number }
    }
    elseif ($tracked[$marker].state -eq 'CLOSED')
    {
        # The alert is open again. If this script closed the issue (the alert had been fixed or
        # dismissed at the time) the finding has come back and the issue comes back with it; an
        # issue a maintainer closed by hand stays closed.
        if (Test-ClosedByWorkflow $tracked[$marker])
        {
            Restore-AlertIssue $tracked[$marker] "alert $marker is open again"
        }
        else
        {
            Write-Host "alert $marker still open but issue #$($tracked[$marker].number) was closed manually — leaving it"
        }
    }
    if ($a.bypass -and -not $tracked.ContainsKey("$marker-bypass")) { New-AlertIssue $a -Bypass | Out-Null }
}

# Close issues whose alert is gone (only for kinds we listed successfully).
foreach ($marker in @($tracked.Keys))
{
    if ($marker -eq 'summary') { continue }
    $issue = $tracked[$marker]
    if ($issue.state -ne 'OPEN') { continue }
    $kind, $rest = $marker -split '#', 2
    if (-not $openByKind.ContainsKey($kind)) { continue }
    $number = [int]($rest -replace '-bypass$', '')
    if ($openByKind[$kind] | Where-Object { $_.number -eq $number }) { continue }
    $detail = Invoke-Api "repos/$Repository/$kind/alerts/$number" -Token (Get-AlertReadToken $kind)
    $state = if ($detail.ok) { $detail.data.state } else { 'unknown' }
    if ($state -in @('open', 'unknown')) { continue }
    Close-AlertIssue $issue "alert $kind #$number is now '$state'"
}

if ($WeeklySummary)
{
    $cutoff = (Get-Date).ToUniversalTime().AddDays(-$StaleDays)
    $stale = @($allOpen | Where-Object { $_.created -lt $cutoff } | Sort-Object created)
    $summaryIssue = if ($tracked.ContainsKey('summary')) { $tracked['summary'] } else { $null }
    $incomplete = if ($unavailable.Count -gt 0) { "`n> **Incomplete:** the $($unavailable -join ', ') listing was unavailable this run; alerts of that kind are not shown.`n" } else { '' }
    if ($stale.Count -eq 0)
    {
        if ($unavailable.Count -gt 0) { Write-Host "summary left as-is: $($unavailable -join ', ') unavailable, so 'no stale alerts' cannot be asserted" }
        elseif ($summaryIssue -and $summaryIssue.state -eq 'OPEN') { Close-AlertIssue $summaryIssue "no alerts open longer than $StaleDays days" }
        else { Write-Host "no alerts older than $StaleDays days" }
    }
    else
    {
        $table = ($stale | ForEach-Object { "| $($_.kind) | $($_.severity) | $($_.rule) | ``$($_.path)`` | $($_.created.ToString('yyyy-MM-dd')) | $($_.url) |" }) -join "`n"
        $text = @"
$summaryMarker
**$($stale.Count) alert(s) open longer than $StaleDays days** as of $(Get-Date -Format 'yyyy-MM-dd').
$incomplete

| Kind | Severity | Rule | Path | Opened | Link |
|---|---|---|---|---|---|
$table

_Updated weekly by the security-alerts workflow._
"@
        if ($summaryIssue -and $summaryIssue.state -eq 'OPEN')
        {
            if ($DryRun) { Write-Host "DRY-RUN comment on summary #$($summaryIssue.number)" }
            else
            {
                $r = Invoke-GhWrite @('issue', 'comment', "$($summaryIssue.number)", '-R', $Repository, '--body', $text)
                if (-not $r.ok) { Write-Warning "summary comment failed: $($r.out)"; $script:failures++ } else { Write-Host "updated summary #$($summaryIssue.number)" }
            }
        }
        else
        {
            $title = "Security alerts open longer than $StaleDays days"
            if ($DryRun) { Write-Host "DRY-RUN create summary: $title" }
            else
            {
                $r = Invoke-GhWrite @('issue', 'create', '-R', $Repository, '--title', $title, '--body', $text, '--label', $label)
                if (-not $r.ok) { Write-Warning "summary create failed: $($r.out)"; $script:failures++ } else { Write-Host "opened summary: $($r.out)" }
            }
        }
    }
}

if ($env:GITHUB_OUTPUT) { "new-code-alerts=$($newCodeAlerts -join ',')" | Add-Content $env:GITHUB_OUTPUT }
Write-Host "done: $($allOpen.Count) open alert(s), $($newCodeAlerts.Count) new code-scanning issue(s), $($unavailable.Count) kind(s) unavailable, $script:failures failure(s)"
if ($script:failures -gt 0) { exit 1 }
