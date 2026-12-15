"""Composable, offline primitives for Yuji sandboxed file tasks."""

import csv
import io

__all__ = [
    "open_image",
    "flatten_image",
    "resize_image",
    "save_image",
    "stack_images",
    "decode_text",
    "read_csv",
    "write_csv",
    "merge_pdfs",
    "write_xlsx",
]


def open_image(data):
    """Open image bytes and apply EXIF orientation."""
    from PIL import Image, ImageOps

    if isinstance(data, Image.Image):
        return data
    return ImageOps.exif_transpose(Image.open(io.BytesIO(data)))


def flatten_image(img, background="white"):
    """Safely convert any Pillow image mode (RGBA, P, LA, CMYK, 16-bit, etc.) to RGB."""
    from PIL import Image

    if img.mode == "P" and "transparency" in img.info:
        img = img.convert("RGBA")
    if img.mode in ("RGBA", "LA", "PA"):
        rgba = img if img.mode == "RGBA" else img.convert("RGBA")
        base = Image.new("RGB", rgba.size, background)
        base.paste(rgba, mask=rgba.getchannel("A"))
        return base
    if img.mode in ("I;16", "I;16B", "I;16L", "I;16N"):
        return img.point(lambda x: min(255, max(0, int(x) >> 8))).convert("L").convert("RGB")
    if img.mode in ("I", "F"):
        lo, hi = img.getextrema()
        if hi > lo and (hi > 255 or lo < 0):
            scale = 255.0 / (hi - lo)
            img = img.point(lambda x: min(255, max(0, int((x - lo) * scale))))
        else:
            img = img.point(lambda x: min(255, max(0, int(x))))
        return img.convert("L").convert("RGB")
    if img.mode != "RGB":
        return img.convert("RGB")
    return img


def resize_image(img, *, max_edge=None, width=None, height=None, keep_aspect=True, allow_enlarge=False):
    """Resize a Pillow image with LANCZOS resampling while preserving bounds."""
    from PIL import Image

    ow, oh = img.size
    if ow <= 0 or oh <= 0:
        raise ValueError("Invalid image dimensions")

    if max_edge is not None:
        if max_edge <= 0:
            raise ValueError("max_edge must be positive")
        scale = max_edge / max(ow, oh)
        if not allow_enlarge and scale >= 1.0:
            return img
        nw = max(1, round(ow * scale))
        nh = max(1, round(oh * scale))
        return img.resize((nw, nh), Image.Resampling.LANCZOS)

    if width is not None and height is not None:
        if width <= 0 or height <= 0:
            raise ValueError("width and height must be positive")
        if keep_aspect:
            scale = min(width / ow, height / oh)
            if not allow_enlarge and scale >= 1.0:
                return img
            nw = max(1, round(ow * scale))
            nh = max(1, round(oh * scale))
        else:
            nw = width if allow_enlarge else min(width, ow)
            nh = height if allow_enlarge else min(height, oh)
        if (nw, nh) == (ow, oh):
            return img
        return img.resize((nw, nh), Image.Resampling.LANCZOS)

    if width is not None:
        if width <= 0:
            raise ValueError("width must be positive")
        nw = width if allow_enlarge else min(width, ow)
        if nw == ow:
            return img
        nh = max(1, round(oh * nw / ow))
        return img.resize((nw, nh), Image.Resampling.LANCZOS)

    if height is not None:
        if height <= 0:
            raise ValueError("height must be positive")
        nh = height if allow_enlarge else min(height, oh)
        if nh == oh:
            return img
        nw = max(1, round(ow * nh / oh))
        return img.resize((nw, nh), Image.Resampling.LANCZOS)

    return img


def _normalize_image_format(fmt: str) -> str:
    cleaned = fmt.strip().upper()
    aliases = {"JPG": "JPEG", "TIF": "TIFF"}
    return aliases.get(cleaned, cleaned)


