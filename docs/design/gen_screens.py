from dc_kit import *
import json
import math
import os
import re

# ---------- shared pieces for the Map ----------
I_CABLE = '<path d="M2 8h3M11 8h3"></path><rect x="5" y="5.5" width="6" height="5" rx="1.5"></rect>'
I_CLOCK = '<circle cx="8" cy="8" r="6.25"></circle><path d="M8 4.5V8l2.5 1.5"></path>'
I_CHEVRON_DOWN = '<path d="M4 6l4 4 4-4"></path>'
I_CHECK = '<path d="M3.5 8.5l3 3 6-7"></path>'
I_WARN = '<path d="M8 2.5l6 11H2z"></path><path d="M8 7v3M8 12h.01"></path>'
I_BELL = '<path d="M8 2.6a3.6 3.6 0 0 0-3.6 3.6c0 3-1.2 3.9-1.2 3.9h9.6s-1.2-.9-1.2-3.9A3.6 3.6 0 0 0 8 2.6z"></path><path d="M6.9 12.4a1.3 1.3 0 0 0 2.2 0"></path>'
I_COPY = '<rect x="5.5" y="5.5" width="8" height="8" rx="1.5"></rect><path d="M10.5 5.5V4a1.5 1.5 0 0 0-1.5-1.5H4A1.5 1.5 0 0 0 2.5 4v5A1.5 1.5 0 0 0 4 10.5h1.5"></path>'

# Two grouped boxes, each trailed by its own footer, under a 44 pt title bar.
SETTINGS_H = 562

# Three cards side by side, sized to the tallest of them with room under it.
# The refused row carries a sentence and its Open System Settings…, which
# makes the middle card the tallest and sets the artboard's height.
STATES_H = 540


# The window the artboards draw: the app's own 640 pt of content, under
# the 52 pt title bar the canvas draws above it. `.defaultSize` sizes a
# scene's content, so an artboard 640 pt tall in total would hand
# every layout 52 pt less room than the shipped window has, and show
# columns clipping where the app has room to spare.
CONTENT_H = 640
TITLEBAR_H = 52
WINDOW_H = CONTENT_H + TITLEBAR_H


def win():
    return (f'width: 920px; height: {WINDOW_H}px; border-radius: 11px; overflow: hidden; display: flex; flex-direction: column; '
            f'background: {P.window}; box-shadow: 0 0 0 1px {P.window_edge};')


def share_tb(enabled=True):
    # Share Folder…, the one toolbar item every page carries: the command
    # ⌘N runs, at the bar's trailing edge, its title beside the plus,
    # since a plus alone says add and not what. A sheet over the window
    # disables it, as it disables everything else the window offers.
    return toolbar_button("Share Folder…", icon=I_PLUS, enabled=enabled)

def titlebar(title="RotorFS", right=None):
    # The bar carries Share Folder… unless a caller hands it more.
    r = share_tb() if right is None else right
    return (f'<div style="display: flex; align-items: center; justify-content: space-between; height: {TITLEBAR_H}px; padding: 0 12px 0 14px; flex-shrink: 0;">'
            f'<div style="display: flex; align-items: center; gap: 14px;">{traffic()}<div style="font-size: 15px; font-weight: 600; color: {ink(0.9)};">{title}</div></div>'
            f'<div style="display: flex; gap: 8px;">{r}</div></div>')

def card(inner, width=300, dashed=False):
    # A card stands off the page by its fill alone, as a grouped form's
    # section does; only a Mac not trusted yet draws an edge, the dash.
    border = f"border: 1px dashed {P.card_dash};" if dashed else ""
    # The 300 pt is the whole card, its 18 pt of side padding included. A
    # card never fades: a Mac that is away or pending fades its picture
    # and draws its name in secondary (`device_head(dim=True)`), so its
    # words keep their contrast.
    return (f'<div style="width: {width}px; box-sizing: border-box; display: flex; flex-direction: column; gap: 14px; padding: 18px 18px 16px 18px; border-radius: 20px; background: {P.card}; '
            f'{border}">{inner}</div>')

# The Map's card header, as both card views lay it out: the glyph, then a
# text column whose first line carries the name with the card's trailing
# controls at its edge, and whose second line is the subtitle across the
# whole column. Beside the shield and the "…" the subtitle would have about
# 130 pt of the card's 264 pt of content, and a state line with a time needs
# about 185, so it would wrap and grow the header past the glyph. The name is
# one line at any width, so it is the line that shares the row.
#
# `trailing_in_title=False` is the details popover, whose 360 pt line
# already fits beside its shield and whose header stands alone.
def device_head(glyph, name, subtitle, trailing="", dim=False,
                trailing_in_title=True):
    c = ink(0.6) if dim else ink(0.9)
    nc = ink(0.55) if dim else ink(0.92)
    fade = " opacity: 0.7;" if dim else ""
    title = f'<div style="font-size: 15px; line-height: 18px; font-weight: 600; color: {nc};">{name}</div>'
    if trailing_in_title:
        title = (f'<div style="display: flex; align-items: center; gap: 12px;">{title}'
                 f'<div style="flex-grow: 1;"></div>{trailing}</div>')
        trailing = ""
    return (f'<div style="display: flex; align-items: center; gap: 12px;">'
            f'<div style="width: 44px; height: 44px; border-radius: 10px; background: {ink(0.08)}; display: flex; align-items: center; justify-content: center; flex-shrink: 0;{fade}">{ico(glyph, 30, c, w=1.4, vb=32)}</div>'
            f'<div style="display: flex; flex-direction: column; gap: 2px; min-width: 0; flex-grow: 1;">{title}{secondary(subtitle)}</div>{trailing}</div>')

def caption(text):
    return f'<div style="font-size: 11px; font-weight: 600; letter-spacing: 0.04em; color: {ink(0.5)}; padding-top: 2px;">{text}</div>'

def line(tile_html, name, sub, right, last=False, detail=None, dim=False, location=None, remedy=None):
    border = "" if last else f"border-bottom: 1px solid {ink(0.08)};"
    nc = ink(0.55) if dim else ink(0.85)
    # RotorFSAttentionLine: an orange triangle before primary text, so the
    # sentence keeps a contrast orange text on a card would not have.
    d = (f'<div style="display: flex; align-items: flex-start; gap: 4px; font-size: 11px; line-height: 14px; color: {ink(0.85)};">'
         f'<span style="display: flex; color: {P.orange}; padding-top: 2px; flex-shrink: 0;">{ico(I_WARN, 10, "currentColor", w=1.8)}</span>'
         f'<span>{detail}</span></div>') if detail else ""
    # RotorFSCardRowLabel's order: title, status, location, attention. A
    # refusal whose recovery is one press draws that press under the whole
    # row, inset by the tile and its gap so it starts under the words: the
    # words column has about 120 pt left once the tile, the … and the row's
    # own control have had theirs, which is not enough for the button to
    # say what it does.
    loc = secondary(location) if location else ""
    rem = (f'<div style="display: flex; padding-top: 6px; padding-left: 32px;">{remedy}</div>'
           if remedy else "")
    # The title and status sit beside the … and the control, level with
    # them; the location and the detail run under all of it with the
    # card's width, inset to start under the words (RotorFSCardRowDetails).
    below = (f'<div style="display: flex; flex-direction: column; gap: 1px; padding-left: 32px;">{loc}{d}</div>'
             if (loc or d) else "")
    return (f'<div style="padding: 9px 0; {border}">'
            f'<div style="display: flex; align-items: center; gap: 10px;">{tile_html}'
            f'<div style="display: flex; flex-direction: column; gap: 1px; min-width: 0; flex-grow: 1;"><div style="font-size: 13px; line-height: 16px; color: {nc}; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;">{name}</div>{secondary(sub, "white-space: nowrap; overflow: hidden; text-overflow: ellipsis;")}</div>'
            # Both row kinds carry their menu as a visible … button before
            # the switch or the row's own control.
            f'<div style="display: flex; align-items: center; gap: 8px; flex-shrink: 0;">{ellipsis_btn()}{right}</div></div>'
            f'{below}{rem}</div>')

def check_line(name, sub, ok=True, action=None, last=False):
    border = "" if last else f"border-bottom: 1px solid {ink(0.08)};"
    if ok:
        mark = f'<div style="width: 22px; height: 22px; border-radius: 11px; background: {P.green}; display: flex; align-items: center; justify-content: center; flex-shrink: 0;">{ico(I_CHECK, 13, "white", w=2)}</div>'
    else:
        mark = f'<div style="width: 22px; height: 22px; border-radius: 11px; background: {P.orange}; display: flex; align-items: center; justify-content: center; flex-shrink: 0;">{ico(I_WARN, 13, "white", w=1.8)}</div>'
    act = f'<div style="display: flex; padding-top: 6px;">{action}</div>' if action else ""
    return (f'<div style="display: flex; align-items: flex-start; gap: 10px; padding: 9px 0; {border}">{mark}'
            f'<div style="display: flex; flex-direction: column; gap: 1px; min-width: 0; flex-grow: 1;"><div style="font-size: 13px; line-height: 16px;">{name}</div>{secondary(sub)}{act}</div></div>')

# The offer to turn notifications on: the checklist row's shape with a mark
# that is none of its three states. Green, grey and orange mean done, in
# progress and needs attention; an offer is none of them, so it wears the
# accent and a bell.
def offer_line(name, sub, action):
    mark = f'<div style="width: 22px; height: 22px; border-radius: 11px; background: {P.accent}; display: flex; align-items: center; justify-content: center; flex-shrink: 0;">{ico(I_BELL, 13, "white", w=1.5)}</div>'
    return (f'<div style="display: flex; align-items: flex-start; gap: 10px; padding: 9px 0;">{mark}'
            f'<div style="display: flex; flex-direction: column; gap: 1px; min-width: 0; flex-grow: 1;"><div style="font-size: 13px; line-height: 16px;">{name}</div>{secondary(sub)}'
            f'<div style="display: flex; padding-top: 6px;">{action}</div></div></div>')

def this_mac_card(sharing=True, warning=None, modal=False):
    # While the banner is up the header says so too, orange, so a green
    # Ready never sits above the alarm (RotorFSSetupChecklist.headline).
    headline = ("Needs attention", P.orange) if warning else ("Ready", None)
    head = device_head(D_STUDIO, "Mac Studio", "This Mac", f'<div style="display: flex; align-items: center; gap: 6px;">{dot(headline[1])}{status(headline[0], ink(0.85))}</div>')
    body = ""
    if warning:
        body += (f'<div style="display: flex; flex-direction: column; gap: 8px; padding: 10px 12px; border-radius: 10px; background: rgba({P.orange_rgb},0.14); box-shadow: inset 0 0 0 1px rgba({P.orange_rgb},0.35);">'
                 f'<div style="display: flex; align-items: flex-start; gap: 8px;"><span style="display: flex; color: {P.orange}; padding-top: 1px;">{ico(I_WARN, 15, "currentColor", w=1.6)}</span><div style="display: flex; flex-direction: column; gap: 1px;"><div style="font-size: 12px; line-height: 15px; font-weight: 600;">{warning[0]}</div>{secondary(warning[1])}</div></div>'
                 f'<div style="display: flex; padding-left: 23px;">{push_button(warning[2], small=True)}</div></div>')
    if sharing:
        body += caption("SHARING") + '<div style="display: flex; flex-direction: column;">' + \
            line(tile(I_FOLDER, *P.folder_tile, 22), "notes", "Read &amp; write", switch(True, mini=True, off=modal)) + \
            line(tile(I_FOLDER, *P.folder_tile, 22), "Project-Data", "Read only", switch(True, mini=True, off=modal), last=True) + '</div>'
    # Share Folder… is the window's toolbar item, not the card's.
    return card(head + body)

def shield_ok():
    return f'<span style="display: flex; color: {P.green};">{ico(I_SHIELD_CHECK, 18, "currentColor", w=1.5)}</span>'

def other_mac_card(state="connected"):
    head = device_head(D_MACBOOK, "mac-laptop", "Trusted since Mar 2", shield_ok() + info_btn(17))
    folders = ('<div style="display: flex; flex-direction: column;">' +
               line(tile(I_DRIVE, *P.drive_tile, 22), "Projects", "Read &amp; write", push_button("Show in Finder", small=True), location="/Volumes/Projects") +
               line(tile(I_DRIVE, *P.drive_tile, 22), "Renders", "Read only", push_button("Connect", small=True), last=True) + '</div>')
    foot = f'<div style="display: flex;">{secondary("Eject a folder in Finder to disconnect it.")}</div>'
    # RotorFSMacCard ends every trusted card with the pairing code line, so
    # the other Mac's card can be checked against this one at any time.
    return card(head + caption("SHARED FOLDERS") + folders + foot + code_line("7K2 · F9Q"))

# The app picks the node's glyph from the link its label names — the bolt for
# Thunderbolt and for every label that is the cable's own name, a cable
# connector for Ethernet, the waves for Wi-Fi — and every cable on these
# artboards is a Thunderbolt one, so the bolt is what they draw. The ring
# breathes in the app while the Mac moves bytes; an artboard is one moment of
# it and draws the resting ring.
def bolt_node(fill=None, ring=None, stroke=None):
    if stroke:
        # RotorFSLinkView strokes the outline node's border inside its 30 pt
        # circle (strokeBorder), so the dashed node is 30 pt like the filled
        # one and every cable sits on the same line.
        return f'<div style="width: 30px; height: 30px; box-sizing: border-box; border-radius: 15px; border: 1.5px dashed {stroke}; display: flex; align-items: center; justify-content: center;">{ico(I_BOLT, 15, stroke, w=1.6)}</div>'
    return (f'<div style="width: 30px; height: 30px; border-radius: 15px; background: {fill or P.accent}; display: flex; align-items: center; justify-content: center; '
            f'box-shadow: 0 0 0 6px {ring or f"rgba({P.accent_rgb},0.18)"};">{ico(I_BOLT, 16, "white", w=1.8)}</div>')

