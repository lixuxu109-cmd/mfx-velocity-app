#!/usr/bin/env python3
"""Generate the printable L1 tracking target as a real-size PDF.

A PDF is worth the few extra lines over the SVG: the page size and every
coordinate are in physical units, so Preview/AirPrint cannot silently scale the
card (the usual way a printed scale ends up wrong). The SVG stays for editing.

    python3 Tools/make_tracking_target.py

Writes `docs/assets/tracking-target.pdf` (A4, 100% scale).
"""

from __future__ import annotations

import math
from pathlib import Path

MM = 72.0 / 25.4  # points per millimetre
PAGE_W = 210.0 * MM
PAGE_H = 297.0 * MM


def pt(value_mm: float) -> float:
    return value_mm * MM


def escape(text: str) -> str:
    return text.replace("\\", r"\\").replace("(", r"\(").replace(")", r"\)")


class Pdf:
    def __init__(self) -> None:
        self.ops: list[str] = []

    def line(self, x1: float, y1: float, x2: float, y2: float, width: float = 0.35) -> None:
        self.ops.append(
            f"{width:.3f} w {pt(x1):.2f} {PAGE_H - pt(y1):.2f} m {pt(x2):.2f} {PAGE_H - pt(y2):.2f} l S"
        )

    def dashed_rect(self, x: float, y: float, w: float, h: float) -> None:
        # PDF rectangles use their bottom-left corner; our input is top-left mm.
        self.ops.append("[2 1.5] 0 d 0.3 w")
        self.ops.append(
            f"{pt(x):.2f} {PAGE_H - pt(y + h):.2f} {pt(w):.2f} {pt(h):.2f} re S"
        )
        self.ops.append("[] 0 d")

    def filled_circle(self, cx: float, cy: float, r: float, gray: float = 0.0) -> None:
        # Four Bezier arcs with kappa = 4/3 * (sqrt(2) - 1).
        k = r * 0.5522847498
        x = pt(cx)
        y = PAGE_H - pt(cy)
        rr = pt(r)
        kk = pt(k)
        self.ops.append(f"{gray:.3f} g")
        self.ops.append(
            f"{x + rr:.2f} {y:.2f} m "
            f"{x + rr:.2f} {y + kk:.2f} {x + kk:.2f} {y + rr:.2f} {x:.2f} {y + rr:.2f} c "
            f"{x - kk:.2f} {y + rr:.2f} {x - rr:.2f} {y + kk:.2f} {x - rr:.2f} {y:.2f} c "
            f"{x - rr:.2f} {y - kk:.2f} {x - kk:.2f} {y - rr:.2f} {x:.2f} {y - rr:.2f} c "
            f"{x + kk:.2f} {y - rr:.2f} {x + rr:.2f} {y - kk:.2f} {x + rr:.2f} {y:.2f} c f"
        )
        self.ops.append("0 g")

    def text(self, x: float, y: float, size_mm: float, content: str, gray: float = 0.0) -> None:
        self.ops.append(
            f"BT {gray:.3f} g /F1 {pt(size_mm):.2f} Tf {pt(x):.2f} {PAGE_H - pt(y):.2f} Td ({escape(content)}) Tj ET"
        )


