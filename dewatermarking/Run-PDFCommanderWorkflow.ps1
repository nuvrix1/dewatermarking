param(
    [string]$InputDir = ".\input",
    [string]$ToolPath = ".\tool\PDFCommander.exe",
    [string]$RecipesPath = ".\recipes.json",
    [string]$Recipe = "",
    [string]$Jobs = "",
    [switch]$Recursive,
    [switch]$AnalyzeFirst,
    [switch]$WhatIfPlan,
    [switch]$StopOnError,
    [switch]$ValidateOnly,
    [switch]$RemoveWork,
    [string]$RunRoot = ""
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"
$script:ReportedUnsupportedPdfSecurityMetadata = $false

function Resolve-WorkflowPath {
    param([string]$Path)

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }

    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot $Path))
}

function New-Directory {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path | Out-Null
    }
}

function Read-JsonFile {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "File not found: $Path"
    }

    return Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Read-TextLoose {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        return ""
    }

    try {
        return Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    } catch {
        return Get-Content -LiteralPath $Path -Raw
    }
}

function Test-UnsupportedPdfEncryptionText {
    param([string]$Text)

    if ($Text -eq "") {
        return $false
    }

    return ($Text -match 'unknown\.encryption\.type\.r\.eq\.1|No message found for unknown\.encryption\.type|unknown encryption|bad user password|encrypted and requires a password|unsupported encryption')
}

function Test-ImportantConsoleLine {
    param([string]$Line)

    if ([string]::IsNullOrWhiteSpace($Line)) {
        return $false
    }
    if (Test-UnsupportedPdfEncryptionText $Line) {
        return $true
    }
    if ($Line -match '(?i)\b(error|warning|failed|failure|unsupported|cannot|exception|corrupt|invalid|denied)\b') {
        return $true
    }
    if ($Line -match '(?i)qpdf|No message found|unknown\.encryption') {
        return $true
    }
    return $false
}

function Write-CommandOutputLine {
    param(
        [string]$Line,
        [string]$LogFile
    )

    Add-Content -LiteralPath $LogFile -Encoding UTF8 -Value $Line
    if (Test-UnsupportedPdfEncryptionText $Line) {
        if (-not $script:ReportedUnsupportedPdfSecurityMetadata) {
            Write-Host "PDFCommander cannot process this PDF security/encryption metadata. The workflow will try qpdf normalization if available."
            $script:ReportedUnsupportedPdfSecurityMetadata = $true
        }
    } elseif (Test-ImportantConsoleLine $Line) {
        Write-Host $Line
    }
}

function Find-Qpdf {
    $candidates = New-Object System.Collections.Generic.List[string]
    $candidates.Add((Join-Path $PSScriptRoot "tool\qpdf.exe"))
    $programFiles = [Environment]::GetEnvironmentVariable("ProgramFiles")
    $programFilesX86 = [Environment]::GetEnvironmentVariable("ProgramFiles(x86)")
    if ($programFiles) {
        $candidates.Add((Join-Path $programFiles "qpdf\bin\qpdf.exe"))
    }
    if ($programFilesX86) {
        $candidates.Add((Join-Path $programFilesX86 "qpdf\bin\qpdf.exe"))
    }

    foreach ($path in $candidates) {
        if (Test-Path -LiteralPath $path) {
            return $path
        }
    }

    foreach ($name in @("qpdf.exe", "qpdf")) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($null -ne $cmd) {
            return $cmd.Source
        }
    }

    return ""
}

function Invoke-PDFCommanderCommand {
    param(
        [string[]]$Arguments,
        [string]$LogFile
    )

    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        & ".\PDFCommander.exe" @Arguments 2>&1 | ForEach-Object {
            Write-CommandOutputLine -Line ([string]$_) -LogFile $LogFile
        }
        if ($null -eq $LASTEXITCODE) {
            return 0
        }
        return [int]$LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorAction
    }
}

