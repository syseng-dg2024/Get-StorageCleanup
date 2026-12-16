function Invoke-DriveAnalysis {
    $Top = $script:Config.Top
    $FolderThresholdMB = $script:Config.FolderThresholdMB
    $folderBytes = [long]$FolderThresholdMB * [long]1048576

    $drive = Select-Drive
    if (-not $drive) { return }
    Start-AnalyzeReport

    $root = "$drive\"
    $disk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$drive'"
    $pctUsed = [math]::Round((($disk.Size - $disk.FreeSpace) / $disk.Size) * 100, 1)
    Write-AnalyzeLog
    Write-AnalyzeLog ("Total capacity of {0} - {1:N0} GB" -f $drive, ($disk.Size / 1GB))
    Write-AnalyzeLog ("Free space on {0} - {1:N0} GB / {2:N0} MB" -f $drive, ($disk.FreeSpace / 1GB), ($disk.FreeSpace / 1MB))
    Write-AnalyzeLog ("Drive usage: {0} - {1}% used ({2:N0} GB used of {3:N0} GB)" -f $drive, $pctUsed, (($disk.Size - $disk.FreeSpace) / 1GB), ($disk.Size / 1GB))

    $scan = {
        param($path)
        $map = Build-FolderMap -RootPath $path
        Write-AnalyzeLog
        $res = @(Get-TopFolders -RootPath $path -FolderMap $map -ThresholdBytes $folderBytes -Top $Top)
        if ($res.Count -eq 0) {
            Write-AnalyzeLog " No folders >= $FolderThresholdMB MB under $path."
        } else {
            $h = "Top $Top largest folders in $path (largest first):"
            Write-AnalyzeLog $h; Write-AnalyzeLog ('-' * $h.Length)
            Write-FolderResults -SortedResults $res
        }
        Write-AnalyzeLog
        Find-LargeFiles -Path $path -ThresholdMB $script:Config.FileThresholdMB -Top $script:Config.FileTop

        # Space accounting (read-only) - drive root only
        if ($path.TrimEnd('\') -eq $drive) {
            Write-AnalyzeLog
            Write-AnalyzeLog 'Space accounting (read-only, nothing is deleted):'
            Write-AnalyzeLog '------------------------------------------------'
            if (-not (Test-IsAdmin)) { Write-AnalyzeLog '  WARNING: not running as administrator - protected folders will be undercounted.' }

            $usedBytes = [long]($disk.Size - $disk.FreeSpace)
            $measuredBytes = [long]0
            foreach ($k in $map.Keys) { $measuredBytes += [long]$map[$k] }

            # Root files (pagefile, hiberfil, swapfile are files, so the folder scan never sees them)
            $rootBytes = [long]0
            foreach ($rf in (Get-ChildItem -LiteralPath ($drive + '\') -File -Force -ErrorAction SilentlyContinue | Sort-Object Length -Descending)) {
                $rootBytes += [long]$rf.Length
                Write-AnalyzeLog ("  Root file: {0,-14} {1,10:N0} MB" -f $rf.Name, ($rf.Length / 1MB))
            }

            # Pagefile configuration
            foreach ($pf in @(Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue)) {
                Write-AnalyzeLog ("  Pagefile config: {0}  allocated {1:N0} MB, in use {2:N0} MB, peak {3:N0} MB" -f $pf.Name, $pf.AllocatedBaseSize, $pf.CurrentUsage, $pf.PeakUsage)
            }

            # Shadow copy storage (lives inside System Volume Information)
            $vol = Get-CimInstance Win32_Volume -Filter "DriveLetter='$drive'" -ErrorAction SilentlyContinue
            $shadowBytes = [long]0
            $ssMine = @(Get-CimInstance Win32_ShadowStorage -ErrorAction SilentlyContinue | Where-Object { $vol -and $_.DiffVolume.DeviceID -eq $vol.DeviceID })
            if ($ssMine.Count -eq 0) { Write-AnalyzeLog "  Shadow copy storage on ${drive}: none configured" }
            foreach ($s in $ssMine) {
                if ([double]$s.MaxSpace -gt 1e15) { $maxTxt = 'unbounded' } else { $maxTxt = ('{0:N0} MB' -f ($s.MaxSpace / 1MB)) }
                $shadowBytes += [long]$s.UsedSpace
                Write-AnalyzeLog ("  Shadow copy storage on ${drive}: used {0:N0} MB, allocated {1:N0} MB, max {2}" -f ($s.UsedSpace / 1MB), ($s.AllocatedSpace / 1MB), $maxTxt)
            }
            $copies = @(Get-CimInstance Win32_ShadowCopy -ErrorAction SilentlyContinue | Where-Object { $vol -and $_.VolumeName -eq $vol.DeviceID })
            Write-AnalyzeLog "  Shadow copies on ${drive}: $($copies.Count)"

            # Recycle Bin (skipped by the folder scan)
            $rbBytes = Measure-FolderSize -Path ($drive + '\$Recycle.Bin') -TimeoutSec 60
            Write-AnalyzeLog ("  Recycle Bin (all users): {0:N0} MB  (0 can also mean unreadable)" -f ($rbBytes / 1MB))

            # NTFS metadata
            foreach ($l in @(& fsutil.exe fsinfo ntfsinfo $drive 2>$null)) { if ($l -match 'Mft Valid Data Length|Mft Zone Size') { Write-AnalyzeLog "  NTFS: $($l.ToString().Trim())" } }

            # Totals
            $gap = $usedBytes - $measuredBytes - $rootBytes - $shadowBytes - $rbBytes
            Write-AnalyzeLog ("  Used on {0}:                {1,10:N1} GB" -f $drive, ($usedBytes / 1GB))
            Write-AnalyzeLog ("  Folders measured (logical):  {0,10:N1} GB  (C:\Windows counts WinSxS hard links more than once)" -f ($measuredBytes / 1GB))
            Write-AnalyzeLog ("  Root files:                  {0,10:N1} GB" -f ($rootBytes / 1GB))
            Write-AnalyzeLog ("  Shadow copy storage:         {0,10:N1} GB" -f ($shadowBytes / 1GB))
            Write-AnalyzeLog ("  Recycle Bin:                 {0,10:N1} GB" -f ($rbBytes / 1GB))
            Write-AnalyzeLog ("  Still unaccounted for:       {0,10:N1} GB" -f ($gap / 1GB))
            if (@($script:ScanSkipped).Count -gt 0)  { Write-AnalyzeLog "  Not measured (skipped): $(@($script:ScanSkipped) -join '; ')" }
            if (@($script:ScanTimedOut).Count -gt 0) { Write-AnalyzeLog "  Timed out (size incomplete): $(@($script:ScanTimedOut) -join '; ')" }
        }
        return ,$res
    }

    Write-AnalyzeTimestamp 'Scan started:'
    $current = & $scan $root
    Write-AnalyzeTimestamp 'Scan ended:'

    $history = @()
    while ($true) {
        Write-Host ' '
        if ($history.Count -gt 0) { $back = 'B up one level' } else { $back = 'B back to menu' }
        Write-Host "  Select a folder: 1-$($current.Count) drill in, 0 custom path, $back"
        $sel = (Read-Host 'Enter selection').Trim()

        if ($sel -match '^[Bb]$') {
            if ($history.Count -eq 0) { Write-Host "Report saved to: $($script:AnalyzeOutput)"; Wait-ForKey; return }
            $current = $history[-1]
            if ($history.Count -gt 1) { $history = $history[0..($history.Count - 2)] } else { $history = @() }
            Write-Host 'Previous level:'; Write-FolderResults -SortedResults $current
            continue
        }
        if ($sel -notmatch '^\d+$' -or [int]$sel -gt $current.Count) { Write-Host ' Invalid selection.'; continue }
        if ([int]$sel -eq 0) {
            $path = Read-Host 'Enter custom folder path'
            if (-not (Test-Path $path)) { Write-Host ' Path not found.'; continue }
        } else { $path = $current[[int]$sel - 1]['Path'] }

        Write-AnalyzeTimestamp 'Drill-down scan started:'
        $sub = & $scan $path
        if ($sub.Count -gt 0) { $history += ,$current; $current = $sub }
        Write-AnalyzeTimestamp 'Drill-down scan ended:'
    }
}
