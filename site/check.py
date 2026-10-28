#!/usr/bin/env python3
"""Check the built site in site/dist before it is published.

    python3 site/build.py && python3 site/check.py

Exits 1 with one line per problem unless all of these hold:
- Every page has lang="en", a <title>, a meta description, one <h1> and no skipped heading level. Ids
  are unique, aria-labelledby points at one, and every <img> has alt, width and height.
- Every src, href, srcset and CSS url() names a file in dist by a relative URL, so the site works under
  /rotorfs/, on its own domain and from a local web server. The exceptions: an <a href> may go to
  any https page; canonical, og:url and og:image are SITE_URL plus a file in dist; and 404.html, which
  GitHub Pages serves at any depth, links with SITE_URL instead of relative URLs. Every #fragment names
  an id on its page.
- Nothing loads from another origin: no inline script, event handler, meta refresh or @import, no
  url() outside dist in the stylesheet, in <style> blocks or in style attributes, no absolute or
  protocol-relative URL in the site's scripts, and every page carries the expected
  Content-Security-Policy before anything that loads. The browser enforces the CSP; these checks
  make sure the pages would not need it.
- Nothing is left over from the build: no {root}, {site}, {url}, {title}, {description} or
  <!-- build: placeholder.
- The text uses only characters in the fonts' latin subsets, plus → and ⌘, which the system font draws.
- sitemap.xml lists every page but 404.html, and og:image is a 1200 × 630 PNG.
- Every fill and stroke color in the home page's drawing has a light-mode rule in styles.css, every
  such rule names a color the drawing uses, and the gradients the light-mode rules recolor exist.
Standard library only.
"""
import html.parser
import pathlib
import re
import struct
import sys
import urllib.parse

SITE = pathlib.Path(__file__).resolve().parent
DIST = SITE / "dist"
sys.dont_write_bytecode = True  # no __pycache__ in the checkout
sys.path.insert(0, str(SITE))
from build import SITE_URL  # noqa: E402

CSP = ("default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; "
       "font-src 'self'; connect-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'")
LEFTOVERS = ["{root}", "{site}", "{url}", "{title}", "{description}", "<!-- build:", "/* build:"]
SCHEME = re.compile(r"^[a-zA-Z][a-zA-Z0-9+.-]*:")
CSS_URL = re.compile(r"url\(\s*(['\"]?)(.*?)\1\s*\)")
# The unicode-range of Google Fonts' latin subset, which the three .woff2 files are.
LATIN = [(0x0000, 0x00FF), (0x0131, 0x0131), (0x0152, 0x0153), (0x02BB, 0x02BC), (0x02C6, 0x02C6),
         (0x02DA, 0x02DA), (0x02DC, 0x02DC), (0x0304, 0x0304), (0x0308, 0x0308), (0x0329, 0x0329),
         (0x2000, 0x206F), (0x20AC, 0x20AC), (0x2122, 0x2122), (0x2191, 0x2191), (0x2193, 0x2193),
         (0x2212, 0x2212), (0x2215, 0x2215), (0xFEFF, 0xFEFF), (0xFFFD, 0xFFFD)]
SYSTEM_GLYPHS = {"→", "⌘"}
URL_ATTRS = {"src", "href", "srcset", "poster", "data", "xlink:href", "action", "formaction"}
LOADING_TAGS = {"link", "script", "img", "source", "style", "svg", "video", "audio", "iframe", "object"}
LAB_COLOR = re.compile(r'\b(fill|stroke)="(#[0-9a-fA-F]{3,6})"')
LIGHT_RULE = re.compile(r'\.lab-art \[(fill|stroke)="(#[0-9a-fA-F]{3,6})"\]')
LIGHT_GRADIENT = re.compile(r"\.lab-art #(b-[a-z]+) stop")

problems = []


def problem(message):
    problems.append(message)


