#!/usr/bin/env python3
"""Build the RotorFS website from site/src into a clean site/dist.

    python3 site/build.py

Everything in src is copied as it is, except dotfiles and src/_partials. On the way:
- each page (every .html file) gets the shared head, header and footer from src/_partials where it says
  <!-- build:head -->, <!-- build:header --> and <!-- build:footer -->. In pages and partials, {root} is
  the relative path back to the site root ("" or "../"), so the site works under /rotorfs/, on its own
  domain and from a local web server (links end in a folder, which a web server, not file://, turns
  into its index.html). 404.html is the exception: GitHub Pages serves it at any
  depth, so its {root} is SITE_URL;
- the head's canonical and og: URLs are SITE_URL plus the page's own path, and its og:title and
  og:description repeat the page's <title> and <meta name="description">;
- the header link to the current page, if the header has one, gets aria-current="page";
- a page with <!-- build:toc --> gets a list of links to its <h2 id> headings;
- index.html gets the hero's drawing from hero.py where it says <!-- build:hero -->: the wide layout and
  the tall one for phones, which styles.css paints as a blueprint and animates;
- the screenshots in IMAGES, which the guide shows, are copied from docs/images into dist/assets/shots;
- dist/sitemap.xml lists every page but 404.html.
readme_drawing() makes the same hero, blueprint and all, as one SVG file for the README; tools/readme_lab.py writes
it into docs/images, and check.py fails while it's out of date.
SITE_URL is the one place the site's address is written; moving the site to its own domain means
changing it here. Standard library only, and the same input always gives byte-identical output.
"""
import pathlib
import re
import shutil
import sys

sys.dont_write_bytecode = True  # no __pycache__ in the checkout
import hero  # noqa: E402

SITE_URL = "https://dev7a.github.io/rotorfs/"

SITE = pathlib.Path(__file__).resolve().parent
REPO = SITE.parent
SRC = SITE / "src"
DIST = SITE / "dist"
PARTIALS = SRC / "_partials"
IMAGES = ["macs-dark.png", "macs-light.png"]
# The home page's hero for the README, which readme_drawing() makes and site/tools/readme_lab.py writes.
README_DRAWINGS = {theme: REPO / f"docs/images/lab-blueprint-{theme}.svg" for theme in ("dark", "light")}
# GitHub's page color in each theme, behind the README's drawing. The labels' outlines are painted in it, so
# they show on GitHub's other themes, such as Dark dimmed.
README_BACKGROUND = {"dark": "#0d1117", "light": "#ffffff"}
# The properties that place the page's layers, which the README's drawing stacks in one SVG instead.
PAGE_LAYOUT = {"position", "inset", "width", "height", "aspect-ratio", "pointer-events", "mask-image"}
# A rule in styles.css for the hero's drawing.
HERO_RULE = r"\.lab-art\b"
# The rules for the hero that are the page's alone: which layout shows, the loop that plugs the second cable
# in, the Pause button and the dive, and reduced motion, which shows the loop's last state and hides the pulses,
# as the README's drawing does. A change to one stops the build until readme_drawing() follows, as does any
# other rule for the hero that it can't read.
PAGE_ONLY = {
    ".lab-art.tall { display: none; max-width: 420px; margin-inline: auto; }",
    "@media (max-width: 639px) { .lab-art.wide { display: none; } .lab-art.tall { display: block; } }",
    ".lab-art .first { animation: hero-first 8s ease-in-out infinite; }",
    ".lab-art .second { animation: hero-second 8s ease-in-out infinite; }",
    ".lab-art .plug-l { animation: hero-plug-l 8s ease-in-out infinite; }",
    ".lab-art .plug-r { animation: hero-plug-r 8s ease-in-out infinite; }",
    ".see-art:is(.is-paused, .is-diving) .lab-art :is(.pulse path, .first, .second, .plug-l, .plug-r) "
    "{ animation-play-state: paused !important; }",
    ".pause, .lab-art .pulse, .ra-pulse, .pair-cable .flow { display: none !important; }",
    ".lab-art :is(.first, .second, .plug-l, .plug-r) { animation: none; }",
    ".lab-art .first { opacity: 0; }",
}

