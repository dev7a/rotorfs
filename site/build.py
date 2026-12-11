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
- index.html gets the home-lab drawing from docs/images/lab-dark.svg where it says <!-- build:lab -->,
  without its backdrop, frame and caption, which the page draws itself, and without the light sweep
  across its floor, which styles.css draws (.lab-sweep); styles.css also repaints the drawing as a
  blueprint;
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

SITE_URL = "https://dev7a.github.io/rotorfs/"

SITE = pathlib.Path(__file__).resolve().parent
REPO = SITE.parent
SRC = SITE / "src"
DIST = SITE / "dist"
PARTIALS = SRC / "_partials"
LAB = REPO / "docs/images/lab-dark.svg"
IMAGES = ["macs-dark.png", "macs-light.png"]
# The home page's hero for the README, which readme_drawing() makes and site/tools/readme_lab.py writes.
README_DRAWINGS = {theme: REPO / f"docs/images/lab-blueprint-{theme}.svg" for theme in ("dark", "light")}
# GitHub's page color in each theme, behind the README's drawing. The labels' outlines are painted in it, so
# they show on GitHub's other themes, such as Dark dimmed.
README_BACKGROUND = {"dark": "#0d1117", "light": "#ffffff"}
# The properties that place the page's layers, which the README's drawing stacks in one SVG instead.
PAGE_LAYOUT = {"position", "inset", "width", "height", "aspect-ratio", "pointer-events", "mask-image"}
# A rule in styles.css for the hero's classes, the drawing's, the floor plan's and the pulses'.
HERO_RULE = r"\.(?:lab-art|lab-plan|lab-pulses)\b|\.(?:plan|pulse)-"
# The rules for the hero that are the page's alone: the drawing's place on the page, the Pause button and the
# dive, and reduced motion, which hides the pulses as the README's drawing does. A change to one stops the build
# until readme_drawing() follows, as does any other rule for the hero that it can't read.
PAGE_ONLY = {
    ".lab-art { position: relative; display: block; width: 100%; overflow: visible; }",
    ".see-art:is(.is-paused, .is-diving) :is(.b-led, .b-breathe, .b-load, .lab-pulses path, .lab-sweep span) "
    "{ animation-play-state: paused !important; }",
    ".pause, .lab-pulses, .ra-pulse, .pair-cable .flow { display: none !important; }",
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


def lab_drawing():
    """docs/images/lab-dark.svg as inline markup for the home page's hero."""
    svg = LAB.read_text(encoding="utf-8")
    svg = svg.replace('<?xml version="1.0" encoding="UTF-8"?>\n', "", 1)
    root = one(r"<svg [^>]*>", svg, "<svg> start tag in the drawing")
    viewbox = one(r'viewBox="[^"]+"', root.group(0), "viewBox on the drawing").group(0)
    title = one(r'<title id="t">([^<]+)</title>', svg, "drawing title")
    # An SVG <title> shows as a tooltip over the whole drawing, so the page names it with aria-label instead.
    label = title.group(1).replace('"', "&quot;")
    svg = svg.replace(root.group(0), f'<svg class="lab-art" {viewbox} role="img" aria-label="{label}">', 1)
    svg = svg.replace(title.group(0), "", 1)
    # The page is the backdrop, and its heading replaces the drawing's frame and caption.
    for pattern, what in [
        (r'<rect width="1200" height="700" fill="url\(#b-bg\)"></rect>\n', "drawing backdrop"),
        (r'<g fill="none" stroke="#4de3ff" stroke-opacity="0.45" stroke-width="1.4" aria-hidden="true">\n'
         r'<path d="M24 52[^"]*"></path>\n</g>\n', "drawing frame"),
        (r'<g>\n<text x="48" y="610".*?</g>\n', "drawing caption"),
    ]:
        svg = svg.replace(one(pattern, svg, what, re.S).group(0), "", 1)
    # The floor drops its mask, which Safari draws again for every frame of anything that moves over it and
    # at each new scale of the dive. The grid fades out by a gradient stroke with the mask's numbers, and the
    # light sweep across the floor leaves the drawing for styles.css (.lab-sweep), which copies these numbers:
    # a drawing that changes them stops the build until styles.css and these patterns follow it.
    for pattern, what in [
        (r"@keyframes b-sweep\{0%\{transform:translateX\(-520px\)\}100%\{transform:translateX\(1320px\)\}\}\n",
         "sweep's keyframes"),
        (r"\.b-sweep\{animation:b-sweep 9s linear infinite\}\n", "sweep's animation"),
        (r'<mask id="b-floor-mask"><rect width="1200" height="700" fill="url\(#b-fade\)"></rect></mask>\n',
         "floor's mask"),
        (r'<linearGradient id="b-band" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#4de3ff" '
         r'stop-opacity="0"></stop><stop offset="0.5" stop-color="#4de3ff" stop-opacity="0.18"></stop><stop '
         r'offset="1" stop-color="#4de3ff" stop-opacity="0"></stop></linearGradient>\n', "sweep's band"),
        (r'<g class="b-sweep"><rect x="0" y="-100" width="420" height="900" fill="url\(#b-band\)" '
         r'transform="skewX\(-30\)"></rect></g>\n', "sweep"),
    ]:
        svg = svg.replace(one(pattern, svg, what).group(0), "", 1)
    fade = (r'<radialGradient id="b-fade" cx="600" cy="330" r="470" gradientUnits="userSpaceOnUse"><stop offset="0" '
            r'stop-color="#fff"></stop><stop offset="0.7" stop-color="#fff" stop-opacity="0.45"></stop><stop '
            r'offset="1" stop-color="#fff" stop-opacity="0"></stop></radialGradient>')
    fade = one(fade, svg, "floor's fade").group(0)
    svg = svg.replace(fade, fade.replace('id="b-fade"', 'id="b-grid"').replace("#fff", "#4de3ff"), 1)
    grid = one(r'<g mask="url\(#b-floor-mask\)" aria-hidden="true">\n(<path d="M603 -89[^"]*" fill="none" '
               r'stroke=)"#4de3ff"( stroke-opacity="0.16" stroke-width="1"></path>\n</g>)', svg, "floor's grid")
    svg = svg.replace(grid.group(0), f'<g aria-hidden="true">\n{grid.group(1)}"url(#b-grid)"{grid.group(2)}', 1)
    return svg.strip()


def readme_drawing(theme, background=None):
    """The home page's hero as one SVG file for the README, in the "dark" or "light" theme.

    The page stacks the hero from four parts: the floor plan in index.html, the drawing from lab_drawing(), the
    pulses in index.html, and the rules in styles.css that repaint the drawing as a blueprint and style the plan
    and the pulses. This stacks the same parts in one SVG, with those rules in its <style>. In the light theme
    the page's rules for light mode follow the others, as they do on the page, and each var() that the page's
    :root sets takes its value for the theme, except --bg, which is `background`, by default README_BACKGROUND:
    the labels knock the plan out in the color of the page behind the drawing. PAGE_LAYOUT properties, which
    place the page's layers, are left out, and the plan's mask-image becomes an SVG mask with the same numbers.
    The light sweep across the floor is the page's alone.

    It reads styles.css a line at a time: a rule for the hero has to be on one line, at the top level or in a
    block of rules for light mode, and start with one of the hero's classes. Any other rule for the hero stops
    the build, unless it's in PAGE_ONLY, so the drawing can't fall behind the page unseen."""
    css = re.sub(r"/\*.*?\*/", "", (SRC / "styles.css").read_text(encoding="utf-8"), flags=re.S)
    page = (SRC / "index.html").read_text(encoding="utf-8")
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
    rules += one(r"@keyframes pulse-out \{[^\n]*\}\n@keyframes pulse-in \{[^\n]*\}", css,
                 "pulses' keyframes").group(0).splitlines()
    rules.append("@media (prefers-reduced-motion:reduce){.lab-pulses{display:none}}")
    style = re.sub(r"var\((--[a-z0-9-]+)\)", lambda m: variables.get(m.group(1), m.group(0)), "\n".join(rules))
    unset = sorted(set(re.findall(r"var\((--[a-z0-9-]+)", style)) - {"--pulse-delay"})
    if unset:
        fail(f"the README's drawing has no value for {', '.join(unset)}")
    # The plan fades out by this mask on the page; the SVG mask below has its numbers, so a change to them stops
    # the build until it follows. The ellipse is 600 × 607.5 around (600, 270.7), in the plan's coordinates.
    one(r"\.lab-plan \{[^\n]*mask-image: radial-gradient\(50% 75% at 50% 47%, #000 60%, transparent\);", css,
        "floor plan's mask")
    plan = one(r'<svg class="lab-plan" viewBox="0 -110 1200 810" aria-hidden="true" focusable="false">\n(.*?)\n\s*'
               r'</svg>', page, "floor plan", re.S).group(1).strip()
    pulses = one(r'<svg class="lab-pulses" viewBox="0 0 1200 700" aria-hidden="true" focusable="false">\n(.*?)\n\s*'
                 r'</svg>', page, "pulses", re.S).group(1)
    pulses = re.sub(r"\s*<!--.*?-->", "", pulses, flags=re.S).strip()
    font = one(r'font-family="[^"]+"', one(r"<svg [^>]*>", LAB.read_text(encoding="utf-8"), "<svg> start tag in the "
               "drawing").group(0), "font-family on the drawing").group(0)
    drawing = lab_drawing()
    root = one(r'<svg class="lab-art" viewBox="0 0 1200 700" role="img" aria-label="([^"]+)">', drawing,
               "<svg> start tag of the page's drawing")
    title = root.group(1).replace("&quot;", '"')
    drawing = drawing.replace(
        root.group(0), '<svg class="lab-art" width="1200" height="700" viewBox="0 0 1200 700" overflow="visible">', 1)
    return "\n".join([
        '<?xml version="1.0" encoding="UTF-8"?>',
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 -110 1200 810" width="1200" height="810" {font} '
        f'role="img" aria-labelledby="t"><title id="t">{title}</title>',
        f"<style>{style}</style>",
        '<defs><radialGradient id="plan-fade" cx="600" cy="270.7" r="600" gradientUnits="userSpaceOnUse" '
        'gradientTransform="translate(0 -3.38) scale(1 1.0125)"><stop offset="0.6" stop-color="#fff"></stop>'
        '<stop offset="1" stop-color="#fff" stop-opacity="0"></stop></radialGradient>'
        '<mask id="plan-mask"><rect x="0" y="-110" width="1200" height="810" fill="url(#plan-fade)"></rect></mask>'
        '</defs>',
        f'<g class="lab-plan" mask="url(#plan-mask)" aria-hidden="true">\n{plan}\n</g>',
        drawing,
        f'<g class="lab-pulses" aria-hidden="true">\n{pulses}\n</g>',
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


def page_values(page, text, partials, lab):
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
    values["lab"] = lab
    values["root"] = root
    values["toc"] = None  # built on demand: only pages with headings ask for it
    return values


def render(page, text, partials, lab):
    values = page_values(page, text, partials, lab)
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
    lab = lab_drawing()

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
            out.write_bytes(render(key, path.read_text(encoding="utf-8"), partials, lab).encode("utf-8"))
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
