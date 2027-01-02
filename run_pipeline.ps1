param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot "config.json"),
    [string]$StageFilter = "",
    [switch]$Force
)

$ErrorActionPreference = "Stop"

$LogFile = Join-Path $PSScriptRoot "pipeline.log"
$LogsDir = Join-Path $PSScriptRoot "logs"
$StateFile = Join-Path $PSScriptRoot "daily_state.json"
$StatusFile = Join-Path $PSScriptRoot "pipeline_status.json"
$LockFile = Join-Path $PSScriptRoot "pipeline.lock"
$AppDataDir = if ($env:ANTIGRAVITY_APP_DATA_DIR) { $env:ANTIGRAVITY_APP_DATA_DIR } else { Join-Path $env:USERPROFILE ".gemini\antigravity" }

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $line = "[$ts] [$Level] $Message"
    Write-Host $line
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}

function Invoke-LogRotation {
    if (Test-Path $LogFile) {
        $info = Get-Item $LogFile
        if ($info.Length -gt 512KB) {
            $lines = Get-Content -Path $LogFile -Tail 500
            Set-Content -Path $LogFile -Value $lines -Encoding UTF8
        }
    }
}

function Get-RepoListText {
    param([string[]]$Repositories)
    $lines = for ($i = 0; $i -lt $Repositories.Count; $i++) {
        "$($i + 1). $($Repositories[$i])"
    }
    return ($lines -join "`n")
}

function Get-ClaudeStageSummaryText {
    param([string]$TodayStr, [hashtable]$State, [string[]]$ConfiguredStages, [object]$Config)

    $summary = @()
    $hasClaude = $false
    foreach ($st in $ConfiguredStages) {
        if ($st -eq "lead") { continue }
        if ((Get-StageRunner -Config $Config -Stage $st) -eq "claude") {
            $hasClaude = $true
            $status = if ($State.stages.ContainsKey($st)) { $State.stages[$st].status } else { "pending" }
            $logFiles = @(Get-ChildItem -Path $LogsDir -Filter "$TodayStr-$st-*.log" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)

            if ($logFiles.Count -gt 0) {
                foreach ($f in $logFiles) {
                    $raw = Get-Content -Path $f.FullName -Raw -Encoding UTF8
                    $lines = @($raw -split "`r?`n")
                    $headerIndices = @(for ($i = 0; $i -lt $lines.Count; $i++) {
                        if ($lines[$i] -match '^--- Timestamp:') { $i }
                    })
                    $lastIdx = if ($headerIndices.Count -gt 0) { $headerIndices[-1] } else { 0 }
                    $header = $lines[$lastIdx].Trim()
                    $body = ($lines | Select-Object -Skip ($lastIdx + 1) | Where-Object { $_ -notmatch '^\[claude-code:unrecognized_model\]' }) -join "`n"
                    $body = $body.Trim()
                    $tail = if ($body.Length -gt 600) { "..." + $body.Substring($body.Length - 600).Trim() } else { $body }
                    $attempts = if ($headerIndices.Count -gt 1) { ", attempts=$($headerIndices.Count)" } else { "" }
                    $summary += "- **$st** ($($f.Name), status=$status$attempts): $header -- $tail"
                }
            } else {
                $summary += "- **$st** (status=$status): no log file found."
            }
        }
    }

    if (-not $hasClaude) { return "None (no Claude-run stages configured)." }
    return ($summary -join "`n")
}

function Get-StagePrompt {
    param(
        [string]$Stage,
        [string]$PromptPath,
        [string[]]$Repositories,
        [int]$MaxParallelSubagents = 2,
        [string]$TesterAssignedStatus = "",
        [string]$TesterExistingIssues = "",
        [string]$ClaudeStageSummary = ""
    )

    $resolvedPath = if ([System.IO.Path]::IsPathRooted($PromptPath)) {
        $PromptPath
    } else {
        Join-Path $PSScriptRoot $PromptPath
    }
    if (-not (Test-Path $resolvedPath)) {
        throw "Prompt file not found for stage '$Stage': $resolvedPath"
    }

    $prompt = Get-Content -Path $resolvedPath -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($prompt)) {
        throw "Empty prompt file for stage '$Stage': $resolvedPath"
    }

    # Inject shared repository list, count, concurrency cap, and execution mode
    $repoCount = $Repositories.Count
    $repoList = Get-RepoListText -Repositories $Repositories
    $maxConcurrent = if ($MaxParallelSubagents -gt 0) { [Math]::Min($MaxParallelSubagents, $repoCount) } else { $repoCount }
    $executionMode = if ($repoCount -eq 1) {
        "Single-repository mode: do NOT spawn subagents. Execute the repository workflow directly yourself and return one concise Markdown report."
    } else {
        "Multi-repository coordinator mode: dispatch repository subagents in a sliding window of at most $maxConcurrent. Start that many, replace each only when one finishes, and do not perform repository operations yourself. After all $repoCount finish, return one concise Markdown report."
    }

    $prompt = $prompt.Replace("{{REPO_COUNT}}", "$repoCount").Replace("{{REPOSITORIES}}", $repoList).Replace("{{MAX_PARALLEL_SUBAGENTS}}", "$maxConcurrent").Replace("{{EXECUTION_MODE}}", $executionMode).Replace("{{TESTER_ASSIGNED_STATUS}}", $TesterAssignedStatus).Replace("{{TESTER_EXISTING_ISSUES}}", $TesterExistingIssues).Replace("{{CLAUDE_STAGE_SUMMARY}}", $ClaudeStageSummary)

    return $prompt
}

