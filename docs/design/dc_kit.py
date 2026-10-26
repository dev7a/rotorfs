import json

# ---------- the palette ----------
# Every colour a helper draws with is a row in this table, so one drawing can
# be rendered in either appearance without a second copy of the drawing code.
# DARK holds the literals the dark artboards are drawn with, character for
# character. LIGHT is the same table read off the app's own light
# appearance — App/UI/RotorFSRows.swift's RotorFSPalette, measured from the
# light captures the UI view tests write.
#
# Text and hairlines are not listed: they climb one alpha ladder over `ink`,
# white in dark and black in light, the way AppKit's label and separator
# colours do. ink(0.08) is the row separator in both, and the two measure the
# same step — #3f3f3f on a dark card, #ebebeb on a white one.
DARK = {
    "ink": "255,255,255",
    # Surfaces. The card reads lighter than the ground it sits on in both
    # appearances; which system level does that differs, so each appearance
    # names its own pair.
    "page": "#1a1a1a",            # the artboard's own backdrop
    "window": "#252525",          # the Map's ground
    "window_edge": "rgba(255,255,255,0.08)",
    "card": "#2e2e2e",
    "card_edge": "rgba(255,255,255,0.06)",
    "card_dash": "rgba(255,255,255,0.18)",
    "sheet": "#2b2b2b",           # a sheet, a popover, the menu bar extra
    "sheet_edge": "rgba(255,255,255,0.1)",
    "sheet_shadow": "rgba(0,0,0,0.5)",
    "field": "#333333",           # a grouped field box on a sheet
    "scrim": "rgba(0,0,0,0.2)",   # the window behind a sheet
    # Controls. A light push button is lighter than a dark one is dark, so
    # these are measured rather than mirrored.
    "control": "rgba(255,255,255,0.12)",
    "control_off": "rgba(255,255,255,0.06)",
    "switch_off": "rgba(255,255,255,0.18)",
    "knob": "#ffffff",
    "knob_shadow": "rgba(0,0,0,0.35)",
    "seg_shadow": "rgba(0,0,0,0.3)",
    "toolbar": "rgba(255,255,255,0.1)",
    "toolbar_off": "rgba(255,255,255,0.04)",
    "toolbar_edge": "rgba(255,255,255,0.08)",
    "toolbar_edge_off": "rgba(255,255,255,0.05)",
    "toolbar_shadow": "rgba(0,0,0,0.25)",
    # The accent: row tiles, the cable and its node, a switch that is on, a
    # prominent button. The user's theme colour and nothing else — RotorFS
    # declares no accent of its own, so Multicolor gives the system blue
    # Finder's folders wear, here the dark appearance's system blue.
    "accent": "#0a84ff",
    "accent_rgb": "10,132,255",
    "accent_hover": "#409cff",
    "on_accent": "#ffffff",
    # Both tiles from the accent: a folder tile wears Finder's folder colour,
    # which is the accent while it is Automatic, and a drive tile the accent
    # itself. The two stops are the accent lightened and darkened.
    "folder_tile": ("#3d9aff", "#0a6fe0"),
    "drive_tile": ("#3d9aff", "#0a6fe0"),
    "off_tile": ("#8e8e93", "#636366"),
    # Data and state colours, which do not follow the accent: read and write
    # name the two directions the way Activity Monitor's graphs name theirs,
    # and green, orange and red are states.
    "read": "#0a84ff",
    "write": "#bf5af2",
    "green": "#30d158",
    "orange": "#ff9f0a",
    "orange_rgb": "255,159,10",
    "danger": "#ff6961",
    "danger_rgb": "255,105,97",
}

