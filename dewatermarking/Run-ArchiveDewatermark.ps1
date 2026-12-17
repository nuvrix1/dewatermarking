param(
    [string]$ArchivePath = "",
    [string]$OutputArchivePath = "",
    [string]$SensitiveWordsPath = ".\sensitive_words.txt",
    [switch]$PreferConservative,
    [switch]$NoSensitiveCheck,
    [switch]$CaseSensitive,
    [switch]$KeepWork,
    [switch]$AllowSensitiveMatches,
    [string]$ArchivePassword = "",
    [switch]$PromptForArchivePassword
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"
$script:ArchiveWorkflowStartedAt = Get-Date
$script:SevenZipLogPath = ""

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $null = & cmd.exe /c chcp 65001 2>$null
} catch {
}

function Format-TimeSpanText {
    param([TimeSpan]$Duration)

    $hours = [Math]::Floor($Duration.TotalHours)
    return ("{0:D2}:{1:D2}:{2:D2}" -f [int]$hours, [int]$Duration.Minutes, [int]$Duration.Seconds)
}

function Write-StatusLine {
    param([string]$Message)

    $now = Get-Date
    $elapsed = Format-TimeSpanText ($now - $script:ArchiveWorkflowStartedAt)
    Write-Host ("[{0} +{1}] {2}" -f $now.ToString("HH:mm:ss"), $elapsed, $Message)
}

function Test-ImportantConsoleLine {
    param([string]$Line)

    if ([string]::IsNullOrWhiteSpace($Line)) {
        return $false
    }
    if ($Line -match '^Failures or warnings:\s*0\s*$') {
        return $false
    }
    if ($Line -match '(?i)\b(error|warning|failed|failure|unsupported|cannot|exception|corrupt|invalid|denied)\b') {
        return $true
    }
    if ($Line -match '(?i)No message found|unknown\.encryption|bad user password|qpdf|sensitive-word status:\s*(FAIL|ERROR)|Job recommendation progress|Progress:\s*\d+/\d+\s+PDFs') {
        return $true
    }
    return $false
}

function Write-ImportantConsoleLine {
    param([string]$Line)

    if (Test-ImportantConsoleLine -Line $Line) {
        Write-Host $Line
    }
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

function Get-FileSizeText {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        return "unknown size"
    }

    $item = Get-Item -LiteralPath $Path
    return (Format-ByteSize ([long]$item.Length))
}

function Get-FileListSize {
    param($Files)

    $total = [int64]0
    foreach ($file in @($Files)) {
        $total += [int64]$file.Length
    }
    return $total
}

function Resolve-WorkflowPath {
    param([string]$Path)

    if ($Path -eq "") {
        return ""
    }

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

function Add-ConsoleLogLine {
    param(
        [string]$Path,
        [string]$Line
    )

    if ($Path -eq "") {
        return
    }

    $parent = Split-Path -Path $Path -Parent
    if ($parent -ne "") {
        New-Directory $parent
    }
    Add-Content -LiteralPath $Path -Encoding UTF8 -Value $Line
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

function Read-PlainArchivePassword {
    $secure = Read-Host "Enter password for the outer archive only" -AsSecureString
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    } finally {
        if ($ptr -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
        }
    }
}

function Get-PowerShellExecutable {
    $currentLeaf = Split-Path -Leaf ([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName)
    if ($currentLeaf -ieq "pwsh.exe" -or $currentLeaf -ieq "pwsh") {
        return [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    }

    $localWindowsPowerShell = Join-Path $PSHOME "powershell.exe"
    if (Test-Path -LiteralPath $localWindowsPowerShell) {
        return $localWindowsPowerShell
    }

    $cmd = Get-Command powershell.exe -ErrorAction SilentlyContinue
    if ($null -ne $cmd) {
        return $cmd.Source
    }

    $cmd = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if ($null -ne $cmd) {
        return $cmd.Source
    }

    $cmd = Get-Command pwsh -ErrorAction SilentlyContinue
    if ($null -ne $cmd) {
        return $cmd.Source
    }

    throw "PowerShell executable not found."
}

function Get-PythonCandidates {
    $candidates = New-Object System.Collections.Generic.List[object]

    foreach ($name in @("py.exe", "py")) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($null -ne $cmd) {
            $candidates.Add([PSCustomObject]@{
                Exe = $cmd.Source
                PrefixArgs = @("-3")
            })
        }
    }

    foreach ($name in @("python.exe", "python", "python3.exe", "python3")) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($null -ne $cmd) {
            $candidates.Add([PSCustomObject]@{
                Exe = $cmd.Source
                PrefixArgs = @()
            })
        }
    }

    return @($candidates.ToArray())
}

function Invoke-ChildPowerShell {
    param(
        [string]$ScriptPath,
        [string[]]$Arguments,
        [string]$TranscriptPath = ""
    )

    $exe = Get-PowerShellExecutable
    $leaf = Split-Path -Leaf $exe
    $cmdArgs = New-Object System.Collections.Generic.List[string]
    $cmdArgs.Add("-NoProfile")
    if ($leaf -ieq "powershell.exe") {
        $cmdArgs.Add("-ExecutionPolicy")
        $cmdArgs.Add("Bypass")
    }
    $cmdArgs.Add("-File")
    $cmdArgs.Add($ScriptPath)
    foreach ($arg in $Arguments) {
        $cmdArgs.Add($arg)
    }

    $argArray = [string[]]$cmdArgs.ToArray()
    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        if ($TranscriptPath -ne "") {
            New-Directory (Split-Path -Path $TranscriptPath -Parent)
            & $exe @argArray 2>&1 | ForEach-Object {
                $line = [string]$_
                Add-ConsoleLogLine -Path $TranscriptPath -Line $line
                Write-ImportantConsoleLine -Line $line
            }
        } else {
            & $exe @argArray 2>&1 | ForEach-Object {
                Write-ImportantConsoleLine -Line ([string]$_)
            }
        }
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorAction
    }
    if ($null -eq $exitCode) {
        return 0
    }
    return [int]$exitCode
}