def save_image(
    img,
    fmt="JPEG",
    *,
    quality=90,
    background="white",
    max_bytes=None,
    keep_dimensions=False,
    report_progress=False,
) -> bytes:
    """Encode an image into bytes, normalizing color modes and optionally fitting max_bytes."""
    from PIL import Image

    norm_fmt = _normalize_image_format(fmt)
    if norm_fmt in ("JPEG", "PDF"):
        img = flatten_image(img, background=background)

    def _report(done: int, total: int) -> None:
        if not report_progress:
            return
        try:
            from yuji_progress import progress

            progress(done, total)
        except Exception:
            pass

    def _encode(target, q=None) -> bytes:
        buf = io.BytesIO()
        kwargs = {}
        if norm_fmt == "JPEG":
            kwargs = {"quality": q if q is not None else quality, "optimize": True}
        elif norm_fmt == "WEBP":
            kwargs = {"quality": q if q is not None else quality}
        elif norm_fmt == "PNG":
            kwargs = {"optimize": True}
        target.save(buf, format=norm_fmt, **kwargs)
        return buf.getvalue()

    if max_bytes is None:
        data = _encode(img)
        _report(1, 1)
        return data

    if max_bytes <= 0:
        raise ValueError("max_bytes must be positive")

    current = img
    if norm_fmt in ("JPEG", "WEBP"):
        qualities = (92, 85, 78, 70, 62, 54, 46, 38, 30)
        rounds = 1 if keep_dimensions else 16
        total_steps = rounds * len(qualities)
        for r in range(rounds):
            for i, q in enumerate(qualities, 1):
                result = _encode(current, q=q)
                _report(r * len(qualities) + i, total_steps)
                if len(result) < max_bytes:
                    return result
            if current.width <= 1 and current.height <= 1:
                break
            current = current.resize(
                (max(1, current.width * 3 // 4), max(1, current.height * 3 // 4)),
                Image.Resampling.LANCZOS,
            )
    else:
        rounds = 1 if keep_dimensions else 16
        for r in range(rounds):
            result = _encode(current)
            _report(r + 1, rounds)
            if len(result) < max_bytes:
                return result
            if current.width <= 1 and current.height <= 1:
                break
            current = current.resize(
                (max(1, current.width * 3 // 4), max(1, current.height * 3 // 4)),
                Image.Resampling.LANCZOS,
            )

    raise ValueError("Output exceeds max_bytes")


def stack_images(images, *, direction="vertical", background="white"):
    """Stack images vertically or horizontally, centered on the cross-axis."""
    from PIL import Image

    opened = [open_image(im) if isinstance(im, (bytes, bytearray)) else im for im in images]
    rgba_images = [im if im.mode == "RGBA" else im.convert("RGBA") for im in opened]
    if not rgba_images:
        raise ValueError("No images to stack")

    if direction == "horizontal":
        width = sum(im.width for im in rgba_images)
        height = max(im.height for im in rgba_images)
        canvas = Image.new("RGB", (width, height), background)
        x = 0
        for im in rgba_images:
            canvas.paste(im, (x, (height - im.height) // 2), im)
            x += im.width
        return canvas

    width = max(im.width for im in rgba_images)
    height = sum(im.height for im in rgba_images)
    canvas = Image.new("RGB", (width, height), background)
    y = 0
    for im in rgba_images:
        canvas.paste(im, ((width - im.width) // 2, y), im)
        y += im.height
    return canvas


def decode_text(data: bytes) -> str:
    """Decode text bytes safely (UTF-8 BOM, UTF-16 BOM, charset_normalizer, GB18030)."""
    has_utf16_bom = data.startswith((b"\xff\xfe", b"\xfe\xff"))
    if b"\x00" in data and not has_utf16_bom:
        raise UnicodeDecodeError("utf-8", data, 0, 1, "null byte in text")
    try:
        return data.decode("utf-8-sig")
    except UnicodeDecodeError as original_error:
        if has_utf16_bom:
            return data.decode("utf-16")
        if len(data) >= 32:
            try:
                from charset_normalizer import from_bytes

                best = from_bytes(data).best()
                if best is not None and best.encoding:
                    return str(best)
            except ImportError:
                pass
        if len(data) >= 4:
            try:
                return data.decode("gb18030")
            except UnicodeDecodeError:
                pass
        if 8 <= len(data) < 32:
            try:
                from charset_normalizer import from_bytes

                best = from_bytes(data).best()
                if best is not None and best.encoding:
                    return str(best)
            except ImportError:
                pass
        raise original_error


def read_csv(data: bytes) -> list[list[str]]:
    """Decode CSV bytes and return parsed rows."""
    text = decode_text(data)
    return list(csv.reader(io.StringIO(text, newline="")))


def write_csv(rows) -> bytes:
    """Serialize rows into UTF-8 CSV bytes."""
    buf = io.StringIO(newline="")
    writer = csv.writer(buf)
    for row in rows:
        if isinstance(row, (list, tuple)):
            writer.writerow(row)
        else:
            writer.writerow([row])
    return buf.getvalue().encode("utf-8")


def merge_pdfs(files: list[bytes]) -> bytes:
    """Merge PDF and image byte payloads in order into a single PDF."""
    from pypdf import PdfWriter

    writer = PdfWriter()
    for data in files:
        if data.startswith(b"%PDF-"):
            writer.append(io.BytesIO(data))
        else:
            image = flatten_image(open_image(data))
            page = io.BytesIO()
            image.save(page, format="PDF")
            page.seek(0)
            writer.append(page)
    out = io.BytesIO()
    writer.write(out)
    return out.getvalue()


def write_xlsx(rows, *, sheet_name="Sheet1") -> bytes:
    """Write rows into an in-memory XLSX workbook without formulas or active links."""
    import xlsxwriter

    out = io.BytesIO()
    book = xlsxwriter.Workbook(
        out,
        {"in_memory": True, "strings_to_formulas": False, "strings_to_urls": False},
    )
    sheet = book.add_worksheet(sheet_name)
    for i, row in enumerate(rows):
        cells = list(row) if isinstance(row, (list, tuple)) else [row]
        sheet.write_row(i, 0, cells)
    book.close()
    return out.getvalue()