PLACEHOLDER = re.compile(r"<!-- build:([a-z-]+) -->")
TITLE = re.compile(r"<title>([^<]+)</title>")
DESCRIPTION = re.compile(r'<meta name="description" content="([^"]+)">')
H2 = re.compile(r'<h2 id="([a-z0-9-]+)">(.+?)</h2>')


def fail(message):
    raise SystemExit("build.py: " + message)


def one(pattern, text, what, flags=0):
    """The single match of `pattern` in `text`; anything else is an error."""
    found = list(re.finditer(pattern, text, flags))
    if len(found) != 1:
        fail(f"expected one {what}, found {len(found)}")
    return found[0]


def hero_drawings():
    """The hero's two drawings for the home page: the wide layout and the tall one, which styles.css shows on
    phones. Each is named by aria-label, as an SVG <title> would show as a tooltip over the whole drawing."""
    out = []
    for layout, ids in (("wide", "hw"), ("tall", "ht")):
        w, h = hero.size(layout)
        out.append(f'<svg class="lab-art {layout}" viewBox="0 0 {w} {h}" role="img" aria-label="{hero.LABEL}">'
                   f'{hero.drawing(layout, "loop", ids)}</svg>')
    return "\n".join(out)


def readme_drawing(theme, background=None, viewbox=None):
    """The home page's hero as one SVG file for the README, in the "dark" or "light" theme.

    It is the wide layout from hero.py with both cables plugged in, and the rules in styles.css that paint the
    drawing in its <style>. In the light theme the page's rules for light mode follow the others, as they do on
    the page, and each var() that the page's :root sets takes its value for the theme, except --bg, which is
    `background`, by default README_BACKGROUND: the labels knock the drawing out in the color of the page behind
    it. PAGE_LAYOUT properties, which place the drawing on the page, are left out. `viewbox` shows a part of the
    drawing, as the link preview does (tools/og.sh).

    It reads styles.css a line at a time: a rule for the hero has to be on one line, at the top level or in a
    block of rules for light mode, and start with .lab-art. Any other rule for the hero stops the build, unless
    it's in PAGE_ONLY, so the drawing can't fall behind the page unseen."""
    css = re.sub(r"/\*.*?\*/", "", (SRC / "styles.css").read_text(encoding="utf-8"), flags=re.S)
    for rule in PAGE_ONLY:
        one(re.escape(rule), css, "rule for the hero that is the page's alone")
    variables, rules, media = {}, [], None
    for line in map(str.rstrip, css.splitlines()):
        if line.strip() in PAGE_ONLY:
            continue
        if line.startswith("@media ") and line.endswith("{"):
            media = line
        elif line == "}":
            media = None
        elif media in (None, "@media (prefers-color-scheme: light) {"):
            applies = media is None or theme == "light"
            setting = re.fullmatch(r"\s*(--[a-z0-9-]+): (.+);", line)
            rule = re.fullmatch(rf"\s*((?:{HERO_RULE})[^{{]*?) \{{ (.*) \}}", line)
            if setting and applies:
                variables[setting.group(1)] = setting.group(2)
            if rule:
                declarations = [part.strip() for part in rule.group(2).split(";") if part.strip()]
                kept = [part for part in declarations if part.split(":")[0] not in PAGE_LAYOUT]
                if kept and applies:
                    rules.append(f"{rule.group(1)}{{{';'.join(kept)}}}")
                continue
        if re.search(HERO_RULE, line):
            fail(f"styles.css has a rule for the hero that the README's drawing can't take: {line.strip()}")
    variables["--bg"] = background or README_BACKGROUND[theme]
    rules.append(one(r"@keyframes pulse-out \{[^\n]*\}", css, "pulses' keyframes").group(0))
    rules.append("@media (prefers-reduced-motion:reduce){.lab-art .pulse{display:none}}")
    style = re.sub(r"var\((--[a-z0-9-]+)\)", lambda m: variables.get(m.group(1), m.group(0)), "\n".join(rules))
    unset = sorted(set(re.findall(r"var\((--[a-z0-9-]+)", style)) - {"--pulse-delay"})
    if unset:
        fail(f"the README's drawing has no value for {', '.join(unset)}")
    w, h = hero.size("wide")
    x, y, w, h = viewbox or (0, 0, w, h)
    return "\n".join([
        '<?xml version="1.0" encoding="UTF-8"?>',
        f'<svg xmlns="http://www.w3.org/2000/svg" class="lab-art" viewBox="{x} {y} {w} {h}" width="{w}" height="{h}" '
        f'role="img" aria-labelledby="t"><title id="t">{hero.LABEL}</title>',
        f"<style>{style}</style>",
        hero.drawing("wide", "final", "h"),
        "</svg>",
        "",
    ])