LIGHT = dict(
    DARK,
    ink="0,0,0",
    page="#e2e2e2",
    # RotorFSPalette.ground names its grey outright and .card is
    # controlBackgroundColor: #efefef under #ffffff, so the cards are the
    # lighter surface here too, by the step the dark pair takes. The page
    # behind the window is a step darker again, so the window still reads
    # against the canvas.
    window="#efefef",
    window_edge="rgba(0,0,0,0.12)",
    card="#ffffff",
    # RotorFSCardChrome strokes .separator at 0.45 and at 0.9 inside the
    # card, so a white card's edge pixel is #f4f4f4 — lighter than the
    # ground, not a dark hairline. The artboard's ring is drawn outside the
    # card, so it names the colour that lands there instead of the alpha
    # that would land it inside. What separates a card from the ground here
    # is the 16/255 step between them, not the rim.
    card_edge="rgba(255,255,255,0.31)",
    card_dash="rgba(0,0,0,0.09)",
    sheet="#ffffff",
    sheet_edge="rgba(0,0,0,0.12)",
    sheet_shadow="rgba(0,0,0,0.22)",
    field="#f2f2f2",
    control="rgba(0,0,0,0.06)",
    control_off="rgba(0,0,0,0.03)",
    switch_off="rgba(0,0,0,0.12)",
    knob_shadow="rgba(0,0,0,0.25)",
    seg_shadow="rgba(0,0,0,0.12)",
    toolbar="rgba(0,0,0,0.05)",
    toolbar_off="rgba(0,0,0,0.02)",
    toolbar_edge="rgba(0,0,0,0.08)",
    toolbar_edge_off="rgba(0,0,0,0.05)",
    toolbar_shadow="rgba(0,0,0,0.12)",
    # The system accent in light under Multicolor: RotorFS declares no
    # accent of its own, so its tiles wear the blue Finder's folders do.
    accent="#007aff",
    accent_rgb="0,122,255",
    accent_hover="#3395ff",
    # One tile colour, since the glyph already tells a share from a
    # connection. The two stops are the accent lightened and darkened by the
    # step the dark tiles use around theirs.
    folder_tile=("#3395ff", "#0062cc"),
    drive_tile=("#3395ff", "#0062cc"),
    off_tile=("#aeaeb2", "#8e8e93"),
    read="#007aff",
    write="#af52de",
    green="#34c759",
    orange="#ff9500",
    orange_rgb="255,149,0",
    danger="#d70015",
    danger_rgb="215,0,21",
)

_current = DARK


class _Palette:
    """The palette in force.

    Helpers read `P.window` while they draw, not while they are defined, so
    `use()` switches the whole kit at once — including the helpers
    gen_screens.py imports by star, which hold this one object rather than a
    copy of a dict.
    """

    def __getattr__(self, name):
        try:
            return _current[name]
        except KeyError:
            raise AttributeError(name) from None


P = _Palette()


def use(palette):
    global _current
    _current = palette


def ink(alpha):
    """Text and hairlines: white in dark, black in light, at the same alpha."""
    return f"rgba({P.ink},{alpha})"


def head():
    return f'''<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <script src="./support.js"></script>
</head>
<body>
<x-dc>
<helmet>
  <style>
    body {{ margin: 0; background: {P.page}; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", Helvetica, sans-serif; font-size: 13px; line-height: 16px; color: {ink(0.85)}; -webkit-font-smoothing: antialiased; }}
    a {{ color: {P.accent}; }} a:hover {{ color: {P.accent_hover}; }}
    svg {{ display: block; }}
  </style>
</helmet>
'''
TAIL = '''</x-dc>
<script data-dc-script data-props='{"$preview":{"width":%d,"height":%d}}'>
class Component extends DCLogic {
  renderVals() { return {}; }
}
</script>
</body>
</html>
'''

def ico(path, size=16, stroke=None, fill="none", w=1.5, vb=16):
    stroke = stroke or ink(0.85)
    return (f'<svg width="{size}" height="{size}" viewBox="0 0 {vb} {vb}" fill="{fill}" stroke="{stroke}" stroke-width="{w}" '
            f'stroke-linecap="round" stroke-linejoin="round" xmlns="http://www.w3.org/2000/svg">{path}</svg>')