function Invoke-DirectSensitiveWordCheck {
    param(
        [string]$InputDir,
        [string]$WordsPath,
        [string]$ReportDir
    )

    $verifier = Join-Path $PSScriptRoot "Verify-SensitiveWordsInPdfs.py"
    if (-not (Test-Path -LiteralPath $verifier)) {
        Write-Host "Direct sensitive-word verifier not found; using analysis fallback."
        return $null
    }

    New-Directory $ReportDir
    $transcript = Join-Path $ReportDir "sensitive_word_console.log"
    foreach ($candidate in Get-PythonCandidates) {
        $pythonArgs = New-Object System.Collections.Generic.List[string]
        foreach ($prefixArg in @($candidate.PrefixArgs)) {
            $pythonArgs.Add([string]$prefixArg)
        }
        $pythonArgs.Add($verifier)
        $pythonArgs.Add("--input-dir")
        $pythonArgs.Add($InputDir)
        $pythonArgs.Add("--words")
        $pythonArgs.Add($WordsPath)
        $pythonArgs.Add("--output-dir")
        $pythonArgs.Add($ReportDir)
        if ($CaseSensitive.IsPresent) {
            $pythonArgs.Add("--case-sensitive")
        }

        Write-StatusLine "Running direct sensitive-word checker."
        Add-ConsoleLogLine -Path $transcript -Line ("== Running direct sensitive-word check with: {0} ==" -f $candidate.Exe)
        $argArray = [string[]]$pythonArgs.ToArray()
        $previousErrorAction = $ErrorActionPreference
        try {
            $ErrorActionPreference = "Continue"
            & ([string]$candidate.Exe) @argArray 2>&1 | ForEach-Object {
                $line = [string]$_
                Add-ConsoleLogLine -Path $transcript -Line $line
                Write-ImportantConsoleLine -Line $line
            }
            $exitCode = [int]$LASTEXITCODE
        } catch {
            Write-Host "Direct verifier could not run with $($candidate.Exe): $($_.Exception.Message)"
            continue
        } finally {
            $ErrorActionPreference = $previousErrorAction
        }

        if ($exitCode -eq 5) {
            Write-Host "PyMuPDF is not available for $($candidate.Exe); trying another Python."
            continue
        }

        $summaryPath = Join-Path $ReportDir "sensitive_word_summary.json"
        if (Test-Path -LiteralPath $summaryPath) {
            $summary = Get-Content -LiteralPath $summaryPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not ($summary.PSObject.Properties.Name -contains "ExitCode")) {
                $summary | Add-Member -NotePropertyName ExitCode -NotePropertyValue $exitCode
            }
            return $summary
        }

        return [PSCustomObject]@{
            Status = $(if ($exitCode -eq 0) { "PASS" } elseif ($exitCode -eq 3) { "FAIL" } else { "ERROR" })
            Method = "PyMuPDF text extraction"
            CheckedPdfCount = 0
            SensitiveWordCount = 0
            MatchRowCount = 0
            ErrorCount = 0
            Csv = ""
            ExitCode = $exitCode
        }
    }

    Write-Host "No usable Python with PyMuPDF was found; using analysis fallback."
    return $null
}

function Invoke-WorkflowRun {
    param(
        [string]$Label,
        [string[]]$Arguments,
        [string]$RunRoot = ""
    )

    $workflow = Join-Path $PSScriptRoot "Run-PDFCommanderWorkflow.ps1"
    if ($RunRoot -eq "") {
        $runsRoot = Join-Path $PSScriptRoot "runs"
        New-Directory $runsRoot
        $RunRoot = Join-Path $runsRoot (Get-Date -Format "yyyyMMdd-HHmmss-fff")
    }
    New-Directory (Split-Path -Path $RunRoot -Parent)
    $transcript = Join-Path $RunRoot "workflow-console.log"

    Write-Host ""
    Write-Host "== $Label =="
    $started = Get-Date
    Write-StatusLine ("Starting workflow: {0}" -f $Label)
    $childArgs = New-Object System.Collections.Generic.List[string]
    foreach ($arg in $Arguments) {
        $childArgs.Add($arg)
    }
    $childArgs.Add("-RunRoot")
    $childArgs.Add($RunRoot)

    $exitCode = Invoke-ChildPowerShell -ScriptPath $workflow -Arguments ([string[]]$childArgs.ToArray()) -TranscriptPath $transcript
    Write-StatusLine ("Finished workflow: {0}; exit code {1}; elapsed {2}; log {3}" -f $Label, $exitCode, (Format-TimeSpanText ((Get-Date) - $started)), $transcript)

    if (-not (Test-Path -LiteralPath $RunRoot)) {
        throw "Workflow did not create expected run folder: $RunRoot. Console log: $transcript"
    }

    $manifestPath = Join-Path $RunRoot "manifest.csv"
    if ($exitCode -ne 0 -and -not (Test-Path -LiteralPath $manifestPath)) {
        throw "Workflow failed before writing manifest. Exit code: $exitCode. Console log: $transcript"
    }

    return [PSCustomObject]@{
        Label = $Label
        ExitCode = $exitCode
        RunDir = $RunRoot
        ConsoleLog = $transcript
    }
}

function Invoke-JobGenerator {
    param(
        [string]$AnalysisRunDir,
        [string]$JobsPath
    )

    $jobScript = Join-Path $PSScriptRoot "New-JobsFromAnalysis.ps1"
    $jobArgs = New-Object System.Collections.Generic.List[string]
    $jobArgs.Add("-RunDir")
    $jobArgs.Add($AnalysisRunDir)
    $jobArgs.Add("-OutputJobs")
    $jobArgs.Add($JobsPath)
    if ($PreferConservative.IsPresent) {
        $jobArgs.Add("-PreferConservative")
    }

    Write-Host ""
    Write-Host "== Generate jobs from analysis =="
    $started = Get-Date
    Write-StatusLine ("Generating jobs from analysis: {0}" -f $AnalysisRunDir)
    $transcript = $JobsPath + ".console.log"
    $exitCode = Invoke-ChildPowerShell -ScriptPath $jobScript -Arguments $jobArgs.ToArray() -TranscriptPath $transcript
    Write-StatusLine ("Finished job generation; exit code {0}; elapsed {1}; output {2}; log {3}" -f $exitCode, (Format-TimeSpanText ((Get-Date) - $started)), $JobsPath, $transcript)
    if ($exitCode -ne 0) {
        throw "Job generation failed with exit code $exitCode."
    }
    if (-not (Test-Path -LiteralPath $JobsPath)) {
        throw "Job generation did not create: $JobsPath"
    }
}

function Get-ArchiveKind {
    param([string]$Path)

    $headerKind = Get-ArchiveHeaderKind $Path
    $ext = [System.IO.Path]::GetExtension($Path).ToLowerInvariant()
    $extensionKind = ""
    if ($ext -eq ".zip") {
        $extensionKind = "zip"
    }
    if ($ext -eq ".7z") {
        $extensionKind = "7z"
    }

    if ($headerKind -ne "") {
        if ($extensionKind -ne "" -and $extensionKind -ne $headerKind) {
            Write-Host "Archive extension is $ext, but file header is $headerKind. Using detected type."
        }
        return $headerKind
    }

    if ($extensionKind -ne "") {
        return $extensionKind
    }

    throw "Unsupported archive type: $ext. Use .zip or .7z."
}

function Get-ArchiveHeaderKind {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        return ""
    }

    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $buffer = New-Object byte[] 8
        $read = $stream.Read($buffer, 0, $buffer.Length)
    } finally {
        $stream.Dispose()
    }

    if ($read -ge 6 -and
        $buffer[0] -eq 0x37 -and $buffer[1] -eq 0x7A -and
        $buffer[2] -eq 0xBC -and $buffer[3] -eq 0xAF -and
        $buffer[4] -eq 0x27 -and $buffer[5] -eq 0x1C) {
        return "7z"
    }

    if ($read -ge 4 -and $buffer[0] -eq 0x50 -and $buffer[1] -eq 0x4B) {
        if (($buffer[2] -eq 0x03 -and $buffer[3] -eq 0x04) -or
            ($buffer[2] -eq 0x05 -and $buffer[3] -eq 0x06) -or
            ($buffer[2] -eq 0x07 -and $buffer[3] -eq 0x08)) {
            return "zip"
        }
    }

    return ""
}

function Get-DefaultOutputArchivePath {
    param([string]$Path)

    $directory = Split-Path -Path $Path -Parent
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($Path)
    $ext = [System.IO.Path]::GetExtension($Path)
    return Join-Path $directory ($stem + "_dewatermarked" + $ext.ToLowerInvariant())
}

