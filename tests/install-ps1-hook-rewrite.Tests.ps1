# Pester 5 regression test for install.ps1 hook re-registration
# Run: Invoke-Pester -Path tests/install-ps1-hook-rewrite.Tests.ps1
#
# Verifies that when install.ps1 preserves a sibling third-party hook entry
# during update, it does not turn a missing `matcher` property into a literal
# JSON `null`. Claude Code's settings validator rejects null matchers with
# "matcher: Expected string, but received null".

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:InstallPs1 = Join-Path $script:RepoRoot "install.ps1"
}

Describe "install.ps1 hook re-registration" {

    It "extracts the matcher-coalesce pattern unchanged in install.ps1" {
        # Guard against accidental removal of the fix. The coalesce is the
        # whole point of this test file, so make sure the source still has it.
        $content = Get-Content $script:InstallPs1 -Raw
        $content | Should -Match 'if \(\$null -eq \$entry\.matcher\) \{ "" \} else \{ \$entry\.matcher \}'
    }

    It "coalesces missing matcher to empty string when preserving sibling hooks" {
        # Mirror the install.ps1 production code path: read settings.json with
        # ConvertFrom-Json (yields PSCustomObject), iterate existing entries,
        # rebuild them with matcher coalesced to "" when absent.

        # Synthetic settings.json with a third-party hook (e.g. omni's broken
        # async-hook output) that has no matcher property at all.
        $settingsJson = @'
{
  "hooks": {
    "PostToolUseFailure": [
      {
        "hooks": [
          { "type": "command", "command": "third-party.exe --hook", "async": true }
        ]
      }
    ]
  }
}
'@
        $settings = $settingsJson | ConvertFrom-Json

        # Same logic as install.ps1: filter peon hooks (none here), rebuild
        # surviving entries with the coalesce.
        $rebuilt = @($settings.hooks.PostToolUseFailure | ForEach-Object {
            $entry = $_
            $keptHooks = @($entry.hooks | Where-Object {
                $hookLine = (@($_.command) + @($_.args)) -join " "
                -not ($hookLine -match "peon\.(ps1|sh)" -or $hookLine -match "notify\.sh")
            })
            if ($keptHooks.Count -gt 0) {
                $matcherValue = if ($null -eq $entry.matcher) { "" } else { $entry.matcher }
                [PSCustomObject]@{
                    matcher = $matcherValue
                    hooks   = $keptHooks
                }
            }
        } | Where-Object { $_ -ne $null })

        $output = $rebuilt | ConvertTo-Json -Depth 10
        $output | Should -Not -Match '"matcher":\s*null'
        $output | Should -Match '"matcher":\s*""'
        # Sibling hook command preserved
        $output | Should -Match 'third-party\.exe --hook'
    }

    It "preserves a non-empty matcher value (e.g. 'Bash')" {
        $settingsJson = @'
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          { "type": "command", "command": "third-party.exe --pre-hook" }
        ]
      }
    ]
  }
}
'@
        $settings = $settingsJson | ConvertFrom-Json

        $rebuilt = @($settings.hooks.PreToolUse | ForEach-Object {
            $entry = $_
            $keptHooks = @($entry.hooks | Where-Object {
                $hookLine = (@($_.command) + @($_.args)) -join " "
                -not ($hookLine -match "peon\.(ps1|sh)" -or $hookLine -match "notify\.sh")
            })
            if ($keptHooks.Count -gt 0) {
                $matcherValue = if ($null -eq $entry.matcher) { "" } else { $entry.matcher }
                [PSCustomObject]@{
                    matcher = $matcherValue
                    hooks   = $keptHooks
                }
            }
        } | Where-Object { $_ -ne $null })

        $output = $rebuilt | ConvertTo-Json -Depth 10
        $output | Should -Match '"matcher":\s*"Bash"'
    }
}