I_SIDEBAR = '<rect x="1.5" y="3" width="13" height="10" rx="2.5"></rect><path d="M6 3v10"></path>'
I_OVERVIEW = '<rect x="1.5" y="3" width="13" height="10" rx="2"></rect><path d="M4.5 6.5h7M4.5 9.5h5"></path>'
I_FOLDER = '<path d="M1.5 5a1.5 1.5 0 0 1 1.5-1.5h3l1.5 1.5h5.5A1.5 1.5 0 0 1 14.5 6.5v5a1.5 1.5 0 0 1-1.5 1.5H3a1.5 1.5 0 0 1-1.5-1.5z"></path>'
I_DRIVE = '<path d="M2 9.5h12M2.5 12h11a1 1 0 0 0 1-1V9.2L12.7 4.6A1 1 0 0 0 11.8 4H4.2a1 1 0 0 0-.9.6L1.5 9.2V11a1 1 0 0 0 1 1z"></path><path d="M12 10.8h.01"></path>'
I_SHIELD = '<path d="M8 1.8l5 1.9v3.6c0 3-2.1 5.6-5 6.7-2.9-1.1-5-3.7-5-6.7V3.7z"></path>'
I_SHIELD_CHECK = I_SHIELD + '<path d="M5.6 8.2l1.6 1.6 3.2-3.4"></path>'
I_PLUS = '<path d="M8 3v10M3 8h10"></path>'
I_ELLIPSIS = '<circle cx="8" cy="8" r="6.25"></circle><circle cx="5" cy="8" r="0.6" fill="currentColor"></circle><circle cx="8" cy="8" r="0.6" fill="currentColor"></circle><circle cx="11" cy="8" r="0.6" fill="currentColor"></circle>'
I_INFO = '<circle cx="8" cy="8" r="6.2"></circle><path d="M8 7.2v4M8 5.2h.01"></path>'
I_ARROW_DOWN = '<path d="M8 3v10M4 9l4 4 4-4"></path>'
I_ARROW_UP = '<path d="M8 13V3M4 7l4-4 4 4"></path>'
I_BOLT = '<path d="M9 1.5L3.5 9H8l-1 5.5L12.5 7H8z"></path>'
I_ACTIVITY = '<path d="M1.5 9.5l3-4 2.5 3 2.5-5 2.5 6 2.5-3"></path>'
# The chart symbol's ink runs y 3.5 to 9.5, so its own centre is 6.5 and it
# hangs 1.5 above the middle of the 16 grid. A sidebar row sets it against two
# symbols centred on 8 and a label centred on the row, where 1.5 reads. This
# is the same path moved down to the grid's centre.
I_ACTIVITY_ROW = f'<g transform="translate(0 1.5)">{I_ACTIVITY}</g>'
# The two symbols a sidebar row needs that nothing else draws yet, on the same
# 16 grid: SF `network`'s globe, and SF
# `point.3.connected.trianglepath.dotted` — three points joined by a triangle
# whose base is dotted, which is the Map at symbol size. The chart symbol the
# third row wants is I_ACTIVITY_ROW above.
I_GLOBE = ('<circle cx="8" cy="8" r="6.25"></circle><path d="M1.75 8h12.5"></path>'
           '<path d="M8 1.75c1.95 2.1 2.95 4.2 2.95 6.25s-1 4.15-2.95 6.25'
           'c-1.95-2.1-2.95-4.2-2.95-6.25s1-4.15 2.95-6.25z"></path>')
# SF draws the three points filled and without an outline, which is what
# carries the symbol's weight against the globe's closed form beside it: a
# 3.0 point against the 1.5 the lines are stroked at. The joins stop 2.2 from
# each centre, 0.7 clear of a point's edge, so a line meets a point rather
# than growing out of it.
#
# The base is dotted in three marks with square ends, which is the only way
# the gaps survive at 16 pt: `ico` draws round caps, and a cap adds half the
# stroke at each end of every dash, so a 1.2 mark over a 1.8 gap closes up
# into a solid line and even zero-length dashes meet. 1.1 of mark and 0.9 of
# gap divides the 5.1 of base into three whole marks, and the 0.7 of air at
# each end keeps the outer two off the points.
I_MAP_POINTS = ('<circle cx="8" cy="3.25" r="1.5" fill="currentColor" stroke="none"></circle>'
                '<circle cx="3.25" cy="12.75" r="1.5" fill="currentColor" stroke="none"></circle>'
                '<circle cx="12.75" cy="12.75" r="1.5" fill="currentColor" stroke="none"></circle>'
                '<path d="M7.02 5.22L4.23 10.78"></path>'
                '<path d="M8.98 5.22l2.79 5.56"></path>'
                '<path d="M5.45 12.75h5.1" stroke-dasharray="1.1 0.9" stroke-linecap="butt"></path>')
I_EJECT = '<path d="M3 9.5l5-6 5 6z"></path><path d="M3 12.5h10"></path>'
I_GEAR = '<circle cx="8" cy="8" r="2.2"></circle><path d="M8 1.8v1.7M8 12.5v1.7M1.8 8h1.7M12.5 8h1.7M3.6 3.6l1.2 1.2M11.2 11.2l1.2 1.2M3.6 12.4l1.2-1.2M11.2 4.8l1.2-1.2"></path>'
I_WINDOW = '<rect x="1.5" y="3" width="13" height="10" rx="2"></rect><path d="M1.5 6h13"></path>'
I_CHEVRON = '<path d="M6 4l4 4-4 4"></path>'
I_SEARCH = '<circle cx="7" cy="7" r="4.5"></circle><path d="M10.5 10.5L14 14"></path>'
I_BACK = '<path d="M10 3L5 8l5 5"></path>'
def rotor_bolt(size=15, color="white"):
    # The menu bar mark: three rotor arcs around the bolt, the Icon
    # artboard's own geometry (256 pt under translate(128 128)) scaled to 16.
    # A template symbol, so it takes the menu bar's own colour, not the
    # palette's.
    return (f'<svg width="{size}" height="{size}" viewBox="0 0 16 16" xmlns="http://www.w3.org/2000/svg">'
            f'<g transform="translate(8 8) scale(0.0625)" fill="none" stroke="{color}" stroke-width="22" stroke-linecap="round">'
            '<path d="M0-74c30 0 54 20 60 46"></path><path d="M64 37c-15 26-44 42-74 36"></path>'
            '<path d="M-64 37c-15-26-10-58 14-82"></path></g>'
            f'<path d="M8.75 3.875l-2.375 4.625h1.875l-0.625 3.625 2.75-5h-2z" fill="{color}"></path></svg>')