function Find-InputArchive {
    $archiveInput = Join-Path $PSScriptRoot "archive_input"
    New-Directory $archiveInput

    $archives = @()
    foreach ($root in @($archiveInput, $PSScriptRoot)) {
        $archives += Get-ChildItem -LiteralPath $root -File -ErrorAction SilentlyContinue |
            Where-Object {
                ($_.Extension -ieq ".zip" -or $_.Extension -ieq ".7z") -and
                ($_.BaseName -notmatch "_dewatermarked$")
            }
    }

    $archives = @($archives | Sort-Object LastWriteTimeUtc -Descending)
    if ($archives.Count -eq 0) {
        throw "No .zip or .7z file was found. Put one archive in archive_input, or specify -ArchivePath."
    }

    if ($archives.Count -gt 1) {
        Write-Host "Multiple archives found; using newest: $($archives[0].FullName)"
    }

    return $archives[0].FullName
}

function Find-SevenZip {
    $candidates = New-Object System.Collections.Generic.List[string]
    $candidates.Add((Join-Path $PSScriptRoot "tool\7z.exe"))
    $programFiles = [Environment]::GetEnvironmentVariable("ProgramFiles")
    $programFilesX86 = [Environment]::GetEnvironmentVariable("ProgramFiles(x86)")
    if ($programFiles) {
        $candidates.Add((Join-Path $programFiles "7-Zip\7z.exe"))
    }
    if ($programFilesX86) {
        $candidates.Add((Join-Path $programFilesX86 "7-Zip\7z.exe"))
    }

    foreach ($path in $candidates) {
        if (Test-Path -LiteralPath $path) {
            return $path
        }
    }

    foreach ($name in @("7z.exe", "7za.exe", "7zr.exe", "7z", "7za", "7zr")) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($null -ne $cmd) {
            return $cmd.Source
        }
    }

    throw "7-Zip was not found. Install 7-Zip or put 7z.exe in the tool folder to process .7z archives and advanced ZIP files."
}

function Invoke-SevenZip {
    param([string[]]$Arguments)

    $sevenZip = Find-SevenZip
    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $safeArguments = @($Arguments | ForEach-Object {
            if ([string]$_ -match '^-p.+') { "-p***" } else { [string]$_ }
        })
        Add-ConsoleLogLine -Path $script:SevenZipLogPath -Line ("== 7-Zip {0} ==" -f ($safeArguments -join " "))
        & $sevenZip @Arguments 2>&1 | ForEach-Object {
            $line = [string]$_
            Add-ConsoleLogLine -Path $script:SevenZipLogPath -Line $line
            Write-ImportantConsoleLine -Line $line
        }
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorAction
    }
    if ($exitCode -ne 0) {
        throw "7-Zip failed with exit code $exitCode."
    }
}

function Get-SevenZipArchiveInfo {
    param(
        [string]$ArchiveFull,
        [string]$Password = ""
    )

    try {
        $sevenZip = Find-SevenZip
    } catch {
        return $null
    }

    $arguments = New-Object System.Collections.Generic.List[string]
    $arguments.Add("l")
    $arguments.Add("-slt")
    if ($Password -ne "") {
        $arguments.Add("-p$Password")
    }
    $arguments.Add($ArchiveFull)

    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $argArray = [string[]]$arguments.ToArray()
        $output = & $sevenZip @argArray 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorAction
    }

    $type = ""
    $encrypted = $false
    $methods = New-Object System.Collections.Generic.List[string]
    foreach ($line in @($output)) {
        $text = [string]$line
        if ($text -match '^Type = (.+)$') {
            $type = $Matches[1].Trim().ToLowerInvariant()
        } elseif ($text -match '^Encrypted = \+$') {
            $encrypted = $true
        } elseif ($text -match '^Method = (.+)$') {
            $method = $Matches[1].Trim()
            if ($method -ne "") {
                $methods.Add($method)
            }
        }
    }

    return [PSCustomObject]@{
        Available = $true
        ExitCode = [int]$exitCode
        Type = $type
        Encrypted = $encrypted
        Methods = [string[]]$methods.ToArray()
    }
}

function Get-ZipExtractionPlan {
    param(
        [string]$ArchiveFull,
        [string]$Password = ""
    )

    if ($Password -ne "") {
        return [PSCustomObject]@{ UseSevenZip = $true; Reason = "password was supplied" }
    }

    $info = Get-SevenZipArchiveInfo -ArchiveFull $ArchiveFull
    if ($null -eq $info) {
        return [PSCustomObject]@{ UseSevenZip = $false; Reason = "7-Zip was not found" }
    }

    if ($info.ExitCode -ne 0) {
        return [PSCustomObject]@{ UseSevenZip = $true; Reason = "7-Zip is needed for reliable ZIP handling" }
    }

    if ($info.Type -ne "" -and $info.Type -ne "zip") {
        return [PSCustomObject]@{ UseSevenZip = $true; Reason = "detected archive type is $($info.Type)" }
    }

    if ($info.Encrypted) {
        return [PSCustomObject]@{ UseSevenZip = $true; Reason = "encrypted ZIP" }
    }

    $unsupportedMethods = @($info.Methods | Where-Object { $_ -match '(?i)deflate64|aes|lzma|bzip2|ppmd|xz|zstd' } | Select-Object -Unique)
    if ($unsupportedMethods.Count -gt 0) {
        $reason = "ZIP method: " + ($unsupportedMethods -join ", ")
        return [PSCustomObject]@{ UseSevenZip = $true; Reason = $reason }
    }

    return [PSCustomObject]@{ UseSevenZip = $true; Reason = "7-Zip recognized this ZIP" }
}

function Expand-ArchiveFile {
    param(
        [string]$ArchiveFull,
        [string]$DestinationDir,
        [string]$Kind,
        [string]$Password = ""
    )

    New-Directory $DestinationDir
    $started = Get-Date
    Write-StatusLine ("Extracting {0} archive: {1} ({2})" -f $Kind, $ArchiveFull, (Get-FileSizeText $ArchiveFull))
    try {
        if ($Kind -eq "zip") {
            $zipPlan = Get-ZipExtractionPlan -ArchiveFull $ArchiveFull -Password $Password
            if ($zipPlan.UseSevenZip) {
                Write-StatusLine ("Using 7-Zip for ZIP extraction ({0})." -f $zipPlan.Reason)
                if ($Password -ne "") {
                    Invoke-SevenZip -Arguments @("x", "-y", "-p$Password", "-o$DestinationDir", $ArchiveFull)
                } else {
                    Invoke-SevenZip -Arguments @("x", "-y", "-o$DestinationDir", $ArchiveFull)
                }
                return
            }

            if ($Password -ne "") {
                Invoke-SevenZip -Arguments @("x", "-y", "-p$Password", "-o$DestinationDir", $ArchiveFull)
                return
            }
            try {
                Expand-Archive -LiteralPath $ArchiveFull -DestinationPath $DestinationDir -Force
            } catch {
                Write-StatusLine "PowerShell built-in ZIP extraction could not handle this archive; switching to 7-Zip."
                Invoke-SevenZip -Arguments @("x", "-y", "-o$DestinationDir", $ArchiveFull)
            }
            return
        }

        if ($Password -ne "") {
            Invoke-SevenZip -Arguments @("x", "-y", "-p$Password", "-o$DestinationDir", $ArchiveFull)
        } else {
            Invoke-SevenZip -Arguments @("x", "-y", "-o$DestinationDir", $ArchiveFull)
        }
    } finally {
        Write-StatusLine ("Extraction step ended for {0}; elapsed {1}" -f (Split-Path -Leaf $ArchiveFull), (Format-TimeSpanText ((Get-Date) - $started)))
    }
}

