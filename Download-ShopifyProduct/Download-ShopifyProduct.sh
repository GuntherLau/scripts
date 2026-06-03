#!/usr/bin/env bash
set -euo pipefail

if command -v python3 >/dev/null 2>&1; then
  PYTHON=python3
elif command -v python >/dev/null 2>&1; then
  PYTHON=python
else
  echo "python not found. Please install Python (3.x) to run this script." >&2
  exit 1
fi

"$PYTHON" - "$@" <<'PY'
import csv
import json
import os
import re
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime
from getpass import getpass
from pathlib import Path
from typing import Dict, Optional, Tuple
from urllib.parse import urlparse


def fail(message: str, code: int = 1) -> None:
    print(f"ERROR: {message}", file=sys.stderr)
    raise SystemExit(code)


def safe_name(text: str) -> str:
    safe = re.sub(r'[\\/:*?"<>|]', '_', text.strip())
    safe = safe.strip().strip(".")
    return safe or "item"


def unique_path(path: Path) -> str:
    if not path.exists():
        return str(path)
    index = 1
    while True:
        candidate = f"{path}-{index}"
        if not Path(candidate).exists():
            return candidate
        index += 1


def parse_product_url(url: str) -> Tuple[str, str]:
    parsed = urlparse(url)
    if not parsed.scheme or not parsed.netloc:
        fail(f"ProductUrl is not a valid URL: {url}")
    if not parsed.path.lower().startswith("/products/"):
        fail("ProductUrl must contain a /products/{handle} path.")
    m = re.match(r"^/products/([^/?#]+)", parsed.path, re.IGNORECASE)
    if not m:
        fail(f"Cannot parse product handle from URL: {url}")
    handle = m.group(1)
    store_base = f"{parsed.scheme}://{parsed.netloc}"
    return store_base, handle


def fetch_url(opener: urllib.request.OpenerDirector, url: str, method: str = "GET", data: Optional[bytes] = None,
              headers: Optional[Dict[str, str]] = None, timeout: int = 60) -> Tuple[int, Dict[str, str], bytes]:
    req = urllib.request.Request(url, method=method, data=data)
    if headers:
        for key, value in headers.items():
            req.add_header(key, value)
    # A common browser-like UA avoids edge-case blocks from Shopify/CDN endpoints.
    req.add_header("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36")
    try:
        with opener.open(req, timeout=timeout) as response:
            body = response.read()
            status = getattr(response, "status", 200)
            return status, dict(response.headers), body
    except urllib.error.HTTPError as e:
        body = e.read() if hasattr(e, "read") else b""
        return e.code, dict(e.headers), body


def detect_image_extension(data: bytes, content_type: str, url: str) -> str:
    parsed = urlparse(url)
    ext = Path(parsed.path).suffix.lower()
    ctype = (content_type or "").split(";")[0].strip().lower()

    if ext in {".jpg", ".jpeg", ".png", ".gif", ".webp"}:
        return ".jpg" if ext == ".jpeg" else ext

    if ctype == "image/jpeg":
        return ".jpg"
    if ctype == "image/png":
        return ".png"
    if ctype == "image/gif":
        return ".gif"
    if ctype == "image/webp":
        return ".webp"

    if len(data) >= 3 and data[:3] == b"\xFF\xD8\xFF":
        return ".jpg"
    if len(data) >= 8 and data[:8] == b"\x89PNG\r\n\x1A\n":
        return ".png"
    if len(data) >= 6 and data[:3] == b"GIF" and data[3:6] in (b"87a", b"89a"):
        return ".gif"
    if len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return ".webp"

    return ".jpg"


def is_valid_image(data: bytes, content_type: str) -> bool:
    if len(data) < 3:
        return False
    ctype = (content_type or "").split(";")[0].strip().lower()
    if ctype.startswith("image/"):
        return True
    if len(data) >= 3 and data[:3] == b"\xFF\xD8\xFF":
        return True
    if len(data) >= 8 and data[:8] == b"\x89PNG\r\n\x1A\n":
        return True
    if len(data) >= 6 and data[:3] == b"GIF" and data[3:6] in (b"87a", b"89a"):
        return True
    if len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return True
    return False