class Page(html.parser.HTMLParser):
    """Every start tag with its attributes and line, the headings, and the inline scripts and styles."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.tags = []
        self.headings = []
        self.inline_scripts = 0
        self.in_style = False
        self.styles = []

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        self.tags.append((tag, attrs, self.getpos()[0]))
        if re.fullmatch(r"h[1-6]", tag):
            self.headings.append(int(tag[1]))
        if tag == "script" and "src" not in attrs:
            self.inline_scripts += 1
        if tag == "style":
            self.in_style = True
        if attrs.get("style"):
            self.styles.append(attrs["style"])

    def handle_startendtag(self, tag, attrs):
        self.handle_starttag(tag, attrs)
        self.in_style = False

    def handle_endtag(self, tag):
        if tag == "style":
            self.in_style = False

    def handle_data(self, data):
        if self.in_style:
            self.styles.append(data)


def target(page, url):
    """The dist file a relative or SITE_URL url names, and its fragment; None if it names nothing."""
    url, _, fragment = url.partition("#")
    if url.startswith(SITE_URL):
        path = DIST / urllib.parse.unquote(url[len(SITE_URL):])
    elif SCHEME.match(url) or url.startswith("//") or url.startswith("/"):
        return None, fragment
    elif url == "":
        path = DIST / page
    else:
        path = (DIST / page).parent / urllib.parse.unquote(url)
    if path.is_dir():
        path = path / "index.html"
    path = path.resolve()
    if DIST.resolve() not in path.parents or not path.is_file():
        return None, fragment
    return path, fragment


ids_cache = {}


def ids_of(path):
    if path not in ids_cache:
        parser = Page()
        parser.feed(path.read_text(encoding="utf-8"))
        ids_cache[path] = {attrs["id"] for _, attrs, _ in parser.tags if "id" in attrs}
    return ids_cache[path]


def check_url(page, line, tag, attr, url, rel):
    where = f"{page}:{line} <{tag} {attr}>"
    is_404 = page == "404.html"
    absolute_ok = tag == "link" and rel == "canonical" or tag == "meta"
    if url.startswith("https://") and not url.startswith(SITE_URL):
        if tag != "a":
            problem(f"{where} loads from another origin: {url}")
        return
    if SCHEME.match(url) and not url.startswith(SITE_URL):
        problem(f"{where} uses an unexpected scheme: {url}")
        return
    if url.startswith(SITE_URL) and not (is_404 or absolute_ok):
        problem(f"{where} should be relative: {url}")
    if is_404 and tag in {"a", "img", "script", "link", "source"} and not url.startswith(SITE_URL) \
            and not url.startswith("#"):
        problem(f"{where} on the 404 page should start with {SITE_URL}: {url}")
    path, fragment = target(page, url)
    if path is None:
        problem(f"{where} names no file in dist: {url}")
    elif fragment and path.suffix == ".html" and fragment not in ids_of(path):
        problem(f"{where} names a missing #{fragment}: {url}")


def check_style(where, base, text):
    """CSS from a stylesheet, a <style> block or a style attribute; url()s resolve against `base`."""
    if "@import" in text:
        problem(f"{where} has an @import")
    for match in CSS_URL.finditer(text):
        url = match.group(2)
        path = (base / url).resolve() if not (SCHEME.match(url) or url.startswith("/")) else None
        if url.startswith("#") or url.startswith("data:"):
            continue
        if path is None or DIST.resolve() not in path.parents or not path.is_file():
            problem(f"{where} has url({url}), which names no file in dist")


def check_text(name, text):
    for leftover in LEFTOVERS:
        if leftover in text:
            problem(f"{name} has a leftover '{leftover}'")
    for line_number, line in enumerate(text.splitlines(), 1):
        for char in line:
            code = ord(char)
            if char not in SYSTEM_GLYPHS and not any(low <= code <= high for low, high in LATIN):
                problem(f"{name}:{line_number} has U+{code:04X} {char!r}, outside the fonts' latin subset")


def check_page(page):
    text = (DIST / page).read_text(encoding="utf-8")
    check_text(page, text)
    parser = Page()
    parser.feed(text)
    if parser.rawdata.strip():
        problem(f"{page} has an unterminated comment, <style> or <script> that hides the rest of the page")
    parser.close()
    tags = parser.tags

    html_tag = next((attrs for tag, attrs, _ in tags if tag == "html"), {})
    if html_tag.get("lang") != "en":
        problem(f"{page} should have <html lang=\"en\">")
    if not re.search(r"<title>[^<]+</title>", text):
        problem(f"{page} has no <title>")
    metas = {attrs.get("name") or attrs.get("property") or attrs.get("http-equiv"): attrs.get("content")
             for tag, attrs, _ in tags if tag == "meta"}
    if not metas.get("description"):
        problem(f"{page} has no meta description")
    elif len(metas["description"]) > 170:
        problem(f"{page} has a meta description longer than 170 characters")
    if metas.get("Content-Security-Policy") != CSP:
        problem(f"{page} does not carry the expected Content-Security-Policy")
    if parser.inline_scripts:
        problem(f"{page} has an inline <script>")
    if any(attrs.get("http-equiv", "").lower() == "refresh" for tag, attrs, _ in tags if tag == "meta"):
        problem(f"{page} has a meta refresh")
    csp_at = next((i for i, (tag, attrs, _) in enumerate(tags)
                   if tag == "meta" and attrs.get("http-equiv") == "Content-Security-Policy"), None)
    first_load = next((i for i, (tag, _, _) in enumerate(tags) if tag in LOADING_TAGS), None)
    if csp_at is not None and first_load is not None and first_load < csp_at:
        problem(f"{page} loads something before its Content-Security-Policy")
    for css in parser.styles:
        check_style(f"{page} inline CSS", (DIST / page).parent, css)
    if parser.headings.count(1) != 1:
        problem(f"{page} should have one <h1>, not {parser.headings.count(1)}")
    for before, after in zip(parser.headings, parser.headings[1:]):
        if after > before + 1:
            problem(f"{page} skips from <h{before}> to <h{after}>")
            break

    ids = [attrs["id"] for _, attrs, _ in tags if "id" in attrs]
    for duplicate in sorted({i for i in ids if ids.count(i) > 1}):
        problem(f"{page} repeats the id '{duplicate}'")
    for tag, attrs, line in tags:
        if any(name.startswith("on") for name in attrs):
            problem(f"{page}:{line} <{tag}> has an inline event handler")
        for ref in (attrs.get("aria-labelledby") or "").split():
            if ref not in ids:
                problem(f"{page}:{line} <{tag}> aria-labelledby names a missing id '{ref}'")
        if tag == "img":
            for required in ("alt", "width", "height"):
                if required not in attrs:
                    problem(f"{page}:{line} <img> has no {required}")
        for attr, value in attrs.items():
            if attr not in URL_ATTRS and not (tag == "meta" and attrs.get("property") in {"og:url", "og:image"}
                                              and attr == "content"):
                continue
            if value is None:
                continue
            urls = [part.strip().split()[0] for part in value.split(",")] if attr == "srcset" else [value]
            for url in urls:
                check_url(page, line, tag, attr, url, attrs.get("rel"))

    canonical = next((attrs.get("href") for tag, attrs, _ in tags
                      if tag == "link" and attrs.get("rel") == "canonical"), None)
    expected = SITE_URL + ("" if page == "index.html" else page.removesuffix("index.html"))
    if page != "404.html" and canonical != expected:
        problem(f"{page} should have the canonical URL {expected}, not {canonical}")
    if metas.get("og:url") != canonical:
        problem(f"{page} should have og:url equal to its canonical URL")
    return metas


def check_css(name):
    text = (DIST / name).read_text(encoding="utf-8")
    check_text(name, text)
    check_style(name, (DIST / name).parent, text)


def check_lab():
    """The light-mode rules in styles.css cover the drawing's colors, and only those."""
    page = (DIST / "index.html").read_text(encoding="utf-8")
    drawing = re.search(r'<svg class="lab-art".*?</svg>', page, re.S)
    if not drawing:
        problem("index.html has no drawing (<svg class=\"lab-art\">)")
        return
    css = (DIST / "styles.css").read_text(encoding="utf-8")
    used = {(kind, color.lower()) for kind, color in LAB_COLOR.findall(drawing.group(0))}
    ruled = {(kind, color.lower()) for kind, color in LIGHT_RULE.findall(css)}
    for kind, color in sorted(used - ruled):
        problem(f"styles.css has no light-mode rule for the drawing's {kind} {color}")
    for kind, color in sorted(ruled - used):
        problem(f"styles.css has a light-mode rule for {kind} {color}, which the drawing doesn't use")
    for gradient in sorted(set(LIGHT_GRADIENT.findall(css))):
        if f'id="{gradient}"' not in drawing.group(0):
            problem(f"styles.css recolors #{gradient}, which the drawing doesn't define")