function New-ArchiveFile {
    param(
        [string]$SourceDir,
        [string]$ArchiveFull,
        [string]$Kind,
        [string]$Password = ""
    )

    $parent = Split-Path -Path $ArchiveFull -Parent
    New-Directory $parent
    if (Test-Path -LiteralPath $ArchiveFull) {
        Remove-Item -LiteralPath $ArchiveFull -Force
    }

    $started = Get-Date
    Write-StatusLine ("Creating {0} archive: {1}" -f $Kind, $ArchiveFull)
    try {
        if ($Kind -eq "zip") {
            if ($Password -ne "") {
                Push-Location $SourceDir
                try {
                    Invoke-SevenZip -Arguments @("a", "-tzip", "-mem=AES256", "-p$Password", $ArchiveFull, ".")
                } finally {
                    Pop-Location
                }
                return
            }

            Add-Type -AssemblyName System.IO.Compression.FileSystem
            try {
                [System.IO.Compression.ZipFile]::CreateFromDirectory(
                    $SourceDir,
                    $ArchiveFull,
                    [System.IO.Compression.CompressionLevel]::Optimal,
                    $false,
                    [System.Text.Encoding]::UTF8
                )
            } catch [System.MissingMethodException] {
                $items = @(Get-ChildItem -LiteralPath $SourceDir -Force)
                if ($items.Count -eq 0) {
                    throw "Nothing to compress: $SourceDir"
                }
                Compress-Archive -LiteralPath ($items | ForEach-Object { $_.FullName }) -DestinationPath $ArchiveFull -Force
            }
            return
        }

        Push-Location $SourceDir
        try {
            if ($Password -ne "") {
                Invoke-SevenZip -Arguments @("a", "-t7z", "-mx=5", "-mhe=on", "-p$Password", $ArchiveFull, ".")
            } else {
                Invoke-SevenZip -Arguments @("a", "-t7z", "-mx=5", $ArchiveFull, ".")
            }
        } finally {
            Pop-Location
        }
    } finally {
        $sizeText = "not created"
        if (Test-Path -LiteralPath $ArchiveFull) {
            $sizeText = Get-FileSizeText $ArchiveFull
        }
        Write-StatusLine ("Archive creation step ended for {0}; elapsed {1}; output size {2}" -f (Split-Path -Leaf $ArchiveFull), (Format-TimeSpanText ((Get-Date) - $started)), $sizeText)
    }
}

function Copy-DirectoryContents {
    param(
        [string]$SourceDir,
        [string]$DestinationDir
    )

    New-Directory $DestinationDir
    foreach ($item in Get-ChildItem -LiteralPath $SourceDir -Force) {
        Copy-Item -LiteralPath $item.FullName -Destination $DestinationDir -Recurse -Force
    }
}

