function Invoke-DriveCleanup {
    <#
    .SYNOPSIS
    Performs the storage cleanup. Called by the scheduled task created from the menu (Clean Storage).
    Settings come from $script:Config in Get-StorageCleanup.psm1.
    #>
    [CmdletBinding()]
    param([switch]$RunningAsTask)

    $TaskName           = 'Start-ServerCleanup'
    $DaysToDelete       = $script:Config.DaysToDelete
    $LogFolder          = $script:Config.LogFolder
    #$DismTimeoutMinutes = $script:Config.DismTimeoutMinutes
    $ReportFilesOverMB  = $script:Config.CleanupLargeFileReportMB
    #$SkipDism           = $false

    if (-not (Test-Path $LogFolder)) { New-Item -ItemType Directory -Path $LogFolder | Out-Null }
    $script:CleanupLogPath = Join-Path $LogFolder "StorageCleanup_$(Get-Date -Format 'MM-dd-yyyy_hhmmtt').log"
    $script:CleanupBuffer  = @()
    $script:CleanupConsole = -not $RunningAsTask
    $Deleted = 0; $Compressed = 0
    $Cutoff = (Get-Date).AddDays(-$DaysToDelete)

    # Services to stop during cleanup (DISM, IIS, N-able)
    $Services = @('wuauserv','bits','cryptsvc') 
    $IsNablePatchClient = 'File Cache Service Agent'

    # Patch management server detection (N-able patch server has the server cache folder and/or repository service)
    $IsNablePatchServer = (Test-Path 'C:\Program Files (x86)\N-able Technologies\NablePatchCache') -or
                     (@(Get-Service -Name 'N-able Patch Repository Service' -ErrorAction SilentlyContinue).Count -gt 0)

    try {
        $c0 = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'"
        $TotalGB  = [double]("{0:F2}" -f ($c0.Size / 1GB))
        $BeforeGB = [double]("{0:F2}" -f ($c0.FreeSpace / 1GB))
        $BeforePct = [double]("{0:F1}" -f (($BeforeGB / $TotalGB) * 100))

        Write-CleanupLog '======================================================'
        Write-CleanupLog "CLEANUP STARTED: $(Get-Date -Format 'MM-dd-yyyy hh:mm:ss tt')  (Get-StorageCleanup v$(Get-StorageCleanupVersion))"
        Write-CleanupLog "Days threshold: $DaysToDelete (cutoff: $($Cutoff.ToString('MM-dd-yyyy hh:mm:ss tt')))"
        Write-CleanupLog "Start Free Space: $BeforeGB GB ($BeforePct% free)"
        Write-CleanupLog '======================================================'

        # Pending reboot
        if ($IsNablePatchServer) { Write-CleanupLog 'Patch management server detected - patch cache and archives will NOT be cleaned.' }
        else { Write-CleanupLog 'Not a patch management server.' }

        # Pending reboot
        Write-CleanupLog 'Checking for pending reboots...'

        $reasons = Get-PendingReboot
        if ($reasons.Count -gt 0) {
            foreach ($r in $reasons) { Write-CleanupLog "WARNING: Pending Reboot - $r" }
            #Write-CleanupLog 'WARNING: DISM may hang with a pending reboot. Proceeding anyway.'
        } else { Write-CleanupLog 'No pending reboot detected.' }
<#
        # DISM
        if ($SkipDism) {
            Write-CleanupLog 'DISM skipped by parameter.'
        } else {
            Write-CleanupLog 'Starting DISM Component Cleanup...'
            $so = Join-Path $LogFolder 'dism_stdout.tmp'; $se = Join-Path $LogFolder 'dism_stderr.tmp'
            $p = Start-Process 'dism.exe' -ArgumentList '/online /Cleanup-Image /StartComponentCleanup /NoRestart' -PassThru -NoNewWindow -RedirectStandardOutput $so -RedirectStandardError $se
            $TimeoutMs = $DismTimeoutMinutes * 60000; $Beat = 30000; $el = 0
            while (-not $p.HasExited -and $el -lt $TimeoutMs) {
                Start-Sleep -Milliseconds $Beat; $el += $Beat
                Write-CleanupLog ("DISM: Still running... ({0:F1} min)" -f ($el / 60000)); Clear-CleanupLogBuffer
            }
            if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force; Write-CleanupLog "ERROR: DISM killed - exceeded $DismTimeoutMinutes min timeout." }
            else { Write-CleanupLog ("DISM completed in {0:F1} min - Exit Code: {1}" -f ($el / 60000), $p.ExitCode) }
            foreach ($f in @(@($so,'DISM'),@($se,'DISM ERROR'))) {
                if (Test-Path $f[0]) {
                    foreach ($l in (Get-Content $f[0] -ErrorAction SilentlyContinue)) { if ($l.Trim()) { Write-CleanupLog "$($f[1]): $l" } }
                    Remove-Item $f[0] -Force -ErrorAction SilentlyContinue
                }
            }
        }
#>
        # Stop services
        Write-CleanupLog "Stopping services: $($Services -join ', '), $IsNablePatchClient"
        Stop-Service -Name $Services -Force -ErrorAction SilentlyContinue
        Stop-Service -Name $IsNablePatchClient -Force -ErrorAction SilentlyContinue

        # IIS
        if (Test-Path 'C:\inetpub\logs\LogFiles\') {
            Write-CleanupLog "Compressing IIS logs older than $DaysToDelete days..."
            $dirs = Get-ChildItem 'C:\inetpub\logs\LogFiles\' -Include *.log -Recurse -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -lt $Cutoff -and $_.Attributes -notmatch 'Compressed' } |
                Select-Object -ExpandProperty DirectoryName -Unique
            foreach ($dir in $dirs) {
                Write-CleanupLog "ACTION: Compressing $dir"
                Start-Process 'compact.exe' -ArgumentList "/c /s:`"$dir`"" -Wait -NoNewWindow
                $Compressed += (Get-ChildItem $dir -Filter *.log -ErrorAction SilentlyContinue).Count
            }
            $fr = 'C:\inetpub\logs\FailedReqLogFiles'
            if (Test-Path $fr) { Start-Process 'compact.exe' -ArgumentList "/c /s:`"$fr`"" -Wait -NoNewWindow }
            Write-CleanupLog "IIS compression complete. Directories: $(@($dirs).Count)"
        } else { Write-CleanupLog 'IIS log path not found - skipping.' }

        # N-able cache
        foreach ($np in @('C:\ProgramData\MspPlatform\FileCacheServiceAgent\cache','C:\ProgramData\MspPlatform\PME\archives')) {
            if ($IsNablePatchServer) { Write-CleanupLog "SKIP (patch server): $np"; continue }
            if (-not (Test-Path $np)) { Write-CleanupLog "N-able path not found - skipping: $np"; continue }
            Write-CleanupLog "Cleaning N-able path: $np"
            $n = 0
            foreach ($f in (Get-ChildItem $np -Recurse -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Attributes -notmatch 'ReparsePoint' })) {
                if (Remove-CleanupFile $f.FullName) { $Deleted++; $n++ }
            }
            Write-CleanupLog "N-able '$np' - $n file(s) deleted."
        }

        # Temp & bloat
        $targets = @(
            'C:\Windows\Temp\*',
            'C:\Windows\LiveKernelReports\*',
            'C:\Windows\Logs\WindowsUpdate\*',  
            'C:\Users\*\AppData\Local\Temp\*',
            'C:\Windows\SoftwareDistribution\Download\*',
            'C:\Windows\SoftwareDistribution\DataStore\Logs\*',
            'C:\Windows\System32\config\systemprofile\AppData\Local\Temp\*',
            'C:\Windows\System32\config\systemprofile\AppData\Local\Microsoft\Windows\INetCache\*',
            'C:\Windows\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache\*',
            'C:\ProgramData\Microsoft\Windows\WER\ReportQueue\*',
            'C:\ProgramData\Microsoft\Windows\WER\ReportArchive\*',
            'C:\ProgramData\Microsoft\Windows\WER\Temp\*',
            'C:\ProgramData\Microsoft\Windows\DeliveryOptimization\Cache\*',
            'C:\ProgramData\Microsoft\Diagnosis\ETLLogs\*',  
            'C:\Windows\Logs\CBS\*',
            'C:\Windows\ServiceProfiles\LocalService\AppData\Local\FontCache\*',
            'C:\Users\*\AppData\Local\CrashDumps\*',
            'C:\Windows\ServiceProfiles\LocalService\AppData\Local\Temp\*',
            'C:\Windows\ServiceProfiles\NetworkService\AppData\Local\Temp\*',
            'C:\Users\*\AppData\Local\Microsoft\Windows\WER\*',
            'C:\Windows\System32\LogFiles\WMI\RtBackup\*',
            'C:\Windows\System32\LogFiles\HTTPERR\*',
            'C:\Users\*\AppData\Local\Microsoft\Windows\INetCache\*')
        Write-CleanupLog 'Purging temporary files and system bloat...'
        
        foreach ($t in $targets) {
            $cnt   = 0
            $logOK = $t -match '\\Temp\\|\\HTTPERR\\|\\Logs\\CBS\\'
            $files = Get-ChildItem $t -Recurse -File -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -lt $Cutoff -and ($logOK -or $_.Name -notlike '*.log') -and $_.Attributes -notmatch 'ReparsePoint' }
            foreach ($f in $files) { if (Remove-CleanupFile $f.FullName) { $Deleted++; $cnt++ } }
            Write-CleanupLog "Path '$t' - $cnt file(s) deleted."
        }

        # Stale JIT profiles (C:\Users\*_jit)
        Write-CleanupLog "Removing JIT profiles (*_jit) unused for $DaysToDelete+ days..."
        $jitRemoved = 0
        $jitProfiles = Get-CimInstance Win32_UserProfile -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalPath -like 'C:\Users\*_jit' -and -not $_.Loaded -and -not $_.Special }
        foreach ($pr in $jitProfiles) {
            $nt = Get-Item -LiteralPath (Join-Path $pr.LocalPath 'NTUSER.DAT') -Force -ErrorAction SilentlyContinue
            if (-not $nt) { Write-CleanupLog "SKIP: $($pr.LocalPath) - no NTUSER.DAT, last use unknown."; continue }
            if ($nt.LastWriteTime -lt $Cutoff) {
                Write-CleanupLog "ACTION: Removing profile $($pr.LocalPath) (last used $($nt.LastWriteTime.ToString('MM-dd-yyyy hh:mm tt')))"
                Remove-CimInstance -InputObject $pr -ErrorAction SilentlyContinue
                if (Test-Path -LiteralPath $pr.LocalPath) { Write-CleanupLog "WARNING: $($pr.LocalPath) still present after removal (files in use?)." }
                else { $jitRemoved++ }
            } else {
                Write-CleanupLog "SKIP: $($pr.LocalPath) - used within $DaysToDelete days."
            }
        }
        Write-CleanupLog "JIT profiles removed: $jitRemoved"

        # Archives
        Write-CleanupLog 'Removing old archived logs from C:\Windows\Logs\...'
        $ac = 0
        Get-ChildItem 'C:\Windows\Logs\*' -Include *.cab,*.gz,*.zip -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt $Cutoff -and $_.Name -notlike '*.log' -and $_.Attributes -notmatch 'ReparsePoint' } |
            ForEach-Object { if (Remove-CleanupFile $_.FullName) { $Deleted++; $ac++ } }
        Write-CleanupLog "Archives removed: $ac"

        # Recycle bin + minidumps
        Write-CleanupLog 'Emptying Recycle Bin...'
        foreach ($bin in (Get-ChildItem 'C:\$Recycle.Bin' -Force -Directory -ErrorAction SilentlyContinue)) {
            foreach ($f in (Get-ChildItem -LiteralPath $bin.FullName -Recurse -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Attributes -notmatch 'ReparsePoint' })) {
                if (Remove-CleanupFile $f.FullName) { $Deleted++ }
            }
        }
        
        if (Test-Path 'C:\Windows\Minidump') {
            $dc = 0
            Get-ChildItem 'C:\Windows\Minidump' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $Cutoff } |
                ForEach-Object { if (Remove-CleanupFile $_.FullName) { $Deleted++; $dc++ } }
            Write-CleanupLog "Minidumps removed: $dc"
        }

        # Restart services
        Write-CleanupLog 'Restarting services...'
        Start-Service -Name $Services -ErrorAction SilentlyContinue
        Start-Service -Name $IsNablePatchClient -ErrorAction SilentlyContinue

        # Optional large-file report (report only, never deletes)
        if ($ReportFilesOverMB -gt 0) {
            Write-CleanupLog "Reporting files >= $ReportFilesOverMB MB on C:\ (report only)..."
            $big = Find-LargeFiles -Path 'C:\' -ThresholdMB $ReportFilesOverMB -Top 25 -PassThru -Quiet
            foreach ($b in $big) { Write-CleanupLog ("LARGE FILE: {0,10:N0} MB  {1}  (modified {2:yyyy-MM-dd})" -f ($b.Length / 1MB), $b.FullName, $b.LastWriteTime) }
        }

        $c1 = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'"
        $AfterGB  = [double]("{0:F2}" -f ($c1.FreeSpace / 1GB))
        $AfterPct = [double]("{0:F1}" -f (($AfterGB / $TotalGB) * 100))
        $Gained   = [double]("{0:F2}" -f ($AfterGB - $BeforeGB))
        Write-CleanupLog @"

=======================================================
               CLEANUP SUMMARY (C: DRIVE)
=======================================================
  Total Disk Capacity:  $TotalGB GB
  STARTING FREE SPACE:  $BeforeGB GB ($BeforePct%)
  ENDING FREE SPACE:    $AfterGB GB ($AfterPct%)
  TOTAL SPACE GAINED:   $Gained GB
  FILES DELETED:        $Deleted
  FILES COMPRESSED:     $Compressed
  JIT PROFILES REMOVED: $jitRemoved
  Log: $($script:CleanupLogPath)
  Completed: $(Get-Date -Format 'MM-dd-yyyy hh:mm:ss tt')
=======================================================
"@
    } catch {
        Write-CleanupLog "FATAL ERROR: $($_.Exception.Message) at line $($_.InvocationInfo.ScriptLineNumber)"
    } finally {
        if ($Services) { Start-Service -Name $Services -ErrorAction SilentlyContinue }
        if ($IsNablePatchClient)    { Start-Service -Name $IsNablePatchClient    -ErrorAction SilentlyContinue }
        Clear-CleanupLogBuffer
        if ($RunningAsTask -and (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)) {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        }
    }
}
