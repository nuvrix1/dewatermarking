param(
    [string]$RunDir,
    [string]$OutputJobs = ".\jobs.generated.json",
    [switch]$PreferConservative,
    [int]$MaxScanMB = 16
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"
$script:JobGeneratorStartedAt = Get-Date

function Format-TimeSpanText {
    param([TimeSpan]$Duration)

    $hours = [Math]::Floor($Duration.TotalHours)
    return ("{0:D2}:{1:D2}:{2:D2}" -f [int]$hours, [int]$Duration.Minutes, [int]$Duration.Seconds)
}

function Write-StatusLine {
    param([string]$Message)

    $now = Get-Date
    $elapsed = Format-TimeSpanText ($now - $script:JobGeneratorStartedAt)
    Write-Host ("[{0} +{1}] {2}" -f $now.ToString("HH:mm:ss"), $elapsed, $Message)
}

function Format-ByteSize {
    param([long]$Bytes)

    if ($Bytes -ge 1099511627776) {
        return ("{0:N2} TB" -f ($Bytes / 1099511627776.0))
    }
    if ($Bytes -ge 1073741824) {
        return ("{0:N2} GB" -f ($Bytes / 1073741824.0))
    }
    if ($Bytes -ge 1048576) {
        return ("{0:N2} MB" -f ($Bytes / 1048576.0))
    }
    if ($Bytes -ge 1024) {
        return ("{0:N2} KB" -f ($Bytes / 1024.0))
    }
    return ("{0} bytes" -f $Bytes)
}

function Resolve-WorkflowPath {
    param([string]$Path)

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }

    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot $Path))
}

function New-Recommendation {
    param(
        [string]$Recipe,
        [string]$Reason,
        $Arguments = $null
    )

    return [PSCustomObject]@{
        recipe = $Recipe
        arguments = $Arguments
        reason = $Reason
    }
}

function New-AnalysisFlags {
    return @{
        Form = $false
        Image = $false
        Artifact = $false
        Annotations = $false
        QqBlock = $false
    }
}

function Update-AnalysisFlags {
    param(
        [hashtable]$Flags,
        [string]$Text
    )

    if (-not [bool]$Flags["Form"] -and $Text -match '/Fm\d*\s+Do') {
        $Flags["Form"] = $true
    }
    if (-not [bool]$Flags["Image"] -and -not $PreferConservative.IsPresent -and $Text -match '/Im\d+\s+Do') {
        $Flags["Image"] = $true
    }
    if (-not [bool]$Flags["Artifact"] -and $Text -match '\bBDC\b|\bBMC\b|/Artifact') {
        $Flags["Artifact"] = $true
    }
    if (-not [bool]$Flags["Annotations"] -and $Text -match '/Annots|/Subtype\s*/(Link|Text|FreeText|Stamp|Widget)') {
        $Flags["Annotations"] = $true
    }
    if (-not [bool]$Flags["QqBlock"] -and $Text -match '(?s)\bq\b.{20,400}\bQ\b') {
        $Flags["QqBlock"] = $true
    }
}

function Add-AnalysisFileFlags {
    param(
        [string]$Path,
        [hashtable]$Flags
    )

    $file = Get-Item -LiteralPath $Path
    $maxScanChars = [int64]0
    if ($MaxScanMB -gt 0) {
        $maxScanChars = [int64]$MaxScanMB * 1024 * 1024
    }

    $reader = New-Object -TypeName System.IO.StreamReader -ArgumentList $Path, ([System.Text.Encoding]::UTF8), $true
    try {
        $buffer = New-Object char[] 32768
        $tail = ""
        $scannedChars = [int64]0
        $count = $reader.Read($buffer, 0, $buffer.Length)
        while ($count -gt 0) {
            $scannedChars += [int64]$count
            $chars = New-Object char[] $count
            [Array]::Copy($buffer, $chars, $count)
            $chunk = -join $chars
            $sample = $tail + $chunk
            Update-AnalysisFlags -Flags $Flags -Text $sample


            if ($maxScanChars -gt 0 -and $scannedChars -ge $maxScanChars) {
                if ($file.Length -gt $maxScanChars) {
                    Write-StatusLine ("Warning: scan limit reached for {0}; scanned {1} of {2}" -f $file.Name, (Format-ByteSize $maxScanChars), (Format-ByteSize ([int64]$file.Length)))
                }
                return
            }

            if ($sample.Length -gt 600) {
                $tail = $sample.Substring($sample.Length - 600)
            } else {
                $tail = $sample
            }
            $count = $reader.Read($buffer, 0, $buffer.Length)
        }
    } finally {
        $reader.Close()
    }
}