function Format-WinArg {
    param([string]$Arg)
    if ($null -eq $Arg) { return '""' }
    $escaped = $Arg -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Resolve-AgentApiTarget {
    if ($env:ANTIGRAVITY_AGENTAPI_EXE -and (Test-Path $env:ANTIGRAVITY_AGENTAPI_EXE)) {
        return @{
            ExePath    = $env:ANTIGRAVITY_AGENTAPI_EXE
            PrefixArgs = @("agentapi")
        }
    }

    $cmd = Get-Command agentapi -ErrorAction SilentlyContinue
    $source = if ($cmd) {
        $cmd.Source
    } else {
        $bundledWrapper = Join-Path $AppDataDir "bin\agentapi.bat"
        if (-not (Test-Path $bundledWrapper -PathType Leaf)) {
            throw "agentapi is unavailable. Set ANTIGRAVITY_AGENTAPI_EXE or add agentapi to PATH."
        }
        $bundledWrapper
    }

    if ($source -match '\.(bat|cmd)$') {
        $batText = Get-Content -Path $source -Raw -ErrorAction Stop
        if ($batText -match '"([^"]+\.exe)"\s+agentapi\b') {
            return @{
                ExePath    = $Matches[1]
                PrefixArgs = @("agentapi")
            }
        }
        throw "Could not resolve native .exe from wrapper: $source"
    }

    return @{
        ExePath    = $source
        PrefixArgs = @()
    }
}

function Invoke-AgentApi {
    param([string[]]$Arguments)

    $target = Resolve-AgentApiTarget
    $allArgs = @($target.PrefixArgs) + $Arguments

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $target.ExePath
    $psi.Arguments = ($allArgs | ForEach-Object { Format-WinArg $_ }) -join " "
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = [System.Diagnostics.Process]::Start($psi)
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    $proc.WaitForExit()

    $combined = (@($stdout, $stderr) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join "`n"
    return @{
        ExitCode = $proc.ExitCode
        Output   = $combined.Trim()
    }
}

function Get-TranscriptLineCounts {
    param([string]$ConversationId)
    $counts = @{}
    if ([string]::IsNullOrWhiteSpace($ConversationId)) {
        return $counts
    }
    $brainDir = Join-Path $AppDataDir "brain\$ConversationId\.system_generated\logs"
    foreach ($fileName in @("transcript.jsonl", "transcript_full.jsonl")) {
        $p = Join-Path $brainDir $fileName
        if (Test-Path $p) {
            try {
                $counts[$fileName] = @(Get-Content -Path $p -ErrorAction SilentlyContinue).Count
            } catch {
                $counts[$fileName] = 0
            }
        } else {
            $counts[$fileName] = 0
        }
    }
    return $counts
}

function Get-ConversationTranscriptText {
    param(
        [string]$ConversationId,
        [hashtable]$StartLineCounts = @{}
    )
    $brainDir = Join-Path $AppDataDir "brain\$ConversationId\.system_generated\logs"
    $chunks = @()
    foreach ($fileName in @("transcript.jsonl", "transcript_full.jsonl")) {
        $p = Join-Path $brainDir $fileName
        if (Test-Path $p) {
            try {
                $skip = if ($StartLineCounts.ContainsKey($fileName)) { [int]$StartLineCounts[$fileName] } else { 0 }
                $newLines = @(Get-Content -Path $p -ErrorAction SilentlyContinue | Select-Object -Skip $skip)
                foreach ($line in $newLines) {
                    if ([string]::IsNullOrWhiteSpace($line)) { continue }
                    try {
                        $entry = $line | ConvertFrom-Json -ErrorAction Stop
                        $content = [string]$entry.content
                        $isOrchestratorResumeMsg = ($entry.type -eq "SYSTEM_MESSAGE") -and ($content -like "*Please continue your work from where you stopped and complete any remaining repositories or steps.*")
                        $isError = ($entry.status -eq "ERROR") -or (-not [string]::IsNullOrWhiteSpace([string]$entry.error)) -or ($entry.type -match "ERROR")
                        $isQuotaSystemMsg = ($entry.type -eq "SYSTEM_MESSAGE") -and (-not $isOrchestratorResumeMsg) -and ($content -match '(?i)(quota\s*(?:exceeded|exhausted|limit|reached)|rate[\s_-]*limit|resource_exhausted|429|capacity\s+exhausted)')
                        if ($isError -or $isQuotaSystemMsg) {
                            $parts = @()
                            if ($entry.error) { $parts += [string]$entry.error }
                            if ($entry.content) { $parts += [string]$entry.content }
                            if ($parts.Count -gt 0) {
                                $chunks += ($parts -join " ")
                            } else {
                                $chunks += $line
                            }
                        }
                    } catch {
                        if ($line -match '"status"\s*:\s*"ERROR"' -or $line -match '"error"\s*:') {
                            $chunks += $line
                        }
                    }
                }
            } catch {}
        }
    }
    return ($chunks -join "`n")
}

function Get-QuotaWaitSeconds {
    param([string]$Text)

    if ($Text -match '(?i)(?:try again|retry|reset|available|wait)[^\n\r]{0,80}?(\d+)\s*d(?:ays?)?(?:\s*(\d+)\s*h(?:ours?)?)?(?:\s*(\d+)\s*m(?:in(?:utes?)?)?)?') {
        $days = [int]$Matches[1]
        $hours = if ($Matches[2]) { [int]$Matches[2] } else { 0 }
        $minutes = if ($Matches[3]) { [int]$Matches[3] } else { 0 }
        return ($days * 86400) + ($hours * 3600) + ($minutes * 60)
    }
    if ($Text -match '(?i)(?:try again|retry|reset|available|wait)[^\n\r]{0,80}?(\d+)\s*h(?:ours?)?(?:\s*(\d+)\s*m(?:in(?:utes?)?)?)?') {
        $hours = [int]$Matches[1]
        $minutes = if ($Matches[2]) { [int]$Matches[2] } else { 0 }
        return ($hours * 3600) + ($minutes * 60)
    }
    if ($Text -match '(?i)(?:try again|retry|reset|available|wait|comes\s+back)[^\n\r]{0,80}?(\d+)\s*m(?:in(?:utes?)?)?') {
        return ([int]$Matches[1]) * 60
    }
    if ($Text -match '(?i)(?:retry_delay|seconds\s*:\s*)(\d+)') {
        return [int]$Matches[1]
    }
    if ($Text -match '(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2}))') {
        try {
            $seconds = ([DateTimeOffset]::Parse($Matches[1]) - [DateTimeOffset]::Now).TotalSeconds
            if ($seconds -gt 0) { return [int][Math]::Ceiling($seconds) }
        } catch {}
    }
    if ($Text -match '(?i)(?:at|until)\s+(\d{1,2}:\d{2}(?:\s*[AP]M)?)') {
        try {
            $target = [DateTime]::Parse($Matches[1])
            if ($target -le (Get-Date)) { $target = $target.AddDays(1) }
            $seconds = ($target - (Get-Date)).TotalSeconds
            if ($seconds -gt 0) { return [int][Math]::Ceiling($seconds) }
        } catch {}
    }
    return $null
}

function Get-QuotaStatus {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return @{ Hit = $false; Type = "none"; WaitSeconds = $null; RawMatch = "" }
    }

    $type = "hourly"
    $rawMatch = $null
    if ($Text -match '(?i)(weekly\s+(?:quota|usage\s+limit|limit)\s+(?:exceeded|exhausted|reached|has been hit)|(?:quota|usage\s+limit|limit)\s+(?:exceeded|exhausted|reached|has been hit).{0,25}week(?:ly)?)') {
        $type = "weekly"
        $rawMatch = $Matches[0]
    }
    elseif ($Text -match '(?i)(quota\s*(?:exceeded|exhausted|limit|reached)|(?:exceeded|exhausted|hit).{0,25}quota|rate[\s_-]*limit(?:ed| exceeded)?|resource_exhausted|too many requests|http(?:\s+status)?\s*429|status(?:\s+code)?\s*[:=]?\s*429|request\s+rejected\s*\(\s*429\s*\)|provider\s+free\s+limits|model_capacity_exhausted|capacity\s+exhausted|try again in\s+\d+\s*[dhm]|quota.{0,40}reset|reset.{0,40}quota)') {
        $rawMatch = $Matches[0]
    }

    if ($rawMatch) {
        return @{ Hit = $true; Type = $type; WaitSeconds = Get-QuotaWaitSeconds -Text $Text; RawMatch = $rawMatch }
    }
    return @{ Hit = $false; Type = "none"; WaitSeconds = $null; RawMatch = "" }
}

function Get-QuotaRetryAfter {
    param(
        [hashtable]$Quota,
        [int]$DefaultHourlyWaitMinutes
    )

    $waitSeconds = $Quota.WaitSeconds
    if (-not $waitSeconds -and $Quota.Type -eq "hourly") {
        $waitSeconds = $DefaultHourlyWaitMinutes * 60
    }
    if ($waitSeconds) {
        return [DateTimeOffset]::Now.AddSeconds($waitSeconds + 30).ToString("o")
    }
    return $null
}

function Extract-ConversationId {
    param([string]$Output)
    try {
        $obj = $Output | ConvertFrom-Json -ErrorAction Stop
        if ($obj.conversationId) { return $obj.conversationId }
        if ($obj.id) { return $obj.id }
        if ($obj.conversation.id) { return $obj.conversation.id }
        if ($obj.response.conversationId) { return $obj.response.conversationId }
    } catch {}
    if ($Output -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
        return $Matches[1]
    }
    return $null
}

function Get-ConversationStatus {
    param([string]$ConversationId)
    $info = @{
        RunState = $null
        Error    = $null
    }

    if ([string]::IsNullOrWhiteSpace($env:ANTIGRAVITY_LS_ADDRESS) -or [string]::IsNullOrWhiteSpace($env:ANTIGRAVITY_CSRF_TOKEN)) {
        $info.Error = "Missing ANTIGRAVITY_LS_ADDRESS or ANTIGRAVITY_CSRF_TOKEN"
        return $info
    }

    $uri = "http://$($env:ANTIGRAVITY_LS_ADDRESS)/product.v1.ConversationService/GetConversation"
    $body = (@{ conversationId = $ConversationId } | ConvertTo-Json -Compress)
    $headers = @{
        "Content-Type"             = "application/json"
        "Connect-Protocol-Version" = "1"
        "x-antigravity-csrf-token" = $env:ANTIGRAVITY_CSRF_TOKEN
    }

    try {
        $resp = Invoke-RestMethod -Method Post -Uri $uri -Headers $headers -Body $body -ErrorAction Stop
        if ($resp.error) { $info.Error = [string]$resp.error }
        if ($resp.state -and $resp.state.runState) {
            $info.RunState = [string]$resp.state.runState
        } elseif ($resp.runState) {
            $info.RunState = [string]$resp.runState
        }
    } catch {
        $errMsg = $_.Exception.Message
        if ($_.Exception.Response) {
            try {
                $reader = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream())
                $respBody = $reader.ReadToEnd()
                if (-not [string]::IsNullOrWhiteSpace($respBody)) {
                    $errMsg = "$errMsg ($respBody)"
                }
            } catch {}
        }
        $info.Error = $errMsg
    }

    return $info
}

function Get-ChildConversationsStatus {
    param([string]$ConversationId)
    $result = @{
        RunningCount = 0
        Error        = $null
    }

    if ([string]::IsNullOrWhiteSpace($env:ANTIGRAVITY_LS_ADDRESS) -or [string]::IsNullOrWhiteSpace($env:ANTIGRAVITY_CSRF_TOKEN)) {
        $result.Error = "Missing ANTIGRAVITY_LS_ADDRESS or ANTIGRAVITY_CSRF_TOKEN"
        return $result
    }

    $uri = "http://$($env:ANTIGRAVITY_LS_ADDRESS)/product.v1.ConversationService/ListConversations"
    $headers = @{
        "Content-Type"             = "application/json"
        "Connect-Protocol-Version" = "1"
        "x-antigravity-csrf-token" = $env:ANTIGRAVITY_CSRF_TOKEN
    }

    $queue = New-Object System.Collections.Generic.Queue[string]
    $visited = @{}
    $queue.Enqueue($ConversationId)
    $visited[$ConversationId] = $true

    try {
        while ($queue.Count -gt 0) {
            $parentId = $queue.Dequeue()
            $pageToken = $null
            do {
                $payload = @{
                    parentConversationId = $parentId
                    pageSize             = 100
                    includeArchived      = $true
                }
                if ($pageToken) { $payload.pageToken = $pageToken }
                $body = ($payload | ConvertTo-Json -Compress)
                $resp = Invoke-RestMethod -Method Post -Uri $uri -Headers $headers -Body $body -ErrorAction Stop

                if ($resp.conversations) {
                    foreach ($conv in $resp.conversations) {
                        $cid = [string]$conv.id
                        if (-not [string]::IsNullOrWhiteSpace($cid) -and -not $visited.ContainsKey($cid)) {
                            $visited[$cid] = $true
                            $queue.Enqueue($cid)
                            $rs = if ($conv.state -and $conv.state.runState) { [string]$conv.state.runState } else { "" }
                            if ($rs -eq "RUN_STATE_RUNNING" -or $rs -eq "RUN_STATE_CANCELLING") {
                                $result.RunningCount++
                            }
                        }
                    }
                }
                $pageToken = [string]$resp.nextPageToken
            } while (-not [string]::IsNullOrWhiteSpace($pageToken))
        }
    } catch {
        $result.Error = $_.Exception.Message
    }

    return $result
}

function ConvertFrom-GhJsonArray {
    param([object]$RawOutput)
    $text = ($RawOutput | Out-String).Trim()
    if ([string]::IsNullOrWhiteSpace($text) -or $text -eq "[]") {
        return ,@()
    }
    $parsed = $text | ConvertFrom-Json
    $items = @()
    foreach ($el in $parsed) {
        if ($null -ne $el) { $items += $el }
    }
    return ,$items
}