function Invoke-QpdfNormalize {
    param(
        [string]$LocalPdf,
        [string]$LogFile
    )

    $qpdf = Find-Qpdf
    if ($qpdf -eq "") {
        Add-Content -LiteralPath $LogFile -Encoding UTF8 -Value "qpdf was not found; cannot normalize PDF security metadata."
        Write-Host "qpdf was not found; keeping the original PDF unchanged for this file."
        return $false
    }

    $normalized = Join-Path (Split-Path -Path $LocalPdf -Parent) "input.qpdf-normalized.pdf"
    if (Test-Path -LiteralPath $normalized) {
        Remove-Item -LiteralPath $normalized -Force
    }

    Add-Content -LiteralPath $LogFile -Encoding UTF8 -Value "Trying qpdf normalization: $qpdf --decrypt input.pdf input.qpdf-normalized.pdf"
    Write-Host "Trying qpdf normalization for PDF security metadata..."

    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        & $qpdf --decrypt $LocalPdf $normalized 2>&1 | ForEach-Object {
            $line = [string]$_
            Add-Content -LiteralPath $LogFile -Encoding UTF8 -Value $line
            if (Test-ImportantConsoleLine $line) {
                Write-Host $line
            }
        }
        $qpdfExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorAction
    }

    if ($qpdfExitCode -ne 0 -or -not (Test-Path -LiteralPath $normalized)) {
        Add-Content -LiteralPath $LogFile -Encoding UTF8 -Value "qpdf normalization failed with exit code $qpdfExitCode."
        Write-Host "qpdf normalization failed; keeping the original PDF unchanged for this file."
        return $false
    }

    Copy-Item -LiteralPath $normalized -Destination $LocalPdf -Force
    Add-Content -LiteralPath $LogFile -Encoding UTF8 -Value "qpdf normalization succeeded; retrying PDFCommander."
    Write-Host "qpdf normalization succeeded; retrying PDFCommander."
    return $true
}

function ConvertTo-StringArray {
    param($Value)

    $items = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Value) {
        return [string[]]$items.ToArray()
    }

    foreach ($item in @($Value)) {
        if ($null -ne $item) {
            $items.Add([string]$item)
        }
    }

    return [string[]]$items.ToArray()
}

function Get-RecipeDefinition {
    param(
        $Config,
        [string]$Name
    )

    foreach ($item in @($Config.recipes)) {
        if ([string]$item.name -eq $Name) {
            return $item
        }
    }

    return $null
}

function Get-RelativePath {
    param(
        [string]$BasePath,
        [string]$FullPath
    )

    $baseUri = New-Object System.Uri((Join-Path ([System.IO.Path]::GetFullPath($BasePath)) "."))
    $fullUri = New-Object System.Uri([System.IO.Path]::GetFullPath($FullPath))
    $relative = $baseUri.MakeRelativeUri($fullUri).ToString()
    return [System.Uri]::UnescapeDataString($relative).Replace("/", "\")
}

function Protect-FileName {
    param([string]$Name)

    $invalid = [System.IO.Path]::GetInvalidFileNameChars()
    $chars = $Name.ToCharArray()
    for ($i = 0; $i -lt $chars.Length; $i++) {
        if ($invalid -contains $chars[$i]) {
            $chars[$i] = "_"
        }
    }

    return -join $chars
}

function Format-CommandLine {
    param(
        [string]$Exe,
        [string[]]$Arguments
    )

    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add($Exe)
    foreach ($arg in $Arguments) {
        if ($arg -match '[\s"]') {
            $parts.Add('"' + ($arg -replace '"', '\"') + '"')
        } else {
            $parts.Add($arg)
        }
    }
    return ($parts -join " ")
}

function Get-FileHashText {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        return ""
    }

    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Copy-AnalysisFiles {
    param(
        [string]$WorkDir,
        [string]$AnalysisDir,
        [string]$LocalPdfPath
    )

    New-Directory $AnalysisDir
    $localPdfFull = [System.IO.Path]::GetFullPath($LocalPdfPath)
    $copied = 0

    foreach ($file in Get-ChildItem -LiteralPath $WorkDir -File) {
        $full = [System.IO.Path]::GetFullPath($file.FullName)
        if ($full -eq $localPdfFull) {
            continue
        }
        if ($file.Name -ieq "PDFCommander.exe") {
            continue
        }
        if ($file.Extension -ieq ".pdf") {
            continue
        }

        Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $AnalysisDir $file.Name) -Force
        $copied++
    }

    return $copied
}