function Initialize-SensitiveWordsFile {
    param([string]$Path)

    if (Test-Path -LiteralPath $Path) {
        return
    }

    $parent = Split-Path -Path $Path -Parent
    if ($parent -ne "") {
        New-Directory $parent
    }

    @(
        "# One sensitive word or phrase per line.",
        "# Lines starting with # are ignored.",
        "# Save this file as UTF-8 for non-ASCII terms.",
        ""
    ) | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Read-SensitiveWords {
    param([string]$Path)

    Initialize-SensitiveWordsFile $Path
    $words = New-Object System.Collections.Generic.List[string]
    foreach ($line in Get-Content -LiteralPath $Path -Encoding UTF8) {
        $word = [string]$line
        $word = $word.Trim()
        if ($word -eq "") {
            continue
        }
        if ($word.StartsWith("#")) {
            continue
        }
        if (-not $words.Contains($word)) {
            $words.Add($word)
        }
    }

    return [string[]]$words.ToArray()
}

function Get-OccurrenceCount {
    param(
        [string]$Text,
        [string]$Needle
    )

    if ([string]::IsNullOrEmpty($Text) -or [string]::IsNullOrEmpty($Needle)) {
        return 0
    }

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    if ($CaseSensitive.IsPresent) {
        $comparison = [System.StringComparison]::Ordinal
    }

    $count = 0
    $offset = 0
    while ($true) {
        $found = $Text.IndexOf($Needle, $offset, $comparison)
        if ($found -lt 0) {
            break
        }
        $count++
        $offset = $found + [Math]::Max(1, $Needle.Length)
        if ($offset -ge $Text.Length) {
            break
        }
    }

    return $count
}

function Write-EmptyCsv {
    param(
        [string]$Path,
        [string[]]$Fields
    )

    ($Fields -join ",") | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Get-ManifestStatusCounts {
    param([string]$ManifestPath)

    $counts = @{}
    if (-not (Test-Path -LiteralPath $ManifestPath)) {
        return $counts
    }

    foreach ($row in @(Import-Csv -LiteralPath $ManifestPath)) {
        $status = [string]$row.Status
        if ($status -eq "") {
            $status = "Unknown"
        }
        if (-not $counts.ContainsKey($status)) {
            $counts[$status] = 0
        }
        $counts[$status] = [int]$counts[$status] + 1
    }

    return $counts
}

function Normalize-JobSourceKey {
    param([string]$Path)

    if ($Path -eq "") {
        return ""
    }
    return $Path.Replace("/", "\").Trim().ToLowerInvariant()
}

function Get-JobReasonMaps {
    param([string]$JobsPath)

    $sourceReasons = @{}
    $leafReasons = @{}
    $leafCounts = @{}

    if (-not (Test-Path -LiteralPath $JobsPath)) {
        return [PSCustomObject]@{
            SourceReasons = $sourceReasons
            LeafReasons = $leafReasons
            LeafCounts = $leafCounts
        }
    }

    try {
        $payload = Get-Content -LiteralPath $JobsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($job in @($payload.jobs)) {
            $source = [string]$job.source
            $reason = [string]$job.reason
            $key = Normalize-JobSourceKey $source
            if ($key -ne "" -and -not $sourceReasons.ContainsKey($key)) {
                $sourceReasons[$key] = $reason
            }

            $leaf = (Split-Path -Path $source -Leaf).ToLowerInvariant()
            if ($leaf -ne "") {
                if (-not $leafCounts.ContainsKey($leaf)) {
                    $leafCounts[$leaf] = 0
                    $leafReasons[$leaf] = $reason
                }
                $leafCounts[$leaf] = [int]$leafCounts[$leaf] + 1
            }
        }
    } catch {
    }

    return [PSCustomObject]@{
        SourceReasons = $sourceReasons
        LeafReasons = $leafReasons
        LeafCounts = $leafCounts
    }
}

function Get-JobReasonForManifestRow {
    param(
        $Row,
        $ReasonMaps
    )

    foreach ($path in @([string]$Row.SourceRelative, [string]$Row.Source)) {
        $key = Normalize-JobSourceKey $path
        if ($key -ne "" -and $ReasonMaps.SourceReasons.ContainsKey($key)) {
            return [string]$ReasonMaps.SourceReasons[$key]
        }
    }

    $leaf = (Split-Path -Path ([string]$Row.SourceRelative) -Leaf).ToLowerInvariant()
    if ($leaf -ne "" -and $ReasonMaps.LeafCounts.ContainsKey($leaf) -and [int]$ReasonMaps.LeafCounts[$leaf] -eq 1) {
        return [string]$ReasonMaps.LeafReasons[$leaf]
    }

    return ""
}

function Get-ProcessingIssueRows {
    param(
        [string]$ArchiveScope,
        [string]$ProcessManifestPath,
        [string]$JobsPath
    )

    $rows = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $ProcessManifestPath)) {
        return @($rows.ToArray())
    }

    $reasonMaps = Get-JobReasonMaps -JobsPath $JobsPath
    foreach ($row in @(Import-Csv -LiteralPath $ProcessManifestPath)) {
        $status = [string]$row.Status
        $recipe = [string]$row.Recipe
        $outputPdf = [string]$row.OutputPdf
        $issueType = ""

        if ($status -in @("CommandFailed", "MissingSource", "UnknownRecipe", "ProcessedNoPdfDetected", "UnsupportedEncryption", "UnsupportedPdfSecurityMetadata")) {
            $issueType = $status
        } elseif ($status -eq "Analyzed" -and $recipe -eq "analyze") {
            $issueType = "AnalyzeOnlyNoDewatermarkRecipe"
        } elseif ($status -eq "ProcessedUnchanged") {
            $issueType = "ProcessedButUnchanged"
        } elseif ($outputPdf -eq "" -and $status -ne "Planned") {
            $issueType = "NoOutputPdf"
        }

        if ($issueType -eq "") {
            continue
        }

        $rows.Add([PSCustomObject]@{
            ArchiveScope = $ArchiveScope
            SourceRelative = [string]$row.SourceRelative
            Status = $status
            IssueType = $issueType
            Recipe = $recipe
            ExitCode = [string]$row.ExitCode
            Reason = (Get-JobReasonForManifestRow -Row $row -ReasonMaps $reasonMaps)
            Message = [string]$row.Message
            OutputPdf = $outputPdf
            LogFile = [string]$row.LogFile
            ProcessManifest = $ProcessManifestPath
            JobsFile = $JobsPath
        }) | Out-Null
    }

    return @($rows.ToArray())
}

function Write-ProcessingIssuesReport {
    param(
        $Rows,
        [string]$Path
    )

    $fields = @("ArchiveScope", "SourceRelative", "Status", "IssueType", "Recipe", "ExitCode", "Reason", "Message", "OutputPdf", "LogFile", "ProcessManifest", "JobsFile")
    New-Directory (Split-Path -Path $Path -Parent)
    $rowsArray = @($Rows)
    if ($rowsArray.Count -eq 0) {
        Write-EmptyCsv -Path $Path -Fields $fields
        return
    }

    $rowsArray | Select-Object $fields | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
}

function Get-BlockingManifestStatusCount {
    param([hashtable]$StatusCounts)

    $blocking = 0
    foreach ($status in @("CommandFailed", "MissingSource", "UnknownRecipe", "UnsupportedEncryption", "UnsupportedPdfSecurityMetadata")) {
        if ($StatusCounts.ContainsKey($status)) {
            $blocking += [int]$StatusCounts[$status]
        }
    }
    return $blocking
}

function Test-SensitiveWordsInAnalysis {
    param(
        [string]$VerifyRunDir,
        [string[]]$Words,
        [string]$ReportDir
    )

    New-Directory $ReportDir
    $manifestPath = Join-Path $VerifyRunDir "manifest.csv"
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        throw "Verification manifest not found: $manifestPath"
    }

    $manifest = @(Import-Csv -LiteralPath $manifestPath)
    $rows = New-Object System.Collections.Generic.List[object]
    $fields = @("SourceRelative", "SensitiveWord", "Occurrences", "EvidenceFiles", "Status")

    foreach ($manifestRow in $manifest) {
        $sourceRelative = [string]$manifestRow.SourceRelative
        $analysisDir = [string]$manifestRow.AnalysisDir
        if ($analysisDir -eq "" -or -not (Test-Path -LiteralPath $analysisDir)) {
            continue
        }

        $counts = @{}
        $evidence = @{}
        foreach ($word in $Words) {
            $counts[$word] = 0
            $evidence[$word] = New-Object System.Collections.Generic.List[string]
        }

        foreach ($file in Get-ChildItem -LiteralPath $analysisDir -File -Recurse) {
            if ($file.Extension -ieq ".pdf" -or $file.Extension -ieq ".exe") {
                continue
            }
            if ($file.Length -gt 52428800) {
                continue
            }

            $text = Read-TextLoose $file.FullName
            foreach ($word in $Words) {
                $count = Get-OccurrenceCount -Text $text -Needle $word
                if ($count -le 0) {
                    continue
                }

                $counts[$word] = [int]$counts[$word] + $count
                if ($evidence[$word].Count -lt 8) {
                    $evidence[$word].Add((Get-RelativePath -BasePath $VerifyRunDir -FullPath $file.FullName))
                }
            }
        }

        foreach ($word in $Words) {
            if ([int]$counts[$word] -le 0) {
                continue
            }

            $rows.Add([PSCustomObject]@{
                SourceRelative = $sourceRelative
                SensitiveWord = $word
                Occurrences = [int]$counts[$word]
                EvidenceFiles = ($evidence[$word].ToArray() -join "; ")
                Status = "Found"
            })
        }
    }

    $csvPath = Join-Path $ReportDir "sensitive_word_check.csv"
    if ($rows.Count -gt 0) {
        $rows | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8
    } else {
        Write-EmptyCsv -Path $csvPath -Fields $fields
    }

    $summary = [PSCustomObject]@{
        Status = $(if ($rows.Count -eq 0) { "PASS" } else { "FAIL" })
        Method = "PDFCommander analysis scan"
        CheckedPdfCount = $manifest.Count
        SensitiveWordCount = $Words.Count
        MatchRowCount = $rows.Count
        ErrorCount = 0
        Csv = $csvPath
        VerificationRun = $VerifyRunDir
        ExitCode = $(if ($rows.Count -eq 0) { 0 } else { 3 })
    }

    $summaryPath = Join-Path $ReportDir "sensitive_word_summary.json"
    $summary | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $summaryPath -Encoding UTF8

    $textPath = Join-Path $ReportDir "sensitive_word_summary.txt"
    @(
        "Status: $($summary.Status)",
        "Checked PDFs: $($summary.CheckedPdfCount)",
        "Sensitive words configured: $($summary.SensitiveWordCount)",
        "Rows with remaining sensitive words: $($summary.MatchRowCount)",
        "CSV: $csvPath",
        "Verification run: $VerifyRunDir"
    ) | Set-Content -LiteralPath $textPath -Encoding UTF8

    return $summary
}

function New-ArchiveScopeStats {
    param(
        [string]$ArchivePath,
        [string]$OutputPath,
        [string]$ArchiveKind,
        [string]$ScopeDir,
        [int]$Depth
    )

    return [PSCustomObject]@{
        ArchivePath = $ArchivePath
        OutputPath = $OutputPath
        ArchiveKind = $ArchiveKind
        ScopeDir = $ScopeDir
        Depth = $Depth
        DirectPdfCount = 0
        NestedArchiveCount = 0
        TotalPdfCount = 0
        ProcessedPdfCopiedCount = 0
        AnalysisRun = ""
        ProcessRun = ""
        JobsFile = ""
        AnalysisStatusCounts = @{}
        ProcessStatusCounts = @{}
        BlockingStatusCount = 0
        ProcessingIssues = (New-Object System.Collections.Generic.List[object])
    }
}

function Add-StatusCounts {
    param(
        [hashtable]$Left,
        [hashtable]$Right
    )

    foreach ($key in $Right.Keys) {
        if (-not $Left.ContainsKey($key)) {
            $Left[$key] = 0
        }
        $Left[$key] = [int]$Left[$key] + [int]$Right[$key]
    }
}