function Test-RepoHasWorkForStage {
    param(
        [string]$Stage,
        [string]$RepoPath
    )

    $excludedLeadLabels = @(
        "moved to human",
        "moved to tester",
        "moved to tester agent",
        "moved to developer",
        "moved to developer agent",
        "deferred",
        "deffered"
    )

    if (-not (Test-Path $RepoPath)) {
        Write-Log "Pre-check [$Stage] path not found '$RepoPath'; including repo (fail-open)." "WARN"
        return @{ Active = $true; Reason = "path-not-found" }
    }

    Push-Location $RepoPath
    try {
        if ($Stage -eq "developer") {
            $prJson = & gh pr list --state open --label "moved to developer agent" --limit 100 --json number 2>&1
            if ($LASTEXITCODE -ne 0) {
                Write-Log "Pre-check [$Stage] gh pr list failed for '$RepoPath': $prJson. Including repo (fail-open)." "WARN"
                return @{ Active = $true; Reason = "gh-error" }
            }
            $issueJson = & gh issue list --state open --label "moved to developer agent" --limit 100 --json number 2>&1
            if ($LASTEXITCODE -ne 0) {
                Write-Log "Pre-check [$Stage] gh issue list failed for '$RepoPath': $issueJson. Including repo (fail-open)." "WARN"
                return @{ Active = $true; Reason = "gh-error" }
            }

            $prs = ConvertFrom-GhJsonArray $prJson
            $issues = ConvertFrom-GhJsonArray $issueJson
            if ($prs.Count -gt 0 -or $issues.Count -gt 0) {
                return @{ Active = $true; Reason = "issues=$($issues.Count), prs=$($prs.Count)" }
            }
            return @{ Active = $false; Reason = "issues=0, prs=0" }
        }

        if ($Stage -eq "lead") {
            $issueJson = & gh issue list --state open --limit 100 --json number,labels 2>&1
            if ($LASTEXITCODE -ne 0) {
                Write-Log "Pre-check [$Stage] gh issue list failed for '$RepoPath': $issueJson. Including repo (fail-open)." "WARN"
                return @{ Active = $true; Reason = "gh-error" }
            }
            $prJson = & gh pr list --state open --limit 100 --json number,labels 2>&1
            if ($LASTEXITCODE -ne 0) {
                Write-Log "Pre-check [$Stage] gh pr list failed for '$RepoPath': $prJson. Including repo (fail-open)." "WARN"
                return @{ Active = $true; Reason = "gh-error" }
            }

            $issues = ConvertFrom-GhJsonArray $issueJson
            $prs = ConvertFrom-GhJsonArray $prJson

            $eligibleIssues = @($issues | Where-Object {
                $names = @($_.labels | ForEach-Object { ([string]$_.name).ToLowerInvariant() })
                -not ($names | Where-Object { $excludedLeadLabels -contains $_ })
            })
            $eligiblePrs = @($prs | Where-Object {
                $names = @($_.labels | ForEach-Object { ([string]$_.name).ToLowerInvariant() })
                -not ($names | Where-Object { $excludedLeadLabels -contains $_ })
            })

            if ($eligibleIssues.Count -gt 0 -or $eligiblePrs.Count -gt 0) {
                return @{ Active = $true; Reason = "eligible_issues=$($eligibleIssues.Count), eligible_prs=$($eligiblePrs.Count)" }
            }
            return @{ Active = $false; Reason = "eligible_issues=0, eligible_prs=0" }
        }

        return @{ Active = $true; Reason = "no-filter" }
    } catch {
        Write-Log "Pre-check [$Stage] error for '$RepoPath': $($_.Exception.Message). Including repo (fail-open)." "WARN"
        return @{ Active = $true; Reason = "exception" }
    } finally {
        Pop-Location
    }
}

function Get-ActiveReposForStage {
    param(
        [string]$Stage,
        [string[]]$Repositories
    )

    $active = @()
    foreach ($repo in $Repositories) {
        $check = Test-RepoHasWorkForStage -Stage $Stage -RepoPath $repo
        if ($check.Active) {
            Write-Log "Pre-check [$Stage] INCLUDE '$repo' ($($check.Reason))"
            $active += $repo
        } else {
            Write-Log "Pre-check [$Stage] SKIP    '$repo' ($($check.Reason))"
        }
    }
    return $active
}

function Get-TesterAssignedStatusText {
    param([string[]]$Repositories)

    $lines = @()
    foreach ($repo in $Repositories) {
        if (-not (Test-Path $repo)) {
            Write-Log "Pre-check [tester] path not found '$repo'; marking UNKNOWN (fail-open)." "WARN"
            $lines += "   - ${repo}: UNKNOWN (check via gh issue list --label `"moved to tester agent`")"
            continue
        }

        Push-Location $repo
        try {
            $issueJson = & gh issue list --state open --label "moved to tester agent" --limit 100 --json number 2>&1
            if ($LASTEXITCODE -ne 0) {
                Write-Log "Pre-check [tester] gh issue list failed for '$repo': $issueJson. Marking UNKNOWN (fail-open)." "WARN"
                $lines += "   - ${repo}: UNKNOWN (check via gh issue list --label `"moved to tester agent`")"
                continue
            }

            $issues = ConvertFrom-GhJsonArray $issueJson
            if ($issues.Count -gt 0) {
                $nums = ($issues | ForEach-Object { "#$($_.number)" }) -join ", "
                Write-Log "Pre-check [tester] '$repo' ASSIGNED ($nums)"
                $lines += "   - ${repo}: ASSIGNED $nums"
            } else {
                Write-Log "Pre-check [tester] '$repo' NONE"
                $lines += "   - ${repo}: NONE"
            }
        } catch {
            Write-Log "Pre-check [tester] error for '$repo': $($_.Exception.Message). Marking UNKNOWN (fail-open)." "WARN"
            $lines += "   - ${repo}: UNKNOWN (check via gh issue list --label `"moved to tester agent`")"
        } finally {
            Pop-Location
        }
    }
    return ($lines -join "`n")
}

function Get-TesterExistingIssuesText {
    param([string[]]$Repositories)

    $lines = @()
    foreach ($repo in $Repositories) {
        if (-not (Test-Path $repo)) {
            Write-Log "Pre-check [tester] path not found '$repo'; marking UNKNOWN (fail-open)." "WARN"
            $lines += "   - ${repo}: UNKNOWN (run gh issue list --state all --limit 100 --json number,state,title)"
            continue
        }

        Push-Location $repo
        try {
            $issueJson = & gh issue list --state all --limit 100 --json number,state,title 2>&1
            if ($LASTEXITCODE -ne 0) {
                Write-Log "Pre-check [tester] gh issue list failed for '$repo': $issueJson. Marking UNKNOWN (fail-open)." "WARN"
                $lines += "   - ${repo}: UNKNOWN (run gh issue list --state all --limit 100 --json number,state,title)"
                continue
            }

            $issues = ConvertFrom-GhJsonArray $issueJson
            if ($issues.Count -gt 0) {
                $lines += "   - ${repo} ($($issues.Count) issue(s)):"
                foreach ($issue in $issues) {
                    $state = $issue.state
                    $title = $issue.title
                    $num = $issue.number
                    $lines += "     - #${num} [${state}] ${title}"
                }
            } else {
                $lines += "   - ${repo}: NONE"
            }
        } catch {
            Write-Log "Pre-check [tester] error for '$repo': $($_.Exception.Message). Marking UNKNOWN (fail-open)." "WARN"
            $lines += "   - ${repo}: UNKNOWN (run gh issue list --state all --limit 100 --json number,state,title)"
        } finally {
            Pop-Location
        }
    }
    return ($lines -join "`n")
}

function New-StageState {
    param([string[]]$CompletedRepos = @())
    return @{
        status                 = "pending"
        conversation_id        = $null
        transcript_line_counts = @{}
        completed_repos        = $CompletedRepos
    }
}

function Convert-HashtableFromPsObject {
    param([object]$Obj)
    $ht = @{}
    if ($null -eq $Obj) { return $ht }
    foreach ($prop in $Obj.PSObject.Properties) {
        $ht[$prop.Name] = $prop.Value
    }
    return $ht
}

function Get-DailyState {
    param(
        [string]$TodayStr,
        [string[]]$ConfiguredStages
    )

    if (Test-Path $StateFile) {
        try {
            $raw = Get-Content -Path $StateFile -Raw -Encoding UTF8 -ErrorAction Stop
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
                if ($parsed.date -eq $TodayStr) {
                    $stagesMap = @{}
                    $legacyRetryAfter = $null
                    if ($parsed.stages) {
                        foreach ($prop in $parsed.stages.PSObject.Properties) {
                            $s = $prop.Value
                            if (-not $legacyRetryAfter -and $s.retry_after) { $legacyRetryAfter = [string]$s.retry_after }
                            $stagesMap[$prop.Name] = @{
                                status                 = if ($s.status) { [string]$s.status } else { "pending" }
                                conversation_id        = if ($s.conversation_id) { [string]$s.conversation_id } else { $null }
                                transcript_line_counts = Convert-HashtableFromPsObject $s.transcript_line_counts
                                completed_repos        = if ($s.completed_repos) { @($s.completed_repos) } else { @() }
                            }
                        }
                    }
                    foreach ($st in $ConfiguredStages) {
                        if (-not $stagesMap.ContainsKey($st)) {
                            $stagesMap[$st] = New-StageState
                        }
                    }
                    return @{
                        date      = $TodayStr
                        preflight = @{
                            fingerprint  = if ($parsed.preflight.fingerprint) { [string]$parsed.preflight.fingerprint } elseif ($parsed.preflight_fingerprint) { [string]$parsed.preflight_fingerprint } else { $null }
                            completed_at = if ($parsed.preflight.completed_at) { [string]$parsed.preflight.completed_at } elseif ($parsed.preflight_completed_at) { [string]$parsed.preflight_completed_at } else { $null }
                        }
                        quota     = @{ retry_after = if ($parsed.quota.retry_after) { [string]$parsed.quota.retry_after } else { $legacyRetryAfter } }
                        stages    = $stagesMap
                    }
                }
            }
        } catch {
            Write-Log "Failed to parse daily_state.json ($($_.Exception.Message)); starting fresh for $TodayStr." "WARN"
        }
    }

    $freshStages = @{}
    foreach ($st in $ConfiguredStages) {
        $freshStages[$st] = New-StageState
    }
    return @{
        date      = $TodayStr
        preflight = @{ fingerprint = $null; completed_at = $null }
        quota     = @{ retry_after = $null }
        stages    = $freshStages
    }
}

function Save-JsonAtomically {
    param([string]$Path, [object]$Value, [int]$Depth = 6)
    $tmpPath = "$Path.tmp"
    Set-Content -Path $tmpPath -Value ($Value | ConvertTo-Json -Depth $Depth) -Encoding UTF8
    Move-Item -Path $tmpPath -Destination $Path -Force
}

function Save-DailyState {
    param([hashtable]$State)
    Save-JsonAtomically -Path $StateFile -Value $State
}

function Set-StageState {
    param(
        [hashtable]$State,
        [string]$Stage,
        [string]$Status,
        [string]$ConversationId = $null,
        [hashtable]$TranscriptLineCounts = @{},
        [string[]]$CompletedRepos = @()
    )
    $State.stages[$Stage] = @{
        status                 = $Status
        conversation_id        = $ConversationId
        transcript_line_counts = $TranscriptLineCounts
        completed_repos        = @($CompletedRepos)
    }
}

function Save-PipelineStatus {
    param(
        [string]$Date,
        [string]$State,
        [string]$Stage = $null,
        [string]$RetryAfter = $null,
        [string]$Error = $null
    )
    $statusError = if ($Error -and $Error.Length -gt 1000) { $Error.Substring(0, 1000) } else { $Error }
    Save-JsonAtomically -Path $StatusFile -Value ([ordered]@{
        date        = $Date
        state       = $State
        stage       = $Stage
        retry_after = $RetryAfter
        error       = $statusError
        updated_at  = [DateTimeOffset]::Now.ToString("o")
    })
}

function Resolve-ClaudeExePath {
    return (Get-Command claude -ErrorAction Stop).Source
}