function Select-OutputPdf {
    param(
        [string]$WorkDir,
        [string]$LocalPdfPath,
        [string]$BeforeHash
    )

    $localPdf = Get-Item -LiteralPath $LocalPdfPath
    $pdfs = Get-ChildItem -LiteralPath $WorkDir -File -Filter "*.pdf" | Sort-Object LastWriteTimeUtc -Descending
    $newPdfs = @($pdfs | Where-Object { $_.FullName -ne $localPdf.FullName })

    if ($newPdfs.Count -gt 0) {
        return $newPdfs[0].FullName
    }

    $afterHash = Get-FileHashText $localPdf.FullName
    if ($afterHash -ne "" -and $afterHash -ne $BeforeHash) {
        return $localPdf.FullName
    }

    return ""
}

function New-JobFromFile {
    param(
        [System.IO.FileInfo]$File,
        [string]$RecipeName,
        [string]$BaseInputDir
    )

    $obj = New-Object PSObject
    $obj | Add-Member -NotePropertyName source -NotePropertyValue $File.FullName
    $obj | Add-Member -NotePropertyName sourceRelative -NotePropertyValue (Get-RelativePath -BasePath $BaseInputDir -FullPath $File.FullName)
    $obj | Add-Member -NotePropertyName recipe -NotePropertyValue $RecipeName
    $obj | Add-Member -NotePropertyName arguments -NotePropertyValue $null
    return $obj
}

function Add-ManifestRow {
    param(
        [System.Collections.Generic.List[object]]$Rows,
        [string]$Source,
        [string]$SourceRelative,
        [string]$RecipeName,
        [string]$Arguments,
        [string]$Status,
        [int]$ExitCode,
        [string]$InputHash,
        [string]$OutputHash,
        [string]$OutputPdf,
        [string]$AnalysisDir,
        [string]$LogFile,
        [string]$Message
    )

    $row = [PSCustomObject]@{
        Source = $Source
        SourceRelative = $SourceRelative
        Recipe = $RecipeName
        Arguments = $Arguments
        Status = $Status
        ExitCode = $ExitCode
        InputHash = $InputHash
        OutputHash = $OutputHash
        OutputPdf = $OutputPdf
        AnalysisDir = $AnalysisDir
        LogFile = $LogFile
        Message = $Message
    }
    $Rows.Add($row)
}

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $null = & cmd.exe /c chcp 65001 2>$null
} catch {
    Write-Warning "Could not switch console code page to UTF-8: $($_.Exception.Message)"
}

$toolFull = Resolve-WorkflowPath $ToolPath
$recipesFull = Resolve-WorkflowPath $RecipesPath
$inputFull = Resolve-WorkflowPath $InputDir
$recipesConfig = Read-JsonFile $recipesFull

if (-not (Test-Path -LiteralPath $toolFull)) {
    throw "PDFCommander executable not found: $toolFull"
}

if ($Recipe -eq "") {
    $Recipe = [string]$recipesConfig.defaultRecipe
}

if ($ValidateOnly.IsPresent) {
    $recipeNames = @{}
    foreach ($item in @($recipesConfig.recipes)) {
        $name = [string]$item.name
        if ($name -eq "") {
            throw "A recipe is missing its name."
        }
        if ($recipeNames.ContainsKey($name)) {
            throw "Duplicate recipe name: $name"
        }
        $recipeNames[$name] = $true
        $null = ConvertTo-StringArray $item.arguments
    }

    if ($Recipe -ne "" -and $null -eq (Get-RecipeDefinition -Config $recipesConfig -Name $Recipe)) {
        throw "Recipe not found: $Recipe"
    }

    Write-Host "Validation OK"
    Write-Host "Tool:    $toolFull"
    Write-Host "Recipes: $recipesFull"
    Write-Host "Input:   $inputFull"
    Write-Host "Recipe count: $($recipeNames.Count)"
    exit 0
}