def main() -> None:
    args = sys.argv[1:]
    if not args:
        fail("Usage: ./Download-ShopifyProduct.sh <product-url> [password]")

    product_url = args[0].strip()
    if not product_url:
        fail("Usage: ./Download-ShopifyProduct.sh <product-url> [password]")

    password = args[1].strip() if len(args) >= 2 else ""
    if not password:
        password = os.environ.get("SHOPIFY_STORE_PASSWORD", "").strip()

    store_base, handle = parse_product_url(product_url)
    api_url = f"{store_base}/products/{handle}.json"

    context = ssl.create_default_context()
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(), urllib.request.HTTPSHandler(context=context))

    status, _, payload = fetch_url(opener, api_url)
    if status in (401, 403):
        if not password:
            password = getpass("Store password (required): ").strip()
            if not password:
                fail("No password provided for password-protected store.")

        login_body = urllib.parse.urlencode({
            "form_type": "storefront_password",
            "utf8": "\\u2713",
            "password": password
        }).encode("utf-8")
        login_headers = {
            "Content-Type": "application/x-www-form-urlencoded",
            "Referer": f"{store_base}/password",
        }

        # Initialize password session first, then submit the access form.
        status_pw, _, _ = fetch_url(opener, f"{store_base}/password")
        if status_pw == 0:
            fail("Failed to open password page.")

        status_login, _, _ = fetch_url(
            opener,
            f"{store_base}/password",
            method="POST",
            data=login_body,
            headers=login_headers
        )
        if status_login not in (200, 302, 303):
            fail(f"Password auth failed. HTTP status: {status_login}")

        status, _, payload = fetch_url(opener, api_url)

    if status != 200:
        fail(f"Cannot fetch product JSON. HTTP status: {status}")

    try:
        data = json.loads(payload.decode("utf-8", errors="replace"))
    except Exception as exc:
        fail(f"Invalid JSON response from {api_url}: {exc}")

    if "product" not in data:
        fail("Returned JSON does not contain 'product'.")

    product = data["product"]
    safe_handle = safe_name(str(product.get("handle", "product")))
    product_id = str(product.get("id", "unknown"))
    output_dir = Path(f"{safe_handle}_{product_id}")
    output_dir = Path(unique_path(output_dir))
    images_dir = output_dir / "images"
    images_dir.mkdir(parents=True, exist_ok=True)

    (output_dir / "product.json").write_text(payload.decode("utf-8", errors="replace"), encoding="utf-8")
    pretty_json = json.dumps(data, ensure_ascii=False, indent=2)
    (output_dir / "product.pretty.json").write_text(pretty_json, encoding="utf-8")

    # Save product HTML page (for traceability)
    page_status, _, page_body = fetch_url(opener, product_url)
    if page_status == 200 and page_body:
        (output_dir / "product-page.html").write_bytes(page_body)

    info_lines = [
        f"ScrapedAt: {datetime.now().isoformat(timespec='seconds')}",
        f"SourceUrl: {product_url}",
        f"StoreBase: {store_base}",
        f"ProductId: {product.get('id', '')}",
        f"Title: {product.get('title', '')}",
        f"Handle: {product.get('handle', '')}",
        f"Vendor: {product.get('vendor', '')}",
        f"Type: {product.get('product_type', '')}",
        f"Tags: {product.get('tags', '')}",
        f"CreatedAt: {product.get('created_at', '')}",
        f"UpdatedAt: {product.get('updated_at', '')}",
        f"PublishedAt: {product.get('published_at', '')}",
        f"ImagesCount: {len(product.get('images', []) or [])}",
        f"VariantsCount: {len(product.get('variants', []) or [])}",
    ]
    if product.get("options"):
        info_lines.append("")
        info_lines.append("Options:")
        for option in product.get("options") or []:
            values = option.get("values") or []
            info_lines.append(f"- {option.get('name')}: {', '.join(values)}")
    info_lines.append("")
    info_lines.append("Description:")
    info_lines.append(product.get("body_html", ""))
    (output_dir / "product-info.txt").write_text("\n".join(info_lines), encoding="utf-8")

    # Variants
    variant_rows = []
    for variant in product.get("variants", []) or []:
        variant_rows.append({
            "variant_id": variant.get("id", ""),
            "title": variant.get("title", ""),
            "sku": variant.get("sku", ""),
            "price": variant.get("price", ""),
            "compare_at_price": variant.get("compare_at_price", ""),
            "position": variant.get("position", ""),
            "option1": variant.get("option1", ""),
            "option2": variant.get("option2", ""),
            "option3": variant.get("option3", ""),
            "barcode": variant.get("barcode", ""),
            "inventory_quantity": variant.get("inventory_quantity", ""),
            "inventory_management": variant.get("inventory_management", ""),
            "available": variant.get("available", ""),
            "image_id": variant.get("image_id", ""),
        })

    with (output_dir / "variants.csv").open("w", encoding="utf-8", newline="") as fp:
        writer = csv.DictWriter(
            fp,
            fieldnames=[
                "variant_id",
                "title",
                "sku",
                "price",
                "compare_at_price",
                "position",
                "option1",
                "option2",
                "option3",
                "barcode",
                "inventory_quantity",
                "inventory_management",
                "available",
                "image_id",
            ],
        )
        writer.writeheader()
        writer.writerows(variant_rows)

    # Images
    images = product.get("images", []) or []
    manifest_rows = []
    seen = set()

    for image in images:
        src = (image.get("src") or "").strip()
        if not src or src in seen:
            continue
        seen.add(src)

        position = int(image.get("position", 0) or 0)
        image_id = image.get("id", "")
        width = image.get("width", "")
        height = image.get("height", "")
        alt = image.get("alt", "")

        safe_alt = ""
        if alt:
            safe_alt = "_" + safe_name(str(alt))
            if len(safe_alt) > 40:
                safe_alt = safe_alt[:40]

        stem = f"{position:02d}_{image_id}_{width}x{height}{safe_alt}"
        status_text = "ok"
        file_name = ""
        size_bytes = 0
        out_path = None

        image_status, image_headers, image_data = fetch_url(
            opener,
            src,
            headers={"Referer": product_url}
        )

        if image_status == 200 and is_valid_image(image_data, image_headers.get("Content-Type", "")):
            file_ext = detect_image_extension(image_data, image_headers.get("Content-Type", ""), src)
            file_name = f"{stem}{file_ext}"
            out_path = images_dir / file_name
            out_path.write_bytes(image_data)
            size_bytes = out_path.stat().st_size
        else:
            status_text = f"invalid image content (http={image_status}, content-type={image_headers.get('Content-Type', '')})"

        manifest_rows.append({
            "position": position,
            "image_id": image_id,
            "width": width,
            "height": height,
            "alt": alt,
            "src": src,
            "file_name": file_name,
            "status": status_text,
            "size_bytes": size_bytes,
        })

    with (output_dir / "image-manifest.csv").open("w", encoding="utf-8", newline="") as fp:
        writer = csv.DictWriter(
            fp,
            fieldnames=[
                "position",
                "image_id",
                "width",
                "height",
                "alt",
                "src",
                "file_name",
                "status",
                "size_bytes",
            ],
        )
        writer.writeheader()
        writer.writerows(sorted(manifest_rows, key=lambda row: int(row["position"]) if str(row["position"]).isdigit() else 999999))

    manifest = {
        "scraped_at": datetime.now().isoformat(timespec='seconds'),
        "source_url": product_url,
        "store_base": store_base,
        "product_id": product_id,
        "product_title": product.get("title", ""),
        "product_handle": product.get("handle", ""),
        "output_dir": str(output_dir),
        "image_count": len(images),
        "downloaded_count": len(manifest_rows),
        "variant_count": len(product.get("variants", []) or []),
        "files": [
            "product.json",
            "product.pretty.json",
            "product-info.txt",
            "variants.csv",
            "image-manifest.csv",
            "product-page.html",
            "images/*",
        ],
    }
    (output_dir / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")

    print("DONE")
    print(f"Output: {output_dir}")
    print(f"Images: {len(manifest_rows)}")


if __name__ == "__main__":
    main()
PY
