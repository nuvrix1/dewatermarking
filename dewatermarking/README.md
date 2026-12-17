# PDF batch dewatermarking

Use these Windows PowerShell scripts with copies of PDFs you have permission to modify. The workflow stages a separate copy for each job, analyzes its contents and recommends a recipe. A recommendation can remove legitimate text, figures, form fields or links. Check the jobs and compare the output with the original.

## Single files and directories

Supply a compatible PDFCommander executable in `tool\PDFCommander.exe` and install the runtime it requires. Put PDF copies in `input`. Run these commands in the script directory.

```powershell
.\Run-PDFCommanderWorkflow.ps1 -ValidateOnly
.\Run-PDFCommanderWorkflow.ps1 -Recipe analyze
.\New-JobsFromAnalysis.ps1 -PreferConservative
.\Run-PDFCommanderWorkflow.ps1 -Jobs jobs.generated.json -WhatIfPlan
```

Review the source paths and recipes in `jobs.generated.json`. Use only trusted job files. Omit `-WhatIfPlan` to apply the reviewed jobs. Inspect each run's manifest and `output` directory under `runs`. Optional qpdf can normalize unsupported PDF structures.

## Archives and verification

```powershell
.\Run-ArchiveDewatermark.ps1 -ArchivePath ARCHIVE_PATH -PreferConservative
```

Archive mode automatically applies recommendations. Use trusted archives only and check available disk space first. Nested ZIP and 7z files are unpacked recursively. Install 7-Zip for 7z or encrypted archives. The optional password prompt covers only the outer archive. The child 7-Zip process receives a password argument that may be visible to local process monitors. Extracted files can remain on disk.

To check output text, put one term per line in a private UTF-8 `sensitive_words.txt`. The default list is empty. Install Python 3 and PyMuPDF for PDF and workbook text verification. The fallback checks analysis text and can miss content. Archive exit code 3 indicates matches. No text scan proves a document is redacted. Keep all work directories, manifests, logs and reports private. They can contain document text, terms and full paths.

## License

Copyright (C) 2026 PDF Batch Dewatermarking contributors.

You may redistribute and modify this package under the [GNU Affero General Public License, version 3 only](LICENSE) (`AGPL-3.0-only`). It comes without any warranty, including implied warranties of merchantability or fitness for a particular purpose.

The optional text verifier uses separately installed PyMuPDF. PDFCommander, qpdf and 7-Zip are separate programs with their own terms. See [PyMuPDF's licensing terms](https://github.com/pymupdf/PyMuPDF/blob/1.27.2/README.md#license-and-copyright).
