#!/usr/bin/env python3
"""Save a bounded same-origin website copy for offline browsing."""

import argparse
import hashlib
import html
from html.parser import HTMLParser
import json
import mimetypes
from pathlib import Path
import re
import sys
from urllib.error import HTTPError, URLError
from urllib.parse import urldefrag, urljoin, urlsplit
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener

MAX_PAGES = 50
MAX_ASSETS = 500
MAX_DEPTH = 2
MAX_FILE_BYTES = 10 * 1024 * 1024
MAX_TOTAL_BYTES = 100 * 1024 * 1024
TIMEOUT = 15


def origin(url):
    parts = urlsplit(url)
    if parts.scheme not in ("http", "https") or not parts.hostname:
        raise ValueError("Only HTTP and HTTPS URLs are supported")
    if parts.username is not None or parts.password is not None:
        raise ValueError("URLs containing credentials are not supported")
    return (parts.scheme.lower(), parts.hostname.lower(),
            parts.port or (443 if parts.scheme.lower() == "https" else 80))


def normalized(base, reference, expected_origin):
    value = reference.strip()
    if not value or value.startswith("#"):
        return None
    try:
        url, _ = urldefrag(urljoin(base, value))
        return url if origin(url) == expected_origin else None
    except ValueError:
        return None


class SameOriginRedirect(HTTPRedirectHandler):
    def __init__(self, expected_origin):
        self.expected_origin = expected_origin

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if origin(newurl) != self.expected_origin:
            raise HTTPError(newurl, code, "Cross-origin redirect blocked",
                            headers, fp)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


CSS_URL = re.compile(
    r"""(?i)(url\(\s*|@import\s+)(["']?)([^"')\s]+)(\2)(\s*\)?)""")
ATTR = re.compile(
    r"""(?i)(\s)(href|src|poster|data|action|srcset|style)(\s*=\s*)"""
    r"""(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))""")


def rewrite_css(text, base, convert):
    def replace(match):
        reference = html.unescape(match.group(3))
        converted = convert(base, reference, False)
        return match.group(1) + match.group(2) + converted + match.group(4) + match.group(5)
    return CSS_URL.sub(replace, text)


class HTMLRewriter(HTMLParser):
    def __init__(self, base, convert):
        super().__init__(convert_charrefs=False)
        self.base = base
        self.convert = convert
        self.output = []
        self.in_style = False

    def handle_starttag(self, tag, attrs):
        if tag.lower() == "base":
            href = next((value for name, value in attrs if name.lower() == "href"), None)
            if href:
                self.base = urljoin(self.base, href)
            return
        if tag.lower() == "meta" and any(
                name.lower() == "charset" or
                (name.lower() == "http-equiv" and (value or "").lower() == "content-type")
                for name, value in attrs):
            return
        self.tag(tag)
        if tag.lower() == "head":
            self.output.append('<meta charset="utf-8">')
        if tag.lower() == "style":
            self.in_style = True

    def handle_startendtag(self, tag, attrs):
        if tag.lower() == "base":
            self.handle_starttag(tag, attrs)
        elif tag.lower() == "meta":
            self.handle_starttag(tag, attrs)
        else:
            self.tag(tag)

    def tag(self, tag):
        raw = self.get_starttag_text()
        name = tag.lower()

        def replace(match):
            attribute = match.group(2).lower()
            value = html.unescape(next(v for v in match.group(4, 5, 6)
                                       if v is not None))
            if attribute == "style":
                value = rewrite_css(value, self.base, self.convert)
            elif attribute == "srcset":
                candidates = []
                for candidate in value.split(","):
                    parts = candidate.strip().split(None, 1)
                    if parts:
                        converted = self.convert(self.base, parts[0], False)
                        candidates.append(converted + (" " + parts[1] if len(parts) > 1 else ""))
                value = ", ".join(candidates)
            else:
                page = name in ("a", "area") and attribute == "href"
                if attribute == "action":
                    return match.group(0)
                value = self.convert(self.base, value, page)
            return (match.group(1) + match.group(2) + match.group(3) +
                    '"' + html.escape(value, quote=True) + '"')

        self.output.append(ATTR.sub(replace, raw))

    def handle_endtag(self, tag):
        self.output.append("</" + tag + ">")
        if tag.lower() == "style":
            self.in_style = False

    def handle_data(self, data):
        self.output.append(rewrite_css(data, self.base, self.convert)
                           if self.in_style else data)

    def handle_entityref(self, name):
        self.output.append("&" + name + ";")

    def handle_charref(self, name):
        self.output.append("&#" + name + ";")

    def handle_comment(self, data):
        self.output.append("<!--" + data + "-->")

    def handle_decl(self, decl):
        self.output.append("<!" + decl + ">")

    def handle_pi(self, data):
        self.output.append("<?" + data + ">")

    def unknown_decl(self, data):
        self.output.append("<![" + data + "]>")


