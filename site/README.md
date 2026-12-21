# RotorFS website

The source of <https://dev7a.github.io/rotorfs/>: a small static site in plain
HTML and CSS, with one script for the home page's motion. There are no
dependencies. The build and the check use only the Python standard library,
and the published pages load nothing from another origin: the fonts, icons and
screenshots are served from the site itself. Links to GitHub and Apple are
ordinary links.

## Build, check and preview

From the repository root:

```sh
python3 site/build.py && python3 site/check.py && python3 -m http.server -d site/dist 8000
```

Then open <http://localhost:8000/>.

- `build.py` deletes `site/dist` and copies `site/src` into it. On the way it
  gives every page the shared head, header and footer from `src/_partials`,
  adds a table of contents to the docs pages, puts the hero's drawing from
  `hero.py` into the home page, copies the guide's
  screenshots of the Connections view from `docs/images`, and writes `sitemap.xml`.
  Its docstring has the details. The same input always gives byte-identical
  output.
- `check.py` fails with one line per problem unless every page has its title,
  description and headings in order, every URL resolves to a file in `dist`,
  nothing loads from another origin, every page carries the expected
  Content-Security-Policy, and nothing is left over from the build. Its
  docstring has the full list.
- The site's address is written once, as `SITE_URL` in `build.py`. Every
  link between pages is relative, so the site also works on its own domain:
  to move it, change `SITE_URL` and set the domain in the repository's Pages
  settings. The app's Help menu opens the guide and troubleshooting pages by
  their full addresses, `RotorFSHelpLink` in `App/RotorFSApp.swift`, so change
  those with it, and when either page moves.

`.github/workflows/pages.yml` runs the same build and check on every pull
request that touches the site, the images it takes from `docs/images` or the
README's copies of its hero, and on `main` in dev7a/rotorfs it publishes
`site/dist` to GitHub Pages.

## What is where

```
site/
  build.py              src → dist, standard library only
  hero.py               draws the home page's hero, for the page, the README and the link preview
  check.py              the checks above
  tools/og.html, og.sh  the link preview image, rendered with Google Chrome
  tools/readme_lab.py   writes the README's copies of the home page's hero
  src/
    _partials/          the head, header and footer every page shares
    index.html          the home page
    get-started/        setup, pairing and a first folder
    guide/              everyday use, settings, updates and uninstalling
    troubleshooting/    fixes for common problems
    support/            how to get help and report security problems
    privacy/            the privacy policy
    404.html            the page GitHub Pages serves for a missing path
    styles.css          every style; dark by default, light under prefers-color-scheme
    site.js             the home page's motion: the dive into the Connections view, the
                        tour and its map, the race, the routes and the pairing
                        codes, and the Pause button
    assets/
      fonts/            Geist, Geist Mono and Instrument Serif (latin), with their licences
      icon-*.png        the app icon, from App/AppIcon.icon
      og.png            the 1200 × 630 link preview image
      shots/tour-*.png  the screenshots of the Connections view and Monitoring for the
                        home page's tour
      shots/turn-*/     frames of the Connections view that the tour plays as the
                        page scrolls, one folder for each color scheme
  dist/                 the built site (not committed)
```

The hero's drawing comes from `hero.py`: NVMe storage on a board in one Mac,
two Thunderbolt 5 cables, and memory on a board in another, wide for wider
screens and turned upright for phones. It paints nothing itself: `styles.css`
paints its classes as a blueprint, in dark and light mode, and plays its loop,
in which the second cable plugs in. The guide's screenshots come from
`docs/images`, where the README shows the same screenshots. The home page's
tour has screenshots of its own, `assets/shots/tour-*.png`, taken on the Mac
Studio with M3 Ultra, and frames of the same window in `assets/shots/turn-*`.

The README can't use the page's styles, so it shows the hero from copies of
its own, `docs/images/lab-blueprint-dark.svg` and `lab-blueprint-light.svg`.
`readme_drawing()` in `build.py` makes each one from the same drawing and
`styles.css` rules as the page, with both cables plugged in. After changing
either, run `python3 site/tools/readme_lab.py`; `check.py` fails until the
copies match.

The home page's motion is fitted to the drawing and the screenshots.
`site.js` lands the screenshot of the app's window on the drawing's right
board, at `DIVE_FACE` in `hero.py`; `check.py` fails if the two differ, if
`styles.css` and the drawing disagree on its classes, if a pulse leaves the
drawing's lit paths, or if `styles.css` animates a class that it doesn't hold
still for the Pause button and the dive. In
`site.js`, `WIN` is the app's window in the screenshots' pixels, which gives
the tour's frame its shape and crops the screenshots to it, and the tour's
stops are boxes measured in the same pixels. Several texts repeat what the
screenshots show, such as the rates and the pairing code: the tour's labels
(`STOPS` in `site.js`), and in `index.html` the tour's steps, the screenshots'
alt texts and captions, and the pairing scene. The labels, alt texts and
captions also name the Mac the screenshots were taken on. After new
screenshots, measure `WIN` and the boxes in `site.js` again, and check each of
those texts.

The tour's map is a canvas over the Connections screenshot. As the page
scrolls, it draws frames of the app's window from `assets/shots/turn-dark/` or
`turn-light/`: the panel of the other Mac Studio opens, then closes as it
opened, backwards, and the view turns to the cables at the back. The canvas in `index.html` gives the number of
frames (`data-frames`) and the frame with the panel open (`data-opened`). The
first frame is the Connections screenshot itself, so each folder starts at
`001.avif`. The frames up to `data-opened` open the panel, and the rest turn
the view from the screenshot's to the one at the back, the last. Each frame is
the window alone, `WIN`'s size, opaque over the page's panel color, as AVIF.
The Share and Pair boxes are measured on the screenshot, the Open box on
the frame with the panel open and the Watch box on the last; `PARTS` in
`site.js` says which frame each stop holds. `check.py` fails if a frame is
missing or the wrong size.

The icons come from the app icon. To make them again after it changes:

```sh
out=$(mktemp -d)
xcrun actool App/AppIcon.icon --compile "$out" --platform macosx \
  --minimum-deployment-target 27.0 --app-icon AppIcon \
  --output-partial-info-plist "$out/partial.plist"
iconutil -c iconset "$out/AppIcon.icns" -o "$out/AppIcon.iconset"
cp "$out/AppIcon.iconset/icon_16x16@2x.png" site/src/assets/icon-32.png
sips -z 64 64 "$out/AppIcon.iconset/icon_128x128@2x.png" --out site/src/assets/icon-64.png
sips -z 180 180 "$out/AppIcon.iconset/icon_128x128@2x.png" --out site/src/assets/icon-180.png
python3 script/strip_png_metadata.py site/src/assets/icon-*.png
```

The last step removes the EXIF and XMP metadata that the macOS image tools
write into the files, which changes nothing on screen. Then run
`site/tools/og.sh`, which renders the link preview image with the new icon.
Run it again whenever the hero changes, after `site/tools/readme_lab.py`:
the preview shows the README's dark copy of the hero.

## Writing for the site

The pages are friendlier, shorter versions of the README and the user guide,
and link to them for detail. Keep them in step: when a change to RotorFS
changes what the README or the user guide says, change the matching page too.
The privacy policy must say exactly what RotorFS stores and sends; update it,
with a new effective date, before the release that changes either.