function Add-ScopeStats {
    param(
        $Target,
        $Child
    )

    $Target.TotalPdfCount = [int]$Target.TotalPdfCount + [int]$Child.TotalPdfCount
    $Target.NestedArchiveCount = [int]$Target.NestedArchiveCount + [int]$Child.NestedArchiveCount
    $Target.ProcessedPdfCopiedCount = [int]$Target.ProcessedPdfCopiedCount + [int]$Child.ProcessedPdfCopiedCount
    $Target.BlockingStatusCount = [int]$Target.BlockingStatusCount + [int]$Child.BlockingStatusCount
    foreach ($issue in @($Child.ProcessingIssues)) {
        $Target.ProcessingIssues.Add($issue) | Out-Null
    }
}

function Invoke-DewatermarkDirectory {
    param(
        [string]$InputDir,
        [string]$PackageDir,
        [string]$ScopeDir,
        [string]$ScopeLabel,
        [switch]$Recursive
    )

    $result = [PSCustomObject]@{
        DirectPdfCount = 0
        ProcessedPdfCopiedCount = 0
        AnalysisRun = ""
        ProcessRun = ""
        JobsFile = ""
        AnalysisStatusCounts = @{}
        ProcessStatusCounts = @{}
        BlockingStatusCount = 0
        ProcessingIssues = (New-Object System.Collections.Generic.List[object])
    }

    $recurseFlag = [bool]$Recursive.IsPresent
    $pdfs = @(Get-ChildItem -LiteralPath $InputDir -File -Filter "*.pdf" -Recurse:$recurseFlag)
    $result.DirectPdfCount = $pdfs.Count
    if ($pdfs.Count -eq 0) {
        return $result
    }

    Write-Host ""
    $pdfBytes = Get-FileListSize $pdfs
    Write-Host "PDF files in this archive level: $($pdfs.Count) ($((Format-ByteSize $pdfBytes)))"
    Write-StatusLine ("Preparing PDF workflow for {0}: {1} PDFs, {2}" -f $ScopeLabel, $pdfs.Count, (Format-ByteSize $pdfBytes))

    $commonWorkflowArgs = New-Object System.Collections.Generic.List[string]
    if (-not $KeepWork.IsPresent) {
        $commonWorkflowArgs.Add("-RemoveWork")
    }

    $analysisArgs = New-Object System.Collections.Generic.List[string]
    $analysisArgs.Add("-InputDir")
    $analysisArgs.Add($InputDir)
    $analysisArgs.Add("-Recipe")
    $analysisArgs.Add("analyze")
    if ($Recursive.IsPresent) {
        $analysisArgs.Add("-Recursive")
    }
    foreach ($arg in $commonWorkflowArgs) {
        $analysisArgs.Add($arg)
    }

    $workflowRunRoot = Join-Path $ScopeDir "workflow_runs"
    $analysisRunRoot = Join-Path $workflowRunRoot "analysis"
    $processRunRoot = Join-Path $workflowRunRoot "process"

    $analysisRun = Invoke-WorkflowRun -Label "Analyze $ScopeLabel" -Arguments $analysisArgs.ToArray() -RunRoot $analysisRunRoot
    $analysisManifest = Join-Path $analysisRun.RunDir "manifest.csv"
    if (-not (Test-Path -LiteralPath $analysisManifest)) {
        throw "Analysis manifest was not created: $analysisManifest"
    }
    $analysisStatusCounts = Get-ManifestStatusCounts -ManifestPath $analysisManifest

    Start-Sleep -Milliseconds 1200

    $jobsPath = Join-Path $ScopeDir "jobs.generated.json"
    Invoke-JobGenerator -AnalysisRunDir $analysisRun.RunDir -JobsPath $jobsPath

    $processArgs = New-Object System.Collections.Generic.List[string]
    $processArgs.Add("-InputDir")
    $processArgs.Add($InputDir)
    $processArgs.Add("-Jobs")
    $processArgs.Add($jobsPath)
    if ($Recursive.IsPresent) {
        $processArgs.Add("-Recursive")
    }
    foreach ($arg in $commonWorkflowArgs) {
        $processArgs.Add($arg)
    }

    $processRun = Invoke-WorkflowRun -Label "Run dewatermark jobs for $ScopeLabel" -Arguments $processArgs.ToArray() -RunRoot $processRunRoot
    $processManifest = Join-Path $processRun.RunDir "manifest.csv"
    $processStatusCounts = Get-ManifestStatusCounts -ManifestPath $processManifest

    $processedOutputRoot = Join-Path $processRun.RunDir "output"
    $replacedCount = 0
    if (Test-Path -LiteralPath $processedOutputRoot) {
        foreach ($processedPdf in Get-ChildItem -LiteralPath $processedOutputRoot -File -Filter "*.pdf" -Recurse:$recurseFlag) {
            $relative = Get-RelativePath -BasePath $processedOutputRoot -FullPath $processedPdf.FullName
            $destination = Join-Path $PackageDir $relative
            New-Directory (Split-Path -Path $destination -Parent)
            Copy-Item -LiteralPath $processedPdf.FullName -Destination $destination -Force
            $replacedCount++
        }
    }

    $result.ProcessedPdfCopiedCount = $replacedCount
    $result.AnalysisRun = $analysisRun.RunDir
    $result.ProcessRun = $processRun.RunDir
    $result.JobsFile = $jobsPath
    $result.AnalysisStatusCounts = $analysisStatusCounts
    $result.ProcessStatusCounts = $processStatusCounts
    $result.BlockingStatusCount = (Get-BlockingManifestStatusCount -StatusCounts $analysisStatusCounts) + (Get-BlockingManifestStatusCount -StatusCounts $processStatusCounts)
    foreach ($issue in @(Get-ProcessingIssueRows -ArchiveScope $ScopeLabel -ProcessManifestPath $processManifest -JobsPath $jobsPath)) {
        $result.ProcessingIssues.Add($issue) | Out-Null
    }

    Write-Host "Processed PDFs copied at this archive level: $replacedCount"
    return $result
}