# One series, the way the app reads one model: 17 samples of the last 60
# seconds in MB/s. The link's sparkline is drawn from it, and mac-laptop's
# Monitoring row, so the two surfaces cannot show different histories.
READ_SAMPLES = [300, 470, 810, 1230, 980, 680, 510, 810, 1190, 1060, 760, 590, 930, 1610, 3063, 7200, 5630]
WRITE_SAMPLES = [75, 105, 165, 220, 195, 135, 110, 165, 235, 210, 150, 120, 195, 325, 620, 1843, 118]
PEAK = max(max(READ_SAMPLES), max(WRITE_SAMPLES))

# The band is 180 by 32: a 1 px baseline at 29, the peak sample at 4, and
# the samples inset 3 pt from either edge so the dot on the last one is
# whole. RotorFSPerformanceSparkline scales to the raw peak, so the peak
# touches the top of the band whatever the rate.
# The baseline is 3 up from the bottom, not 2: a series whose newest sample
# is zero centres its 2.5 pt dot on the baseline, and the band clips.
SPARK_W, SPARK_H, SPARK_BASE, SPARK_TOP, SPARK_INSET = 180, 32, 29, 4, 3

def spark_xy(samples, peak=PEAK):
    span = SPARK_W - 2 * SPARK_INSET
    return [(SPARK_INSET + i * span / (len(samples) - 1),
             SPARK_BASE - (SPARK_BASE - SPARK_TOP) * v / peak)
            for i, v in enumerate(samples)]

def spark_points(samples, peak=PEAK):
    return " ".join(f"{x:.1f},{y:.1f}" for x, y in spark_xy(samples, peak))

# The two directions beside their arrows, tabular so a column of them lines
# up on the decimal point. RotorFSPerformanceUnits.compactRate writes the
# numbers; this draws them.
def rate_pair(down, up):
    return (f'<div style="display: flex; gap: 14px; font-size: 12px; font-variant-numeric: tabular-nums; color: {ink(0.85)};">'
            f'<span style="display: flex; align-items: center; gap: 4px;"><span style="display: flex; color: {P.read};">{ico(I_ARROW_DOWN, 12, "currentColor", w=2)}</span>{down}</span>'
            f'<span style="display: flex; align-items: center; gap: 4px;"><span style="display: flex; color: {P.write};">{ico(I_ARROW_UP, 12, "currentColor", w=2)}</span>{up}</span></div>')

# RotorFSPerformanceSparkline: one Mac's minute in 180 by 32, both series
# against that Mac's own peak. Each series is a shape and not a stroke: a
# 1.5 px line with round caps, the area under it filled with its own tint
# fading to nothing at the baseline, and a dot on the last sample, so the
# line ends at now on purpose rather than somewhere in the band. The
# baseline is the hairline the cards use, so the band has a floor to stand
# on. The two gradients are the same in every band on a page, so the ids
# repeat and resolve to the first, which is the same definition.
def spark_series(samples, peak, color, key):
    pts = spark_xy(samples, peak)
    line = " ".join(f"{x:.1f},{y:.1f}" for x, y in pts)
    area = f"{pts[0][0]:.1f},{SPARK_BASE} " + line + f" {pts[-1][0]:.1f},{SPARK_BASE}"
    x, y = pts[-1]
    return (f'<polygon points="{area}" fill="url(#spark-{key})" stroke="none"></polygon>'
            f'<polyline points="{line}" fill="none" stroke="{color}" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"></polyline>'
            f'<circle cx="{x:.1f}" cy="{y:.1f}" r="2.5" fill="{color}"></circle>')

def sparkline(read, write):
    peak = max(max(read), max(write))
    defs = "".join(
        f'<linearGradient id="spark-{key}" x1="0" y1="0" x2="0" y2="1">'
        f'<stop offset="0" stop-color="{color}" stop-opacity="0.28"></stop>'
        f'<stop offset="1" stop-color="{color}" stop-opacity="0"></stop></linearGradient>'
        for key, color in (("read", P.read), ("write", P.write)))
    return (f'<svg width="{SPARK_W}" height="{SPARK_H}" viewBox="0 0 {SPARK_W} {SPARK_H}" xmlns="http://www.w3.org/2000/svg">'
            f'<defs>{defs}</defs>'
            f'<line x1="0" y1="{SPARK_BASE + 0.5}" x2="{SPARK_W}" y2="{SPARK_BASE + 0.5}" stroke="{ink(0.12)}" stroke-width="1"></line>'
            f'{spark_series(write, peak, P.write, "write")}{spark_series(read, peak, P.read, "read")}</svg>')

# A live segment draws the samples of the Mac it belongs to, so a Map with a
# segment per card never prints one Mac's rate under another's cable.
def link_live(read=READ_SAMPLES, write=WRITE_SAMPLES, down="5.63 GB/s", up="118 MB/s", label="Thunderbolt"):
    return (f'<div style="width: 220px; display: flex; flex-direction: column; align-items: center; gap: 10px; align-self: flex-start; padding-top: 22px;">'
            f'<div style="display: flex; align-items: center; width: 100%;">'
            f'<div style="flex-grow: 1; height: 2px; background: linear-gradient(90deg, rgba({P.accent_rgb},0.2), {P.accent});"></div>{bolt_node()}'
            f'<div style="flex-grow: 1; height: 2px; background: linear-gradient(90deg, {P.accent}, rgba({P.accent_rgb},0.2));"></div></div>'
            f'<div style="font-size: 12px; font-weight: 600; color: {ink(0.9)};">{label}</div>'
            f'{rate_pair(down, up)}'
            f'{sparkline(read, write)}{secondary("Last 60 seconds")}</div>')

def link_idle(label, sub, dashed_color=None, node=None):
    dashed_color = dashed_color or ink(0.25)
    n = node or bolt_node(stroke=dashed_color)
    return (f'<div style="width: 220px; display: flex; flex-direction: column; align-items: center; gap: 10px; align-self: flex-start; padding-top: 22px;">'
            f'<div style="display: flex; align-items: center; width: 100%;">'
            f'<div style="flex-grow: 1; height: 0; border-top: 2px dashed {dashed_color};"></div>{n}'
            f'<div style="flex-grow: 1; height: 0; border-top: 2px dashed {dashed_color};"></div></div>'
            f'<div style="font-size: 12px; font-weight: 600; color: {ink(0.55)};">{label}</div>'
            f'<div style="font-size: 11px; line-height: 14px; color: {ink(0.55)}; text-align: center; max-width: 180px;">{sub}</div></div>')

# One link segment per right-hand card, as a grid: Python cannot measure a
# card's rendered height, so the two columns — 220 pt of link, 300 pt of card —
# share one grid whose rows carry the right column's own 16 pt gap. Every row is
# as tall as its own card, so each segment meets the card it belongs to without
# a measured number anywhere. This is what the shipped Map draws once its right
# column holds more than one card.
#
# The additional Macs hang off the first cable: a drop leaves it 24 pt from
# This Mac, where the segment draws nothing, runs down through the row gap,
# and turns into each further segment with a 12 pt elbow, the way a tree
# connector branches. 37 pt is a segment's 22 pt of top padding plus half its
# 30 pt node, the cable's centre, so the drop leaves the first cable and the
# elbows land on the others exactly on the 2 pt band. 37 pt is the mock's own
# number: its node row is 30 pt where the app's node and ring are 42, so the app
# meets its cables at 43. The drop and the elbow are the same 24 and 12 in both.
# A further segment's own cable is masked up to the elbow, so it begins where
# the elbow ends rather than at the column's edge.
DROP_X = 24
ELBOW_R = 12
CABLE_Y = 37

def link_cell(link, first, last):
    spine = ink(0.25)

    def rail(pos):
        return f'<div style="position: absolute; left: {DROP_X}px; width: 2px; background: {spine}; {pos}"></div>'
    parts = [link]
    if not first:
        top = CABLE_Y + 1 - ELBOW_R
        parts.append(f'<div style="position: absolute; left: 0; top: {CABLE_Y - 1}px; width: {DROP_X + ELBOW_R}px; height: 2px; background: {P.window};"></div>')
        parts.append(rail(f"top: 0; height: {top}px;"))
        parts.append(f'<div style="position: absolute; left: {DROP_X}px; top: {top}px; width: {ELBOW_R}px; height: {ELBOW_R}px; box-sizing: border-box; '
                     f'border-left: 2px solid {spine}; border-bottom: 2px solid {spine}; border-bottom-left-radius: {ELBOW_R}px;"></div>')
        if not last:
            parts.append(rail(f"top: {top}px; bottom: -16px;"))
    elif not last:
        parts.append(rail(f"top: {CABLE_Y}px; bottom: -16px;"))
    return f'<div style="position: relative; align-self: stretch; display: flex;">{"".join(parts)}</div>'

def link_column(pairs):
    last = len(pairs) - 1
    cells = "".join(link_cell(link, i == 0, i == last) + card_html for i, (link, card_html) in enumerate(pairs))
    return (f'<div style="display: grid; grid-template-columns: 220px 300px; '
            f'row-gap: 16px; align-items: start;">{cells}</div>')

def map_content(left, link, right, footer_text):
    # What the window holds under its title bar, without the window around
    # it: the columns, the spacer that keeps the footer at the bottom, and
    # the footer. A pane 920 pt wide holds exactly this, so the Map beside a
    # sidebar is the Map and not a second drawing of it.
    # link_column carries the cards itself, so right=None drops the column.
    col = f'<div style="display: flex; flex-direction: column; gap: 16px;">{right}</div>' if right is not None else ""
    # The Map's columns are scrollers that run under the footer's bar, a
    # hairline over the sentence, and the window itself never scrolls.
    # Every artboard here stands inside the window's own content height, as
    # the shipped Map does at its default size, so none of them draws a
    # card cut by the bar.
    return (f'<div style="display: flex; align-items: flex-start; justify-content: center; padding: 26px 40px 0 40px;">{left}{link}{col}</div>'
            f'<div style="flex-grow: 1;"></div>'
            f'<div style="display: flex; justify-content: center; margin: 0 40px; padding: 8px 0 18px 0; border-top: 1px solid {ink(0.08)};">{secondary(footer_text)}</div>')

def map_window(left, link, right, footer_text, modal=False):
    return (f'<div style="{win()}">{titlebar(right=share_tb(enabled=not modal))}'
            f'{map_content(left, link, right, footer_text)}</div>')

# ---------- 1. Home ----------
# The small code line a trusted card ends with, where nobody is about to
# compare anything.
def code_line(code):
    return (f'<div style="font-size: 12px; line-height: 16px; font-variant-numeric: tabular-nums; '
            f'color: {ink(0.55)};">Pairing code {code}</div>')

# RotorFSMapPairingCodeText: the code at 34 pt, the two triplets read apart
# by a dimmed separator. One view draws it in the app, so one helper draws it
# here — on the discovered card and in the Trust sheet alike.
def code_text(code):
    head, tail = code.split(" · ")
    return (f'<div style="display: flex; justify-content: center; gap: 10px; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 34px; line-height: 40px; font-weight: 500; letter-spacing: 0.08em; color: {ink(0.95)};">'
            f'<span>{head}</span><span style="color: {ink(0.3)};">·</span><span>{tail}</span></div>')

# The card takes the sheet's own 34 pt unscaled: the widest code the alphabet
# can spell measures 239 pt of the card's 264 pt of content.
def code_plate(code):
    return (f'<div style="display: flex; flex-direction: column; align-items: center; gap: 2px;">'
            f'{caption("PAIRING CODE")}{code_text(code)}</div>')

# A discovered card, as RotorFSMacCard lays it out: the header's trailing edge
# stays empty; one sentence says what connecting does, and the Trust sheet says
# the rest a click later; then the code, the loudest thing on the card, since
# both Macs derive it from the two fingerprints alone and show it the moment
# the cable is in; then Connect…, centred under the code. Behind a sheet the
# button is disabled and the store's one reason is written under it, so modal
# is that reason rather than a flag: a dimmed button whose explanation is a
# hover away leaves the reader with nothing to read.
TRUST_SHEET_REASON = "Finish or cancel the open Trust sheet first."
WINDOW_MODAL_REASON = "Finish what the RotorFS window is asking first."

def discovered_card(glyph, name, code, state="Found on Thunderbolt · Not trusted yet", modal=None):
    button = push_button("Connect…", prominent=True, small=True, off=bool(modal))
    connect = (
        f'<div style="display: flex; flex-direction: column; align-items: center; gap: 4px;">'
        f'{button}{secondary(modal, "text-align: center;")}</div>'
        if modal else
        f'<div style="display: flex; justify-content: center;">{button}</div>')
    return card(device_head(glyph, name, state) +
                f'<div style="font-size: 12px; line-height: 16px; color: {ink(0.55)};">Connecting sets up trust with {name}.</div>' +
                code_plate(code) + connect, dashed=True)

def found(modal=None):
    return discovered_card(D_MINI, "Lab Mac mini", "Q4M · 8XT", modal=modal)

# A trusted Mac and one found on the cable, both cards whole: the window's
# own 640 pt of content holds them with room left, which is what the shipped
# Map does at its default size.
write("Main.dc.html", map_window(this_mac_card(), link_live(), other_mac_card() + found(), "Plug a Mac in with Thunderbolt and it appears here."), 920, WINDOW_H)

# ---------- 2. First run ----------
setup = (caption("SETUP") + '<div style="display: flex; flex-direction: column;">' +
         check_line("Background sharing", "Allowed in Login Items") +
         check_line("Finder integration", "Not allowed yet", ok=False, action=push_button("Open System Settings…", small=True)) +
         check_line("Identity", "Created for this user", last=True) + '</div>' +
         # Not a fourth step: the headline still reads One step left, and the
         # offer sits under the list behind its own divider.
         f'<div style="border-top: 1px solid {ink(0.08)};">' +
         offer_line("Turn on notifications",
                    "RotorFS notifies you when another Mac asks to trust this one or a connection is interrupted.",
                    push_button("Turn On…", small=True)) + '</div>')
