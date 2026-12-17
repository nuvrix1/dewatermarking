# PDF watermarking

Add visible, editable text to copies of PDF documents. The tool fits a repeated watermark to each page and preserves the page size and rotation. It works locally. A watermark does not redact content, prevent editing or remove metadata. Review each document before sharing it.

## Install

Use Python 3.10 or newer. The desktop app also needs Tkinter. Check the licensing terms of PyMuPDF and any custom font before redistribution.

```sh
python -m pip install -r requirements.txt
```

## Command line

```sh
python watermark_pdf.py -i INPUT -o OUTPUT -t "WATERMARK TEXT"
python watermark_pdf.py --help
```

Supply one line of text and a destination directory. The tool reads folders without descending into subfolders. It prints each output path and returns a nonzero code when a file fails. Output names end with `_marked.pdf`. Existing copies are protected unless you specify `--overwrite`. Choose an output folder separate from all inputs. Saving without replacement requires a filesystem that supports hard links.

Use `--font path/to/font.ttf` for characters outside the built-in font. Text shaping depends on the font and PDF library. Check the result before processing a batch. Encrypted documents are rejected. Editing a signed document may invalidate its signature.

## Desktop

Run `python pdf_watermark.py`. Select PDFs or add a folder, enter the watermark text, choose an output folder and select **Save copies**. **Settings** controls placement, opacity, size, color and font. The desktop app numbers duplicate filenames. Cancel discards the current unfinished copy and leaves earlier copies in place.

## License

Copyright (C) 2026 PDF Watermarking contributors.

You may redistribute and modify this package under the [GNU Affero General Public License, version 3 only](LICENSE) (`AGPL-3.0-only`). It comes without any warranty, including implied warranties of merchantability or fitness for a particular purpose.

The PDF engine uses separately installed PyMuPDF. See [PyMuPDF's licensing terms](https://github.com/pymupdf/PyMuPDF/blob/1.27.2/README.md#license-and-copyright).