function Get-RecommendationFromFlags {
    param([hashtable]$Flags)

    if ([bool]$Flags["Form"]) {
        return (New-Recommendation -Recipe "form-xobject-wildcard" -Reason "Found /Fm... Do form XObject draw calls.")
    }
    if ([bool]$Flags["Image"]) {
        return (New-Recommendation -Recipe "image-xobject-all" -Reason "Found /Im... Do image XObject draw calls. Review carefully; this can remove real images.")
    }
    if ([bool]$Flags["Artifact"]) {
        return (New-Recommendation -Recipe "artifact-marked-content" -Reason "Found BDC/BMC or Artifact marked content.")
    }
    if ([bool]$Flags["Annotations"]) {
        return (New-Recommendation -Recipe "annotations" -Reason "Found annotation-related structures.")
    }
    if ([bool]$Flags["QqBlock"]) {
        if ($PreferConservative.IsPresent) {
            return (New-Recommendation -Recipe "analyze" -Reason "Found q/Q graphics-state blocks, but conservative mode avoids the qQ-drawing-test recipe.")
        }
        return (New-Recommendation -Recipe "qQ-drawing-test" -Reason "Found q/Q graphics-state blocks. This is a test recipe and needs visual review.")
    }

    return (New-Recommendation -Recipe "analyze" -Reason "No confident automated pattern found in analysis files.")
}

function Get-RecommendationFromAnalysisDir {
    param(
        [string]$AnalysisDir,
        [int]$RowIndex,
        [int]$RowCount
    )

    $flags = New-AnalysisFlags
    $files = @(Get-ChildItem -LiteralPath $AnalysisDir -File | Where-Object { $_.Name -match 'Contents|Text|Annots|Operators|Detail' })
    $fileIndex = 0
    foreach ($file in $files) {
        $fileIndex++
        Add-AnalysisFileFlags -Path $file.FullName -Flags $flags
    }

    return (Get-RecommendationFromFlags -Flags $flags)
}

if ($RunDir -eq "") {
    $runsRoot = Resolve-WorkflowPath ".\runs"
    if (-not (Test-Path -LiteralPath $runsRoot)) {
        throw "No runs folder found. Run .\Run-PDFCommanderWorkflow.ps1 -Recipe analyze first or pass -RunDir."
    }

    $latestRun = Get-ChildItem -LiteralPath $runsRoot -Directory | Sort-Object Name -Descending | Select-Object -First 1
    if ($null -eq $latestRun) {
        throw "No run folders found. Run .\Run-PDFCommanderWorkflow.ps1 -Recipe analyze first or pass -RunDir."
    }

    $RunDir = $latestRun.FullName
}

$runFull = Resolve-WorkflowPath $RunDir
$manifestPath = Join-Path $runFull "manifest.csv"
$analysisRoot = Join-Path $runFull "analysis"

if (-not (Test-Path -LiteralPath $manifestPath)) {
    throw "Manifest not found: $manifestPath"
}

if (-not (Test-Path -LiteralPath $analysisRoot)) {
    throw "Analysis folder not found: $analysisRoot"
}

$manifest = Import-Csv -LiteralPath $manifestPath
$jobs = New-Object System.Collections.Generic.List[object]
$rowCount = @($manifest).Count
$rowIndex = 0
Write-StatusLine ("Generating jobs for {0} manifest rows. Max scan per analysis file: {1} MB." -f $rowCount, $MaxScanMB)

foreach ($row in $manifest) {
    $rowIndex++
    if ($rowIndex -eq 1 -or ($rowIndex % 25) -eq 0 -or $rowIndex -eq $rowCount) {
        Write-StatusLine ("Job recommendation progress: {0}/{1}" -f $rowIndex, $rowCount)
    }

    $analysisDir = [string]$row.AnalysisDir
    if ($analysisDir -eq "" -or -not (Test-Path -LiteralPath $analysisDir)) {
        continue
    }

    $rec = Get-RecommendationFromAnalysisDir -AnalysisDir $analysisDir -RowIndex $rowIndex -RowCount $rowCount

    $job = [PSCustomObject]@{
        source = [string]$row.Source
        recipe = [string]$rec.recipe
        reason = [string]$rec.reason
    }
    if ($null -ne $rec.arguments) {
        $job | Add-Member -NotePropertyName arguments -NotePropertyValue $rec.arguments
    }
    $jobs.Add($job)
}

$outputFull = Resolve-WorkflowPath $OutputJobs
$payload = [PSCustomObject]@{
    generatedFrom = $runFull
    jobs = $jobs
}

$payload | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $outputFull -Encoding UTF8
Write-StatusLine ("Finished generating {0} jobs." -f $jobs.Count)
Write-Host "Generated jobs: $outputFull"
Write-Host "Job count: $($jobs.Count)"