function Invoke-ArchiveScope {
    param(
        [string]$ArchiveFull,
        [string]$OutputFull,
        [string]$ScopeDir,
        [int]$Depth,
        [string]$Password = ""
    )

    $archiveKind = Get-ArchiveKind $ArchiveFull
    $extractDir = Join-Path $ScopeDir "extracted"
    $packageDir = Join-Path $ScopeDir "package"
    New-Directory $extractDir
    New-Directory $packageDir

    $stats = New-ArchiveScopeStats -ArchivePath $ArchiveFull -OutputPath $OutputFull -ArchiveKind $archiveKind -ScopeDir $ScopeDir -Depth $Depth

    Write-Host ""
    Write-Host "== Archive level $Depth =="
    Write-Host "Input:  $ArchiveFull"
    Write-Host "Output: $OutputFull"
    Write-StatusLine ("Archive level {0} started: {1} ({2}, {3})" -f $Depth, (Split-Path -Leaf $ArchiveFull), $archiveKind, (Get-FileSizeText $ArchiveFull))

    Expand-ArchiveFile -ArchiveFull $ArchiveFull -DestinationDir $extractDir -Kind $archiveKind -Password $Password
    $copyStarted = Get-Date
    Write-StatusLine ("Copying extracted files into repackaging tree: {0}" -f $packageDir)
    Copy-DirectoryContents -SourceDir $extractDir -DestinationDir $packageDir
    Write-StatusLine ("Finished repackaging tree copy; elapsed {0}" -f (Format-TimeSpanText ((Get-Date) - $copyStarted)))

    $nestedArchives = @(Get-ChildItem -LiteralPath $extractDir -File -Recurse |
        Where-Object {
            ($_.Extension -ieq ".zip" -or $_.Extension -ieq ".7z") -and
            -not ($_.FullName -ieq $ArchiveFull)
        } |
        Sort-Object FullName)

    $stats.NestedArchiveCount = $nestedArchives.Count
    Write-StatusLine ("Nested archives found at level {0}: {1}" -f $Depth, $nestedArchives.Count)
    $nestedIndex = 0
    foreach ($nested in $nestedArchives) {
        $nestedIndex++
        $relativeNested = Get-RelativePath -BasePath $extractDir -FullPath $nested.FullName
        $nestedOutput = Join-Path $packageDir $relativeNested
        $nestedScope = Join-Path $ScopeDir ("nested_{0:D4}" -f $nestedIndex)
        New-Directory $nestedScope

        Write-StatusLine ("Processing nested archive {0}/{1}: {2} ({3})" -f $nestedIndex, $nestedArchives.Count, $relativeNested, (Get-FileSizeText $nested.FullName))
        $childStats = Invoke-ArchiveScope -ArchiveFull $nested.FullName -OutputFull $nestedOutput -ScopeDir $nestedScope -Depth ($Depth + 1)
        Add-ScopeStats -Target $stats -Child $childStats
    }

    $direct = Invoke-DewatermarkDirectory -InputDir $extractDir -PackageDir $packageDir -ScopeDir $ScopeDir -ScopeLabel ([System.IO.Path]::GetFileName($ArchiveFull)) -Recursive
    $stats.DirectPdfCount = $direct.DirectPdfCount
    $stats.TotalPdfCount = [int]$stats.TotalPdfCount + [int]$direct.DirectPdfCount
    $stats.ProcessedPdfCopiedCount = [int]$stats.ProcessedPdfCopiedCount + [int]$direct.ProcessedPdfCopiedCount
    $stats.AnalysisRun = $direct.AnalysisRun
    $stats.ProcessRun = $direct.ProcessRun
    $stats.JobsFile = $direct.JobsFile
    $stats.AnalysisStatusCounts = $direct.AnalysisStatusCounts
    $stats.ProcessStatusCounts = $direct.ProcessStatusCounts
    $stats.BlockingStatusCount = [int]$stats.BlockingStatusCount + [int]$direct.BlockingStatusCount
    foreach ($issue in @($direct.ProcessingIssues)) {
        $stats.ProcessingIssues.Add($issue) | Out-Null
    }

    New-ArchiveFile -SourceDir $packageDir -ArchiveFull $OutputFull -Kind $archiveKind -Password $Password
    Write-StatusLine ("Archive level {0} finished: {1}" -f $Depth, (Split-Path -Leaf $ArchiveFull))
    return $stats
}

function Copy-FinalFilesForVerification {
    param(
        [string]$SourceDir,
        [string]$DestinationDir,
        [string]$ScratchDir,
        [string]$Prefix,
        [ref]$Counter
    )

    New-Directory $DestinationDir
    New-Directory $ScratchDir

    $checkExtensions = @(".pdf", ".xlsx", ".xlsm", ".xltx", ".xltm")
    foreach ($file in Get-ChildItem -LiteralPath $SourceDir -File -Recurse) {
        if ($checkExtensions -notcontains $file.Extension.ToLowerInvariant()) {
            continue
        }

        $relative = Get-RelativePath -BasePath $SourceDir -FullPath $file.FullName
        $destRelative = $relative
        if ($Prefix -ne "") {
            $destRelative = Join-Path $Prefix $relative
        }
        $dest = Join-Path $DestinationDir $destRelative
        New-Directory (Split-Path -Path $dest -Parent)
        Copy-Item -LiteralPath $file.FullName -Destination $dest -Force
        $Counter.Value = [int]$Counter.Value + 1
        if ($Counter.Value -gt 0 -and ($Counter.Value % 250) -eq 0) {
            Write-StatusLine ("Staged {0} files for sensitive-word verification..." -f $Counter.Value)
        }
    }

    $nestedArchives = @(Get-ChildItem -LiteralPath $SourceDir -File -Recurse |
        Where-Object { $_.Extension -ieq ".zip" -or $_.Extension -ieq ".7z" } |
        Sort-Object FullName)

    $index = 0
    foreach ($nested in $nestedArchives) {
        $index++
        $relativeArchive = Get-RelativePath -BasePath $SourceDir -FullPath $nested.FullName
        $childPrefix = $relativeArchive
        if ($Prefix -ne "") {
            $childPrefix = Join-Path $Prefix $relativeArchive
        }

        $childScratch = Join-Path $ScratchDir ("nested_verify_{0:D4}" -f $index)
        $childExtract = Join-Path $childScratch "extracted"
        New-Directory $childExtract
        Write-StatusLine ("Extracting nested archive for sensitive-word verification {0}/{1}: {2}" -f $index, $nestedArchives.Count, $relativeArchive)
        Expand-ArchiveFile -ArchiveFull $nested.FullName -DestinationDir $childExtract -Kind (Get-ArchiveKind $nested.FullName)
        Copy-FinalFilesForVerification -SourceDir $childExtract -DestinationDir $DestinationDir -ScratchDir $childScratch -Prefix $childPrefix -Counter $Counter
    }
}

$workflowScript = Join-Path $PSScriptRoot "Run-PDFCommanderWorkflow.ps1"
$jobScript = Join-Path $PSScriptRoot "New-JobsFromAnalysis.ps1"
if (-not (Test-Path -LiteralPath $workflowScript)) {
    throw "Run-PDFCommanderWorkflow.ps1 was not found in: $PSScriptRoot"
}
if (-not (Test-Path -LiteralPath $jobScript)) {
    throw "New-JobsFromAnalysis.ps1 was not found in: $PSScriptRoot"
}

if ($ArchivePath -eq "") {
    $ArchivePath = Find-InputArchive
}

$archiveFull = Resolve-WorkflowPath $ArchivePath
if (-not (Test-Path -LiteralPath $archiveFull)) {
    throw "Archive not found: $archiveFull"
}

$archiveKind = Get-ArchiveKind $archiveFull
if ($OutputArchivePath -eq "") {
    $OutputArchivePath = Get-DefaultOutputArchivePath $archiveFull
}
$outputFull = Resolve-WorkflowPath $OutputArchivePath

if ($PromptForArchivePassword.IsPresent -and $ArchivePassword -eq "") {
    $ArchivePassword = Read-PlainArchivePassword
}

if ([System.IO.Path]::GetFullPath($archiveFull) -ieq [System.IO.Path]::GetFullPath($outputFull)) {
    throw "Output archive must not be the same file as the input archive."
}

if (Test-Path -LiteralPath $outputFull) { throw "Output archive already exists. Choose a new path." }

$sensitiveFull = Resolve-WorkflowPath $SensitiveWordsPath
Initialize-SensitiveWordsFile $sensitiveFull

$timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
$archiveRunRoot = Join-Path $PSScriptRoot (Join-Path "archive_runs" $timestamp)
$topScopeRoot = Join-Path $archiveRunRoot "top_archive"
$finalExtractRoot = Join-Path $archiveRunRoot "final_output_tree"
$verificationFileRoot = Join-Path $archiveRunRoot "final_files_for_sensitive_check"
$verificationScratchRoot = Join-Path $archiveRunRoot "final_nested_verify_work"
$reportsRoot = Join-Path $archiveRunRoot "reports"
New-Directory $archiveRunRoot
New-Directory $topScopeRoot
New-Directory $finalExtractRoot
New-Directory $verificationFileRoot
New-Directory $verificationScratchRoot
New-Directory $reportsRoot
$script:SevenZipLogPath = Join-Path $archiveRunRoot "sevenzip-console.log"

