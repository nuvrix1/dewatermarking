"""Add visible text to PDF copies, retaining each page's size and rotation."""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import math
import os
from pathlib import Path
import re
import sys
import tempfile

import pymupdf as pdf


@dataclass(frozen=True)
class WatermarkResult:
    files: tuple[Path, ...]
    failed: tuple[tuple[str, str], ...]
    pages: int
    cancelled: bool = False


def validate(text, density=9, opacity=0.15, base_size=36, color="#666666",
             font_path=None, angle=30):
    if (not isinstance(text, str) or not text.strip() or len(text) > 500
            or not text.isprintable()):
        raise ValueError("Enter one line of up to 500 printable characters.")
    if type(density) is not int or not 1 <= density <= 200:
        raise ValueError("Choose between 1 and 200 marks per page.")
    if not math.isfinite(opacity) or not 0 < opacity <= 1:
        raise ValueError("Opacity must be greater than zero and at most 1.")
    if not math.isfinite(base_size) or not 1 <= base_size <= 500:
        raise ValueError("Font size must be between 1 and 500.")
    if not math.isfinite(angle) or not -90 <= angle <= 90:
        raise ValueError("Angle must be between -90 and 90 degrees.")
    if not re.fullmatch(r"#[0-9a-fA-F]{6}", color):
        raise ValueError("Use #RRGGBB for the color.")
    if font_path and not Path(font_path).expanduser().is_file():
        raise ValueError("Choose an existing font file.")


def check_output(output, sources, overwrite):
    if output.is_symlink():
        raise ValueError("Choose an output file without a symbolic link.")
    if output in sources or (output.exists() and any(
            source.exists() and os.path.samefile(source, output) for source in sources)):
        raise ValueError("Choose an output file separate from every input.")
    if output.exists() and not overwrite:
        raise FileExistsError(f"Output already exists: {output.name}")


def check_cancelled(cancelled):
    if cancelled and cancelled():
        raise InterruptedError("Cancelled")


def stamp(page, text, density, opacity, base_size, rgb, font, font_path, angle, cancelled):
    rect = page.rect
    columns = min(density, max(1, math.ceil(math.sqrt(density * rect.width / rect.height))))
    rows = math.ceil(density / columns)
    cell_width, cell_height = rect.width / columns, rect.height / rows
    width = font.text_length(text, fontsize=1)
    height = max(1.5, font.ascender - font.descender)
    radians = math.radians(angle)
    cosine, sine = abs(math.cos(radians)), abs(math.sin(radians))
    rotated_width = width * cosine + height * sine
    rotated_height = width * sine + height * cosine
    size = min(base_size, cell_width * 0.8 / max(rotated_width, 1),
               cell_height * 0.8 / max(rotated_height, 1))
    font_name = "helv"
    if font_path:
        existing = {entry[4] for entry in page.get_fonts()}
        font_name = "MarkFont"
        while font_name in existing:
            font_name += "X"
    for position in range(density):
        check_cancelled(cancelled)
        row, column = divmod(position, columns)
        count = min(columns, density - row * columns)
        center = pdf.Point((column + 0.5) * rect.width / count, (row + 0.5) * cell_height)
        baseline = pdf.Point(center.x - width * size / 2,
                             center.y + (font.ascender + font.descender) * size / 2)
        inserted = page.insert_text(
            baseline, text, fontsize=size, fontname=font_name, fontfile=font_path,
            color=rgb, morph=(center, pdf.Matrix(angle)), overlay=True,
            fill_opacity=opacity, stroke_opacity=opacity,
        )
        if inserted < 1:
            raise ValueError("The watermark could not fit on this page.")