first_left = card(device_head(D_STUDIO, "Mac Studio", "This Mac", f'<div style="display: flex; align-items: center; gap: 6px;">{dot(P.orange)}{status("One step left", ink(0.85))}</div>') + setup)
waiting = card((f'<div style="display: flex; flex-direction: column; align-items: center; gap: 12px; padding: 18px 6px 10px 6px; text-align: center;">'
                f'<div style="width: 56px; height: 56px; border-radius: 14px; background: {ink(0.06)}; display: flex; align-items: center; justify-content: center;">{ico(I_CABLE, 30, ink(0.6), w=1.4)}</div>'
                f'<div style="font-size: 15px; font-weight: 600; color: {ink(0.85)};">Connect another Mac</div>'
                f'<div style="font-size: 12px; line-height: 16px; color: {ink(0.55)}; max-width: 240px;">Join two Macs with a Thunderbolt cable and run RotorFS on both. The other Mac appears here on its own.</div>'
                f'<div style="display: flex; align-items: center; gap: 8px; padding-top: 4px;"><div style="width: 12px; height: 12px; border-radius: 6px; border: 1.5px solid {ink(0.35)}; border-top-color: transparent;"></div>{secondary("Looking on Thunderbolt…")}</div></div>'), dashed=True)
write("FirstRun.dc.html", map_window(first_left, link_idle("Thunderbolt", "No Mac on the cable yet"), waiting, "RotorFS runs in the menu bar. Close this window and it keeps working."), 920, WINDOW_H)

# ---------- 3. Discovered ----------
def disc(modal=None):
    return discovered_card(D_MACBOOK, "mac-laptop", "7K2 · F9Q", modal=modal)

# RotorFSMapLinkState.discovered: "Cable connected", no rate, and a node
# that stays an outline until the link is solid.
def disc_link():
    return link_idle("Thunderbolt", "Cable connected", f"rgba({P.accent_rgb},0.55)")

write("Discovered.dc.html", map_window(this_mac_card(), disc_link(), disc(), "Plug a Mac in with Thunderbolt and it appears here."), 920, WINDOW_H)

# ---------- in-context helpers ----------
def in_window(base_window_html, overlay_html, x, y, dim=False):
    shade = f'<div style="position: absolute; inset: 0; background: {P.scrim};"></div>' if dim else ""
    return (f'<div style="width: 920px; height: {WINDOW_H}px; position: relative; border-radius: 11px; overflow: hidden;">{base_window_html}{shade}'
            f'<div style="position: absolute; left: {x}px; top: {y}px;">{overlay_html}</div></div>')

def arrow_up(x):
    return (f'<div style="position: absolute; top: -7px; left: {x}px; width: 14px; height: 14px; background: {P.sheet}; transform: rotate(45deg); '
            f'box-shadow: -1px -1px 0 {P.sheet_edge};"></div>')

HOME = map_window(this_mac_card(), link_live(), other_mac_card() + found(), "Plug a Mac in with Thunderbolt and it appears here.")
# Behind a sheet the window is modal: Share Folder… and Connect… disable,
# while the folder rows' own verbs stay live. A popover is not a sheet, so
# MacDetails keeps HOME.
HOME_SHEET = map_window(this_mac_card(modal=True), link_live(), other_mac_card() + found(modal=WINDOW_MODAL_REASON), "Plug a Mac in with Thunderbolt and it appears here.", modal=True)
HOME_DISC = map_window(this_mac_card(modal=True), disc_link(), disc(modal=TRUST_SHEET_REASON), "Plug a Mac in with Thunderbolt and it appears here.", modal=True)

# The Mac being asked sees a pending card: the state line the mark on the
# epoch gives it, the code, and Trust… where a resumable trust would put
# Connect…. Its picture faded and its name secondary, as every pending
# card's are.
def asking_card(modal=False):
    return card(device_head(D_MACBOOK, "mac-laptop", "Wants to trust this Mac",
                            f'<span style="display: flex; color: {P.orange};">{ico(I_SHIELD, 18, "currentColor", w=1.5)}</span>',
                            dim=True) +
                f'<div style="display: flex; align-items: center; gap: 8px;">{code_line("7K2 · F9Q")}'
                f'<div style="flex-grow: 1;"></div>{push_button("Trust…", prominent=True, small=True, off=modal)}</div>')

HOME_REQUEST = map_window(this_mac_card(modal=True), disc_link(), asking_card(modal=True) + found(modal=WINDOW_MODAL_REASON), "Plug a Mac in with Thunderbolt and it appears here.", modal=True)

# ---------- 4. Pairing sheet ----------
def sheet(title, subtitle, body, buttons, w=560, h=None):
    hh = f"height: {h}px;" if h else ""
    return (f'<div style="width: {w}px; {hh} border-radius: 12px; background: {P.sheet}; box-shadow: 0 0 0 1px {P.sheet_edge}, 0 20px 50px {P.sheet_shadow}; display: flex; flex-direction: column; overflow: hidden;">'
            f'<div style="padding: 22px 24px 0 24px; display: flex; flex-direction: column; gap: 3px;">'
            f'<div style="font-size: 17px; line-height: 22px; font-weight: 600; color: {ink(0.9)};">{title}</div>{secondary(subtitle) if subtitle else ""}</div>'
            f'<div style="display: flex; flex-direction: column; gap: 14px; padding: 20px 24px; flex-grow: 1;">{body}</div>'
            f'<div style="display: flex; justify-content: flex-end; align-items: center; gap: 10px; padding: 0 20px 18px 20px;">{buttons}</div></div>')

code = code_text("7K2 · F9Q")
pair_visual = (f'<div style="display: flex; align-items: center; justify-content: center; gap: 0; padding: 6px 0 2px 0;">'
               f'<div style="width: 64px; height: 64px; border-radius: 16px; background: {ink(0.08)}; display: flex; align-items: center; justify-content: center;">{ico(D_STUDIO, 40, ink(0.9), w=1.3, vb=32)}</div>'
               f'<div style="width: 90px; display: flex; align-items: center;"><div style="flex-grow: 1; height: 2px; background: {P.accent};"></div>{bolt_node()}<div style="flex-grow: 1; height: 2px; background: {P.accent};"></div></div>'
               f'<div style="width: 64px; height: 64px; border-radius: 16px; background: {ink(0.08)}; display: flex; align-items: center; justify-content: center;">{ico(D_MACBOOK, 40, ink(0.9), w=1.3, vb=32)}</div></div>')
pair_body = (pair_visual + code +
             f'<div style="font-size: 13px; line-height: 18px; text-align: center; color: {ink(0.85)};">mac-laptop shows the same code while this sheet is open.<br>Trust it only if the codes match.</div>'
             f'<div style="font-size: 12px; line-height: 16px; text-align: center; color: {ink(0.55)};">Both Macs can open each other’s shared folders, now and later. Each folder keeps its own Read only or Read &amp; write setting.</div>'
             f'<div style="display: flex; align-items: center; gap: 6px; color: {ink(0.65)}; justify-content: center;">{ico(I_CHEVRON, 12, "currentColor", w=1.5)}<span style="font-size: 12px;">Fingerprints</span></div>')
pairing_sheet = sheet("Trust mac-laptop?", "Mac Studio and mac-laptop will trust each other.", pair_body, push_button("Cancel") + push_button("Trust", prominent=True), 560, 430)
write("Pairing.dc.html", in_window(HOME_DISC, pairing_sheet, 180, 52, dim=True), 920, WINDOW_H)

# ---------- 4b. Waiting for the other Mac ----------
# The same sheet a moment later: Trust is pressed, the Agent is waiting for
# the person at mac-laptop, and the line under the code says so, because the
# same code is on their screen until they answer. Trust stays on the sheet
# and disabled — the press has been made — and Cancel stays live, since it
# cancels the call.
spinner = (f'<div style="width: 13px; height: 13px; border-radius: 7px; border: 1.5px solid {ink(0.35)}; '
           f'border-top-color: transparent; flex-shrink: 0;"></div>')
waiting_body = (pair_visual + code +
                f'<div style="display: flex; align-items: center; justify-content: center; gap: 8px; font-size: 13px; line-height: 18px; color: {ink(0.85)};">{spinner}<span>Waiting for mac-laptop to confirm. Compare the codes.</span></div>'
                f'<div style="font-size: 12px; line-height: 16px; text-align: center; color: {ink(0.55)};">Both Macs can open each other’s shared folders, now and later. Each folder keeps its own Read only or Read &amp; write setting.</div>'
                f'<div style="display: flex; align-items: center; gap: 6px; color: {ink(0.65)}; justify-content: center;">{ico(I_CHEVRON, 12, "currentColor", w=1.5)}<span style="font-size: 12px;">Fingerprints</span></div>')
waiting_sheet = sheet("Trust mac-laptop?", "Mac Studio and mac-laptop will trust each other.", waiting_body,
                      push_button("Cancel") + push_button("Trust", prominent=True, off=True), 560, 430)
write("PairingWaiting.dc.html", in_window(HOME_DISC, waiting_sheet, 180, 52, dim=True), 920, WINDOW_H)

# ---------- 4c. Request sheet ----------
# The same sheet on the Mac being asked. Both Macs derive the code from the
# two fingerprints alone, so it is the same code, drawn the same way; nothing
# is trusted behind it, which is why the card behind the sheet is a pending
# one that says what the other Mac wants. The buttons are a red Don't Trust
# alone at the leading edge, then Not Now and Trust, none of them the default:
# the sheet can come up while the reader types in another app. The title asks
# the question outright.
request_body = (pair_visual + code +
                f'<div style="font-size: 13px; line-height: 18px; text-align: center; color: {ink(0.85)};">mac-laptop shows the same code.<br>Trust it only if the codes match.</div>'
                f'<div style="font-size: 12px; line-height: 16px; text-align: center; color: {ink(0.55)};">Both Macs can open each other’s shared folders, now and later. Each folder keeps its own Read only or Read &amp; write setting.</div>'
                f'<div style="display: flex; align-items: center; gap: 6px; color: {ink(0.65)}; justify-content: center;">{ico(I_CHEVRON, 12, "currentColor", w=1.5)}<span style="font-size: 12px;">Fingerprints</span></div>')
request_sheet = sheet("Trust mac-laptop?", None, request_body,
                      push_button("Don’t Trust", destructive=True) + '<div style="flex-grow: 1;"></div>' +
                      push_button("Not Now") + push_button("Trust"), 560, 430)
write("TrustRequest.dc.html", in_window(HOME_REQUEST, request_sheet, 180, 52, dim=True), 920, WINDOW_H)

# ---------- 5. Share Folder sheet ----------
def field_row(label, value_html, last=False):
    border = "" if last else f"border-bottom: 1px solid {ink(0.08)};"
    return (f'<div style="display: flex; align-items: center; justify-content: space-between; gap: 16px; padding: 10px 12px; {border}">'
            f'<div style="font-size: 13px;">{label}</div><div style="display: flex; align-items: center; gap: 8px;">{value_html}</div></div>')
seg = (f'<div style="display: flex; padding: 2px; border-radius: 7px; background: {ink(0.08)};">'
       f'<div style="padding: 3px 12px; border-radius: 5px; font-size: 12px; color: {ink(0.85)};">Read only</div>'
       f'<div style="padding: 3px 12px; border-radius: 5px; font-size: 12px; background: {ink(0.18)}; color: {P.on_accent}; box-shadow: 0 1px 2px {P.seg_shadow};">Read &amp; write</div></div>')
# The form sheet the system sizes: about 470 pt wide and as tall as its
# form. The title, then Folder and Access in a grouped form's box, the
# footnote under the box, and Cancel and Share in the sheet's bottom bar,
# where macOS draws a sheet's cancellation and confirmation actions.
SHARE_W = 470
share_body = (f'<div style="background: {P.field}; border-radius: 10px; display: flex; flex-direction: column;">' +
              field_row("Folder", f'<div style="display: flex; align-items: center; gap: 8px;">{tile(I_FOLDER, *P.folder_tile, 20)}<span style="font-size: 13px;">notes</span>{secondary("~/notes")}</div>' + push_button("Choose…", small=True)) +
              field_row("Access", seg, last=True) + '</div>' +
              f'<div style="display: flex; gap: 8px; align-items: flex-start; padding: 0 10px;"><span style="display: flex; color: {ink(0.5)}; padding-top: 1px;">{ico(I_INFO, 14, "currentColor", w=1.5)}</span>{secondary("Trusted Macs can change and delete files in this folder. You can switch to Read only at any time.")}</div>')
share_sheet = (f'<div style="width: {SHARE_W}px; border-radius: 16px; background: {P.sheet}; box-shadow: 0 0 0 1px {P.sheet_edge}, 0 20px 50px {P.sheet_shadow}; display: flex; flex-direction: column; overflow: hidden;">'
               f'<div style="padding: 22px 24px 0 24px; font-size: 17px; line-height: 22px; font-weight: 600; color: {ink(0.9)};">Share a Folder</div>'
               f'<div style="display: flex; flex-direction: column; gap: 10px; padding: 18px 20px 20px 20px;">{share_body}</div>'
               f'<div style="display: flex; justify-content: flex-end; gap: 10px; padding: 16px 20px 18px 20px; border-top: 1px solid {ink(0.08)};">'
               f'{push_button("Cancel")}{push_button("Share", prominent=True)}</div></div>')