Describe "peon hooks in settings.json" {
    # Runs the shipped code under Windows PowerShell 5.1, which reads files without a BOM as ANSI.
    BeforeEach {
        $script:Home5 = Join-Path ([System.IO.Path]::GetTempPath()) "peon-hooks-$([guid]::NewGuid().ToString('N'))"
        $script:PeonDir = Join-Path $script:Home5 ".claude\hooks\peon-ping"
        New-Item -ItemType Directory -Path $script:PeonDir -Force | Out-Null
        $script:Settings = Join-Path $script:Home5 ".claude\settings.json"
        $peon = (Join-Path $script:PeonDir "peon.ps1").Replace('\', '\\')
        $umlaut = [char]0xFC
        $json = @"
{ "note": "gr$($umlaut)ezi", "hooks": {
  "Stop": [ { "matcher": "", "hooks": [
    { "type": "command", "command": "powershell -NoProfile -File \"$peon\"" },
    { "type": "command", "command": "powershell.exe", "args": ["-File", "$peon"], "async": true },
    { "type": "command", "command": "node", "args": ["other.js"] } ] } ],
  "PreCompact": [ { "matcher": "", "hooks": [ { "type": "command", "command": "third-party.exe" } ] } ] } }
"@
        [System.IO.File]::WriteAllText($script:Settings, $json, (New-Object System.Text.UTF8Encoding $false))
        $script:Run5 = {
            param($file)
            $saved = $env:USERPROFILE, $env:PSModulePath
            try {
                $env:USERPROFILE = $script:Home5
                $env:PSModulePath = $null
                & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file 2>&1 | Out-Null
            } finally { $env:USERPROFILE, $env:PSModulePath = $saved }
            Get-Content $script:Settings -Raw -Encoding UTF8 | ConvertFrom-Json
        }
    }
    AfterEach { Remove-Item $script:Home5 -Recurse -Force -ErrorAction SilentlyContinue }

    It "install replaces both hook forms with one shell-free hook and keeps the rest" {
        $src = Get-Content $script:InstallPs1 -Raw -Encoding UTF8
        $from = $src.IndexOf('# Load settings as PSCustomObject')
        $to = $src.IndexOf('Write-Host "  Hooks registered for:')
        $file = Join-Path $script:Home5 "register.ps1"
        $head = ". '$(Join-Path $script:RepoRoot 'scripts\install-utils.ps1')'`n`$SettingsFile = '$script:Settings'`n`$hookScriptPath = '$(Join-Path $script:PeonDir 'peon.ps1')'`n"
        Set-Content -Path $file -Value ($head + $src.Substring($from, $to - $from)) -Encoding utf8BOM

        $s = & $script:Run5 $file
        $s = & $script:Run5 $file

        $s.note | Should -Be "gr$([char]0xFC)ezi"
        foreach ($evt in "SessionStart", "SessionEnd", "UserPromptSubmit", "SubagentStart", "Stop", "Notification", "PermissionRequest", "PostToolUseFailure", "PreCompact") {
            $peonHooks = @($s.hooks.$evt.hooks | Where-Object { "$($_.command) $($_.args)" -match 'peon\.ps1' })
            $peonHooks.Count | Should -Be 1 -Because "$evt has one peon hook"
            $peonHooks[0].command | Should -Be "powershell.exe"
            $peonHooks[0].args[-1] | Should -Be (Join-Path $script:PeonDir "peon.ps1")
            $peonHooks[0].async | Should -BeTrue
        }
        @($s.hooks.Stop.hooks | Where-Object command -eq "node").Count | Should -Be 1
        @($s.hooks.PreCompact.hooks | Where-Object command -eq "third-party.exe").Count | Should -Be 1
    }

    It "uninstall removes both hook forms and keeps the rest" {
        $file = Join-Path $script:PeonDir "uninstall.ps1"
        Copy-Item (Join-Path $script:RepoRoot "uninstall.ps1") $file

        $s = & $script:Run5 $file

        $s.note | Should -Be "gr$([char]0xFC)ezi"
        @($s.hooks.Stop.hooks).Count | Should -Be 1
        $s.hooks.Stop.hooks[0].command | Should -Be "node"
        $s.hooks.PreCompact.hooks[0].command | Should -Be "third-party.exe"
    }
}

Describe "install.ps1 Copilot CLI camelCase fallback" {

    It "embeds a hookName fallback for camelCase-leaky events (peon hook script)" {
        # Guard the upstream-bug shim: GitHub Copilot CLI's permissionRequest
        # event delivers camelCase fields ("hookName", "sessionId", "toolName")
        # even when registered with the PascalCase key, breaking peon's
        # detection. The hook script embedded in install.ps1 must read
        # event.hookName as a fallback when event.hook_event_name is empty.
        $content = Get-Content $script:InstallPs1 -Raw
        $content | Should -Match '\$rawEvent = \$event\.hookName'
    }

    It "registers PermissionRequest in the Copilot CLI camelCase event map" {
        $content = Get-Content $script:InstallPs1 -Raw
        $content | Should -Match '"permissionRequest" = "PermissionRequest"'
    }

    It "extracts session_id from camelCase sessionId fallback" {
        $content = Get-Content $script:InstallPs1 -Raw
        $content | Should -Match 'elseif \(\$event\.sessionId\) \{ \$event\.sessionId \}'
    }
}

Describe "install.ps1 hook stdin read is bounded" {
    # A host can hand the hook a stdin pipe and never close the write end. A plain
    # ReadToEnd() then parks the pipeline thread for the life of the process, and the
    # 8-second safety timer cannot help: Register-ObjectEvent runs its action on that
    # same blocked thread. peon.sh has guarded this since #445 with `timeout 2 cat`;
    # these tests hold the PowerShell path to the same bound.

    BeforeAll {
        # Lift the hook body out of the here-string that install.ps1 writes to peon.ps1.
        $lines = Get-Content $script:InstallPs1
        $startLine = ($lines | Select-String -Pattern '^\$hookScript = @' | Select-Object -First 1).LineNumber
        $endLine = ($lines | Select-String -Pattern "^'@" | Where-Object { $_.LineNumber -gt $startLine } | Select-Object -First 1).LineNumber
        $script:HookBody = $lines[$startLine..($endLine - 2)] -join "`n"
    }

    # Asserted as booleans rather than `$HookBody | Should -Match`, so a failure reports
    # one line instead of dumping the whole 3000-line hook body into the CI log.
    It "uses a timed async read rather than a blocking ReadToEnd" {
        ($script:HookBody -match '\$readTask = \$reader\.ReadToEndAsync\(\)') |
            Should -BeTrue -Because 'the stdin read must not block indefinitely'
        ($script:HookBody -match '\$readTask\.Wait\(2000\)') |
            Should -BeTrue -Because 'the read is bounded at 2s, matching peon.sh'
    }

    It "no longer calls ReadToEnd() unbounded in the hook body" {
        ($script:HookBody -match '\$reader\.ReadToEnd\(\)') |
            Should -BeFalse -Because 'the unbounded read is what wedged the process'
    }

    It "exits instead of hanging when stdin never closes" {
        # The bug is an indefinite hang, so the ceiling only has to separate "bounded"
        # from "forever". Bound is 2s plus interpreter startup.
        $sandbox = Join-Path ([System.IO.Path]::GetTempPath()) "peon-stdin-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $sandbox -Force | Out-Null
        $peon = Join-Path $sandbox 'peon.ps1'
        $proc = $null
        try {
            Set-Content -Path $peon -Value $script:HookBody -Encoding UTF8
            Copy-Item (Join-Path $script:RepoRoot 'config.json') (Join-Path $sandbox 'config.json') -Force

            $psi = [System.Diagnostics.ProcessStartInfo]::new('powershell.exe',
                "-NoProfile -NonInteractive -File `"$peon`"")
            $psi.RedirectStandardInput = $true
            $psi.UseShellExecute = $false
            $proc = [System.Diagnostics.Process]::Start($psi)

            # Write the payload a host sends, then hold the write end open.
            $proc.StandardInput.Write('{"hook_event_name":"SessionStart","session_id":"pester-stdin"}')
            $proc.StandardInput.Flush()

            $proc.WaitForExit(20000) | Should -BeTrue -Because 'the hook must not block forever on a stdin pipe that never closes'
        } finally {
            if ($proc -and -not $proc.HasExited) { $proc.Kill(); $proc.WaitForExit(5000) | Out-Null }
            Remove-Item $sandbox -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It "still reads the payload when stdin closes normally" {
        $sandbox = Join-Path ([System.IO.Path]::GetTempPath()) "peon-stdin-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $sandbox -Force | Out-Null
        $peon = Join-Path $sandbox 'peon.ps1'
        $proc = $null
        try {
            Set-Content -Path $peon -Value $script:HookBody -Encoding UTF8
            Copy-Item (Join-Path $script:RepoRoot 'config.json') (Join-Path $sandbox 'config.json') -Force

            $psi = [System.Diagnostics.ProcessStartInfo]::new('powershell.exe',
                "-NoProfile -NonInteractive -File `"$peon`"")
            $psi.RedirectStandardInput = $true
            $psi.UseShellExecute = $false
            $proc = [System.Diagnostics.Process]::Start($psi)

            $proc.StandardInput.Write('{"hook_event_name":"SessionStart","session_id":"pester-stdin"}')
            $proc.StandardInput.Close()

            $proc.WaitForExit(20000) | Should -BeTrue
            $proc.ExitCode | Should -Be 0
        } finally {
            if ($proc -and -not $proc.HasExited) { $proc.Kill(); $proc.WaitForExit(5000) | Out-Null }
            Remove-Item $sandbox -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
