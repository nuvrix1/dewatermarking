#!/usr/bin/env python3
from __future__ import annotations

import argparse
import csv
import json
import sys
import zipfile
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Iterable, List, Tuple


try:
    import fitz  # PyMuPDF
except Exception as exc:
    fitz = None
    FITZ_IMPORT_ERROR = exc
else:
    FITZ_IMPORT_ERROR = None


EXCEL_EXTENSIONS = {".xlsx", ".xlsm", ".xltx", ".xltm"}
EXCEL_TEXT_PREFIXES = (
    "docprops/",
    "xl/comments",
    "xl/sharedstrings.xml",
    "xl/threadedcomments",
    "xl/worksheets/",
)
EXCEL_TEXT_FILES = {"xl/workbook.xml"}


def read_words(path: Path) -> List[str]:
    words: List[str] = []
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(
            "# One sensitive word or phrase per line.\n"
            "# Lines starting with # are ignored.\n"
            "# Save this file as UTF-8 for non-ASCII terms.\n",
            encoding="utf-8",
        )
        return words

    for line in path.read_text(encoding="utf-8-sig").splitlines():
        word = line.strip()
        if not word or word.startswith("#"):
            continue
        if word not in words:
            words.append(word)
    return words


def count_occurrences(text: str, needle: str, case_sensitive: bool) -> int:
    if not text or not needle:
        return 0

    haystack = text if case_sensitive else text.casefold()
    target = needle if case_sensitive else needle.casefold()
    count = 0
    offset = 0
    while True:
        found = haystack.find(target, offset)
        if found < 0:
            break
        count += 1
        offset = found + max(1, len(target))
        if offset >= len(haystack):
            break
    return count


def page_texts(pdf_path: Path) -> Iterable[Tuple[int, str]]:
    if fitz is None:
        raise RuntimeError(f"PyMuPDF is required for PDF text verification: {FITZ_IMPORT_ERROR}")

    doc = fitz.open(str(pdf_path))
    try:
        if doc.needs_pass:
            raise RuntimeError("PDF is encrypted and requires a password.")
        for page_index in range(doc.page_count):
            text = doc.load_page(page_index).get_text("text", sort=True)
            yield page_index + 1, text
    finally:
        doc.close()


def should_scan_excel_part(name: str) -> bool:
    lower = name.lower()
    if not lower.endswith(".xml"):
        return False
    if lower in EXCEL_TEXT_FILES:
        return True
    return any(lower.startswith(prefix) for prefix in EXCEL_TEXT_PREFIXES)


def xml_stream_text(fh) -> str:
    parts: List[str] = []
    for _event, elem in ET.iterparse(fh, events=("end",)):
        if elem.text:
            parts.append(elem.text)
        if elem.tail:
            parts.append(elem.tail)
        elem.clear()
    return "\n".join(parts)


def workbook_texts(path: Path) -> Iterable[Tuple[str, str]]:
    with zipfile.ZipFile(path) as zf:
        for info in zf.infolist():
            if info.is_dir() or not should_scan_excel_part(info.filename):
                continue
            try:
                with zf.open(info) as fh:
                    text = xml_stream_text(fh)
            except Exception as exc:
                raise RuntimeError(f"Could not read workbook XML part {info.filename}: {exc}") from exc
            yield info.filename, text