def build() -> bytes:
    pdf = Pdf()

    pdf.text(12, 16, 4.0, "MFX L1 tracking target - A4, print at 100% (actual size), no fit-to-page")
    pdf.text(12, 22, 3.2, "1. Print at 100%.  2. Check the 100 mm bar below with a ruler (must read 100 mm).")
    pdf.text(12, 27, 3.2, "3. Cut only the dashed square (80 x 80 mm). Glue it flat onto thin card, then onto the sensor box face.")
    pdf.text(12, 32, 3.2, "4. Keep the disc matte and uncovered. Leave the white ring: it is the contrast the tracker needs.")

    # Cut card, 80 x 80 mm.
    pdf.dashed_rect(64, 44, 82, 82)
    pdf.text(65, 42.5, 2.6, "cut line - 80 x 80 mm card", gray=0.45)
    pdf.filled_circle(105, 85, 25.0)
    pdf.filled_circle(105, 85, 0.6, gray=1.0)

    # 100 mm print-scale check bar (outside the card on purpose).
    pdf.line(55, 140, 155, 140)
    pdf.line(55, 135, 55, 145)
    pdf.line(155, 135, 155, 145)
    for tick in range(1, 10):
        x = 55 + tick * 10
        height = 4.0 if tick == 5 else 3.0
        pdf.line(x, 140 - height, x, 140 + height)
    pdf.text(55, 149, 2.6, "0")
    pdf.text(147, 149, 2.6, "100 mm")
    pdf.text(55, 154, 2.4, "print-scale check only - do NOT use this bar as the L1 reference scale", gray=0.4)

    pdf.text(12, 170, 3.4, "If the 100 mm bar is not 100 mm")
    pdf.text(12, 177, 3.0, "Your printer scaled the page. Set scaling to 100% / actual size (Safari or Chrome print dialog).")
    pdf.text(12, 182.5, 3.0, "The disc does not have to be exactly 50 mm for tracking - only the 1 m rigid scale in the frame has to be true.")

    pdf.text(12, 194, 3.4, "Mounting")
    pdf.text(12, 201, 3.0, "- Matte paper (plain A4 is ideal; glossy photo paper causes reflections). Glue onto thin cardboard so it cannot curl.")
    pdf.text(12, 206.5, 3.0, "- Put double-sided tape on the back of the card only - never tape over the disc.")
    pdf.text(12, 212, 3.0, "- The disc must face the camera squarely (side view), stay flat, and keep a white ring around it.")
    pdf.text(12, 217.5, 3.0, "- If the card is larger than the box face, trim white margin but keep at least 10 mm of white around the disc.")
    pdf.text(12, 223, 3.0, "- After mounting, take one frame: the disc should be at least ~25 px across, sharp, and not blown out.")

    pdf.text(12, 235, 3.4, "Camera setup reminders")
    pdf.text(12, 242, 3.0, "- 1x main lens, 2.5-3 m, optical axis perpendicular to the movement plane, tripod, no digital zoom.")
    pdf.text(12, 247.5, 3.0, "- Lock AE/AF, shutter >= 1/1000 s if the camera allows, no stabilisation, no HDR.")
    pdf.text(12, 253, 3.0, "- 240 fps native source; keep the original .mov (do not export a 30 fps file).")
    pdf.text(12, 258.5, 3.0, "- Put the rigid 1 m scale in the same plane at the target depth (or two 450 mm plates stacked).")

    pdf.text(12, 272, 2.6, "docs/assets/tracking-target.pdf - generated by Tools/make_tracking_target.py", gray=0.4)

    content = "\n".join(pdf.ops).encode("latin-1")

    objects: list[bytes] = []
    objects.append(b"<< /Type /Catalog /Pages 2 0 R >>")
    objects.append(b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>")
    objects.append(
        (
            "<< /Type /Page /Parent 2 0 R "
            f"/MediaBox [0 0 {PAGE_W:.2f} {PAGE_H:.2f}] "
            "/Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>"
        ).encode()
    )
    objects.append(b"<< /Length " + str(len(content)).encode() + b" >>\nstream\n" + content + b"\nendstream")
    objects.append(b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")

    out = bytearray(b"%PDF-1.4\n")
    offsets: list[int] = []
    for index, body in enumerate(objects, start=1):
        offsets.append(len(out))
        out += f"{index} 0 obj\n".encode() + body + b"\nendobj\n"
    xref = len(out)
    out += f"xref\n0 {len(objects) + 1}\n".encode()
    out += b"0000000000 65535 f \n"
    for offset in offsets:
        out += f"{offset:010d} 00000 n \n".encode()
    out += (
        f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n"
    ).encode()
    return bytes(out)


def main() -> int:
    target = Path(__file__).resolve().parents[1] / "docs" / "assets" / "tracking-target.pdf"
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(build())
    print(f"wrote {target} ({target.stat().st_size} bytes, A4 {PAGE_W:.1f} x {PAGE_H:.1f} pt)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())