Write-Host "Archive run: $archiveRunRoot"
Write-Host "Input archive: $archiveFull"
Write-Host "Output archive: $outputFull"
Write-Host "Sensitive words file: $sensitiveFull"
Write-StatusLine ("Archive workflow started. Input size: {0}" -f (Get-FileSizeText $archiveFull))
if ($ArchivePassword -ne "") {
    Write-Host "Archive password: supplied for outer archive only"
}

$scopeStats = Invoke-ArchiveScope -ArchiveFull $archiveFull -OutputFull $outputFull -ScopeDir $topScopeRoot -Depth 0 -Password $ArchivePassword

if ([int]$scopeStats.TotalPdfCount -eq 0) {
    throw "No PDF files were found inside the archive or nested archives."
}

Write-Host ""
Write-Host "Total PDFs found across archive tree: $($scopeStats.TotalPdfCount)"
Write-Host "Processed PDFs copied across archive tree: $($scopeStats.ProcessedPdfCopiedCount)"
Write-Host "Nested archives processed: $($scopeStats.NestedArchiveCount)"
$processingIssuesPath = Join-Path $reportsRoot "dewatermark_processing_issues.csv"
$processingIssueRows = @($scopeStats.ProcessingIssues)
Write-ProcessingIssuesReport -Rows $processingIssueRows -Path $processingIssuesPath
if ($processingIssueRows.Count -gt 0) {
    Write-Host "Dewatermark processing warnings: $($processingIssueRows.Count)"
    Write-Host "Dewatermark processing issues CSV: $processingIssuesPath"
} else {
    Write-Host "Dewatermark processing warnings: 0"
}

Write-StatusLine "Preparing final output tree for sensitive-word verification."
Expand-ArchiveFile -ArchiveFull $outputFull -DestinationDir $finalExtractRoot -Kind $archiveKind -Password $ArchivePassword
$verificationFileCount = 0
Copy-FinalFilesForVerification -SourceDir $finalExtractRoot -DestinationDir $verificationFileRoot -ScratchDir $verificationScratchRoot -Prefix "" -Counter ([ref]$verificationFileCount)
Write-Host "Files staged for sensitive-word check, including nested archives: $verificationFileCount"

$sensitiveSummary = $null
$verifyRun = $null
$words = @()
if (-not $NoSensitiveCheck.IsPresent) {
    $words = @(Read-SensitiveWords $sensitiveFull)
    if ($words.Count -eq 0) {
        Write-Host ""
        Write-Host "Sensitive-word check skipped because no words are configured."
        Write-Host "Edit this file and rerun to enable it: $sensitiveFull"
    } else {
        Write-StatusLine ("Checking sensitive words in {0} staged files." -f $verificationFileCount)
        $sensitiveSummary = Invoke-DirectSensitiveWordCheck -InputDir $verificationFileRoot -WordsPath $sensitiveFull -ReportDir $reportsRoot
        if ($null -eq $sensitiveSummary) {
            Start-Sleep -Milliseconds 1200
            $commonWorkflowArgs = New-Object System.Collections.Generic.List[string]
            if (-not $KeepWork.IsPresent) {
                $commonWorkflowArgs.Add("-RemoveWork")
            }
            $verifyArgs = New-Object System.Collections.Generic.List[string]
            $verifyArgs.Add("-InputDir")
            $verifyArgs.Add($verificationFileRoot)
            $verifyArgs.Add("-Recipe")
            $verifyArgs.Add("analyze")
            $verifyArgs.Add("-Recursive")
            foreach ($arg in $commonWorkflowArgs) {
                $verifyArgs.Add($arg)
            }

            $verifyRunRoot = Join-Path $archiveRunRoot "workflow_runs\verify_sensitive_words"
            $verifyRun = Invoke-WorkflowRun -Label "Verify sensitive words in final PDFs" -Arguments $verifyArgs.ToArray() -RunRoot $verifyRunRoot
            $sensitiveSummary = Test-SensitiveWordsInAnalysis -VerifyRunDir $verifyRun.RunDir -Words $words -ReportDir $reportsRoot
        }
        Write-Host "Sensitive-word status: $($sensitiveSummary.Status)"
        Write-Host "Sensitive-word CSV: $($sensitiveSummary.Csv)"
    }
}

$archiveSummary = [PSCustomObject]@{
    CreatedAt = (Get-Date -Format o)
    InputArchive = $archiveFull
    OutputArchive = $outputFull
    ArchiveKind = $archiveKind
    ArchiveRun = $archiveRunRoot
    SevenZipConsoleLog = $script:SevenZipLogPath
    TotalPdfCount = $scopeStats.TotalPdfCount
    DirectTopLevelPdfCount = $scopeStats.DirectPdfCount
    NestedArchiveCount = $scopeStats.NestedArchiveCount
    ProcessedPdfCopiedCount = $scopeStats.ProcessedPdfCopiedCount
    DewatermarkProcessingStatus = $(if ($processingIssueRows.Count -eq 0) { "PASS" } else { "WARN" })
    DewatermarkProcessingIssueCount = $processingIssueRows.Count
    DewatermarkProcessingIssuesCsv = $processingIssuesPath
    SensitiveCheckFileRoot = $verificationFileRoot
    SensitiveCheckFileCount = $verificationFileCount
    SensitiveCheckPdfRoot = $verificationFileRoot
    SensitiveCheckPdfCount = $verificationFileCount
    TopAnalysisRun = $scopeStats.AnalysisRun
    TopJobsFile = $scopeStats.JobsFile
    TopProcessRun = $scopeStats.ProcessRun
    TopAnalysisStatusCounts = $scopeStats.AnalysisStatusCounts
    TopProcessStatusCounts = $scopeStats.ProcessStatusCounts
    BlockingStatusCount = $scopeStats.BlockingStatusCount
    SensitiveWordsFile = $sensitiveFull
    SensitiveWordCount = $words.Count
    SensitiveCheckStatus = $(if ($null -eq $sensitiveSummary) { "SKIPPED" } else { $sensitiveSummary.Status })
    SensitiveCheckMethod = $(if ($null -eq $sensitiveSummary) { "" } elseif ($sensitiveSummary.PSObject.Properties.Name -contains "Method") { $sensitiveSummary.Method } else { "" })
    SensitiveCheckCsv = $(if ($null -eq $sensitiveSummary) { "" } else { $sensitiveSummary.Csv })
    SensitiveCheckConsoleLog = (Join-Path $reportsRoot "sensitive_word_console.log")
    VerifyRun = $(if ($null -eq $verifyRun) { "" } else { $verifyRun.RunDir })
}

$archiveSummaryPath = Join-Path $archiveRunRoot "archive_summary.json"
$archiveSummary | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $archiveSummaryPath -Encoding UTF8

Write-Host ""
Write-Host "Done."
Write-Host "Output archive: $outputFull"
Write-Host "Archive summary: $archiveSummaryPath"
Write-Host "Reports: $reportsRoot"

$finalExitCode = 0
if ([int]$scopeStats.BlockingStatusCount -gt 0) {
    $finalExitCode = 1
}
if ($null -ne $verifyRun -and $verifyRun.ExitCode -ne 0) {
    $finalExitCode = 1
}
if ($null -ne $sensitiveSummary -and ($sensitiveSummary.PSObject.Properties.Name -contains "ExitCode") -and [int]$sensitiveSummary.ExitCode -eq 4) {
    $finalExitCode = 1
}
if ($null -ne $sensitiveSummary -and $sensitiveSummary.Status -eq "FAIL" -and -not $AllowSensitiveMatches.IsPresent) {
    $finalExitCode = 3
}

exit $finalExitCode
