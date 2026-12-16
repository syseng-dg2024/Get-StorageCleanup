function Invoke-DriveAnalysis {
    $Top = $script:Config.Top
    $FolderThresholdMB = $script:Config.FolderThresholdMB
    $folderBytes = [long]$FolderThresholdMB * [long]1048576

    $drive = Select-Drive
    if (-not $drive) { return }
    Start-AnalyzeReport

    $root = "$drive\"
    $disk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$drive'"
    $pctUsed = '{0:N1}' -f ((($disk.Size - $disk.FreeSpace) / $disk.Size) * 100)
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
        # Second level for the biggest folders (drive root only)
        if ($path.TrimEnd('\') -eq $drive) {
            Write-AnalyzeLog
            Write-AnalyzeLog 'Largest subfolders of the top 4 folders:'
            Write-AnalyzeLog '----------------------------------------'
            foreach ($top in ($res | Select-Object -First 4)) {
                $sub2 = @()
                foreach ($d in (Get-ChildItem -LiteralPath $top['Path'] -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Attributes -notmatch 'ReparsePoint' })) {
                    $sz = Measure-FolderSize -Path $d.FullName -TimeoutSec 120
                    if ($sz -ge 200MB) { $sub2 += ,@([long]$sz, $d.FullName) }
                }
                Write-AnalyzeLog "  $($top['Path'])"
                foreach ($x in ($sub2 | Sort-Object { $_[0] } -Descending | Select-Object -First 8)) {
                    Write-AnalyzeLog ("    {0,10:N0} MB  {1}" -f ($x[0] / 1MB), $x[1])
                }
            }
        }
        Write-AnalyzeLog
        Find-LargeFiles -Path $path -ThresholdMB $script:Config.FileThresholdMB -Top $script:Config.FileTop

        # Space accounting - drive root only
        if ($path.TrimEnd('\') -eq $drive) {
            Write-AnalyzeLog
            Write-AnalyzeLog 'Space accounting:'
            Write-AnalyzeLog '-----------------'
            if (-not (Test-IsAdmin)) { Write-AnalyzeLog '  WARNING: not running as administrator - results may be undercounted.' }

            # Space used outside the folder scan
            $hidTotal = [long]0

            foreach ($rf in (Get-ChildItem -LiteralPath ($drive + '\') -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Length -ge 10MB } | Sort-Object Length -Descending)) {
                Write-AnalyzeLog ("  {0,-24} {1,10:N0} MB" -f $rf.Name, ($rf.Length / 1MB))
                $hidTotal += [long]$rf.Length
            }
            foreach ($pf in @(Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue)) {
                Write-AnalyzeLog ("    (pagefile in use: {0:N0} MB, peak {1:N0} MB)" -f $pf.CurrentUsage, $pf.PeakUsage)
            }

            $vol = Get-CimInstance Win32_Volume -Filter "DriveLetter='$drive'" -ErrorAction SilentlyContinue
            $ssMine = @(Get-CimInstance Win32_ShadowStorage -ErrorAction SilentlyContinue | Where-Object { $vol -and $_.DiffVolume.DeviceID -eq $vol.DeviceID })
            $copies = @(Get-CimInstance Win32_ShadowCopy -ErrorAction SilentlyContinue | Where-Object { $vol -and $_.VolumeName -eq $vol.DeviceID })
            $shadowBytes = [long]0
            foreach ($s in $ssMine) {
                $shadowBytes += [long]$s.UsedSpace
                if ([double]$s.MaxSpace -gt 1e15) { $maxTxt = 'unbounded' } else { $maxTxt = ('{0:N0} MB' -f ($s.MaxSpace / 1MB)) }
                Write-AnalyzeLog ("  {0,-24} {1,10:N0} MB  (max {2}, {3} copies)" -f 'Shadow copies', ($s.UsedSpace / 1MB), $maxTxt, $copies.Count)
            }
            if ($ssMine.Count -eq 0) { Write-AnalyzeLog ("  {0,-24} {1,10}" -f 'Shadow copies', 'none') }
            $hidTotal += $shadowBytes

            $rbBytes = Measure-FolderSize -Path ($drive + '\$Recycle.Bin') -TimeoutSec 60
            Write-AnalyzeLog ("  {0,-24} {1,10:N0} MB" -f 'Recycle Bin', ($rbBytes / 1MB))
            $hidTotal += [long]$rbBytes

            foreach ($l in @(& fsutil.exe fsinfo ntfsinfo $drive 2>$null)) {
                if ($l -match 'Mft Valid Data Length\s*:\s*([\d\.,]+)\s*(\w+)') { Write-AnalyzeLog ("  {0,-24} {1,10} {2}" -f 'MFT (NTFS metadata)', $Matches[1], $Matches[2]) }
            }

            Write-AnalyzeLog ("  {0,-24} {1,10:N1} GB" -f 'Total outside folder scan', ($hidTotal / 1GB))

            if (@($script:ScanSkipped).Count -gt 0)  { Write-AnalyzeLog "  Not measured: $(@($script:ScanSkipped) -join '; ')" }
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