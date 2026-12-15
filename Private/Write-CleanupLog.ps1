function Write-CleanupLog {
    param([string]$Message)
    $line = "$(Get-Date -Format 'hh:mm:ss tt') - $Message"
    $script:CleanupBuffer += $line
    if ($script:CleanupConsole) { Write-Host $line }
    if ($script:CleanupBuffer.Count -ge 50) { Clear-CleanupLogBuffer }
}

function Remove-CleanupFile {
    # Deletes one file and logs it. Returns $true only if the file was really removed.
    param([Parameter(Mandatory)][string]$Path)
    try {
        Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
        Write-CleanupLog "DELETED: $Path"
        return $true
    } catch {
        Write-CleanupLog "FAILED:  $Path - $($_.Exception.Message)"
        return $false
    }
}