write("ShareFolder.dc.html", in_window(HOME_SHEET, share_sheet, (920 - SHARE_W) // 2, 52, dim=True), 920, WINDOW_H)

# ---------- 6. Mac details popover ----------
def popover_frame(inner, w=360):
    return (f'<div style="width: {w - 32}px; border-radius: 12px; background: {P.sheet}; box-shadow: 0 0 0 1px {P.sheet_edge}, 0 16px 40px {P.sheet_shadow}; padding: 14px 16px 12px 16px; display: flex; flex-direction: column; gap: 12px;">{inner}</div>')
def kv(label, value_html, last=False):
    border = "" if last else f"border-bottom: 1px solid {ink(0.08)};"
    return (f'<div style="display: flex; align-items: center; justify-content: space-between; gap: 12px; padding: 8px 0; {border}">'
            f'{secondary(label)}<div style="display: flex; align-items: center; gap: 6px; font-size: 12px; color: {ink(0.85)};">{value_html}</div></div>')
def mono_grid(text, color=None):
    color = color or ink(0.6)
    groups = [text[i:i + 4] for i in range(0, len(text), 4)]
    lines = "<br>".join(" ".join(groups[i:i + 4]) for i in range(0, len(groups), 4))
    return f'<div style="font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 11px; line-height: 15px; color: {color}; letter-spacing: 0.2px;">{lines}</div>'
details = popover_frame(
    device_head(D_MACBOOK, "mac-laptop", "Trusted since Mar 2, 2026 · Thunderbolt", shield_ok(),
                trailing_in_title=False) +
    '<div style="display: flex; flex-direction: column;">' +
    kv("Pairing code",
       '<span style="font-family: ui-monospace, SFMono-Regular, Menlo, monospace;">7K2 · F9Q</span>'
       + f'<span style="display: flex; color: {ink(0.5)};">{ico(I_COPY, 13, "currentColor", w=1.5)}</span>') +
    kv("Folders open", "1 of 2") +
    f'<div style="display: flex; flex-direction: column; gap: 6px; padding: 8px 0;"><div style="display: flex; align-items: center; gap: 4px;"><div style="font-size: 13px; line-height: 16px; color: {ink(0.85)};">Fingerprint</div><span style="display: flex; color: {ink(0.5)};">{ico(I_COPY, 13, "currentColor", w=1.5)}</span></div>{mono_grid("f0e1d2c3f0e1d2c3f0e1d2c3f0e1d2c3f0e1d2c3f0e1d2c3f0e1d2c3f0e1d2c3")}</div>' +
    f'<div style="display: flex; flex-direction: column; gap: 6px; padding: 8px 0 0 0; border-top: 1px solid {ink(0.08)};"><div style="display: flex; align-items: center; gap: 4px;"><div style="font-size: 13px; line-height: 16px; color: {ink(0.85)};">This Mac</div><span style="display: flex; color: {ink(0.5)};">{ico(I_COPY, 13, "currentColor", w=1.5)}</span></div>{mono_grid("a1b2c3d4a1b2c3d4a1b2c3d4a1b2c3d4a1b2c3d4a1b2c3d4a1b2c3d4a1b2c3d4")}</div>' +
    '</div>' +
    f'<div style="display: flex; align-items: center; justify-content: space-between; gap: 8px; padding-top: 2px;">{push_button("Copy Trust ID", small=True)}<div style="display: flex; align-items: center; height: 22px; padding: 0 10px; border-radius: 11px; background: rgba({P.danger_rgb},0.16); font-size: 11px; color: {P.danger};">Remove Trust…</div></div>')
# The "…" centres 18 pt of card padding plus half a 20 pt button in from
# the card's right edge at 870. The popover is clamped to the window, so
# the arrow moves and the frame does not — as AppKit does. The button rides
# the name's line, 8 pt above the middle of the 44 pt glyph row, and the
# popover hangs from it.
DETAILS_X = 914 - 360
details_anchored = f'<div style="position: relative;">{arrow_up(842 - DETAILS_X - 7)}{details}</div>'
write("MacDetails.dc.html", in_window(HOME, details_anchored, DETAILS_X, 126), 920, WINDOW_H)

# ---------- 7. Rates and bytes ----------
# RotorFSPerformanceUnits.sharedScale rounds the aggregate's 9.06 GB/s peak
# up to 10 GB/s, and Monitoring's dials and chart are drawn against it.
SCALE = 10_000

def perf_rate(mbs):
    """RotorFSPerformanceUnits.rate: two decimals, whatever the unit."""
    return f"{mbs / 1000:.2f} GB/s" if mbs >= 1000 else f"{mbs:.2f} MB/s"

def perf_bytes(mb):
    if mb >= 1_000_000:
        return f"{mb / 1_000_000:.2f} TB"
    return f"{mb / 1000:.2f} GB" if mb >= 1000 else f"{mb:.2f} MB"

def perf_window_bytes(samples):
    return sum(samples) / len(samples) * 60

# ---------- 8. Menu bar popover ----------
# The menu bar and the desktop behind it are macOS, not the app, so they keep
# their own colours whatever palette the app draws with.
menubar = ('<div style="height: 24px; background: rgba(40,40,40,0.9); display: flex; align-items: center; justify-content: flex-end; gap: 18px; padding: 0 14px; font-size: 13px; color: rgba(255,255,255,0.9); border-bottom: 1px solid rgba(255,255,255,0.06);">'
           f'<span style="display: flex; align-items: center; height: 22px; padding: 0 5px; border-radius: 4px; background: rgba(255,255,255,0.18);">{rotor_bolt(15, "white")}</span>'
           f'<span style="display: flex; color: rgba(255,255,255,0.9);">{ico(I_SEARCH, 15, "currentColor", w=1.7)}</span><span>Mon Mar 9&nbsp; 10:23 AM</span></div>')
def pop_row(tile_html, name, sub, right, location=None):
    loc = secondary(location) if location else ""
    return (f'<div style="display: flex; align-items: center; gap: 10px; padding: 6px 8px;">{tile_html}'
            f'<div style="display: flex; flex-direction: column; gap: 1px; min-width: 0; flex-grow: 1;"><div style="font-size: 13px; line-height: 16px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;">{name}</div>{secondary(sub)}{loc}</div>'
            f'<div style="display: flex; align-items: center; gap: 10px;">{ellipsis_btn()}{right}</div></div>')
def pop_caption(text):
    return f'<div style="font-size: 11px; font-weight: 600; color: {ink(0.5)}; padding: 8px 8px 4px 8px;">{text}</div>'
def pop_action(icon, label):
    return (f'<div style="display: flex; align-items: center; gap: 10px; height: 28px; padding: 0 8px; border-radius: 6px;">'
            f'<span style="display: flex; width: 22px; justify-content: center; color: {ink(0.85)};">{ico(icon, 16, "currentColor", w=1.4)}</span><span style="font-size: 13px;">{label}</span></div>')
pdiv = f'<div style="height: 1px; background: {ink(0.1)}; margin: 6px 0;"></div>'
popover = (f'<div style="width: 340px; border-radius: 14px; background: {P.sheet}; box-shadow: 0 0 0 1px {P.sheet_edge}, 0 16px 40px {P.sheet_shadow}; padding: 8px; display: flex; flex-direction: column;">'
           f'<div style="display: flex; align-items: center; gap: 10px; padding: 6px 8px;">'
           f'<div style="width: 32px; height: 32px; border-radius: 8px; background: {ink(0.08)}; display: flex; align-items: center; justify-content: center;">{ico(D_MACBOOK, 22, ink(0.9), w=1.5, vb=32)}</div>'
           f'<div style="display: flex; flex-direction: column; gap: 1px; flex-grow: 1;"><div style="font-size: 13px; font-weight: 600;">mac-laptop</div>{secondary("Thunderbolt · ↓ 5.63 GB/s · ↑ 118 MB/s")}</div>'
           f'<span style="display: flex; color: {P.green};">{ico(I_SHIELD_CHECK, 16, "currentColor", w=1.5)}</span></div>'
           f'{pdiv}{pop_caption("Folders from mac-laptop")}'
           f'{pop_row(tile(I_DRIVE, *P.drive_tile, 22), "Projects", "Read &amp; write", push_button("Show in Finder", small=True), location="/Volumes/Projects")}'
           f'{pop_row(tile(I_DRIVE, *P.drive_tile, 22), "Renders", "Read only", push_button("Connect", small=True))}'
           f'{pop_caption("Sharing from this Mac")}'
           f'{pop_row(tile(I_FOLDER, *P.folder_tile, 22), "notes", "Read &amp; write", switch(True, mini=True))}'
           f'{pop_row(tile(I_FOLDER, *P.folder_tile, 22), "Project-Data", "Read only", switch(True, mini=True))}'
           f'{pdiv}{pop_action(I_PLUS, "Share Folder…")}{pop_action(I_WINDOW, "Open RotorFS…")}'
           f'{pdiv}<div style="display: flex; justify-content: space-between; padding: 2px 8px 2px 8px; font-size: 13px;"><span>Settings…</span><span>Quit RotorFS</span></div></div>')
write("Popover.dc.html", f'<div style="width: 440px; height: 560px; border-radius: 11px; overflow: hidden; position: relative; background: radial-gradient(120% 90% at 30% 110%, #1e2c44 0%, #141821 55%, #0f1015 100%);">{menubar}<div style="position: absolute; top: 30px; right: 40px;">{popover}</div></div>', 440, 560)

# ---------- 9. Settings ----------
# A grouped Form draws each Section as its own box, with the Section's
# footer full width beneath it — not as a subtitle beside the switch.
def toggle_row(label, on):
    return ('<div style="display: flex; align-items: center; justify-content: space-between; gap: 16px; padding: 10px 12px;">'
            f'<div style="font-size: 13px;">{label}</div>{switch(on)}</div>')
open_at_login = section(
    None, group(toggle_row("Open at login", True)),
    footer="Shared folders and connections keep running even when RotorFS isn't open.")
menu_bar = section(
    None, group(toggle_row("Show in menu bar", True)),
    footer="With it off, RotorFS stays in the Dock.")
notifications = section(
    None, group(toggle_row("Show notifications", True)),
    footer="When another Mac asks to trust this one or a connection is interrupted.")
auto_reconnect = section(
    None, group(toggle_row("Reconnect folders automatically", True)),
    footer="When a connection ends and the folder is still in Finder, RotorFS tries to reconnect it: within seconds, then less often for an hour, and again whenever a cable or network comes back. With this off, folders wait for you to click Reconnect. Changes apply from the next attempt.")
auto_faster_link = section(
    None, group(toggle_row("Upgrade connections automatically", True)),
    footer="When a faster way to reach a Mac comes up, such as a Thunderbolt cable, a second cable or Ethernet instead of Wi-Fi, RotorFS upgrades the connection to each folder from that Mac. Apps using a folder pause for a few seconds while RotorFS upgrades its connection. With this off, click Use Faster Link on the folder instead.")
settings = (f'<div style="width: 480px; border-radius: 11px; overflow: hidden; background: {P.window}; box-shadow: 0 0 0 1px {P.window_edge}; display: flex; flex-direction: column;">'
            f'<div style="display: flex; align-items: center; gap: 14px; height: 44px; padding: 0 14px;">{traffic()}<div style="font-size: 13px; font-weight: 600;">RotorFS Settings</div></div>'
            f'<div style="display: flex; flex-direction: column; gap: 18px; padding: 6px 20px 20px 20px;">'
            f'{open_at_login}{menu_bar}{notifications}{auto_reconnect}{auto_faster_link}</div></div>')
write("Settings.dc.html", settings, 480, SETTINGS_H)

# ---------- 10. Edge states (three Mac cards) ----------
offline = card(device_head(D_MACBOOK, "mac-laptop", "Not connected · Last seen 9:14 AM", f'<span style="display: flex; color: {ink(0.4)};">{ico(I_SHIELD_CHECK, 18, "currentColor", w=1.5)}</span>' + info_btn(17), dim=True) +
               caption("SHARED FOLDERS") + '<div style="display: flex; flex-direction: column;">' +
               line(tile(I_DRIVE, *P.off_tile, 22), "Projects", "Read &amp; write", push_button("Connect", small=True), dim=True) + line(tile(I_DRIVE, *P.off_tile, 22), "Renders", "Read only", push_button("Connect", small=True), last=True, dim=True) + '</div>' +
               secondary("Connect tries the cable first, then the network.") +
               code_line("7K2 · F9Q"))
attention = card(device_head(D_MACBOOK, "mac-laptop", "Trusted since Mar 2", shield_ok() + info_btn(17)) +
                 caption("SHARED FOLDERS") + '<div style="display: flex; flex-direction: column;">' +
                 line(tile(I_DRIVE, *P.drive_tile, 22), "Projects", "Not connected", push_button("Reconnect", small=True), location="/Volumes/Projects", detail="Disconnected unexpectedly. Reconnect to use it again.") +
                 line(tile(I_DRIVE, *P.drive_tile, 22), "Renders", "Read only", push_button("Connect", small=True), last=True,
                      detail="RotorFS Finder integration is not enabled.",
                      remedy=push_button("Open System Settings…", small=True)) + '</div>' +
                 f'<div style="display: flex;">{secondary("Eject a folder in Finder to disconnect it.")}</div>' +
                 code_line("7K2 · F9Q"))
approval = this_mac_card(sharing=True, warning=("Finder integration needs your approval", "Folders from other Macs can open once it is allowed.", "Open System Settings…"))
states = (f'<div style="width: 1132px; display: flex; align-items: flex-start; gap: 40px; padding: 24px; background: {P.page};">'
          f'<div style="display: flex; flex-direction: column; gap: 10px;">{caption("MAC OFFLINE")}{offline}</div>'
          f'<div style="display: flex; flex-direction: column; gap: 10px;">{caption("FOLDER NEEDS ATTENTION")}{attention}</div>'
          f'<div style="display: flex; flex-direction: column; gap: 10px;">{caption("THIS MAC · APPROVAL PENDING")}{approval}</div></div>')
write("States.dc.html", states, 1180, STATES_H)

# ---------- 11. App icon concept ----------
# The icon is artwork: its own colours in both appearances, on the artboard's
# own backdrop. It draws App/AppIcon.icon itself, the fill and then every layer
# from the back, so the two cannot drift apart: a glass porthole whose rim is
# the rotor's three arcs, with the floor and the bolt inside. Icon Composer's
# glass (specular edges, translucency and shadows) is drawn by macOS, not here.
ICON_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "App", "AppIcon.icon")


def icon_color(spec):
    # "extended-srgb:r,g,b,a" with components from 0 to 1, as Icon Composer writes them.
    r, g, b, _ = (float(v) for v in spec.split(":", 1)[1].split(","))
    return "#%02x%02x%02x" % (round(r * 255), round(g * 255), round(b * 255))


def icon_layer(name, prefix):
    with open(os.path.join(ICON_DIR, "Assets", name)) as handle:
        svg = handle.read()
    body = svg[svg.index(">", svg.index("<svg")) + 1:svg.rindex("</svg>")]
    body = "".join(line.strip() for line in body.splitlines())
    # Every layer names its own gradients, so give each layer's ids a prefix,
    # and close every element the way the other artboards do.
    body = re.sub(r'id="([^"]+)"', lambda m: f'id="{prefix}{m[1]}"', body)
    body = re.sub(r"url\(#([^)]+)\)", lambda m: f"url(#{prefix}{m[1]})", body)
    return re.sub(r"<([a-zA-Z]+)([^<>]*?)\s*/>", r"<\1\2></\1>", body)


with open(os.path.join(ICON_DIR, "icon.json")) as handle:
    icon_doc = json.load(handle)
icon_top, icon_bottom = (icon_color(c) for c in icon_doc["fill-specializations"][0]["value"]["linear-gradient"])
icon_art = "".join(icon_layer(layer["image-name"], f'icon-{layer["name"]}-')
                   for group in reversed(icon_doc["groups"]) for layer in reversed(group["layers"]))
ICON_BODY = "M56 8h144c26.5 0 48 21.5 48 48v144c0 26.5-21.5 48-48 48H56c-26.5 0-48-21.5-48-48V56C8 29.5 29.5 8 56 8z"
icon = (f'<div style="width: 320px; height: 320px; display: flex; align-items: center; justify-content: center; background: {P.page};">'
        '<svg width="256" height="256" viewBox="0 0 256 256" xmlns="http://www.w3.org/2000/svg">'
        f'<defs><linearGradient id="icon-fill" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{icon_top}"></stop><stop offset="1" stop-color="{icon_bottom}"></stop></linearGradient>'
        f'<clipPath id="icon-body"><path d="{ICON_BODY}"></path></clipPath></defs>'
        f'<path d="{ICON_BODY}" fill="url(#icon-fill)"></path>'
        f'<g clip-path="url(#icon-body)"><g transform="translate(8 8) scale(0.234375)">{icon_art}</g></g>'
        '</svg></div>')
write("Icon.dc.html", icon, 320, 320)

# ---------- 12. Two Mac cards, one link segment each ----------
# Home's own right column, mac-laptop trusted and moving bytes and the Lab Mac
# mini found on the cable: a solid segment at its rate to the first and a
# dashed one reading Cable connected to the second, so the Map says which cable
# carries what.
write("MultiMac.dc.html",
      map_window(this_mac_card(),
                 link_column([(link_live(), other_mac_card()), (disc_link(), found())]),
                 None,
                 "Plug a Mac in with Thunderbolt and it appears here."),
      920, WINDOW_H)

# ---------- 13. Two Macs connected, one segment each ----------
# Both Macs trusted and moving bytes: each segment carries its own node, its
# own rates and its own sparkline under its own cable, so the Map says whose
# traffic moves. With a segment per card the link scrolls with the Mac column
# rather than standing still beside it.
LAB_READ = [120, 180, 260, 410, 380, 290, 240, 330, 520, 610, 480, 350, 420, 700, 1260, 1480, 1210]
LAB_WRITE = [30, 40, 60, 90, 80, 60, 50, 70, 110, 130, 100, 80, 90, 150, 280, 420, 64]

def lab_mac_card():
    head = device_head(D_MINI, "Lab Mac mini", "Trusted since Mar 4", shield_ok() + info_btn(17))
    folders = ('<div style="display: flex; flex-direction: column;">' +
               line(tile(I_DRIVE, *P.drive_tile, 22), "Captures", "Read &amp; write", push_button("Show in Finder", small=True), last=True, location="/Volumes/Captures") + '</div>')
    foot = f'<div style="display: flex;">{secondary("Eject a folder in Finder to disconnect it.")}</div>'
    return card(head + caption("SHARED FOLDERS") + folders + foot + code_line("Q4M · 8XT"))

# mac-laptop is on two of this Mac's Thunderbolt ports, so its label
# counts them; the cable is drawn once.
write("MultiMacLive.dc.html",
      map_window(this_mac_card(),
                 link_column([(link_live(label="Thunderbolt · 2 links"), other_mac_card()),
                              (link_live(LAB_READ, LAB_WRITE, "1.21 GB/s", "64 MB/s"), lab_mac_card())]),
                 None,
                 "Plug a Mac in with Thunderbolt and it appears here."),
      920, WINDOW_H)

# ---------- 14. Home in the light appearance ----------
# The same drawing as Main, called again under the light palette: the Map on
# the ground a page sits on, the cards white above it, the tiles, cable and
# node on the accent. Only the helpers read the palette, so a second
# appearance has to call them — the artboards composed above hold the dark
# colours they were built with, so a light drawing comes after every dark one
# it shares helpers with. Each section from here on names the palette it wants
# rather than inheriting the one the section before it left in force.
use(LIGHT)
write("MainLight.dc.html",
      map_window(this_mac_card(), link_live(), other_mac_card() + found(),
                 "Plug a Mac in with Thunderbolt and it appears here."),
      920, WINDOW_H)

# ---------- 15. The sidebar ----------
# The shipped window. The Map is untouched: the Sidebar artboard draws
# map_content() for the two-Mac fixture, so whatever the Map holds, the pane
# beside the sidebar holds. 1120 pt is 200 pt of sidebar and the shipped
# 920 pt of window; collapse the sidebar and the window is the 920 pt Map
# for that fixture, which the MultiMacLive artboard already draws.
#
# Network and Monitoring carry a larger fixture than the Map board's two Macs,
# because a list has to show the range a Map card shows one at a time: four
# trusted Macs over three links. The Map drawn from that fixture would carry
# a card for each, the one nothing reaches faded, as the States artboard
# draws an offline Mac.
#
# 200 pt is Screen Sharing's sidebar, measured from a screenshot at 2x. Its
# ground is the window one step toward the ink, which is darker than
# the content in light — the direction Finder and Screen Sharing take a
# sidebar — and lighter in dark. It is not the page colour: the canvas paints
# the page behind every artboard, so a sidebar painted with it would take the
# window's left edge away and leave the corner with nothing to round.
SIDEBAR_W = 200
PAGE_W = 840
# A source list row is 28 pt with a 6 pt selection pill, inset 8 pt from the
# sidebar's edges and 10 pt inside the pill, and its symbol is 16 pt tinted
# the accent, as macOS tints a sidebar's symbols. Monitoring wears the chart
# symbol.
SIDEBAR_ROWS = [("Map", I_MAP_POINTS), ("Network", I_GLOBE), ("Monitoring", I_ACTIVITY_ROW)]

def sidebar_row(label, icon, selected):
    pill = f"background: {P.control};" if selected else ""
    return (f'<div style="display: flex; align-items: center; gap: 8px; height: 28px; margin: 0 8px; padding: 0 10px; border-radius: 6px; {pill}">'
            f'<span style="display: flex; color: {P.accent};">{ico(icon, 16, "currentColor", w=1.5)}</span>'
            f'<span style="font-size: 13px; color: {ink(0.85)};">{label}</span></div>')

def sidebar(selected):
    # The window controls belong to the sidebar's own title bar row, with the
    # sidebar toggle at its trailing edge, where Screen Sharing puts both. No
    # header over three rows, and no footer: the + − a connection list carries
    # is not ours, since a Mac is trusted from the Map and nowhere else.
    rows = "".join(sidebar_row(label, icon, label == selected) for label, icon in SIDEBAR_ROWS)
    return (f'<div style="width: {SIDEBAR_W}px; box-sizing: border-box; flex-shrink: 0; display: flex; flex-direction: column; '
            f'background: linear-gradient({ink(0.08)}, {ink(0.08)}), {P.window}; border-right: 1px solid {ink(0.08)};">'
            f'<div style="display: flex; align-items: center; justify-content: space-between; height: {TITLEBAR_H}px; padding: 0 12px 0 14px; flex-shrink: 0;">'
            f'{traffic()}{toolbar_button(icon=I_SIDEBAR)}</div>'
            f'<div style="display: flex; flex-direction: column; gap: 2px; padding-top: 4px;">{rows}</div></div>')

def content_titlebar(title, right=None):
    # titlebar() draws the window's name at 15 pt 600 beside the traffic
    # lights. With a sidebar the lights are the sidebar's and the title is the
    # selected view's, at the same 15 pt 600, inset 20 pt from the divider as
    # a toolbar title is.
    return (f'<div style="display: flex; align-items: center; justify-content: space-between; height: {TITLEBAR_H}px; padding: 0 12px 0 20px; flex-shrink: 0;">'
            f'<div style="font-size: 15px; font-weight: 600; color: {ink(0.9)};">{title}</div>'
            f'<div style="display: flex; gap: 8px;">{right or ""}{share_tb()}</div></div>')

def split_window(selected, body, right=None):
    # The selected row names the window, as Screen Sharing's does, so one word
    # says which of the three the reader is in.
    return (f'<div style="width: {SIDEBAR_W + 920}px; height: {WINDOW_H}px; border-radius: 11px; overflow: hidden; display: flex; '
            f'background: {P.window}; box-shadow: 0 0 0 1px {P.window_edge};">{sidebar(selected)}'
            f'<div style="width: 920px; display: flex; flex-direction: column;">{content_titlebar(selected, right)}{body}</div></div>')

def page_body(cards):
    # A view made of cards rather than columns keeps the Map's own margins —
    # 26 pt above, 40 pt either side — and stacks them 16 pt apart. The stack
    # does not shrink: a page taller than the window scrolls in the app, and
    # is cut at the window's edge here, which says the same thing.
    return (f'<div style="display: flex; flex-direction: column; gap: 16px; flex-shrink: 0; padding: 26px 40px 0 40px;">{cards}</div>'
            f'<div style="flex-grow: 1;"></div>')

# A grouped form: its sections centred at the form's own 704 pt, each
# header over its box rather than captioned inside it, the box at the
# card's fill with 12 pt corners and rows inset 10 pt, and the sections
# 24 pt apart. The footer is a bar under a hairline across the whole pane,
# as the form is.
FORM_W = 704

def form_page(sections, footer_text):
    return (f'<div style="display: flex; flex-direction: column; gap: 24px; flex-shrink: 0; width: {FORM_W}px; margin: 0 auto; padding-top: 20px;">{sections}</div>'
            f'<div style="flex-grow: 1;"></div>'
            f'<div style="display: flex; justify-content: center; padding: 8px 0 18px 0; border-top: 1px solid {ink(0.08)};">{secondary(footer_text)}</div>')

# A list row's glyph box is the menu bar popover's header box — 32 pt, 8 pt
# radius, the glyph at 22 — and not a card header's 44 pt one.
def glyph_box(glyph, dim=False):
    return (f'<div style="width: 32px; height: 32px; border-radius: 8px; background: {ink(0.08)}; display: flex; align-items: center; justify-content: center; flex-shrink: 0;">'
            f'{ico(glyph, 22, ink(0.6) if dim else ink(0.9), w=1.5, vb=32)}</div>')


def compact_rate(mbs):
    """RotorFSPerformanceUnits.compactRate: three significant digits, the
    form the link and the menu print a rate in — 5.63 GB/s, 118 MB/s."""
    value, unit = (mbs / 1000, "GB/s") if mbs >= 1000 else (mbs, "MB/s")
    digits = 0 if value >= 100 else 1 if value >= 10 else 2
    return f"{value:.{digits}f} {unit}"

# The two Macs the Map draws keep the Map's own minute on every board here —
# mac-laptop on READ_SAMPLES/WRITE_SAMPLES and the Lab Mac mini on section
# 13's second series — because one Mac cannot be reading at two rates in the
# same minute on two artboards that sit side by side.
#
# The link this view has to show that the Map's fixture has not got is a Mac
# whose folder runs over Ethernet while the cable is there, so the fixture
# carries a fourth trusted Mac with a minute of its own: a gigabit link's
# own numbers, the window's peak a little over the rate it ends on.
BOOTH_READ = [64, 78, 96, 112, 104, 88, 72, 96, 118, 110, 92, 80, 101, 116, 108, 94, 112]
BOOTH_WRITE = [5.2, 6.4, 7.9, 9.2, 8.6, 7.2, 5.9, 7.9, 9.7, 9.0, 7.6, 6.6, 8.3, 9.5, 8.9, 7.7, 9.4]

def net_rates(down, up):
    # rate_pair's own pair, each direction in a box of its own width, so the
    # arrows share a column down a list. The Map draws one pair at a time
    # under a cable and needs no column, which is why rate_pair does not
    # carry the boxes itself.
    box = ("width: 104px; flex-shrink: 0; white-space: nowrap; display: flex; align-items: center; gap: 4px;")
    return (f'<div style="display: flex; flex-shrink: 0; font-size: 12px; font-variant-numeric: tabular-nums; color: {ink(0.85)};">'
            f'<span style="{box}"><span style="display: flex; color: {P.read};">{ico(I_ARROW_DOWN, 12, "currentColor", w=2)}</span>{down}</span>'
            f'<span style="{box}"><span style="display: flex; color: {P.write};">{ico(I_ARROW_UP, 12, "currentColor", w=2)}</span>{up}</span></div>')

# ---------- Network ----------
def net_row(glyph, name, sub, rates=None, detail=None, dim=False, last=False):
    # A form row: the form's own insets around the row's 3 pt, its
    # hairline across the row, over device_head()'s glyph and its 12 pt
    # gap. The name is 13 pt: this is a list row, not a card header.
    border = "" if last else f"border-bottom: 1px solid {ink(0.08)};"
    nc = ink(0.55) if dim else ink(0.85)
    # The Network row's detail is an offer, drawn as quietly as the folder
    # row draws it: nothing is wrong.
    d = secondary(detail) if detail else ""
    return (f'<div style="display: flex; align-items: center; gap: 12px; padding: 12px 0; {border}">{glyph_box(glyph, dim)}'
            f'<div style="display: flex; flex-direction: column; gap: 1px; min-width: 0; flex-grow: 1;">'
            f'<div style="font-size: 13px; line-height: 16px; color: {nc}; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;">{name}</div>'
            f'{secondary(sub, "white-space: nowrap; overflow: hidden; text-overflow: ellipsis;")}{d}</div>'
            f'<div style="display: flex; align-items: center; gap: 16px; flex-shrink: 0;">{rates or ""}{info_btn()}</div></div>')

def net_group(link, rows):
    # A section of the form: the link's name over its box, in title case,
    # as System Settings heads a group. Only a link that has a Mac is drawn.
    return (f'<div style="display: flex; flex-direction: column; gap: 10px;">'
            f'<div style="font-size: 13px; line-height: 16px; font-weight: 600; color: {ink(0.85)}; padding: 0 10px;">{link}</div>'
            f'<div style="display: flex; flex-direction: column; padding: 0 10px; border-radius: 12px; background: {P.card};">{"".join(rows)}</div></div>')

# How many of a Mac's folders are open is the one sentence
# RotorFSLinkView writes, and it has three forms and no fourth: "No folders
# open", "1 folder open", "<n> folders open". The total belongs to the Mac
# details popover the ⓘ opens, which prints "<open> of <total>" beside
# Folders open; a row that said it here would be writing copy the app has
# nowhere to write.
def network_card():
    # Grouped by the link this Mac reaches the Macs over, best link
    # first: RotorFSLinkClass ranks the cable before Ethernet before Wi-Fi,
    # and routeTitle names them. A route is chosen when a folder opens and
    # stays until RotorFS upgrades the folder's connection to a faster link,
    # which is why a Mac with the cable in can sit under ETHERNET. A Mac
    # nothing reaches is last, under the words its own card uses.
    #
    # A Mac is named once. Its folders each keep the route they opened
    # over, so two of them can run over two links at once; the Mac then
    # sits under the best of them, the link routeTitle names for its card
    # and its segment, and its row says how many folders run over a lesser
    # one. The rates are the Mac's, ratesByTrust's whole for it, which is
    # why the row does not split them by link: the model counts a Mac, not
    # a route.
    thunderbolt = net_group("Thunderbolt", [
        net_row(D_MACBOOK, "mac-laptop", "1 folder open · Trusted since Mar 2",
                net_rates(compact_rate(READ_SAMPLES[-1]), compact_rate(WRITE_SAMPLES[-1]))),
        # The Map's own second Mac at the Map's own rates: the board beside
        # this one draws its segment, and the two have to agree.
        net_row(D_MINI, "Lab Mac mini", "1 folder open · Trusted since Mar 4",
                net_rates(compact_rate(LAB_READ[-1]), compact_rate(LAB_WRITE[-1])), last=True)])
    ethernet = net_group("Ethernet", [
        # Two folders over two links: one over Ethernet, one over Wi-Fi, so
        # the Mac sits under the better of the two and the row counts the
        # other. "1 over Wi-Fi" is the split's one form: the folders on the
        # named link are the rest.
        net_row(D_MINI, "Sound Booth", "2 folders open · 1 over Wi-Fi · Trusted since Mar 6",
                net_rates(compact_rate(BOOTH_READ[-1]), compact_rate(BOOTH_WRITE[-1])),
                # A folder row's own sentence, carried onto the Mac: the
                # folders opened over the network and stay there, and the
                # cable is in and unused until Use Faster Link on each
                # folder's row upgrades its connection. With one such folder
                # the line names it, "Click Use Faster Link on “<folder>”";
                # with two or more, it says each folder.
                detail="Thunderbolt is available. Click Use Faster Link on each folder.",
                last=True)])
    # RotorFSMacCard.lastSeenText has three forms: the time alone for today,
    # "yesterday at <time>" for yesterday, and otherwise the abbreviated date
    # with its year. The fixture's today is Mar 9, so Mar 8 is the second.
    offline = net_group("Not connected", [
        net_row(D_STUDIO, "Edit Bay", "Last seen yesterday at 6:12 PM · Trusted since Feb 24",
                dim=True, last=True)])
    return thunderbolt + ethernet + offline

# ---------- Monitoring ----------
# RotorFSPerformanceModel.readBytesPerSecond and .recentReadBytes are the
# link aggregate over every counter. .ratesByTrust and .historyByTrust are
# the same window split per Mac, and they leave one thing out on purpose: a
# share serving two or more Macs at once is no one Mac's, and its counter
# goes to the aggregate and to unattributedRate alone, and so do the bytes
# every recorded checkpoint closes, which stay in the aggregate's minute
# after the share that moved them is down to one Mac. So the aggregate is
# the Mac rows plus what no Mac owns, and the page draws the current part
# of that remainder — the shares serving two or more Macs right now — and
# promises no sum: the minute above the rows can exceed them by what has
# already aged out of unattributedRate and never had a Mac. The fixture has
# the case: notes serves mac-laptop and the Sound Booth in the sessions
# table, so its bytes are here and not in either Mac's row. It carries a
# rate and nothing else — unattributedRate is the current rate, and the
# model keeps no minute for it — so its row prints the rate and no
# sparkline and no bytes. These minutes are three Macs and one shared
# folder moving bytes.
NOTES_READ = [140, 160, 210, 260, 230, 180, 150, 210, 270, 250, 190, 160, 220, 300, 320, 290, 240]
NOTES_WRITE = [8.0, 9.5, 12, 14, 13, 10, 9.0, 12, 15, 14, 11, 9.5, 13, 16, 17, 16, 12]
AGG_READ = [a + b + c + d for a, b, c, d in zip(READ_SAMPLES, LAB_READ, BOOTH_READ, NOTES_READ)]
AGG_WRITE = [a + b + c + d for a, b, c, d in zip(WRITE_SAMPLES, LAB_WRITE, BOOTH_WRITE, NOTES_WRITE)]
AGG_PEAK = max(max(AGG_READ), max(AGG_WRITE))

def range_label(minutes):
    # The picker's own options: 1 minute, 5, 10 and 30 minutes, 1 hour.
    return "1 minute" if minutes == 1 else "1 hour" if minutes == 60 else f"{minutes} minutes"

def range_phrase(minutes):
    # The summary's phrase for the range, as RotorFSMonitoringView writes it.
    return "the last minute" if minutes == 1 else "the last hour" if minutes == 60 else f"the last {minutes} minutes"

# The page's chart, as RotorFSMonitoringChart draws it: the scale written
# on the trailing axis at RotorFSPerformanceUnits.axisTicks, the time ticks
# RotorFSPerformanceHistoryGeometry.timeTicks picks under the plot, a wash
# under each line from its colour at the top of the plot to nothing at
# zero, and Charts' monotone interpolation between samples.
MON_PLOT_H = 190
MON_Y_GUTTER = 58
MON_TICKS = [0, 2500, 5000, 7500, 10000]

def axis_rate(mbs):
    """RotorFSPerformanceUnits.axisRate: no trailing zeros, zero bare."""
    if mbs == 0:
        return "0"
    return f"{mbs / 1000:g} GB/s" if mbs >= 1000 else f"{mbs:g} MB/s"

def time_labels(minutes):
    # timeTicks: 15 s steps for the minute, 10 min steps for the hour.
    if minutes == 1:
        return ["60 s ago", "45 s", "30 s", "15 s", "now"]
    return ["60 min ago", "50 min", "40 min", "30 min", "20 min", "10 min", "now"]

def mono_path(pts):
    """Fritsch–Carlson monotone cubic, which Charts' .monotone draws."""
    n = len(pts)
    d = [(pts[i + 1][1] - pts[i][1]) / (pts[i + 1][0] - pts[i][0]) for i in range(n - 1)]
    m = [d[0]] + [0.0 if d[i - 1] * d[i] <= 0 else (d[i - 1] + d[i]) / 2 for i in range(1, n - 1)] + [d[-1]]
    for i in range(n - 1):
        if d[i] == 0:
            m[i] = m[i + 1] = 0
            continue
        a, b = m[i] / d[i], m[i + 1] / d[i]
        if a * a + b * b > 9:
            t = 3 / math.sqrt(a * a + b * b)
            m[i], m[i + 1] = t * a * d[i], t * b * d[i]
    p = f"M{pts[0][0]:.1f},{pts[0][1]:.1f}"
    for i in range(n - 1):
        (x0, y0), (x1, y1) = pts[i], pts[i + 1]
        h = (x1 - x0) / 3
        p += f" C{x0 + h:.1f},{y0 + m[i] * h:.1f} {x1 - h:.1f},{y1 - m[i + 1] * h:.1f} {x1:.1f},{y1:.1f}"
    return p

def monitoring_chart(width, minutes=1, hover=None):
    x0, x1 = 0, width - MON_Y_GUTTER
    top, base = 6, 6 + MON_PLOT_H
    labels = time_labels(minutes)
    X = lambda i, n: x0 + (x1 - x0) * i / (n - 1)
    Y = lambda v: base - MON_PLOT_H * min(1, max(0, v / SCALE))
    s = [f'<svg width="{width}" height="{base + 22}" viewBox="0 0 {width} {base + 22}" xmlns="http://www.w3.org/2000/svg" style="overflow: visible;"><defs>']
    for key, color in (("read", P.read), ("write", P.write)):
        s.append(f'<linearGradient id="mon-{key}" x1="0" y1="{top}" x2="0" y2="{base}" gradientUnits="userSpaceOnUse">'
                 f'<stop offset="0" stop-color="{color}" stop-opacity="0.26"></stop>'
                 f'<stop offset="1" stop-color="{color}" stop-opacity="0"></stop></linearGradient>')
    s.append("</defs>")
    for k in range(len(labels)):
        x = x0 + (x1 - x0) * k / (len(labels) - 1)
        s.append(f'<line x1="{x:.1f}" y1="{top}" x2="{x:.1f}" y2="{base}" stroke="{ink(0.06)}" stroke-width="1"></line>')
    for t in MON_TICKS:
        y = round(Y(t)) + 0.5
        s.append(f'<line x1="{x0}" y1="{y}" x2="{x1}" y2="{y}" stroke="{ink(0.2) if t == 0 else ink(0.1)}" stroke-width="1"></line>'
                 f'<text x="{x1 + 8}" y="{y + 3.5}" font-size="11" fill="{ink(0.45)}" style="font-variant-numeric: tabular-nums;">{axis_rate(t)}</text>')
    for samples, color, key in ((AGG_WRITE, P.write, "write"), (AGG_READ, P.read, "read")):
        pts = [(X(i, len(samples)), Y(v)) for i, v in enumerate(samples)]
        path = mono_path(pts)
        # Write is dashed, as the app draws it, so the lines differ without colour.
        dash = ' stroke-dasharray="5 3"' if key == "write" else ""
        s.append(f'<path d="{path} L{pts[-1][0]:.1f},{base} L{pts[0][0]:.1f},{base} Z" fill="url(#mon-{key})"></path>'
                 f'<path d="{path}" fill="none" stroke="{color}" stroke-width="2" stroke-linejoin="round"{dash}></path>')
    if hover is not None:
        x = X(hover, len(AGG_READ))
        s.append(f'<line x1="{x:.1f}" y1="{top}" x2="{x:.1f}" y2="{base}" stroke="{ink(0.4)}" stroke-width="1"></line>')
        for samples, color in ((AGG_READ, P.read), (AGG_WRITE, P.write)):
            s.append(f'<circle cx="{x:.1f}" cy="{Y(samples[hover]):.1f}" r="4" fill="{color}"></circle>')
    for k, label in enumerate(labels):
        x = x0 + (x1 - x0) * k / (len(labels) - 1)
        anchor = "start" if k == 0 else "end" if k == len(labels) - 1 else "middle"
        s.append(f'<text x="{x:.1f}" y="{base + 17}" text-anchor="{anchor}" font-size="11" fill="{ink(0.45)}">{label}</text>')
    s.append("</svg>")
    return "".join(s)

# The pointer's readout, on the side of the rule with more room: the
# sample's age, then both rates at it in the gauges' two decimals.
def hover_readout(index):
    secs = round(60 - index * 60 / (len(AGG_READ) - 1))
    row = lambda color, label, value: (
        f'<div style="display: contents;"><div style="width: 8px; height: 8px; border-radius: 4px; background: {color}; align-self: center;"></div>'
        f'<div style="color: {ink(0.55)};">{label}</div><div style="color: {ink(0.9)};">{value}</div></div>')
    return (f'<div style="padding: 8px 10px; border-radius: 8px; background: {P.sheet}; box-shadow: 0 0 0 1px {P.sheet_edge}, 0 2px 6px {P.sheet_shadow}; '
            f'display: flex; flex-direction: column; gap: 4px;">'
            f'<div style="font-size: 11px; color: {ink(0.55)};">{secs} s ago</div>'
            f'<div style="display: grid; grid-template-columns: auto auto auto; gap: 3px 6px; font-size: 12px; font-variant-numeric: tabular-nums;">'
            f'{row(P.read, "Read", perf_rate(AGG_READ[index]))}{row(P.write, "Write", perf_rate(AGG_WRITE[index]))}</div></div>')

# RotorFSMonitoringDial: three quarters of a ring on the chart's own scale,
# the rate inside it, the direction and the scale beside it.
DIAL = 84

def dial(value, color, label, icon):
    r, c = DIAL / 2 - 3.5, DIAL / 2
    def arc(f):
        a0, a1 = math.radians(135), math.radians(135 + 270 * f)
        return (f"M{c + r * math.cos(a0):.2f},{c + r * math.sin(a0):.2f} "
                f"A{r},{r} 0 {1 if 270 * f > 180 else 0} 1 {c + r * math.cos(a1):.2f},{c + r * math.sin(a1):.2f}")
    num, unit = perf_rate(value).split(" ")
    return (f'<div style="display: flex; align-items: center; gap: 12px;">'
            f'<div style="position: relative; width: {DIAL}px; height: {DIAL}px; flex-shrink: 0;">'
            f'<svg width="{DIAL}" height="{DIAL}" viewBox="0 0 {DIAL} {DIAL}">'
            f'<path d="{arc(1)}" fill="none" stroke="{ink(0.12)}" stroke-width="7" stroke-linecap="round"></path>'
            f'<path d="{arc(max(value / SCALE, 0.004))}" fill="none" stroke="{color}" stroke-width="7" stroke-linecap="round"></path></svg>'
            f'<div style="position: absolute; inset: 0; display: flex; flex-direction: column; align-items: center; justify-content: center;">'
            f'<div style="font-size: 15px; line-height: 19px; font-weight: 500; font-variant-numeric: tabular-nums; color: {ink(0.92)};">{num}</div>'
            f'<div style="font-size: 10px; line-height: 13px; color: {ink(0.55)};">{unit}</div></div></div>'
            f'<div style="display: flex; flex-direction: column; gap: 2px;">'
            f'<div style="display: flex; align-items: center; gap: 4px; font-size: 13px;"><span style="display: flex; color: {color};">{ico(icon, 12, "currentColor", w=2)}</span>{label}</div>'
            f'{secondary("of " + axis_rate(SCALE))}</div></div>')

def range_tb(minutes=1):
    # The Time Range menu, the one control that is Monitoring's alone, in
    # the toolbar before Share Folder…: what it chooses is the range the
    # chart, the totals and the rows below are drawn over. Its label is a
    # clock and the range, as Share Folder… is its plus and its title, and
    # a menu's chevron follows it.
    return (f'<div aria-label="Time Range" style="display: flex; align-items: center; gap: 6px; height: 36px; padding: 0 14px 0 16px; border-radius: 18px; '
            f'background: {P.toolbar}; border: 1px solid {P.toolbar_edge}; box-shadow: 0 1px 3px {P.toolbar_shadow}; '
            f'font-size: 13px; font-weight: 500; color: {ink(0.9)}; white-space: nowrap;">'
            f'<span style="display: flex; color: {ink(0.85)};">{ico(I_CLOCK, 16, "currentColor", w=1.6)}</span>'
            f'<span>{range_label(minutes)}</span>'
            f'<span style="display: flex; color: {ink(0.6)};">{ico(I_CHEVRON_DOWN, 10, "currentColor", w=1.8)}</span></div>')

def activity_card(minutes=1, hover=None):
    # The link aggregate: the whole, with the parts in the card under it.
    #
    # The title is RotorFSActivityTitle's — "<n> Macs" while more than one
    # is online — and the transport is transportShortTitle,
    # which reads "Thunderbolt + Network" for a link carrying both. The link
    # sits under the title, and the chart has no caption row over it.
    head = (f'<div style="display: flex; flex-direction: column; gap: 3px;"><div style="font-size: 13px; font-weight: 600;">Activity</div>'
            f'<div style="display: flex; align-items: center; gap: 6px;">{dot()}{status("3 Macs · Thunderbolt + Network")}</div></div>')
    # Two dials beside the chart, on the chart's own scale, so a dial and
    # the newest sample of its line are one reading. The band is 212 pt —
    # two dials, or the plot and its time labels — and the chart takes the
    # card's height, and the sessions card waits below the window's edge
    # for the page to scroll to it.
    dials = (f'<div style="display: flex; flex-direction: column; justify-content: space-between; width: 168px; flex-shrink: 0; padding-bottom: 20px;">'
             f'{dial(AGG_READ[-1], P.read, "Read", I_ARROW_DOWN)}{dial(AGG_WRITE[-1], P.write, "Write", I_ARROW_UP)}</div>')
    chart_w = PAGE_W - 36 - 168 - 41
    chart = monitoring_chart(chart_w, minutes, hover)
    if hover is not None:
        x = (chart_w - MON_Y_GUTTER) * hover / (len(AGG_READ) - 1)
        chart = (f'<div style="position: relative;">{chart}'
                 f'<div style="position: absolute; right: {chart_w - x + 8:.0f}px; top: 6px;">{hover_readout(hover)}</div></div>')
    band = (f'<div style="display: flex; gap: 20px; height: 212px;">{dials}'
            f'<div style="border-left: 1px solid {ink(0.08)}; padding-left: 20px;">{chart}</div></div>')
    # The range summary, then what the totals count, 4 pt apart.
    summary = [f'<div style="display: flex; justify-content: space-between;">'
               f'{secondary("Read " + perf_bytes(perf_window_bytes(AGG_READ) * minutes) + " · Written " + perf_bytes(perf_window_bytes(AGG_WRITE) * minutes) + " in " + range_phrase(minutes))}'
               f'{secondary("Peak " + perf_rate(AGG_PEAK))}</div>']
    if minutes > 1:
        summary.append(secondary("Chart shows sampled peaks."))
    summary.append(secondary("Totals count complete intervals. Gaps mean missing history."))
    foot = f'<div style="display: flex; flex-direction: column; gap: 4px;">{"".join(summary)}</div>'
    return card(head + band + foot, width=PAGE_W)

def by_mac_card(minutes=1):
    # The parts, a card of their own under the whole, closing on the
    # sentence that ties them to the total above.
    return card(caption("BY MAC") + by_mac_rows(minutes) +
                caption("SHARED BY TWO OR MORE MACS") + shared_rows() +
                secondary("Traffic that no single Mac owns counts only in the total above."), width=PAGE_W)

def by_mac_row(glyph, name, route, read, write, last=False, minutes=1):
    # One Mac's own minute: its sparkline against its own peak, its current
    # rates, and what it moved in the window, one total to a line. The three
    # trailing columns are fixed so the numbers line up down the card, the
    # rates in the same boxes the Network rows use.
    border = "" if last else f"border-bottom: 1px solid {ink(0.08)};"
    moved = (secondary("Read " + perf_bytes(perf_window_bytes(read) * minutes)) +
             secondary("Written " + perf_bytes(perf_window_bytes(write) * minutes)))
    return (f'<div style="display: flex; align-items: center; gap: 12px; padding: 9px 0; {border}">{glyph_box(glyph)}'
            f'<div style="display: flex; flex-direction: column; gap: 1px; min-width: 0; flex-grow: 1;">'
            f'<div style="font-size: 13px; line-height: 16px; color: {ink(0.85)};">{name}</div>{secondary(route)}</div>'
            f'<div style="display: flex; align-items: center; gap: 16px; flex-shrink: 0;">{sparkline(read, write)}'
            f'{net_rates(compact_rate(read[-1]), compact_rate(write[-1]))}'
            f'<div style="width: 190px; text-align: right; display: flex; flex-direction: column; gap: 2px;">{moved}</div></div></div>')

# The rows print compactRate, the form the link and the menu bar print a rate
# in, while the dials above them print rate, with its two decimals. Both are
# RotorFSPerformanceUnits and each belongs to the surface it is drawn from;
# they never print the same number here, since the dials carry the aggregate
# and the rows the Macs it is made of.
def by_mac_rows(minutes=1):
    return ('<div style="display: flex; flex-direction: column;">' +
            by_mac_row(D_MACBOOK, "mac-laptop", "Thunderbolt", READ_SAMPLES, WRITE_SAMPLES, minutes=minutes) +
            by_mac_row(D_MINI, "Lab Mac mini", "Thunderbolt", LAB_READ, LAB_WRITE, minutes=minutes) +
            by_mac_row(D_MINI, "Sound Booth", "Ethernet", BOOTH_READ, BOOTH_WRITE, last=True, minutes=minutes) +
            '</div>')

# The remainder: the folders of this Mac's that two or more Macs have open
# at once, under their own caption so the BY MAC rows stay Macs. It is one
# row for all of them, not a row each: the model keeps one rate for every
# counter no Mac owns, unattributedRate, and not one per share, so a row
# per folder would have to invent a split. The row names each such folder
# and prints that one rate. Its tile is the folder tile a SHARING row
# wears, since these are this Mac's shares and not a Mac; the sparkline and
# the bytes columns are left empty rather than derived, since the model
# keeps neither for the remainder. The caption and its row are drawn only
# while such a share is serving. The subtitle counts the Macs rather than
# naming them: the words column beside three fixed trailing columns has
# about 150 pt, two names and an "and" want 200, and the sessions table
# under the card names them.
def shared_row(names, macs, read, write, last=False):
    name = ", ".join(names)
    border = "" if last else f"border-bottom: 1px solid {ink(0.08)};"
    tile_box = (f'<div style="width: 32px; height: 32px; display: flex; align-items: center; justify-content: center; flex-shrink: 0;">'
                f'{tile(I_FOLDER, *P.folder_tile, 26)}</div>')
    return (f'<div style="display: flex; align-items: center; gap: 12px; padding: 9px 0; {border}">{tile_box}'
            f'<div style="display: flex; flex-direction: column; gap: 1px; min-width: 0; flex-grow: 1;">'
            f'<div style="font-size: 13px; line-height: 16px; color: {ink(0.85)};">{name}</div>{secondary(macs, "white-space: nowrap;")}</div>'
            f'<div style="display: flex; align-items: center; gap: 16px; flex-shrink: 0;"><div style="width: 180px;"></div>'
            f'{net_rates(compact_rate(read[-1]), compact_rate(write[-1]))}'
            f'<div style="width: 190px;"></div></div></div>')

def shared_rows():
    return ('<div style="display: flex; flex-direction: column;">' +
            shared_row(["notes"], "Serving 2 Macs", NOTES_READ, NOTES_WRITE, last=True) +
            '</div>')

# What a session carries is what RotorFSServiceRuntimeSession carries: the
# folder it serves, the Mac, the access and the transport. The column says
# Folder and not Share, which is the word every other surface uses for the
# same thing. There is no start time and no per-session byte count, so the
# table has four columns and not six.
SESSION_COLS = "200px 200px 160px 1fr"

def session_row(cells, head=False, last=False):
    border = "" if last else f"border-bottom: 1px solid {ink(0.08)};"
    if head:
        body = "".join(secondary(c) for c in cells)
    else:
        body = "".join(f'<div style="font-size: 13px; line-height: 16px; color: {ink(0.85)};">{c}</div>' for c in cells)
    return (f'<div style="display: grid; grid-template-columns: {SESSION_COLS}; align-items: center; gap: 16px; padding: 9px 0; {border}">'
            f'{body}</div>')

def sessions_card():
    # RotorFSTransport.title spells the protocol out here: Thunderbolt RDMA,
    # Authenticated TCP.
    table = (session_row(("Folder", "Mac", "Access", "Transport"), head=True) +
             session_row(("notes", "mac-laptop", "Read &amp; write", "Thunderbolt RDMA")) +
             session_row(("Project-Data", "mac-laptop", "Read only", "Thunderbolt RDMA")) +
             session_row(("notes", "Sound Booth", "Read &amp; write", "Authenticated TCP"), last=True))
    return card(caption("SESSIONS") + f'<div style="display: flex; flex-direction: column;">{table}</div>' +
                secondary("The Macs using this Mac’s shared folders right now."), width=PAGE_W)

# ---------- the four artboards ----------
# Section 14 left the light palette in force, so each of these says which
# palette it is drawn with.
def sidebar_map():
    # MultiMacLive's own content, called again rather than copied: both Macs
    # trusted and moving bytes, a segment per card.
    return split_window(
        "Map",
        map_content(this_mac_card(),
                    link_column([(link_live(label="Thunderbolt · 2 links"), other_mac_card()),
                                 (link_live(LAB_READ, LAB_WRITE, "1.21 GB/s", "64 MB/s"), lab_mac_card())]),
                    None,
                    "Plug a Mac in with Thunderbolt and it appears here."))

use(DARK)
write("Sidebar.dc.html", sidebar_map(), SIDEBAR_W + 920, WINDOW_H)
# The footer is the Mac card's sentence — this view acts on no connection;
# the Map and Finder do.
write("Network.dc.html",
      split_window("Network", form_page(network_card(), "Eject a folder in Finder to disconnect it.")),
      SIDEBAR_W + 920, WINDOW_H)
# Monitoring's toolbar carries its Time Range before Share Folder…; the
# sidebar and the View menu reach the page itself.
def monitoring_window(minutes=1, hover=None):
    return split_window(
        "Monitoring",
        page_body(activity_card(minutes, hover) + by_mac_card(minutes) + sessions_card()),
        right=range_tb(minutes))
write("Monitoring.dc.html", monitoring_window(), SIDEBAR_W + 920, WINDOW_H)
# The pointer over the chart: the rule, both samples under it, and the
# readout on the side of the rule with more room.
write("MonitoringHover.dc.html", monitoring_window(hover=15), SIDEBAR_W + 920, WINDOW_H)
write("MonitoringHour.dc.html", monitoring_window(60), SIDEBAR_W + 920, WINDOW_H)
use(LIGHT)
write("MonitoringLight.dc.html", monitoring_window(), SIDEBAR_W + 920, WINDOW_H)
write("SidebarLight.dc.html", sidebar_map(), SIDEBAR_W + 920, WINDOW_H)

canvas = {
  "artboards": [
    {"file": "Main.dc.html", "x": 0, "y": 0, "w": 920, "h": WINDOW_H, "title": "Home · connected"},
    {"file": "FirstRun.dc.html", "x": 1040, "y": 0, "w": 920, "h": WINDOW_H, "title": "First run"},
    {"file": "Discovered.dc.html", "x": 2080, "y": 0, "w": 920, "h": WINDOW_H, "title": "A Mac appears on the cable"},
    {"file": "Pairing.dc.html", "x": 0, "y": 800, "w": 920, "h": WINDOW_H, "title": "Pairing · sheet on the window"},
    {"file": "ShareFolder.dc.html", "x": 1040, "y": 800, "w": 920, "h": WINDOW_H, "title": "Share a Folder · sheet on the window"},
    {"file": "MacDetails.dc.html", "x": 2080, "y": 800, "w": 920, "h": WINDOW_H, "title": "Mac details · popover from the card’s ⓘ"},
    {"file": "Popover.dc.html", "x": 1040, "y": 1600, "w": 440, "h": 560, "title": "Menu bar extra"},
    {"file": "Settings.dc.html", "x": 1600, "y": 1600, "w": 480, "h": SETTINGS_H, "title": "Settings"},
    {"file": "Icon.dc.html", "x": 2140, "y": 1600, "w": 320, "h": 320, "title": "App icon concept"},
    {"file": "States.dc.html", "x": 0, "y": 2400, "w": 1180, "h": STATES_H, "title": "Edge states"},
    {"file": "MultiMac.dc.html", "x": 1300, "y": 2400, "w": 920, "h": WINDOW_H, "title": "Home · two Mac cards, one segment each"},
    {"file": "MultiMacLive.dc.html", "x": 2340, "y": 2400, "w": 920, "h": WINDOW_H, "title": "Home · two Macs connected"},
    {"file": "MainLight.dc.html", "x": 3120, "y": 0, "w": 920, "h": WINDOW_H, "title": "Home · light appearance"},
    {"file": "PairingWaiting.dc.html", "x": 3120, "y": 800, "w": 920, "h": WINDOW_H, "title": "Pairing · waiting for the other Mac"},
    {"file": "TrustRequest.dc.html", "x": 4160, "y": 800, "w": 920, "h": WINDOW_H, "title": "Trust requested · sheet on the other Mac"},
    {"file": "Sidebar.dc.html", "x": 0, "y": 3200, "w": SIDEBAR_W + 920, "h": WINDOW_H, "title": "Map · with the sidebar"},
    {"file": "Network.dc.html", "x": 1240, "y": 3200, "w": SIDEBAR_W + 920, "h": WINDOW_H, "title": "Network"},
    {"file": "Monitoring.dc.html", "x": 2480, "y": 3200, "w": SIDEBAR_W + 920, "h": WINDOW_H, "title": "Monitoring"},
    {"file": "MonitoringHour.dc.html", "x": 2480, "y": 4100, "w": SIDEBAR_W + 920, "h": WINDOW_H, "title": "Monitoring · 60 minutes"},
    {"file": "MonitoringLight.dc.html", "x": 3720, "y": 4100, "w": SIDEBAR_W + 920, "h": WINDOW_H, "title": "Monitoring · light"},
    {"file": "MonitoringHover.dc.html", "x": 4960, "y": 4100, "w": SIDEBAR_W + 920, "h": WINDOW_H, "title": "Monitoring · pointer over the chart"},
    {"file": "SidebarLight.dc.html", "x": 3720, "y": 3200, "w": SIDEBAR_W + 920, "h": WINDOW_H, "title": "Map · with the sidebar, light"},
  ],
  "annotations": [
    {"id": "note-home", "x": 0, "y": -170, "w": 480, "text": "Home. The Map, drawn here without the sidebar beside it. This Mac on the left, every other Mac on the right — trusted, or just found on the cable — with the Thunderbolt link between them carrying the live rate. A Mac's card lists every folder it shares; Connect opens one in Finder, Show in Finder finds it again, ejecting in Finder disconnects it. There is no separate Connections page: a Mac's folders are the connections."},
    {"id": "note-first", "x": 1040, "y": -170, "w": 480, "text": "First run. No wizard. The setup checklist lives in This Mac's card and ticks itself off as macOS approvals land; identity is created without asking. The right side waits for a cable."},
    {"id": "note-disc", "x": 2080, "y": -170, "w": 480, "text": "Discovery. A Mac on the cable appears as a dashed card with its pairing code large under a PAIRING CODE caption and Connect… centred below; only a pending or offline card fades. The code is the loudest thing on the card because both Macs show it the moment the cable is in, whichever of them opens the sheet. The link is drawn dashed until trust exists. One sentence says what Connect means; the sheet says the rest."},
    {"id": "note-pair", "x": 0, "y": 700, "w": 560, "text": "Pairing is a sheet on the window, opened by Connect… on a discovered Mac, and on a pending card whose prepared trust nobody is waiting on. The two Macs and the cable, then a six-character code derived from both fingerprints; mac-laptop shows the same code. Fingerprints stay one click away and in Mac details afterwards."},
    {"id": "note-waiting", "x": 3120, "y": 700, "w": 560, "text": "Trust is pressed and the sheet waits. The Agent's call runs past the physical proof and stops for the person at mac-laptop, so the line under the code says who is being waited for and keeps the comparison in front of both people. Trust stays on the sheet, disabled, and Cancel stays live and cancels the call. A Don't Trust over there ends this sheet with “mac-laptop did not trust this Mac.” and a Retry; five minutes with no answer ends it with “mac-laptop did not confirm in time.”"},
    {"id": "note-request", "x": 4160, "y": 700, "w": 560, "text": "The decision sheet, on the Mac being asked. Trust is a confirmation: nothing is trusted on either Mac until this one answers, so the card behind the sheet is pending and reads Wants to trust this Mac. The same code, derived from the two fingerprints alone, is on both screens at once, which is what the two people compare; Trust completes the pair, Don't Trust aborts it on both Macs and leaves nothing behind, and Not Now (Escape) puts it off without answering. None of the three is the default: the sheet can come up while the reader types in another app, and a stray Return must not trust a Mac. It appears on the Map, which a request with no window open asks for once per epoch per launch; a request nobody has answered waits on the badge and the menu bar's request line until it is answered or its five minutes run out."},
    {"id": "note-share", "x": 1040, "y": 700, "w": 560, "text": "Share a Folder is a sheet on the window. Two fields only: the folder and its access. The share takes the folder's own name (a second folder with the same name gets a numeral). Choose… summons the Agent's folder dialog."},
    {"id": "note-details", "x": 2080, "y": 700, "w": 560, "text": "Mac details is a popover anchored to the ⓘ on the Mac's card: pairing code with copy, folders open, both fingerprints with copy, Copy Trust ID, Remove Trust…."},
    {"id": "note-popover", "x": 1040, "y": 1500, "w": 440, "text": "Menu bar extra. The other Mac and its live rate lead; folders and shares follow; Open RotorFS… brings up the map. Footer commands in full contrast."},
    {"id": "note-settings", "x": 1600, "y": 1500, "w": 480, "text": "Settings (⌘,): Open at login, Show in menu bar, Show notifications, Reconnect folders automatically, Upgrade connections automatically, and Advanced: Use multiple Thunderbolt links, Use extra processor cores for shared folders, Use an extra processor core for small reads, Recheck missing items from other Macs and Watch for items other Macs remove (not drawn here). Everything else the app needs it asks for in place."},
    {"id": "note-icon", "x": 2140, "y": 1510, "w": 320, "text": "App icon: a glass porthole whose rim is the rotor's three arcs, with the Thunderbolt bolt inside. The arcs and the bolt, without the glass, become the menu bar template symbol."},
    {"id": "note-states", "x": 0, "y": 2300, "w": 560, "text": "Edge states on the same card: an offline Mac fades and keeps its folders listed, and keeps their Connect — the press tries the cable first, then the network, which is what the footer says; a folder whose connection dropped with its volume still in Finder carries one orange line and a Reconnect, which resumes that same volume rather than opening a second one; a Connect refused because Finder integration is not enabled carries the checklist's own Open System Settings… under its line; a pending approval is a banner inside This Mac's card, never a table value."},
    {"id": "note-multimac", "x": 1300, "y": 2300, "w": 560, "text": "Once the right column holds more than one card the link is one segment per card, aligned to the card it belongs to, each with its own node, dashed or solid by that card's state, its own second line, and its own rate where the card has one. The additional Macs hang off the first cable: a drop leaves it 24 pt from This Mac and turns into each further segment with a 12 pt elbow, so no cable starts in the background. Here mac-laptop is moving bytes and the Lab Mac mini is found on the cable, not yet trusted. A Mac that is not on the cable reads Not connected, the words its own card uses. One card keeps the single link, and Monitoring keeps the aggregate whatever the link draws."},
    {"id": "note-light", "x": 3120, "y": -170, "w": 480, "text": "The light appearance, the same Home. The Map follows Appearance: a folder tile wears Finder's folder colour (Appearance › Folder color; Automatic gives the accent), and the drive tiles, the cable and its node take the theme colour — the system blue under Multicolor, grey under Graphite. Read and write keep their blue and purple, which name data rather than taste. The cards are #F9F9F9 on the white page, the system's .background.secondary on .background, so a card reads a step darker than the ground here, where in dark it reads a step lighter."},
    {"id": "note-multimac-live", "x": 2340, "y": 2300, "w": 560, "text": "Both Macs trusted and moving bytes: each segment carries its own node, its own rates and its own sparkline under its own cable, attributed to that Mac and scaled to that Mac's own peak, so the Map says whose traffic moves. The Mac column is a scroller, and a segment aligned to its card scrolls with it rather than standing still beside it. mac-laptop is on two Thunderbolt links, so its label reads Thunderbolt · 2 links; the cable is drawn once."},
    {"id": "note-sidebar", "x": 0, "y": 3100, "w": 560, "text": "A 200 pt sidebar selects one of three views and the Map keeps its 920 pt beside it, unchanged — This Mac, a segment per card, the other Macs, the footer sentence, and Share Folder… in the toolbar. The pane is MultiMacLive's own content, drawn by the same call, so collapsing the sidebar leaves the window that board already draws. The selected row names the window, so the app's name moves to the menu bar. The sidebar toggle sits at the sidebar's trailing edge."},
    {"id": "note-network", "x": 1240, "y": 3100, "w": 560, "text": "Network lists the trusted Macs by the link this Mac reaches them over, best link first, each group under the link's own name and a Mac nothing reaches last. A route is chosen when a folder opens and stays until a faster link takes over: with Upgrade connections automatically on, the Agent upgrades the folder's connection to that link a few seconds after it comes up; with it off, as drawn here, the reader clicks Use Faster Link. That is why the Sound Booth sits under Ethernet with the cable in: its row carries the line a folder row carries in the Map — Thunderbolt is available — and, since two of its folders run over the network, tells the reader to click Use Faster Link on each folder, where a row with one such folder names it. A row carries the Mac, how many of its folders are open, when it was trusted, its current rates, and an info button that opens the Mac details popover. Nothing here connects or disconnects: the footer says where that is done. This board and Monitoring draw four trusted Macs where the Map board draws the two its own fixture has; the Map drawn from this one would carry a card for each, Edit Bay faded."},
    {"id": "note-monitoring", "x": 2480, "y": 3100, "w": 560, "text": "Monitoring is the link's activity, reached from the sidebar and with ⌘3; its toolbar carries the Time Range menu before Share Folder…. The first card is the link aggregate: two dials, Read and Write, beside a chart drawn to the same scale, so a dial and the newest sample of its line are one reading; the chart writes that scale on its trailing axis in round ticks, and the pointer over it reads out both rates at the nearest sample, on the side of the rule with more room. The Time Range menu offers 1 minute (default), 5, 10 and 30 minutes, and 1 hour; history, axes, totals and peak follow it, while speeds and sessions stay live. The Agent retains at most an hour in memory even while the app is closed. Long charts show sampled peaks in bounded bins, with gaps preserved and totals computed before reduction. The Map stays at one minute. BY MAC shows the selected range per Mac, each sparkline against that Mac's own peak. The aggregate is the link's and the rows are what each Mac owns; what no Mac owns — a folder serving two or more Macs, and the bytes a checkpoint closes — is in the link's numbers alone, so the page promises no sum and draws the current part of that remainder as one row under SHARED BY TWO OR MORE MACS while a share is serving two or more Macs. The dials keep rate's two decimals and the rows the three significant digits the link prints, which is how the app writes each. Write is drawn dashed, so the two lines differ without their colours. SESSIONS is what this Mac's folders are serving: the folder, the Mac, the access and the transport, which is everything a session carries — no start time, no per-session bytes. It is a system table, so rows select, columns sort and resize, and Command-C copies. The chart takes the height rather than stopping short to keep the sessions card in view: the three cards want more than the window's 640 pt, so the page scrolls to SESSIONS."},
    {"id": "note-sidebar-light", "x": 3720, "y": 3100, "w": 560, "text": "The same window in the light appearance. The sidebar is the darker grey and the content the lighter, as Finder and Screen Sharing draw a sidebar; the hairline between them is the separator step both appearances share."},
  ],
  "launch": {"view": "canvas"}
}
json.dump(canvas, open("canvas.json", "w"), indent=2)
print("generated", len(canvas["artboards"]), "artboards")