class Downloader:
    def __init__(self, start, directory):
        self.start = urldefrag(start)[0]
        self.origin = origin(self.start)
        self.directory = Path(directory)
        # Use direct connections; ignore environment and system proxy settings.
        self.opener = build_opener(ProxyHandler({}), SameOriginRedirect(self.origin))
        self.queue = [(self.start, True, 0)]
        self.queued = {self.start}
        self.queued_pages = 1
        self.queued_assets = 0
        self.files = {}
        self.documents = {}
        self.pages = 0
        self.assets = 0
        self.total = 0
        self.warnings = []

    def enqueue(self, base, reference, page, depth):
        url = normalized(base, reference, self.origin)
        if url and url not in self.queued and (not page or depth <= MAX_DEPTH):
            if page and self.queued_pages >= MAX_PAGES:
                if "Page limit reached" not in self.warnings:
                    self.warnings.append("Page limit reached")
                return reference
            if not page and self.queued_assets >= MAX_ASSETS:
                if "Asset limit reached" not in self.warnings:
                    self.warnings.append("Asset limit reached")
                return reference
            if page:
                self.queued_pages += 1
            else:
                self.queued_assets += 1
            self.queued.add(url)
            self.queue.append((url, page, depth))
        return reference

    def fetch(self, url):
        request = Request(url, headers={"User-Agent": "Thingy2-OfflineDownloader/1.0"})
        with self.opener.open(request, timeout=TIMEOUT) as response:
            if origin(response.geturl()) != self.origin:
                raise ValueError("Cross-origin response blocked")
            remaining = MAX_TOTAL_BYTES - self.total
            limit = min(MAX_FILE_BYTES, remaining)
            if limit <= 0:
                raise ValueError("Total download limit reached")
            data = response.read(limit + 1)
            if len(data) > limit:
                raise ValueError("Download size limit exceeded")
            self.total += len(data)
            return data, response.headers.get_content_type(), response.headers.get_content_charset(), response.geturl()

    def run(self):
        self.directory.mkdir(parents=True, exist_ok=False)
        pos = 0
        while pos < len(self.queue):
            url, page, depth = self.queue[pos]
            pos += 1
            if page:
                self.pages += 1
            else:
                self.assets += 1
            try:
                data, kind, charset, final_url = self.fetch(url)
            except (HTTPError, URLError, OSError, ValueError) as error:
                if url == self.start:
                    raise ValueError(f"Could not download the starting page: {error}") from error
                self.warnings.append(f"{url}: {error}")
                continue
            if url == self.start and kind not in ("text/html", "application/xhtml+xml"):
                raise ValueError("The starting URL did not return an HTML page")
            suffix = Path(urlsplit(final_url).path).suffix.lower()
            if not re.fullmatch(r"\.[a-z0-9]{1,10}", suffix):
                suffix = mimetypes.guess_extension(kind) or ".bin"
            if kind in ("text/html", "application/xhtml+xml"):
                suffix = ".html"
            name = "index.html" if url == self.start else hashlib.sha256(url.encode()).hexdigest() + suffix
            self.files[url] = name
            self.documents[url] = (data, kind, charset, final_url, depth)
            if kind in ("text/html", "application/xhtml+xml"):
                text = data.decode(charset or "utf-8", errors="replace")
                parser = HTMLRewriter(final_url, lambda b, r, p: self.enqueue(b, r, p, depth + 1))
                parser.feed(text)
            elif kind == "text/css":
                text = data.decode(charset or "utf-8", errors="replace")
                rewrite_css(text, final_url, lambda b, r, p: self.enqueue(b, r, p, depth))

        def convert(base, reference, page):
            url = normalized(base, reference, self.origin)
            if url in self.files:
                fragment = urlsplit(urljoin(base, reference)).fragment
                return self.files[url] + ("#" + fragment if fragment else "")
            return reference

        for url, (data, kind, charset, final_url, depth) in self.documents.items():
            if kind in ("text/html", "application/xhtml+xml"):
                parser = HTMLRewriter(final_url, convert)
                parser.feed(data.decode(charset or "utf-8", errors="replace"))
                data = "".join(parser.output).encode("utf-8")
            elif kind == "text/css":
                data = rewrite_css(data.decode(charset or "utf-8", errors="replace"),
                                   final_url, convert).encode("utf-8")
            (self.directory / self.files[url]).write_bytes(data)
        return {"index": str((self.directory / "index.html").resolve()),
                "pages": self.pages, "assets": self.assets,
                "warnings": self.warnings}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("url")
    parser.add_argument("directory")
    args = parser.parse_args()
    try:
        print(json.dumps(Downloader(args.url, args.directory).run()))
    except (OSError, ValueError) as error:
        print(str(error), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