def write_csv(path: Path, rows: List[dict], fieldnames: List[str]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", newline="", encoding="utf-8-sig") as fh:
        writer = csv.DictWriter(fh, fieldnames=fieldnames, extrasaction="ignore")
        writer.writeheader()
        for row in rows:
            writer.writerow(row)


def main() -> int:
    parser = argparse.ArgumentParser(description="Verify whether configured sensitive words remain in PDFs and Excel workbooks.")
    parser.add_argument("--input-dir", required=True, help="Folder containing final files to check.")
    parser.add_argument("--words", required=True, help="UTF-8 text file, one sensitive word or phrase per line.")
    parser.add_argument("--output-dir", required=True, help="Folder for verification reports.")
    parser.add_argument("--case-sensitive", action="store_true", help="Use case-sensitive matching.")
    args = parser.parse_args()

    input_dir = Path(args.input_dir).resolve()
    words_path = Path(args.words).resolve()
    output_dir = Path(args.output_dir).resolve()
    output_dir.mkdir(parents=True, exist_ok=True)

    words = read_words(words_path)
    pdfs = sorted(p for p in input_dir.rglob("*") if p.is_file() and p.suffix.lower() == ".pdf")
    workbooks = sorted(
        path
        for path in input_dir.rglob("*")
        if path.is_file() and path.suffix.lower() in EXCEL_EXTENSIONS
    )
    rows: List[dict] = []
    error_rows: List[dict] = []

    for pdf_path in pdfs:
        relative = str(pdf_path.relative_to(input_dir))
        counts = {word: 0 for word in words}
        pages = {word: [] for word in words}

        try:
            for page_number, text in page_texts(pdf_path):
                for word in words:
                    count = count_occurrences(text, word, args.case_sensitive)
                    if count <= 0:
                        continue
                    counts[word] += count
                    pages[word].append(str(page_number))
        except Exception as exc:
            error_rows.append(
                {
                    "File": relative,
                    "FileType": "PDF",
                    "Status": "Error",
                    "Message": str(exc),
                }
            )
            continue

        for word in words:
            if counts[word] <= 0:
                continue
            rows.append(
                {
                    "File": relative,
                    "FileType": "PDF",
                    "SensitiveWord": word,
                    "Occurrences": counts[word],
                    "Pages": ",".join(pages[word]),
                    "Locations": "",
                    "Status": "Found",
                    "Message": "",
                }
            )

    for workbook_path in workbooks:
        relative = str(workbook_path.relative_to(input_dir))
        counts = {word: 0 for word in words}
        locations = {word: [] for word in words}

        try:
            for location, text in workbook_texts(workbook_path):
                for word in words:
                    count = count_occurrences(text, word, args.case_sensitive)
                    if count <= 0:
                        continue
                    counts[word] += count
                    locations[word].append(location)
        except Exception as exc:
            error_rows.append(
                {
                    "File": relative,
                    "FileType": "Excel",
                    "Status": "Error",
                    "Message": str(exc),
                }
            )
            continue

        for word in words:
            if counts[word] <= 0:
                continue
            rows.append(
                {
                    "File": relative,
                    "FileType": "Excel",
                    "SensitiveWord": word,
                    "Occurrences": counts[word],
                    "Pages": "",
                    "Locations": ",".join(sorted(set(locations[word]))),
                    "Status": "Found",
                    "Message": "",
                }
            )

    check_csv = output_dir / "sensitive_word_check.csv"
    write_csv(
        check_csv,
        rows,
        ["File", "FileType", "SensitiveWord", "Occurrences", "Pages", "Locations", "Status", "Message"],
    )

    errors_csv = output_dir / "sensitive_word_errors.csv"
    write_csv(errors_csv, error_rows, ["File", "FileType", "Status", "Message"])

    status = "PASS"
    if error_rows:
        status = "ERROR"
    elif rows:
        status = "FAIL"

    summary = {
        "Status": status,
        "Method": "PyMuPDF PDF text extraction + OOXML workbook XML text extraction",
        "InputDir": str(input_dir),
        "CheckedPdfCount": len(pdfs),
        "CheckedExcelCount": len(workbooks),
        "CheckedFileCount": len(pdfs) + len(workbooks),
        "SensitiveWordCount": len(words),
        "MatchRowCount": len(rows),
        "ErrorCount": len(error_rows),
        "Csv": str(check_csv),
        "ErrorsCsv": str(errors_csv),
        "CaseSensitive": bool(args.case_sensitive),
    }
    summary_path = output_dir / "sensitive_word_summary.json"
    summary_path.write_text(json.dumps(summary, ensure_ascii=False, indent=2), encoding="utf-8")

    (output_dir / "sensitive_word_summary.txt").write_text(
        "\n".join(
            [
                f"Status: {summary['Status']}",
                f"Method: {summary['Method']}",
                f"Checked PDFs: {summary['CheckedPdfCount']}",
                f"Checked Excel workbooks: {summary['CheckedExcelCount']}",
                f"Checked files: {summary['CheckedFileCount']}",
                f"Sensitive words configured: {summary['SensitiveWordCount']}",
                f"Rows with remaining sensitive words: {summary['MatchRowCount']}",
                f"Errors: {summary['ErrorCount']}",
                f"CSV: {summary['Csv']}",
                f"Errors CSV: {summary['ErrorsCsv']}",
            ]
        )
        + "\n",
        encoding="utf-8",
    )

    if status == "PASS":
        return 0
    if status == "FAIL":
        return 3
    return 4


if __name__ == "__main__":
    raise SystemExit(main())