function Get-StageRunner {
    param(
        [object]$Config,
        [string]$Stage
    )
    $runners = $Config.stage_runners
    if ($runners -and $runners.PSObject.Properties[$Stage]) {
        return ($runners.$Stage).ToString().Trim().ToLowerInvariant()
    }
    return "gemini"
}

function Get-ClaudeToolsForStage {
    param([string]$Stage)
    if ($Stage -eq "tester") { return "Read,Grep,Glob,Bash,PowerShell" }
    if ($Stage -eq "developer") { return "Read,Edit,Write,Grep,Glob,Bash,PowerShell" }
    return "Read,Grep,Glob,Bash,PowerShell"
}

function Get-AgentWorktreeIssues {
    param([string]$RepoPath)
    $wtPath = Join-Path $RepoPath ".agent-worktree"
    if (-not (Test-Path $wtPath -PathType Container)) {
        return $null
    }

    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $statusOutput = & git -C $wtPath status --porcelain 2>&1
        $statusExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    $statusText = (($statusOutput | ForEach-Object { $_.ToString() }) -join "`n").Trim()

    if ($statusExitCode -eq 0) {
        if ($statusText -ne "") {
            return @{
                Path     = $wtPath
                HasDirty = $true
                Summary  = "Uncommitted changes in ${wtPath}:`n$statusText"
            }
        }
        return $null
    }

    # Not itself a git worktree (e.g. parent container holding nested sub-worktrees)
    $children = @(Get-ChildItem -Path $wtPath -Force -ErrorAction SilentlyContinue)
    if ($children.Count -eq 0) {
        return $null
    }

    $details = New-Object System.Collections.Generic.List[string]
    $hasDirty = $false
    foreach ($child in $children) {
        if ($child.PSIsContainer) {
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            try {
                $childOut = & git -C $child.FullName status --porcelain 2>&1
                $childExit = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $prevEap
            }
            $childText = (($childOut | ForEach-Object { $_.ToString() }) -join "`n").Trim()
            if ($childExit -eq 0) {
                if ($childText -ne "") {
                    $hasDirty = $true
                    $details.Add("DIRTY nested worktree '$($child.FullName)':`n$childText")
                } else {
                    $details.Add("Leftover clean nested worktree '$($child.FullName)'")
                }
            } else {
                $hasDirty = $true
                $details.Add("Unrecognized directory '$($child.FullName)' (git status exit=$childExit): $childText")
            }
        } else {
            $hasDirty = $true
            $details.Add("Leftover file '$($child.FullName)'")
        }
    }

    return @{
        Path     = $wtPath
        HasDirty = $hasDirty
        Summary  = "Leftover items inside ${wtPath}:`n$($details -join "`n")"
    }
}

function New-RemediationPrompt {
    param(
        [string]$Stage,
        [string]$TargetDescription,
        [string]$IssueSummary
    )
    return @"
The '$Stage' stage just finished for $TargetDescription, but the orchestrator caught the following post-run error(s):

$IssueSummary

Resolve these error(s) cleanly right now (headless, no confirmation needed):
1. Inspect the repository state, recent logs, and any error details above.
2. If the error involves a non-zero exit, non-idle state, or incomplete stage work, fix the underlying issue and finish the remaining step(s) required for the '$Stage' stage (tests, commit, push, PR checks/handoff as applicable).
3. If there is any dirty or leftover worktree/nested directory under '.agent-worktree' (or any leftover '.agent-worktree-*' directory), inspect its branch and changes first ('git -C <path> branch --show-current', 'git -C <path> status', 'git -C <path> diff', 'git -C <path> log -n 3 --oneline'):
   - NEVER commit or push directly to 'main', 'master', or any default branch.
   - If HEAD is detached or on a default branch with dirty task work, stash it or save a patch ('git diff > ...') and report 'BLOCKED | dirty changes on default branch' instead of committing or pushing.
   - Only on a non-default task branch: commit and push valid unfinished/unpushed task work after running relevant tests.
   - Discard only temporary/generated/debug junk or already merged/superseded work.
   - Only remove '.agent-worktree' (and any leftover '.agent-worktree-*' directories, including nested subdirectories like '.agent-worktree/issue-*') and run 'git worktree prune' when no unpushed task branch work would be lost.
4. Reply in one line: RESOLVED | <short-summary> (or BLOCKED | <reason>).
"@
}

function Invoke-PostRunCheckAndRemediate {
    param(
        [string]$Stage,
        [string]$TargetDescription,
        [string[]]$CheckWorktreeRepos,
        [string[]]$CleanupWorktreeRepos,
        [string]$QuotaCheckText,
        [string[]]$PostRunErrors,
        [int]$DefaultHourlyWaitMinutes,
        [scriptblock]$Remediate
    )

    # a) Check quota FIRST
    $quota = Get-QuotaStatus -Text $QuotaCheckText
    if ($quota.Hit) {
        $retryAfter = Get-QuotaRetryAfter -Quota $quota -DefaultHourlyWaitMinutes $DefaultHourlyWaitMinutes
        return @{
            Status = 'QUOTA_WAIT'
            RetryAfter = $retryAfter
            Error = $quota.RawMatch
            Remediated = $false
            RemediationResult = $null
        }
    }

    # b) Collect issues
    $issues = New-Object System.Collections.Generic.List[string]
    if ($PostRunErrors) { $issues.AddRange($PostRunErrors) }
    foreach ($r in $CheckWorktreeRepos) {
        $wtIssues = Get-AgentWorktreeIssues -RepoPath $r
        if ($wtIssues) { $issues.Add($wtIssues.Summary) }
    }

    # c) If any issues exist, run ONE remediation pass
    if ($issues.Count -gt 0) {
        $issueSummary = $issues -join "`n`n"
        $prompt = New-RemediationPrompt -Stage $Stage -TargetDescription $TargetDescription -IssueSummary $issueSummary
        Write-Log "WARN: Post-run error(s) detected after '$Stage' finished. Sending follow-up remediation pass." "WARN"
        $remediation = & $Remediate $prompt

        # Re-check quota on remediation output
        $remQuota = Get-QuotaStatus -Text ([string]$remediation.Output)
        if ($remQuota.Hit) {
            $retryAfter = Get-QuotaRetryAfter -Quota $remQuota -DefaultHourlyWaitMinutes $DefaultHourlyWaitMinutes
            return @{
                Status = 'QUOTA_WAIT'
                RetryAfter = $retryAfter
                Error = $remQuota.RawMatch
                Remediated = $true
                RemediationResult = $remediation
            }
        }

        if (-not $remediation.Success) {
            $errDetail = if ($remediation.TimedOut) {
                "Error remediation timed out on '$TargetDescription' following: $issueSummary"
            } elseif (-not [string]::IsNullOrWhiteSpace([string]$remediation.Error)) {
                "Follow-up remediation failed for '$Stage' on '$TargetDescription': $($remediation.Error)"
            } else {
                $rawDetail = if ($remediation.Combined) { [string]$remediation.Combined } else { [string]$remediation.Output }
                $tail = if ($rawDetail.Length -gt 1000) { $rawDetail.Substring($rawDetail.Length - 1000) } else { $rawDetail }
                "Follow-up remediation failed for '$Stage' on '$TargetDescription': $tail"
            }
            Write-Log "ERROR: $errDetail; leaving worktree untouched if present." "ERROR"
            return @{
                Status = 'FAILED'
                RetryAfter = $null
                Error = $errDetail
                Remediated = $true
                RemediationResult = $remediation
            }
        }

        # Re-check worktree state after successful remediation
        $remainingIssues = New-Object System.Collections.Generic.List[string]
        foreach ($r in $CheckWorktreeRepos) {
            $wtIssues = Get-AgentWorktreeIssues -RepoPath $r
            if ($wtIssues) { $remainingIssues.Add($wtIssues.Summary) }
        }
        if ($remainingIssues.Count -gt 0) {
            $errDetail = "Uncommitted changes or leftover worktree remain after remediation: $($remainingIssues -join '; ')"
            Write-Log "ERROR: $errDetail; not removing worktree." "ERROR"
            return @{
                Status = 'FAILED'
                RetryAfter = $null
                Error = $errDetail
                Remediated = $true
                RemediationResult = $remediation
            }
        }

        Write-Log "Error remediation resolved post-run error(s) for '$Stage'."
    }

    # d) Clean worktrees and return COMPLETED
    foreach ($r in $CleanupWorktreeRepos) {
        Remove-StaleAgentWorktree -RepoPath $r
    }
    return @{
        Status = 'COMPLETED'
        RetryAfter = $null
        Error = $null
        Remediated = ($issues.Count -gt 0)
        RemediationResult = if ($issues.Count -gt 0) { $remediation } else { $null }
    }
}

function Wait-ConversationCompletion {
    param(
        [string]$ConversationId,
        [string]$Stage,
        [int]$PollIntervalSeconds,
        [int]$TimeoutMinutes
    )

    $metaFailures = 0
    $maxMetaFailures = 5
    $terminalState = $null
    $metaErrorText = ""
    $idleConfirmations = 0
    $deadline = [DateTimeOffset]::Now.AddMinutes($TimeoutMinutes)

    while ($true) {
        if ([DateTimeOffset]::Now -ge $deadline) {
            $metaErrorText = "Stage exceeded its $TimeoutMinutes-minute timeout."
            $terminalState = "TIMEOUT"
            break
        }
        Start-Sleep -Seconds $PollIntervalSeconds
        $metaInfo = Get-ConversationStatus -ConversationId $ConversationId

        if ($metaInfo.Error) {
            $qMeta = Get-QuotaStatus -Text $metaInfo.Error
            if ($qMeta.Hit) {
                $metaErrorText = $metaInfo.Error
                $terminalState = "QUOTA"
                break
            }
        }

        if ($metaInfo.Error -or [string]::IsNullOrWhiteSpace($metaInfo.RunState)) {
            $metaFailures++
            $errDetail = if ($metaInfo.Error) { $metaInfo.Error } else { "missing runState" }
            Write-Log "Status check failed for '$Stage' ($ConversationId) ($metaFailures/$maxMetaFailures): $errDetail" "WARN"
            if ($metaFailures -ge $maxMetaFailures) {
                $metaErrorText = $errDetail
                $terminalState = "META_ERROR"
                break
            }
            continue
        }

        $metaFailures = 0
        if ($metaInfo.RunState -eq "RUN_STATE_RUNNING" -or $metaInfo.RunState -eq "RUN_STATE_CANCELLING") {
            $idleConfirmations = 0
            continue
        }

        if ($metaInfo.RunState -eq "RUN_STATE_IDLE") {
            $childStatus = Get-ChildConversationsStatus -ConversationId $ConversationId
            if ($childStatus.Error) {
                $metaFailures++
                Write-Log "Child status check failed for '$Stage' ($ConversationId) ($metaFailures/$maxMetaFailures): $($childStatus.Error)" "WARN"
                if ($metaFailures -ge $maxMetaFailures) {
                    $metaErrorText = $childStatus.Error
                    $terminalState = "META_ERROR"
                    break
                }
                continue
            }
            if ($childStatus.RunningCount -gt 0) {
                $idleConfirmations = 0
                continue
            }
            $idleConfirmations++
            if ($idleConfirmations -lt 2) {
                Start-Sleep -Seconds 5
                continue
            }
        }

        $terminalState = $metaInfo.RunState
        break
    }

    return @{
        TerminalState = $terminalState
        ErrorText = $metaErrorText
    }
}

function Invoke-ClaudeErrorRemediation {
    param(
        [string]$RepoPath,
        [string]$ClaudeExe,
        [string]$Tools,
        [string]$LogPath,
        [string]$Stage,
        [string]$IssueSummary = "",
        [int]$TimeoutMinutes = 15,
        [string]$TargetDescription = "",
        [string]$Prompt = ""
    )

    if ([string]::IsNullOrWhiteSpace($TargetDescription)) {
        $TargetDescription = "repository '$RepoPath'"
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $remediationPrompt = if (-not [string]::IsNullOrWhiteSpace($Prompt)) {
        $Prompt
    } else {
        New-RemediationPrompt -Stage $Stage -TargetDescription $TargetDescription -IssueSummary $IssueSummary
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ClaudeExe
    $psi.Arguments = (@("-p", "--model", "auto:claude", "--output-format", "text", "--no-session-persistence", "--permission-mode", "dontAsk", "--strict-mcp-config", "--disable-slash-commands", "--no-chrome", "--tools", $Tools, "--allowedTools", $Tools) | ForEach-Object { Format-WinArg $_ }) -join " "
    $psi.WorkingDirectory = $RepoPath
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    Write-Log "Running error remediation follow-up for '$Stage' on '$RepoPath' (timeout=${TimeoutMinutes}m)..."
    $proc = [System.Diagnostics.Process]::Start($psi)
    $promptBytes = $utf8NoBom.GetBytes($remediationPrompt)
    $proc.StandardInput.BaseStream.Write($promptBytes, 0, $promptBytes.Length)
    $proc.StandardInput.BaseStream.Flush()
    $proc.StandardInput.BaseStream.Close()

    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $startedAt = [DateTimeOffset]::Now

    while (-not $proc.HasExited) {
        if (([DateTimeOffset]::Now - $startedAt).TotalMinutes -ge $TimeoutMinutes) {
            & taskkill /T /F /PID $proc.Id 2>&1 | Out-Null
            $timeoutLine = "--- Timestamp: $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) | Stage: $Stage (error-remediation) | Repo: $RepoPath | TIMEOUT after $TimeoutMinutes min ---"
            Add-Content -Path $LogPath -Value $timeoutLine -Encoding UTF8
            Write-Log "Error remediation timed out on '$RepoPath' after $TimeoutMinutes min." "ERROR"
            return @{ Success = $false; TimedOut = $true; ExitCode = -1; Output = $timeoutLine }
        }
        Start-Sleep -Seconds 2
    }

    $stdout = $stdoutTask.GetAwaiter().GetResult()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    $combined = "--- Timestamp: $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) | Stage: $Stage (error-remediation) | Repo: $RepoPath | Exit: $($proc.ExitCode) ---`n$stdout`n$stderr"
    Add-Content -Path $LogPath -Value $combined -Encoding UTF8
    Write-Log "Error remediation finished '$RepoPath' (exit=$($proc.ExitCode))."
    $err = $null
    if ($proc.ExitCode -ne 0) {
        $err = $combined.Substring([Math]::Max(0, $combined.Length - 1000))
    }
    return @{ Success = ($proc.ExitCode -eq 0); TimedOut = $false; ExitCode = $proc.ExitCode; Output = "$stderr`n$stdout"; Combined = $combined; Error = $err }
}

function Remove-StaleAgentWorktree {
    param([string]$RepoPath)
    $worktrees = @(Get-ChildItem -Path $RepoPath -Force -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq ".agent-worktree" -or $_.Name -like ".agent-worktree-*" })
    if ($worktrees.Count -eq 0) {
        return
    }
    Push-Location $RepoPath
    try {
        foreach ($wt in $worktrees) {
            $worktree = $wt.FullName
            Write-Log "WARN: Cleaning stale worktree $worktree at $RepoPath"
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            try {
                $wtOut = & git worktree remove --force $wt.Name 2>&1
                $exitCode = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $prevEap
            }
            if ($exitCode -ne 0) {
                $wtOutStr = ($wtOut | Out-String).Trim()
                if ($wtOutStr -match '(?i)fatal:') {
                    Write-Log "git worktree remove failed (fatal): $wtOutStr" "WARN"
                } else {
                    Write-Log "git worktree remove failed (exit=$exitCode): $wtOutStr" "WARN"
                }
            }
            if (Test-Path $worktree) {
                try {
                    Remove-Item -Recurse -Force $worktree -ErrorAction Stop
                    Write-Log "Removed stale worktree directory via Remove-Item"
                } catch {
                    Write-Log "Remove-Item failed for ${worktree}: $($_.Exception.Message); trying long-path rmdir." "WARN"
                    & cmd /c "rmdir /s /q `"\\?\$worktree`"" 2>&1 | Out-Null
                    if (Test-Path $worktree) {
                        Write-Log "Failed to remove worktree directory: $worktree" "ERROR"
                    } else {
                        Write-Log "Removed stale worktree directory via long-path rmdir"
                    }
                }
            }
        }
        & git worktree prune 2>&1 | Out-Null
    } catch {
        Write-Log "Failed to clean worktree: $($_.Exception.Message)" "ERROR"
    } finally {
        Pop-Location
    }
}

function Invoke-ClaudeStage {
    param(
        [string]$Stage,
        [string]$PromptPath,
        [string[]]$Repositories,
        [int]$StageTimeoutMinutes,
        [int]$RepoTimeoutMinutes = 0,
        [int]$MaxParallel = 1,
        [int]$DefaultHourlyWaitMinutes,
        [hashtable]$StageState,
        [hashtable]$State,
        [switch]$StartFresh,
        [string]$ClaudeStageSummary = ""
    )

    [string[]]$completedRepos = @()
    if (-not $StartFresh -and $StageState -and $StageState.completed_repos) {
        $completedRepos = @($StageState.completed_repos)
    }
    $tools = Get-ClaudeToolsForStage -Stage $Stage
    $effectiveTimeout = if ($RepoTimeoutMinutes -gt 0) { $RepoTimeoutMinutes } else { $StageTimeoutMinutes }
    $concurrency = [Math]::Max(1, [Math]::Min($MaxParallel, $Repositories.Count))
    $claudeExe = Resolve-ClaudeExePath
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    $pending = New-Object System.Collections.Generic.Queue[string]
    foreach ($repo in $Repositories) {
        if ($repo -in $completedRepos) {
            Write-Log "Skipping already completed repo: $repo"
            continue
        }
        $pending.Enqueue($repo)
    }

    if ($pending.Count -eq 0) {
        return @{ Status = "COMPLETED"; ConversationId = $null; TranscriptLineCounts = @{}; CompletedRepos = $completedRepos; RetryAfter = $null; Error = $null }
    }

    Write-Log "Running claude stage '$Stage' on $($pending.Count) repo(s) (max_parallel=$concurrency, per_repo_timeout=${effectiveTimeout}m)."
    if (-not (Test-Path $LogsDir)) { New-Item -ItemType Directory -Path $LogsDir | Out-Null }

    $active = New-Object System.Collections.Generic.List[hashtable]
    $stopLaunching = $false
    $firstFailure = $null

    while (($pending.Count -gt 0 -and -not $stopLaunching) -or $active.Count -gt 0) {
        while (-not $stopLaunching -and $active.Count -lt $concurrency -and $pending.Count -gt 0) {
            $repo = $pending.Dequeue()
            $testerStatus = if ($Stage -eq "tester") { Get-TesterAssignedStatusText -Repositories @($repo) } else { "" }
            $testerExistingIssues = if ($Stage -eq "tester") { Get-TesterExistingIssuesText -Repositories @($repo) } else { "" }
            $prompt = Get-StagePrompt -Stage $Stage -PromptPath $PromptPath -Repositories @($repo) -MaxParallelSubagents 1 -TesterAssignedStatus $testerStatus -TesterExistingIssues $testerExistingIssues -ClaudeStageSummary $ClaudeStageSummary

            $safeName = (Split-Path $repo -Leaf) -replace '[^a-zA-Z0-9._-]', '_'
            $logPath = Join-Path $LogsDir ("{0}-{1}-{2}.log" -f $State.date, $Stage, $safeName)

            $claudeWorkDir = $repo
            if ($Stage -eq "tester") {
                Remove-StaleAgentWorktree -RepoPath $repo
                $wtPath = Join-Path $repo ".agent-worktree"
                Push-Location $repo
                try {
                    $prevEap = $ErrorActionPreference
                    $ErrorActionPreference = "Continue"
                    try {
                        $wtOut = & git worktree add --detach ".agent-worktree" HEAD 2>&1
                        $exitCode = $LASTEXITCODE
                    } finally {
                        $ErrorActionPreference = $prevEap
                    }
                    if ($exitCode -eq 0 -and (Test-Path $wtPath -PathType Container)) {
                        $claudeWorkDir = $wtPath
                        Write-Log "Created isolated worktree for tester: $wtPath"
                    } else {
                        $wtOutStr = ($wtOut | Out-String).Trim()
                        if ($wtOutStr -match '(?i)fatal:') {
                            Write-Log "git worktree add failed (fatal): $wtOutStr; running in repo root." "WARN"
                        } else {
                            Write-Log "Could not create tester worktree (exit=$exitCode): $wtOutStr; running in repo root." "WARN"
                        }
                    }
                } finally {
                    Pop-Location
                }
            }

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $claudeExe
            $psi.Arguments = (@("-p", "--model", "auto:claude", "--output-format", "text", "--no-session-persistence", "--permission-mode", "dontAsk", "--strict-mcp-config", "--disable-slash-commands", "--no-chrome", "--tools", $tools, "--allowedTools", $tools) | ForEach-Object { Format-WinArg $_ }) -join " "
            $psi.WorkingDirectory = $claudeWorkDir
            $psi.UseShellExecute = $false
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
            $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

            Write-Log "Running claude stage '$Stage' on '$repo' (log: $logPath)..."
            $proc = [System.Diagnostics.Process]::Start($psi)
            $promptBytes = $utf8NoBom.GetBytes($prompt)
            $proc.StandardInput.BaseStream.Write($promptBytes, 0, $promptBytes.Length)
            $proc.StandardInput.BaseStream.Flush()
            $proc.StandardInput.BaseStream.Close()

            $active.Add(@{
                Repo       = $repo
                Proc       = $proc
                StdoutTask = $proc.StandardOutput.ReadToEndAsync()
                StderrTask = $proc.StandardError.ReadToEndAsync()
                LogPath    = $logPath
                StartedAt  = [DateTimeOffset]::Now
            })
        }

        if ($active.Count -eq 0) { break }
        Start-Sleep -Seconds 2

        for ($i = $active.Count - 1; $i -ge 0; $i--) {
            $job = $active[$i]
            $elapsedMinutes = ([DateTimeOffset]::Now - $job.StartedAt).TotalMinutes
            $timedOut = (-not $job.Proc.HasExited) -and ($elapsedMinutes -ge $effectiveTimeout)

            if (-not $job.Proc.HasExited -and -not $timedOut) {
                continue
            }

            $active.RemoveAt($i)
            $repo = $job.Repo

            if ($timedOut) {
                & taskkill /T /F /PID $job.Proc.Id 2>&1 | Out-Null
                $timeoutLine = "--- Timestamp: $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) | Stage: $Stage | Repo: $repo | TIMEOUT after $effectiveTimeout min ---"
                Add-Content -Path $job.LogPath -Value $timeoutLine -Encoding UTF8
                Write-Log "Claude stage '$Stage' timed out on '$repo' after $effectiveTimeout min." "ERROR"
                $wtError = $null
                if ($Stage -eq "developer") {
                    $wtIssues = Get-AgentWorktreeIssues -RepoPath $repo
                    if ($wtIssues) {
                        Write-Log "WARN: Worktree issues remain in $($wtIssues.Path) after timeout; preserving worktree. $($wtIssues.Summary)" "WARN"
                        $wtError = " Leftover/uncommitted state preserved in $($wtIssues.Path)."
                    } else {
                        Remove-StaleAgentWorktree -RepoPath $repo
                    }
                } elseif ($Stage -eq "tester") {
                    Remove-StaleAgentWorktree -RepoPath $repo
                }
                $stopLaunching = $true
                if (-not $firstFailure) {
                    $firstFailure = @{ Status = "FAILED"; RetryAfter = $null; Error = "Stage '$Stage' timed out after $effectiveTimeout minutes on '$repo'.$wtError" }
                }
                continue
            }

            $stdout = $job.StdoutTask.GetAwaiter().GetResult()
            $stderr = $job.StderrTask.GetAwaiter().GetResult()
            $combined = "--- Timestamp: $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) | Stage: $Stage | Repo: $repo | Exit: $($job.Proc.ExitCode) ---`n$stdout`n$stderr"
            Add-Content -Path $job.LogPath -Value $combined -Encoding UTF8
            Write-Log "Claude stage '$Stage' finished '$repo' (exit=$($job.Proc.ExitCode))."

            $checkWorktreeRepos = if ($Stage -in @('developer','tester')) { @($repo) } else { @() }
            $cleanupWorktreeRepos = if ($Stage -in @('developer','tester')) { @($repo) } else { @() }
            $quotaCheckText = if ($job.Proc.ExitCode -ne 0) { "$stderr`n$stdout" } else { '' }
            $postRunErrors = if ($job.Proc.ExitCode -ne 0) {
                $tail = $combined.Substring([Math]::Max(0, $combined.Length - 1000))
                @("Agent exited with non-zero exit code $($job.Proc.ExitCode). Recent output:`n$tail")
            } else { @() }
            $remediateScriptBlock = {
                param($prompt)
                $remTimeout = [Math]::Min(15, $effectiveTimeout)
                return Invoke-ClaudeErrorRemediation -RepoPath $repo -ClaudeExe $claudeExe -Tools $tools -LogPath $job.LogPath -Stage $Stage -Prompt $prompt -TimeoutMinutes $remTimeout -TargetDescription "repository '$repo'"
            }

            $postResult = Invoke-PostRunCheckAndRemediate `
                -Stage $Stage `
                -TargetDescription "repository '$repo'" `
                -CheckWorktreeRepos $checkWorktreeRepos `
                -CleanupWorktreeRepos $cleanupWorktreeRepos `
                -QuotaCheckText $quotaCheckText `
                -PostRunErrors $postRunErrors `
                -DefaultHourlyWaitMinutes $DefaultHourlyWaitMinutes `
                -Remediate $remediateScriptBlock

            if ($postResult.Status -eq 'QUOTA_WAIT') {
                $stopLaunching = $true
                if (-not $firstFailure) {
                    $firstFailure = @{ Status = "QUOTA_WAIT"; RetryAfter = $postResult.RetryAfter; Error = $postResult.Error }
                }
                continue
            }
            if ($postResult.Status -eq 'FAILED') {
                $stopLaunching = $true
                if (-not $firstFailure) {
                    $firstFailure = @{ Status = "FAILED"; RetryAfter = $null; Error = $postResult.Error }
                }
                continue
            }

            [string[]]$completedRepos = @($completedRepos) + @($repo)
            Set-StageState -State $State -Stage $Stage -Status "started" -CompletedRepos $completedRepos
            Save-DailyState -State $State
        }
    }

    if ($firstFailure) {
        return @{ Status = $firstFailure.Status; ConversationId = $null; TranscriptLineCounts = @{}; CompletedRepos = $completedRepos; RetryAfter = $firstFailure.RetryAfter; Error = $firstFailure.Error }
    }

    return @{ Status = "COMPLETED"; ConversationId = $null; TranscriptLineCounts = @{}; CompletedRepos = $completedRepos; RetryAfter = $null; Error = $null }
}

function Invoke-Stage {
    param(
        [string]$Stage,
        [string]$PromptPath,
        [string]$Model,
        [string[]]$Repositories,
        [int]$PollIntervalSeconds,
        [int]$StageTimeoutMinutes,
        [int]$DefaultHourlyWaitMinutes,
        [int]$MaxParallelSubagents = 2,
        [string]$TesterAssignedStatus = "",
        [string]$TesterExistingIssues = "",
        [hashtable]$StageState = $null,
        [hashtable]$State = $null,
        [switch]$StartFresh,
        [string]$ClaudeStageSummary = ""
    )

    $prompt = Get-StagePrompt -Stage $Stage -PromptPath $PromptPath -Repositories $Repositories -MaxParallelSubagents $MaxParallelSubagents -TesterAssignedStatus $TesterAssignedStatus -TesterExistingIssues $TesterExistingIssues -ClaudeStageSummary $ClaudeStageSummary
    $title = "Daily Pipeline - $($Stage.ToUpper())"

    $convId = $null
    $startLineCounts = @{}
    if (-not $StartFresh -and $StageState -and -not [string]::IsNullOrWhiteSpace($StageState.conversation_id)) {
        $convId = [string]$StageState.conversation_id
        if ($StageState.transcript_line_counts) {
            $startLineCounts = $StageState.transcript_line_counts
        }
    }

    if ($convId) {
        $existingStatus = Get-ConversationStatus -ConversationId $convId
        $isStillRunning = $false
        if (-not $existingStatus.Error) {
            if ($existingStatus.RunState -eq "RUN_STATE_RUNNING" -or $existingStatus.RunState -eq "RUN_STATE_CANCELLING") {
                $isStillRunning = $true
            } elseif ($existingStatus.RunState -eq "RUN_STATE_IDLE") {
                $childCheck = Get-ChildConversationsStatus -ConversationId $convId
                if (-not $childCheck.Error -and $childCheck.RunningCount -gt 0) {
                    $isStillRunning = $true
                }
            }
        }

        if ($isStillRunning) {
            Write-Log "Stage '$Stage' conversation $convId is still running; attaching to monitor."
            if ($State) {
                Set-StageState -State $State -Stage $Stage -Status "started" -ConversationId $convId -TranscriptLineCounts $startLineCounts -CompletedRepos $StageState.completed_repos
                Save-DailyState -State $State
            }
        } else {
            $resumeReason = if ($StageState.status -eq "quota_wait") {
                "Your previous run paused because of a quota limit and its reset time has passed."
            } elseif ($StageState.status -eq "started") {
                "Your previous run was interrupted before completion."
            } else {
                "Your previous run did not finish cleanly."
            }
            $resumeMsg = "$resumeReason Please continue your work from where you stopped and complete any remaining repositories or steps."
            Write-Log "Resuming stage '$Stage' in existing conversation $convId (previous status=$($StageState.status))..."
            $resumeRes = Invoke-AgentApi @("send-message", "--title=Resume stage $Stage", $convId, $resumeMsg)
            if ($resumeRes.ExitCode -ne 0) {
                $qResume = Get-QuotaStatus -Text $resumeRes.Output
                if ($qResume.Hit) {
                    $retryAfter = Get-QuotaRetryAfter -Quota $qResume -DefaultHourlyWaitMinutes $DefaultHourlyWaitMinutes
                    $resetDetail = if ($retryAfter) { "Will retry after $retryAfter." } else { "No reset time was reported; waiting for a manual resume." }
                    Write-Log "$($qResume.Type.ToUpperInvariant()) quota hit resuming '$Stage' ($($qResume.RawMatch)). $resetDetail" "WARN"
                    return @{ Status = "QUOTA_WAIT"; ConversationId = $convId; TranscriptLineCounts = $startLineCounts; RetryAfter = $retryAfter; Error = $qResume.RawMatch; CompletedRepos = @($StageState.completed_repos) }
                }
                Write-Log "Failed to resume conversation $convId (exit=$($resumeRes.ExitCode)): $($resumeRes.Output). Starting fresh conversation." "WARN"
                $convId = $null
                $startLineCounts = @{}
            } elseif ($State) {
                Set-StageState -State $State -Stage $Stage -Status "started" -ConversationId $convId -TranscriptLineCounts $startLineCounts -CompletedRepos $StageState.completed_repos
                Save-DailyState -State $State
            }
        }
    }

    if (-not $convId) {
        Write-Log "Starting stage '$Stage' (from '$PromptPath') using model '$Model'..."
        $startRes = Invoke-AgentApi @("new-conversation", "--model=$Model", "--title=$title", "--", $prompt)
        $rawOut = $startRes.Output
        $exitCode = $startRes.ExitCode
        $convId = Extract-ConversationId -Output $rawOut

        if ($exitCode -ne 0 -or -not $convId) {
            $q = Get-QuotaStatus -Text $rawOut
            if ($q.Hit) {
                $retryAfter = Get-QuotaRetryAfter -Quota $q -DefaultHourlyWaitMinutes $DefaultHourlyWaitMinutes
                $resetDetail = if ($retryAfter) { "Will retry after $retryAfter." } else { "No reset time was reported; waiting for a manual resume." }
                Write-Log "$($q.Type.ToUpperInvariant()) quota hit starting '$Stage' ($($q.RawMatch)). $resetDetail" "WARN"
                return @{ Status = "QUOTA_WAIT"; ConversationId = $null; TranscriptLineCounts = @{}; RetryAfter = $retryAfter; Error = $q.RawMatch; CompletedRepos = @() }
            }
            Write-Log "Failed to start stage '$Stage' (exit=$exitCode): $rawOut" "ERROR"
            return @{ Status = "FAILED"; ConversationId = $null; TranscriptLineCounts = @{}; RetryAfter = $null; Error = $rawOut; CompletedRepos = @() }
        }
        Write-Log "Stage '$Stage' started conversation: $convId"
        if ($State) {
            Set-StageState -State $State -Stage $Stage -Status "started" -ConversationId $convId -TranscriptLineCounts $startLineCounts -CompletedRepos @()
            Save-DailyState -State $State
        }
    }

    $pollResult = Wait-ConversationCompletion -ConversationId $convId -Stage $Stage -PollIntervalSeconds $PollIntervalSeconds -TimeoutMinutes $StageTimeoutMinutes
    $terminalState = $pollResult.TerminalState
    $metaErrorText = $pollResult.ErrorText

    $transcript = Get-ConversationTranscriptText -ConversationId $convId -StartLineCounts $startLineCounts
    $combined = (@($metaErrorText, $transcript) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join "`n"
    $latestLineCounts = Get-TranscriptLineCounts -ConversationId $convId

    $checkWorktreeRepos = if ($Stage -in @('developer','tester')) { $Repositories } else { @() }
    $cleanupWorktreeRepos = if ($Stage -in @('developer','tester')) { $Repositories } else { @() }
    $quotaCheckText = $combined
    $postRunErrors = if ($terminalState -ne 'RUN_STATE_IDLE') {
        $errMsg = if ($metaErrorText) { $metaErrorText } else { "Ended in non-idle state '$terminalState'" }
        @($errMsg)
    } else { @() }
    $remediateScriptBlock = {
        param($prompt)
        $sendRes = Invoke-AgentApi @("send-message", "--title=Remediation for $Stage", $convId, $prompt)
        if ($sendRes.ExitCode -ne 0) {
            return @{ Success = $false; TimedOut = $false; Output = $sendRes.Output; Error = "Failed to send remediation message (exit=$($sendRes.ExitCode)): $($sendRes.Output)"; TranscriptLineCounts = $latestLineCounts }
        }
        $remTimeout = [Math]::Min(15, $StageTimeoutMinutes)
        $remPoll = Wait-ConversationCompletion -ConversationId $convId -Stage $Stage -PollIntervalSeconds $PollIntervalSeconds -TimeoutMinutes $remTimeout
        $remLineCounts = Get-TranscriptLineCounts -ConversationId $convId
        $remTranscript = Get-ConversationTranscriptText -ConversationId $convId -StartLineCounts $latestLineCounts
        $remCombined = (@($remPoll.ErrorText, $remTranscript) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join "`n"
        $err = $null
        if ($remPoll.TerminalState -ne 'RUN_STATE_IDLE') {
            $err = if ($remPoll.ErrorText) { $remPoll.ErrorText } else { "Ended in non-idle state '$($remPoll.TerminalState)'" }
        }
        return @{
            Success = ($remPoll.TerminalState -eq 'RUN_STATE_IDLE')
            TimedOut = ($remPoll.TerminalState -eq 'TIMEOUT')
            Output = $remCombined
            Error = $err
            TranscriptLineCounts = $remLineCounts
        }
    }

    $postResult = Invoke-PostRunCheckAndRemediate `
        -Stage $Stage `
        -TargetDescription "stage '$Stage' across $($Repositories.Count) repository(ies)" `
        -CheckWorktreeRepos $checkWorktreeRepos `
        -CleanupWorktreeRepos $cleanupWorktreeRepos `
        -QuotaCheckText $quotaCheckText `
        -PostRunErrors $postRunErrors `
        -DefaultHourlyWaitMinutes $DefaultHourlyWaitMinutes `
        -Remediate $remediateScriptBlock

    # Update transcript line counts from remediation result if present
    if ($postResult.RemediationResult -and $postResult.RemediationResult.TranscriptLineCounts) {
        $latestLineCounts = $postResult.RemediationResult.TranscriptLineCounts
    }

    if ($postResult.Status -eq 'QUOTA_WAIT') {
        $resetDetail = if ($postResult.RetryAfter) { "Will resume after $($postResult.RetryAfter)." } else { "No reset time was reported; waiting for a manual resume." }
        Write-Log "$($postResult.Error) quota hit during '$Stage' ($convId). Saving progress. $resetDetail" "WARN"
        return @{ Status = "QUOTA_WAIT"; ConversationId = $convId; TranscriptLineCounts = $latestLineCounts; RetryAfter = $postResult.RetryAfter; Error = $postResult.Error; CompletedRepos = @($StageState.completed_repos) }
    }

    if ($postResult.Status -eq 'FAILED') {
        Write-Log "Stage '$Stage' ($convId) post-run check failed." "ERROR"
        return @{ Status = "FAILED"; ConversationId = $convId; TranscriptLineCounts = $latestLineCounts; RetryAfter = $null; Error = $postResult.Error; CompletedRepos = @($StageState.completed_repos) }
    }

    Write-Log "Stage '$Stage' ($convId) completed successfully."
    return @{ Status = "COMPLETED"; ConversationId = $convId; TranscriptLineCounts = $latestLineCounts; RetryAfter = $null; Error = $null; CompletedRepos = @($StageState.completed_repos) }
}

function Test-PipelinePrerequisites {
    param(
        [object]$Config,
        [string[]]$ConfiguredStages
    )

    $errors = @()
    if (-not $Config.repositories -or @($Config.repositories).Count -eq 0) { $errors += "config.repositories must contain at least one repository." }
    if (-not $Config.poll_interval_seconds -or [int]$Config.poll_interval_seconds -le 0) { $errors += "config.poll_interval_seconds must be positive." }
    if (-not $Config.stage_timeout_minutes -or [int]$Config.stage_timeout_minutes -le 0) { $errors += "config.stage_timeout_minutes must be positive." }
    if ($Config.PSObject.Properties["per_repo_timeout_minutes"] -and [int]$Config.per_repo_timeout_minutes -le 0) { $errors += "config.per_repo_timeout_minutes must be positive." }
    if (-not $Config.default_hourly_wait_minutes -or [int]$Config.default_hourly_wait_minutes -le 0) { $errors += "config.default_hourly_wait_minutes must be positive." }
    if (-not $Config.max_parallel_subagents -or [int]$Config.max_parallel_subagents -le 0) { $errors += "config.max_parallel_subagents must be positive." }

    foreach ($stage in $ConfiguredStages) {
        $promptPath = [string]$Config.stage_prompts.$stage
        if ([string]::IsNullOrWhiteSpace($promptPath)) {
            $errors += "No prompt path is configured for stage '$stage'."
            continue
        }
        $resolvedPromptPath = if ([System.IO.Path]::IsPathRooted($promptPath)) { $promptPath } else { Join-Path $PSScriptRoot $promptPath }
        if (-not (Test-Path $resolvedPromptPath -PathType Leaf)) { $errors += "Prompt file for stage '$stage' was not found: $resolvedPromptPath" }

        # Check runners
        $runner = Get-StageRunner -Config $Config -Stage $stage
        if ($runner -eq "claude") {
            try { Resolve-ClaudeExePath | Out-Null } catch { $errors += "Stage '$stage' uses 'claude' runner but claude CLI is not found." }
        }
        elseif ($runner -ne "gemini") { $errors += "Stage '$stage' has unknown runner '$runner'." }
    }

    # Check model requirement
    $usesGemini = @($ConfiguredStages | Where-Object { (Get-StageRunner -Config $Config -Stage $_) -eq "gemini" }).Count -gt 0
    if ($usesGemini -and [string]::IsNullOrWhiteSpace([string]$Config.model)) { $errors += "config.model is required for Gemini-based stages." }

    try {
        $agentApi = Resolve-AgentApiTarget
        if (-not (Test-Path $agentApi.ExePath -PathType Leaf)) { $errors += "agentapi executable was not found: $($agentApi.ExePath)" }
    } catch {
        $errors += "agentapi is unavailable: $($_.Exception.Message)"
    }

    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
        $errors += "GitHub CLI (gh) is unavailable."
    } else {
        $authOutput = & gh auth status 2>&1
        if ($LASTEXITCODE -ne 0) { $errors += "GitHub CLI is not authenticated: $authOutput" }
    }

    $requiredLabels = @("moved to lead agent", "moved to developer agent", "moved to tester agent", "moved to human", "priority:critical", "priority:high", "priority:medium", "priority:low")
    foreach ($repo in @($Config.repositories)) {
        if (-not (Test-Path $repo -PathType Container)) {
            $errors += "Repository path was not found: $repo"
            continue
        }
        Push-Location $repo
        try {
            $labelJson = & gh label list --limit 100 --json name 2>&1
            if ($LASTEXITCODE -ne 0) {
                $errors += "Could not list labels for '$repo': $labelJson"
                continue
            }
            $labels = ConvertFrom-GhJsonArray $labelJson
            $labelNames = @($labels | ForEach-Object { [string]$_.name })
            $missingLabels = @($requiredLabels | Where-Object { $_ -notin $labelNames })
            if ($missingLabels.Count -gt 0) { $errors += "Repository '$repo' is missing labels: $($missingLabels -join ', ')" }
        } catch {
            $errors += "Could not validate labels for '$repo': $($_.Exception.Message)"
        } finally {
            Pop-Location
        }
    }

    if ($errors.Count -gt 0) {
        throw "Pipeline prerequisite validation failed:`n - $($errors -join "`n - ")"
    }
}

function Get-PreflightFingerprint {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Invoke-FreshRunPreflight {
    param(
        [object]$Config,
        [string[]]$ConfiguredStages,
        [hashtable]$State,
        [string]$Fingerprint
    )

    Test-PipelinePrerequisites -Config $Config -ConfiguredStages $ConfiguredStages
    $State.preflight.fingerprint = $Fingerprint
    $State.preflight.completed_at = [DateTimeOffset]::Now.ToString("o")
    Save-DailyState -State $State
}

function Test-ShouldSkipScheduledTick {
    param(
        [hashtable]$State,
        [string[]]$Stages,
        [switch]$Force
    )

    if ($Force) { return $false }
    foreach ($stage in $Stages) {
        if (-not $State.stages.ContainsKey($stage) -or $State.stages[$stage].status -in @("completed", "skipped")) { continue }
        return $false
    }
    return $true
}

function Enter-PipelineLock {
    if (Test-Path $LockFile) {
        $existingPid = 0
        try {
            $rawPid = (Get-Content -Path $LockFile -Raw -ErrorAction Stop).Trim()
            [void][int]::TryParse($rawPid, [ref]$existingPid)
        } catch {}
        if ($existingPid -gt 0 -and (Get-Process -Id $existingPid -ErrorAction SilentlyContinue)) {
            return $null
        }
        try {
            Remove-Item -Path $LockFile -Force -ErrorAction Stop
        } catch {
            return $null
        }
    }

    try {
        $handle = [System.IO.File]::Open($LockFile, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $bytes = [System.Text.Encoding]::UTF8.GetBytes("$PID")
        $handle.Write($bytes, 0, $bytes.Length)
        $handle.Flush()
        return $handle
    } catch [System.IO.IOException] {
        return $null
    }
}

function Exit-PipelineLock {
    param([System.IO.FileStream]$Handle)
    if ($Handle) { $Handle.Dispose() }
    Remove-Item -Path $LockFile -Force -ErrorAction SilentlyContinue
}

# --- Main ---
if (-not (Test-Path $ConfigPath)) {
    throw "Config file not found: $ConfigPath"
}

$cairoNow = try {
    [System.TimeZoneInfo]::ConvertTimeBySystemTimeZoneId([DateTimeOffset]::UtcNow, "Egypt Standard Time")
} catch {
    [DateTimeOffset]::Now
}
$todayStr = $cairoNow.ToString("yyyy-MM-dd")
$todayDow = $cairoNow.DayOfWeek.ToString()

$config = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
if ($config.PSObject.Properties["weekly_schedule"] -and $config.weekly_schedule) {
    $dayProp = $config.weekly_schedule.PSObject.Properties[$todayDow]
    $scheduledRepos = if ($dayProp) { @($dayProp.Value) } else { @() }
    if ($scheduledRepos.Count -eq 0) {
        Write-Log "No repositories scheduled for $todayDow. Skipping run."
        exit 0
    }
    $config.repositories = $scheduledRepos
}
$configuredStages = @($config.stages)
$stages = if ($StageFilter) { @($StageFilter) } else { $configuredStages }
$state = Get-DailyState -TodayStr $todayStr -ConfiguredStages $configuredStages

if (-not $Force -and [string]::IsNullOrWhiteSpace($StageFilter)) {
    $incompleteStages = @($configuredStages | Where-Object { $state.stages[$_].status -notin @("completed", "skipped") })
    if ($incompleteStages.Count -eq 0) {
        exit 0
    }
}

if (Test-ShouldSkipScheduledTick -State $state -Stages $stages -Force:$Force) {
    exit 0
}

$preflightFingerprint = Get-PreflightFingerprint -Path $ConfigPath
$runPath = if ($Force -or $state.preflight.fingerprint -ne $preflightFingerprint) { "fresh" } else { "continue" }

$lockHandle = Enter-PipelineLock
if (-not $lockHandle) { exit 0 }

try {
    Invoke-LogRotation
    if ($runPath -eq "fresh") {
        Write-Log "Fresh run: validating tools, authentication, repository paths, and labels."
        try {
            Invoke-FreshRunPreflight -Config $config -ConfiguredStages $configuredStages -State $state -Fingerprint $preflightFingerprint
        } catch {
            Save-PipelineStatus -Date $todayStr -State "preflight_failed" -Error $_.Exception.Message
            throw
        }
    } else {
        Write-Log "Continuation run: reusing preflight from $($state.preflight.completed_at)."
    }
    $maxParallel = if ($config.max_parallel_subagents) { [int]$config.max_parallel_subagents } else { 2 }
    Write-Log "=== Daily Pipeline Orchestrator started (model=$($config.model), repos=$($config.repositories.Count), max_parallel=$maxParallel, stages=$($stages -join ' -> '), runners=$($config.stage_runners | ConvertTo-Json -Compress)) ==="

    foreach ($stage in $stages) {
        if (-not $state.stages.ContainsKey($stage)) {
            $state.stages[$stage] = New-StageState
        }
        $stageState = $state.stages[$stage]

        if (-not $Force -and $stageState.status -in @("completed", "skipped")) {
            Write-Log "Skipping stage '$stage': already $($stageState.status) today ($todayStr)."
            continue
        }

        $runner = Get-StageRunner -Config $config -Stage $stage
        Write-Log "Starting stage '$stage' using runner '$runner'..."

        # Retry quota_wait stages on every scheduled run so manual account switches take effect on the next hourly tick.
        $promptPath = $config.stage_prompts.$stage
        if (-not $promptPath) {
            throw "No prompt path found in config.json for stage '$stage'"
        }

        $stageRepos = @($config.repositories)
        $testerAssignedStatus = ""
        $testerExistingIssues = ""
        if ($stage -eq "tester" -and $runner -eq "gemini") {
            $testerAssignedStatus = Get-TesterAssignedStatusText -Repositories $stageRepos
            $testerExistingIssues = Get-TesterExistingIssuesText -Repositories $stageRepos
        }
        elseif ($stage -eq "developer" -or $stage -eq "lead") {
            $hasExistingConv = ($runner -eq "gemini") -and (-not $Force) -and (-not [string]::IsNullOrWhiteSpace($stageState.conversation_id))
            $hasCompletedRepos = ($runner -eq "claude") -and (-not $Force) -and (@($stageState.completed_repos).Count -gt 0)
            $stageRepos = @(Get-ActiveReposForStage -Stage $stage -Repositories $config.repositories)
            if ($stageRepos.Count -eq 0) {
                if (-not $hasExistingConv -and -not $hasCompletedRepos) {
                    Write-Log "Skipping stage '$stage': no eligible open issues or PRs across any repository."
                    Set-StageState -State $state -Stage $stage -Status "skipped"
                    Save-DailyState -State $state
                    continue
                }
                if ($hasExistingConv) {
                    Write-Log "Stage '$stage' has 0 active repos now, but has existing conversation $($stageState.conversation_id) (status=$($stageState.status)); checking/resuming."
                    $stageRepos = @($config.repositories)
                } else {
                    Write-Log "Stage '$stage' has 0 remaining active repos after completing $(@($stageState.completed_repos).Count) repo(s); marking completed."
                    Set-StageState -State $state -Stage $stage -Status "completed" -CompletedRepos @($stageState.completed_repos)
                    Save-DailyState -State $state
                    continue
                }
            } else {
                Write-Log "Stage '$stage' will run on $($stageRepos.Count)/$($config.repositories.Count) repository(ies)."
            }
        }

        Save-PipelineStatus -Date $todayStr -State "running" -Stage $stage

        if ($runner -eq "gemini" -and $stage -eq "lead") {
            $claudeSummary = Get-ClaudeStageSummaryText -TodayStr $todayStr -State $state -ConfiguredStages $configuredStages -Config $config
        } else {
            $claudeSummary = ""
        }

        $repoTimeout = if ($config.PSObject.Properties["per_repo_timeout_minutes"] -and $config.per_repo_timeout_minutes) { [int]$config.per_repo_timeout_minutes } else { [int]$config.stage_timeout_minutes }
        $result = if ($runner -eq "claude") {
            Invoke-ClaudeStage `
                -Stage $stage `
                -PromptPath $promptPath `
                -Repositories $stageRepos `
                -StageTimeoutMinutes ([int]$config.stage_timeout_minutes) `
                -RepoTimeoutMinutes $repoTimeout `
                -MaxParallel $maxParallel `
                -DefaultHourlyWaitMinutes ([int]$config.default_hourly_wait_minutes) `
                -StageState $stageState `
                -State $state `
                -StartFresh:$Force `
                -ClaudeStageSummary $claudeSummary
        } else {
            Invoke-Stage `
                -Stage $stage `
                -PromptPath $promptPath `
                -Model $config.model `
                -Repositories $stageRepos `
                -PollIntervalSeconds ([int]$config.poll_interval_seconds) `
                -StageTimeoutMinutes ([int]$config.stage_timeout_minutes) `
                -DefaultHourlyWaitMinutes ([int]$config.default_hourly_wait_minutes) `
                -MaxParallelSubagents $maxParallel `
                -TesterAssignedStatus $testerAssignedStatus `
                -TesterExistingIssues $testerExistingIssues `
                -StageState $stageState `
                -State $state `
                -StartFresh:$Force `
                -ClaudeStageSummary $claudeSummary
        }

        if ($result.Status -eq "QUOTA_WAIT") {
            Set-StageState -State $state -Stage $stage -Status "quota_wait" -ConversationId $result.ConversationId -TranscriptLineCounts $result.TranscriptLineCounts -CompletedRepos $result.CompletedRepos
            $state.quota.retry_after = $result.RetryAfter
            Save-DailyState -State $state
            Save-PipelineStatus -Date $todayStr -State "quota_wait" -Stage $stage -RetryAfter $result.RetryAfter -Error $result.Error
            Write-Log "Pipeline paused at stage '$stage' (quota_wait). It will retry on the next scheduled run." "WARN"
            exit 0
        }

        if ($result.Status -ne "COMPLETED") {
            Set-StageState -State $state -Stage $stage -Status "failed" -ConversationId $result.ConversationId -TranscriptLineCounts $result.TranscriptLineCounts -CompletedRepos $result.CompletedRepos
            Save-DailyState -State $state
            Save-PipelineStatus -Date $todayStr -State "failed" -Stage $stage -Error $result.Error
            Write-Log "Pipeline stopped at stage '$stage' with status '$($result.Status)'. Next hourly check will resume/retry." "ERROR"
            exit 1
        }

        Set-StageState -State $state -Stage $stage -Status "completed" -ConversationId $result.ConversationId -TranscriptLineCounts $result.TranscriptLineCounts -CompletedRepos $result.CompletedRepos
        $state.quota.retry_after = $null
        Save-DailyState -State $state
    }

    Write-Log "=== Daily Pipeline Orchestrator finished all stages ==="
    Save-PipelineStatus -Date $todayStr -State "completed"
    exit 0
} finally {
    Exit-PipelineLock -Handle $lockHandle
}