def png_size(path):
    data = path.read_bytes()[:24]
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    return struct.unpack(">II", data[16:24])


def main():
    if not (DIST / "index.html").is_file():
        sys.exit("check.py: no site/dist/index.html; run site/build.py first")
    pages = sorted(path.relative_to(DIST).as_posix() for path in DIST.rglob("*.html"))
    og_images = set()
    for page in pages:
        og_images.add(check_page(page).get("og:image"))
    for path in sorted(DIST.rglob("*")):
        if path.suffix in {".css", ".js"}:
            name = path.relative_to(DIST).as_posix()
            if path.suffix == ".css":
                check_css(name)
            else:
                script = path.read_text(encoding="utf-8")
                check_text(name, script)
                if re.search(r"https?://|[\"'`]//", script):
                    problem(f"{name} has an absolute or protocol-relative URL")
    check_lab()

    for image in sorted(i for i in og_images if i):
        path = DIST / image[len(SITE_URL):] if image.startswith(SITE_URL) else None
        if path is None or not path.is_file() or png_size(path) != (1200, 630):
            problem(f"og:image {image} should be a 1200 × 630 PNG in dist")

    sitemap = (DIST / "sitemap.xml").read_text(encoding="utf-8") if (DIST / "sitemap.xml").is_file() else ""
    listed = sorted(re.findall(r"<loc>([^<]+)</loc>", sitemap))
    expected = sorted(SITE_URL + ("" if page == "index.html" else page.removesuffix("index.html"))
                      for page in pages if page != "404.html")
    if listed != expected:
        problem(f"sitemap.xml should list {expected}, not {listed}")

    for line in problems:
        print("check.py: " + line)
    if problems:
        sys.exit(1)
    print(f"check.py: {len(pages)} pages, all checks passed")


if __name__ == "__main__":
    main()
