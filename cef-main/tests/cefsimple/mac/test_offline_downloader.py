import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest


SCRIPT = Path(__file__).with_name("offline_downloader.py")
spec = importlib.util.spec_from_file_location("offline_downloader", SCRIPT)
downloader = importlib.util.module_from_spec(spec)
spec.loader.exec_module(downloader)


class Handler(BaseHTTPRequestHandler):
    requests = []

    def do_GET(self):
        self.requests.append(self.path)
        if self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", "http://localhost:1/blocked")
            self.end_headers()
            return
        pages = {
            "/": ("text/html", b'''<!doctype html><html><head>
              <base href="/sub/"><meta charset="iso-8859-1">
              <link rel="stylesheet" href="style.css"></head><body>
              <a href="page#section">Page</a><a href="/redirect">Redirect</a>
              <img src="image.png"><img src="/missing">
              <a href="http://localhost:1/external">External</a>
              </body></html>'''),
            "/sub/page": ("text/html", b'<a href="/level2">Next</a>'),
            "/level2": ("text/html", b'<a href="/level3">Too deep</a>'),
            "/level3": ("text/html", b"Must not be downloaded"),
            "/sub/style.css": ("text/css", b'body{background:url("image.png")}'),
            "/sub/image.png": ("image/png", b"PNG"),
        }
        if self.path not in pages:
            self.send_error(404)
            return
        content_type, body = pages[self.path]
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        pass


class DownloaderTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.base = f"http://127.0.0.1:{cls.server.server_port}"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join()

    def setUp(self):
        Handler.requests = []

    def test_download_rewrites_links_and_assets_and_respects_boundaries(self):
        with tempfile.TemporaryDirectory() as temp:
            result = downloader.Downloader(self.base + "/", Path(temp) / "copy").run()
            root = Path(result["index"])
            content = root.read_text()
            self.assertNotIn("<base", content)
            self.assertIn('<meta charset="utf-8">', content)
            self.assertNotIn("iso-8859-1", content)
            self.assertIn("http://localhost:1/external", content)
            self.assertNotIn("/level3", Handler.requests)
            self.assertEqual(len(result["warnings"]), 2)

            html_files = list(root.parent.glob("*.html"))
            self.assertEqual(len(html_files), 3)
            page_url = self.base + "/sub/page"
            expected_page = hashlib.sha256(page_url.encode()).hexdigest() + ".html"
            self.assertIn(expected_page + "#section", content)
            self.assertTrue((root.parent / expected_page).exists())
            css = next(root.parent.glob("*.css")).read_text()
            image = next(root.parent.glob("*.png"))
            self.assertIn(image.name, content)
            self.assertIn(image.name, css)
            self.assertEqual(image.read_bytes(), b"PNG")

    def test_page_and_asset_limits_are_reported(self):
        with tempfile.TemporaryDirectory() as temp:
            old_pages, old_assets = downloader.MAX_PAGES, downloader.MAX_ASSETS
            downloader.MAX_PAGES, downloader.MAX_ASSETS = 1, 1
            try:
                result = downloader.Downloader(self.base + "/", Path(temp) / "copy").run()
            finally:
                downloader.MAX_PAGES, downloader.MAX_ASSETS = old_pages, old_assets
            self.assertIn("Page limit reached", result["warnings"])
            self.assertIn("Asset limit reached", result["warnings"])
            self.assertEqual(result["pages"], 1)
            self.assertEqual(result["assets"], 1)

    def test_cli_reports_starting_page_errors(self):
        with tempfile.TemporaryDirectory() as temp:
            result = subprocess.run(
                [sys.executable, str(SCRIPT), self.base + "/missing", str(Path(temp) / "copy")],
                capture_output=True, text=True, check=False)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Could not download the starting page", result.stderr)

    def test_rejects_non_web_and_credential_urls(self):
        for url in ("file:///tmp/file", "https://user:password@example.com/"):
            with self.subTest(url=url), self.assertRaises(ValueError):
                downloader.Downloader(url, "unused")


if __name__ == "__main__":
    unittest.main()