def process_file(input_pdf, output_pdf, text, density=9, opacity=0.15,
                 base_size=36, color="#666666", font_path=None, angle=30,
                 overwrite=False, progress=None, cancelled=None, *, protected=()):
    """Write one complete copy and return the page count. Progress receives (done, total)."""
    source = Path(input_pdf).expanduser().resolve()
    target = Path(output_pdf).expanduser()
    output = target.parent.resolve() / target.name
    if not source.is_file():
        raise ValueError("Choose an existing PDF file.")
    if not output.parent.is_dir():
        raise ValueError("Output directory does not exist.")
    sources = {source, *protected}
    check_output(output, sources, overwrite)
    check_cancelled(cancelled)
    validate(text, density, opacity, base_size, color, font_path, angle)
    rgb = tuple(int(color[i:i + 2], 16) / 255 for i in (1, 3, 5))
    if font_path:
        font_path = str(Path(font_path).expanduser().resolve(strict=True))
        try:
            font = pdf.Font(fontfile=font_path)
        except (RuntimeError, ValueError, pdf.mupdf.FzErrorBase) as error:
            raise ValueError("Choose a readable font file.") from error
    else:
        font_path = None
        font = pdf.Font(fontname="helv")
    if any((not font_path and ord(char) > 255) or not font.has_glyph(ord(char))
           for char in text):
        raise ValueError("Choose a font that supports every character in the watermark.")

    fd, temporary = tempfile.mkstemp(dir=output.parent, prefix=".watermark-", suffix=".pdf")
    os.close(fd)
    try:
        with pdf.open(source) as doc:
            if not doc.is_pdf or doc.needs_pass or doc.metadata.get("encryption") or not len(doc):
                raise ValueError("Choose an unencrypted PDF with at least one page.")
            pages = len(doc)
            for index, page in enumerate(doc, 1):
                check_cancelled(cancelled)
                rotation = page.rotation
                page.set_rotation(0)
                try:
                    stamp(page, text, density, opacity, base_size, rgb, font,
                          font_path, angle, cancelled)
                finally:
                    page.set_rotation(rotation)
                if progress:
                    progress(index, pages)
            check_cancelled(cancelled)
            doc.save(temporary, garbage=3, deflate=True)
        check_cancelled(cancelled)
        check_output(output, sources, overwrite)
        if overwrite:
            os.replace(temporary, output)
        else:
            # A concurrent file creation must never turn into an implicit overwrite.
            os.link(temporary, output)
        return pages
    finally:
        Path(temporary).unlink(missing_ok=True)


def collect_files(paths):
    """Expand nonrecursive folder inputs and remove duplicate paths."""
    if isinstance(paths, (str, os.PathLike)):
        paths = [paths]
    result = {}
    for path in paths:
        source = Path(path).expanduser().resolve()
        if source.is_file():
            result[source] = None
        elif source.is_dir():
            for item in sorted(source.iterdir()):
                if item.suffix.lower() == ".pdf" and item.is_file():
                    result[item.resolve()] = None
        else:
            raise ValueError(f"Input does not exist: {source.name}")
    if not result:
        raise ValueError("Select at least one PDF file.")
    return tuple(result)


def watermark_files(input_paths, output_dir, text, *, progress=None, cancelled=None,
                    overwrite=False, unique=True, **settings):
    """Save complete copies. Progress receives file and page counts."""
    validate(text, **settings)
    sources = collect_files(input_paths)
    output = Path(output_dir).expanduser().resolve()
    output.mkdir(parents=True, exist_ok=True)
    saved, failures, page_count = [], [], 0
    for index, source in enumerate(sources, 1):
        base = output / f"{source.stem}_marked.pdf"
        destination, suffix = base, 2
        while (destination in saved or (unique and (
                destination.exists() or destination.is_symlink() or destination in sources))):
            destination = base.with_name(f"{base.stem}_{suffix}.pdf")
            suffix += 1

        def page_progress(done, total):
            if progress:
                progress(index, len(sources), done, total)

        try:
            pages = process_file(source, destination, text, progress=page_progress,
                                 cancelled=cancelled, protected=sources,
                                 overwrite=overwrite, **settings)
        except InterruptedError:
            return WatermarkResult(tuple(saved), tuple(failures), page_count, True)
        except (OSError, ValueError, RuntimeError, pdf.FileDataError, pdf.mupdf.FzErrorBase) as error:
            failures.append((source.name, str(error)))
        else:
            saved.append(destination)
            page_count += pages
    return WatermarkResult(tuple(saved), tuple(failures), page_count)


def batch_process(input_path, output_dir, text, **kwargs):
    result = watermark_files(input_path, output_dir, text, unique=False, **kwargs)
    for output in result.files:
        print(output)
    for name, message in result.failed:
        print(f"{name}: {message}", file=sys.stderr)
    return len(result.failed) + int(result.cancelled)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("-i", "--input", type=Path, required=True, nargs="+",
                        help="PDF files or folders (nonrecursive)")
    parser.add_argument("-o", "--output", type=Path, required=True, help="output folder")
    parser.add_argument("-t", "--text", required=True, help="one line of watermark text")
    parser.add_argument("-d", "--density", type=int, default=9, help="marks per page (1 to 200)")
    parser.add_argument("--opacity", type=float, default=0.15)
    parser.add_argument("--size", type=float, default=36, help="maximum font size in points")
    parser.add_argument("--color", default="#666666")
    parser.add_argument("--font", type=Path, help="optional font file")
    parser.add_argument("--angle", type=float, default=30, help="degrees (-90 to 90)")
    parser.add_argument("--overwrite", action="store_true", help="replace existing output copies")
    args = parser.parse_args(argv)
    try:
        failures = batch_process(args.input, args.output, args.text, density=args.density,
                                 opacity=args.opacity, base_size=args.size, color=args.color,
                                 font_path=args.font, angle=args.angle, overwrite=args.overwrite)
    except (OSError, ValueError, RuntimeError) as error:
        parser.exit(1, f"{error}\n")
    except KeyboardInterrupt:
        return 130
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