def toc(page, text):
    items = [f'<li><a href="#{anchor}">{re.sub(r"<[^>]+>", "", label)}</a></li>'
             for anchor, label in H2.findall(text)]
    if not items:
        fail(f"{page} asks for a table of contents but has no <h2 id> headings")
    if len(items) != text.count("<h2"):
        fail(f'{page} has an <h2> the table of contents can\'t list: write each as <h2 id="name">Text</h2>')
    return '<ol class="toc-list">\n' + "\n".join(items) + "\n</ol>"


def page_values(page, text, partials, drawing):
    """The value of every placeholder the page may use."""
    depth = page.count("/")
    root = SITE_URL if page == "404.html" else "../" * depth
    path = "" if page == "index.html" else page.removesuffix("index.html")
    title = one(TITLE, text, f"<title> in {page}").group(1).replace('"', "&quot;")
    description = one(DESCRIPTION, text, f'<meta name="description"> in {page}').group(1)
    section = page.split("/")[0] if depth else ""

    def fill(partial):
        out = partials[partial]
        if partial == "header" and section:
            link = f'href="{{root}}{section}/"'
            if out.count(link) > 1:
                fail(f"the header links to {section}/ more than once")
            out = out.replace(link, link + ' aria-current="page"')
        return (out.replace("{root}", root).replace("{site}", SITE_URL).replace("{url}", SITE_URL + path)
                .replace("{title}", title).replace("{description}", description))

    values = {name: fill(name) for name in partials}
    values["hero"] = drawing
    values["root"] = root
    values["toc"] = None  # built on demand: only pages with headings ask for it
    return values


def render(page, text, partials, drawing):
    values = page_values(page, text, partials, drawing)
    seen = []

    def swap(match):
        key = match.group(1)
        if key not in values or key == "root":
            fail(f"{page} has an unknown placeholder '{key}'")
        seen.append(key)
        return toc(page, text) if key == "toc" else values[key]

    out = PLACEHOLDER.sub(swap, text).replace("{root}", values["root"])
    for key in ("head", "header", "footer"):
        if seen.count(key) != 1:
            fail(f"{page} should have the placeholder '{key}' once, not {seen.count(key)} times")
    if len(seen) != len(set(seen)):
        fail(f"{page} repeats a placeholder")
    return out


def main():
    partials = {path.stem: path.read_text(encoding="utf-8") for path in sorted(PARTIALS.glob("*.html"))}
    if sorted(partials) != ["footer", "head", "header"]:
        fail("src/_partials should hold footer.html, head.html and header.html")
    drawing = hero_drawings()

    if DIST.exists():
        shutil.rmtree(DIST)
    pages = []
    for path in sorted(SRC.rglob("*")):
        rel = path.relative_to(SRC)
        if rel.parts[0] == "_partials" or any(part.startswith(".") for part in rel.parts) or not path.is_file():
            continue
        out = DIST / rel
        out.parent.mkdir(parents=True, exist_ok=True)
        key = rel.as_posix()
        if path.suffix == ".html":
            out.write_bytes(render(key, path.read_text(encoding="utf-8"), partials, drawing).encode("utf-8"))
            pages.append(key)
        else:
            shutil.copyfile(path, out)

    shots = DIST / "assets/shots"
    shots.mkdir(parents=True, exist_ok=True)
    for name in IMAGES:
        shutil.copyfile(REPO / "docs/images" / name, shots / name)

    urls = [SITE_URL + ("" if page == "index.html" else page.removesuffix("index.html"))
            for page in pages if page != "404.html"]
    sitemap = ['<?xml version="1.0" encoding="UTF-8"?>',
               '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">']
    sitemap += [f"  <url><loc>{url}</loc></url>" for url in urls]
    sitemap += ["</urlset>", ""]
    (DIST / "sitemap.xml").write_text("\n".join(sitemap), encoding="utf-8")
    print(f"build.py: wrote {len(pages)} pages to {DIST.relative_to(REPO)} for {SITE_URL}")


if __name__ == "__main__":
    main()