if ($RunRoot -ne "") {
    $runRoot = Resolve-WorkflowPath $RunRoot
} else {
    $timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $runRoot = Join-Path $PSScriptRoot (Join-Path "runs" $timestamp)
}
$workRoot = Join-Path $runRoot "work"
$outputRoot = Join-Path $runRoot "output"
$analysisRoot = Join-Path $runRoot "analysis"
$logsRoot = Join-Path $runRoot "logs"
New-Directory $runRoot
New-Directory $workRoot
New-Directory $outputRoot
New-Directory $analysisRoot
New-Directory $logsRoot

$jobsList = New-Object System.Collections.Generic.List[object]

if ($Jobs -ne "") {
    $jobsFull = Resolve-WorkflowPath $Jobs
    $jobsConfig = Read-JsonFile $jobsFull
    foreach ($job in @($jobsConfig.jobs)) {
        $sourcePath = [string]$job.source
        $sourceFull = Resolve-WorkflowPath $sourcePath
        $sourceRelative = ""
        if ($sourceFull.StartsWith($inputFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            $sourceRelative = Get-RelativePath -BasePath $inputFull -FullPath $sourceFull
        } else {
            $sourceRelative = Split-Path -Path $sourceFull -Leaf
        }

        $job | Add-Member -NotePropertyName sourceFull -NotePropertyValue $sourceFull -Force
        $job | Add-Member -NotePropertyName sourceRelative -NotePropertyValue $sourceRelative -Force
        $jobsList.Add($job)
    }
} else {
    if (-not (Test-Path -LiteralPath $inputFull)) {
        throw "Input directory not found: $inputFull"
    }

    $recurseFlag = $false
    if ($Recursive.IsPresent) {
        $recurseFlag = $true
    }

    $pdfs = Get-ChildItem -LiteralPath $inputFull -Filter "*.pdf" -File -Recurse:$recurseFlag | Sort-Object FullName
    foreach ($pdf in $pdfs) {
        $jobsList.Add((New-JobFromFile -File $pdf -RecipeName $Recipe -BaseInputDir $inputFull))
    }
}

$manifestRows = New-Object System.Collections.Generic.List[object]

Write-Host "Run folder: $runRoot"
Write-Host "Jobs: $($jobsList.Count)"

if ($jobsList.Count -eq 0) {
    Write-Host "No PDFs found."
}

$index = 0
foreach ($job in $jobsList) {
    $index++

    $sourceFull = ""
    if ($job.PSObject.Properties.Name -contains "sourceFull") {
        $sourceFull = [string]$job.sourceFull
    } else {
        $sourceFull = [string]$job.source
    }

    $sourceRelative = [string]$job.sourceRelative
    if ($sourceRelative -eq "") {
        $sourceRelative = Split-Path -Path $sourceFull -Leaf
    }

    $jobRecipeName = [string]$job.recipe
    if ($jobRecipeName -eq "") {
        $jobRecipeName = $Recipe
    }

    $recipeDefinition = Get-RecipeDefinition -Config $recipesConfig -Name $jobRecipeName
    $arguments = @()
    $producesPdf = $true

    if ($job.PSObject.Properties.Name -contains "arguments" -and $null -ne $job.arguments) {
        $arguments = ConvertTo-StringArray $job.arguments
        $producesPdf = $true
    } elseif ($null -ne $recipeDefinition) {
        $arguments = ConvertTo-StringArray $recipeDefinition.arguments
        if ($recipeDefinition.PSObject.Properties.Name -contains "producesPdf") {
            $producesPdf = [bool]$recipeDefinition.producesPdf
        }
    } else {
        Add-ManifestRow -Rows $manifestRows -Source $sourceFull -SourceRelative $sourceRelative -RecipeName $jobRecipeName -Arguments "" -Status "UnknownRecipe" -ExitCode -1 -InputHash "" -OutputHash "" -OutputPdf "" -AnalysisDir "" -LogFile "" -Message "Recipe not found and no custom arguments were supplied."
        if ($StopOnError.IsPresent) {
            break
        }
        continue
    }

    if ($AnalyzeFirst.IsPresent -and -not ($arguments.Count -eq 1 -and $arguments[0] -eq "-o")) {
        $arguments = @("-o") + $arguments
    }

    $argText = $arguments -join " "

    if (-not (Test-Path -LiteralPath $sourceFull)) {
        Add-ManifestRow -Rows $manifestRows -Source $sourceFull -SourceRelative $sourceRelative -RecipeName $jobRecipeName -Arguments $argText -Status "MissingSource" -ExitCode -1 -InputHash "" -OutputHash "" -OutputPdf "" -AnalysisDir "" -LogFile "" -Message "Source PDF does not exist."
        if ($StopOnError.IsPresent) {
            break
        }
        continue
    }

    $sourceItem = Get-Item -LiteralPath $sourceFull
    $safeStem = Protect-FileName ([System.IO.Path]::GetFileNameWithoutExtension($sourceItem.Name))
    $jobId = "{0:D4}-{1}" -f $index, $safeStem
    $workDir = Join-Path $workRoot $jobId
    $jobAnalysisDir = Join-Path $analysisRoot $jobId
    $jobLog = Join-Path $logsRoot ($jobId + ".log")
    New-Directory $workDir
    New-Directory $jobAnalysisDir

    $localExe = Join-Path $workDir "PDFCommander.exe"
    $localPdf = Join-Path $workDir "input.pdf"
    Copy-Item -LiteralPath $toolFull -Destination $localExe -Force
    Copy-Item -LiteralPath $sourceFull -Destination $localPdf -Force

    $inputHash = Get-FileHashText $sourceFull
    $localBeforeHash = Get-FileHashText $localPdf
    $exitCode = -1
    $status = "Planned"
    $message = ""
    $outputPdf = ""
    $outputHash = ""

    if ($index -eq 1 -or ($index % 10) -eq 0 -or $index -eq $jobsList.Count) {
        Write-Host ("Progress: {0}/{1} PDFs" -f $index, $jobsList.Count)
    }

    if ($WhatIfPlan.IsPresent) {
        $cmdLine = Format-CommandLine -Exe ".\PDFCommander.exe" -Arguments (@("-f", "input.pdf") + $arguments)
        Set-Content -LiteralPath $jobLog -Encoding UTF8 -Value ("PLAN: " + $cmdLine)
        Add-ManifestRow -Rows $manifestRows -Source $sourceFull -SourceRelative $sourceRelative -RecipeName $jobRecipeName -Arguments $argText -Status "Planned" -ExitCode 0 -InputHash $inputHash -OutputHash "" -OutputPdf "" -AnalysisDir $jobAnalysisDir -LogFile $jobLog -Message $cmdLine
        continue
    }

    Push-Location $workDir
    try {
        $cmdArgs = @("-f", "input.pdf") + $arguments
        $cmdLine = Format-CommandLine -Exe ".\PDFCommander.exe" -Arguments $cmdArgs
        Set-Content -LiteralPath $jobLog -Encoding UTF8 -Value ("Command: " + $cmdLine)
        Add-Content -LiteralPath $jobLog -Encoding UTF8 -Value ("Started: " + (Get-Date -Format o))
        Add-Content -LiteralPath $jobLog -Encoding UTF8 -Value ""

        $exitCode = Invoke-PDFCommanderCommand -Arguments $cmdArgs -LogFile $jobLog
        if ($exitCode -ne 0 -and (Test-UnsupportedPdfEncryptionText (Read-TextLoose $jobLog))) {
            if (Invoke-QpdfNormalize -LocalPdf $localPdf -LogFile $jobLog) {
                $localBeforeHash = Get-FileHashText $localPdf
                $exitCode = Invoke-PDFCommanderCommand -Arguments $cmdArgs -LogFile $jobLog
            }
        }
    } catch {
        $exitCode = -1
        $message = $_.Exception.Message
        Add-Content -LiteralPath $jobLog -Encoding UTF8 -Value ("ERROR: " + $message)
    } finally {
        Pop-Location
        Add-Content -LiteralPath $jobLog -Encoding UTF8 -Value ""
        Add-Content -LiteralPath $jobLog -Encoding UTF8 -Value ("Finished: " + (Get-Date -Format o))
    }

    $analysisCount = Copy-AnalysisFiles -WorkDir $workDir -AnalysisDir $jobAnalysisDir -LocalPdfPath $localPdf

    if ($exitCode -ne 0) {
        $jobLogText = Read-TextLoose $jobLog
        if (Test-UnsupportedPdfEncryptionText $jobLogText) {
            $status = "UnsupportedPdfSecurityMetadata"
            $message = "PDFCommander could not process this PDF security/encryption metadata. The file may open without a password. qpdf normalization was unavailable or did not resolve it, so the original PDF was preserved unchanged."
        } else {
            $status = "CommandFailed"
            if ($message -eq "") {
                $message = "PDFCommander exited with code $exitCode."
            }
        }
    } elseif (-not $producesPdf) {
        $status = "Analyzed"
        $message = "Copied $analysisCount analysis files."
    } else {
        $selectedPdf = Select-OutputPdf -WorkDir $workDir -LocalPdfPath $localPdf -BeforeHash $localBeforeHash
        if ($selectedPdf -eq "") {
            $status = "ProcessedNoPdfDetected"
            $message = "Command succeeded, but no new or modified PDF was detected in the isolated work folder."
        } else {
            $destRelative = $sourceRelative
            $destDir = Join-Path $outputRoot (Split-Path -Path $destRelative -Parent)
            New-Directory $destDir
            $destPdf = Join-Path $destDir (Split-Path -Path $destRelative -Leaf)
            Copy-Item -LiteralPath $selectedPdf -Destination $destPdf -Force
            $outputPdf = $destPdf
            $outputHash = Get-FileHashText $destPdf
            if ($outputHash -eq $inputHash) {
                $status = "ProcessedUnchanged"
                $message = "Output PDF hash matches input hash."
            } else {
                $status = "Processed"
                $message = "Output PDF copied."
            }
        }
    }

    Add-ManifestRow -Rows $manifestRows -Source $sourceFull -SourceRelative $sourceRelative -RecipeName $jobRecipeName -Arguments $argText -Status $status -ExitCode $exitCode -InputHash $inputHash -OutputHash $outputHash -OutputPdf $outputPdf -AnalysisDir $jobAnalysisDir -LogFile $jobLog -Message $message

    if ($StopOnError.IsPresent -and ($status -eq "CommandFailed" -or $status -eq "ProcessedNoPdfDetected" -or $status -eq "UnsupportedEncryption" -or $status -eq "UnsupportedPdfSecurityMetadata")) {
        break
    }
}

$manifestCsv = Join-Path $runRoot "manifest.csv"
$manifestJson = Join-Path $runRoot "manifest.json"
$manifestRows | Export-Csv -LiteralPath $manifestCsv -NoTypeInformation -Encoding UTF8
$manifestRows | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $manifestJson -Encoding UTF8

if ($RemoveWork.IsPresent) {
    Remove-Item -LiteralPath $workRoot -Recurse -Force
    Write-Host "Removed isolated work folders."
} else {
    Write-Host "Kept isolated work folders for auditability."
}

$failures = @($manifestRows | Where-Object { $_.Status -in @("CommandFailed", "MissingSource", "UnknownRecipe", "ProcessedNoPdfDetected", "UnsupportedEncryption", "UnsupportedPdfSecurityMetadata") })

Write-Host ""
Write-Host "Manifest: $manifestCsv"
Write-Host "Output:   $outputRoot"
Write-Host "Analysis: $analysisRoot"
Write-Host "Logs:     $logsRoot"

if ($failures.Count -gt 0) {
    Write-Host "Failures or warnings: $($failures.Count)"
    exit 1
}

exit 0