# device glyphs on a 32 grid
D_STUDIO = '<rect x="4" y="9" width="24" height="16" rx="3"></rect><path d="M9 20.5h2M14 20.5h2"></path><path d="M22 14.5a2 2 0 1 0 .01 0"></path>'
D_MACBOOK = '<rect x="5" y="7" width="22" height="14" rx="2"></rect><path d="M2.5 24.5h27a2 2 0 0 1-2 1.5h-23a2 2 0 0 1-2-1.5z"></path>'
D_MINI = '<rect x="4" y="11" width="24" height="12" rx="3"></rect><path d="M22 17a1 1 0 1 0 .01 0"></path>'

def tile(path, c1, c2, size=26):
    return (f'<div style="width: {size}px; height: {size}px; border-radius: 6px; background: linear-gradient(180deg, {c1}, {c2}); '
            f'display: flex; align-items: center; justify-content: center; flex-shrink: 0;">{ico(path, 15, "white", w=1.6)}</div>')

def switch(on, mini=False, off=False):
    w, h, k = (26, 15, 13) if mini else (38, 22, 20)
    bg = P.accent if on else P.switch_off
    left = (w - k - 1) if on else 1
    # A disabled switch keeps its position and loses its contrast.
    dim = "opacity: 0.4; " if off else ""
    return (f'<div style="{dim}width: {w}px; height: {h}px; border-radius: {h}px; background: {bg}; position: relative; flex-shrink: 0;">'
            f'<div style="position: absolute; top: 1px; left: {left}px; width: {k}px; height: {k}px; border-radius: {k}px; background: {P.knob}; box-shadow: 0 1px 2px {P.knob_shadow};"></div></div>')

def secondary(text, extra=""):
    return f'<div style="font-size: 11px; line-height: 14px; color: {ink(0.55)}; {extra}">{text}</div>'

def tertiary(text):
    return (f'<div style="font-size: 11px; line-height: 14px; color: {ink(0.4)}; '
            f'white-space: nowrap; overflow: hidden; text-overflow: ellipsis;">{text}</div>')

def status(text, color=None):
    return f'<div style="font-size: 11px; line-height: 14px; color: {color or ink(0.55)}; white-space: nowrap;">{text}</div>'

def dot(color=None):
    return f'<div style="width: 7px; height: 7px; border-radius: 4px; background: {color or P.green}; flex-shrink: 0;"></div>'

def ellipsis_btn(size=15):
    # A row's "more actions" menu button. The artboards draw it at 15 pt,
    # one step under the card's info button, as the app draws them at 13
    # and 15; the box keeps the same 20 pt hit target either way.
    return f'<div style="width: 20px; height: 20px; display: flex; align-items: center; justify-content: center; color: {ink(0.85)};">{ico(I_ELLIPSIS, size, "currentColor", w=1.2)}</div>'

def info_btn(size=15):
    # macOS's info button, in the same 20 pt box, so a row that carries it
    # beside a "…" keeps both on one line. It opens the Mac details popover,
    # from a trusted card (17 pt) and from a Network row (15 pt).
    return (f'<div style="width: 20px; height: 20px; display: flex; align-items: center; justify-content: center; color: {ink(0.85)};">'
            f'{ico(I_INFO, size, "currentColor", w=1.5)}</div>')

def push_button(label, prominent=False, icon=None, small=False, off=False,
                destructive=False):
    # A disabled prominent button loses its accent, so off overrides prominent.
    # A destructive button is a plain one whose label is tinted: the role
    # itself paints nothing outside a menu or an alert on macOS, so the app
    # tints the label and the capsule follows it.
    bg = P.control_off if off else (P.accent if prominent else P.control)
    color = ink(0.35) if off else (P.on_accent if prominent else ink(0.85))
    if destructive and not off:
        bg = f"rgba({P.danger_rgb},0.16)"
        color = P.danger
    h = 22 if small else 26
    # .controlSize(.small) draws its label in the 11 pt small system font,
    # in tighter insets than a regular button's.
    fs = 11 if small else 13
    i = f'<span style="display: flex; color: {color};">{ico(icon, 13, "currentColor", w=1.7)}</span>' if icon else ""
    return (f'<div style="display: flex; align-items: center; gap: 6px; height: {h}px; padding: 0 {8 if small else 12}px; border-radius: {h//2}px; background: {bg}; '
            f'font-size: {fs}px; color: {color}; white-space: nowrap; flex-shrink: 0;">{i}{label}</div>')

def toolbar_button(label=None, icon=None, enabled=True):
    w = "" if label else "width: 36px; padding: 0;"
    # Disabled keeps the shape and drops the contrast, as AppKit does.
    glyph = ink(0.85) if enabled else ink(0.35)
    bg = P.toolbar if enabled else P.toolbar_off
    edge = P.toolbar_edge if enabled else P.toolbar_edge_off
    shadow = f"box-shadow: 0 1px 3px {P.toolbar_shadow}; " if enabled else ""
    label_color = ink(0.9) if enabled else ink(0.35)
    inner = ""
    if icon: inner += f'<span style="display: flex; color: {glyph};">{ico(icon, 16, "currentColor", w=1.6)}</span>'
    if label: inner += f'<span>{label}</span>'
    return (f'<div style="display: flex; align-items: center; justify-content: center; gap: 6px; height: 36px; padding: 0 16px; {w} border-radius: 18px; '
            f'background: {bg}; border: 1px solid {edge}; {shadow}'
            f'font-size: 13px; font-weight: 500; color: {label_color}; white-space: nowrap;">{inner}</div>')

def row_label(tile_html, title, subtitle, detail=None):
    d = f'<div style="font-size: 11px; line-height: 14px; color: {P.orange};">{detail}</div>' if detail else ""
    return (f'<div style="display: flex; align-items: center; gap: 10px; min-width: 0; flex-grow: 1;">{tile_html}'
            f'<div style="display: flex; flex-direction: column; gap: 2px; min-width: 0;">'
            f'<div style="font-size: 13px; line-height: 16px; color: {ink(0.85)}; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;">{title}</div>'
            f'{secondary(subtitle, "white-space: nowrap; overflow: hidden; text-overflow: ellipsis;")}{d}</div></div>')

def row(left, right, last=False):
    border = "" if last else f"border-bottom: 1px solid {ink(0.08)};"
    return (f'<div style="display: flex; align-items: center; justify-content: space-between; gap: 16px; padding: 11px 12px 11px 10px; margin-left: 10px; {border}">'
            f'{left}<div style="display: flex; align-items: center; gap: 12px; flex-shrink: 0;">{right}</div></div>')

def value_row(label, value, last=False):
    border = "" if last else f"border-bottom: 1px solid {ink(0.08)};"
    return (f'<div style="display: flex; align-items: center; justify-content: space-between; gap: 16px; padding: 9px 12px 9px 0; margin-left: 10px; {border}">'
            f'<div style="font-size: 13px; line-height: 16px; color: {ink(0.85)};">{label}</div>{value}</div>')

def group(rows_html):
    return f'<div style="background: {P.card}; border-radius: 10px; display: flex; flex-direction: column;">{rows_html}</div>'

def section(title, body, footer=None):
    h = f'<div style="font-size: 13px; line-height: 16px; font-weight: 600; color: {ink(0.85)}; padding: 0 0 8px 10px;">{title}</div>' if title else ""
    f = f'<div style="font-size: 11px; line-height: 14px; color: {ink(0.55)}; padding: 8px 0 0 10px;">{footer}</div>' if footer else ""
    return f'<div style="display: flex; flex-direction: column;">{h}{body}{f}</div>'

def traffic():
    # The window controls are the same three colours in both appearances.
    return ('<div style="display: flex; gap: 8px;"><div style="width: 12px; height: 12px; border-radius: 6px; background: #ff5f57;"></div>'
            '<div style="width: 12px; height: 12px; border-radius: 6px; background: #febc2e;"></div><div style="width: 12px; height: 12px; border-radius: 6px; background: #28c840;"></div></div>')

def write(name, body, w, h):
    with open(name, "w") as f:
        f.write(head() + body + "\n" + TAIL % (w, h))
