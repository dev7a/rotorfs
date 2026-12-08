"""Writes the design canvas: every artboard's .dc.html and canvas.json.

The boards are built from shared pieces, so every board draws a card, a row
or the cable the same way. Run render.sh afterwards to refresh renders/."""
import json
import math
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
SANS = "-apple-system, 'SF Pro Text', system-ui, sans-serif"
ROUND = "'SF Pro Rounded', ui-rounded, -apple-system, system-ui, sans-serif"

DARK = dict(
    win="#1e1e1f", ink="rgba(255,255,255,0.92)", sec="rgba(255,255,255,0.6)",
    card="#2a2a2c", card_edge="inset 0 0 0 0.5px rgba(255,255,255,0.11)",
    dash="rgba(255,255,255,0.26)", rule="rgba(255,255,255,0.08)",
    ctl="rgba(255,255,255,0.13)", bar="rgba(255,255,255,0.09)",
    bar_edge="inset 0 0 0 0.5px rgba(255,255,255,0.12)",
    seg_sel="background: rgba(255,255,255,0.18)", seg_off="rgba(255,255,255,0.72)",
    read="#4de3ff", write="#a995ff", read_rgb="77,227,255", write_rgb="169,149,255",
    hi_read="214,249,255", hi_write="232,226,255", wash="rgba(77,227,255,0.14)",
    axis="rgba(255,255,255,0.14)", grid="rgba(255,255,255,0.07)",
    node="linear-gradient(135deg, #4de3ff, #6fa8ff 50%, #9b84ff)", bolt="#0f1633",
    glow="111,168,255", blue="#0a84ff", on_blue="#ffffff", green="#30d158",
    orange="#ff9f0a", knob="#ffffff", studio_a="#c4c5ca", studio_b="#e1e2e5",
    port="#66676b", bezel="#3a3a3d", screen="#3f8cff", base="#c4c5ca",
    sheet="#2c2c2e", sheet_edge="0 0 0 0.5px rgba(255,255,255,0.14), 0 24px 60px rgba(0,0,0,0.55)",
    scrim="rgba(0,0,0,0.38)", plate="rgba(255,255,255,0.06)",
    cable=("#4de3ff", "#6fa8ff", "#9b84ff"), cable_hi="235,246,255", spine="#4f71a5",
)
LIGHT = dict(
    DARK,
    win="#ffffff", ink="rgba(0,0,0,0.88)", sec="rgba(0,0,0,0.58)",
    card="#f5f5f7", card_edge="inset 0 0 0 0.5px rgba(0,0,0,0.09), 0 1px 2px rgba(0,0,0,0.04)",
    dash="rgba(0,0,0,0.28)", rule="rgba(0,0,0,0.08)",
    ctl="rgba(0,0,0,0.07)", bar="rgba(0,0,0,0.05)",
    bar_edge="inset 0 0 0 0.5px rgba(0,0,0,0.08)",
    seg_sel="background: #ffffff; box-shadow: 0 0.5px 2.5px rgba(0,0,0,0.22)", seg_off="rgba(0,0,0,0.62)",
    read="#0a93b8", write="#6b52e0", read_rgb="10,147,184", write_rgb="107,82,224",
    hi_read="255,255,255", hi_write="255,255,255", wash="rgba(10,147,184,0.12)",
    axis="rgba(0,0,0,0.16)", grid="rgba(0,0,0,0.07)",
    node="linear-gradient(135deg, #0c9cc0, #5b8df0 50%, #7a64e8)", bolt="#ffffff",
    glow="91,141,240", blue="#007aff", green="#28b84e",
    studio_a="#a6a7ae", studio_b="#c6c7cd", port="#55565b", bezel="#2f2f33",
    base="#b4b5bb", sheet="#ffffff",
    sheet_edge="0 0 0 0.5px rgba(0,0,0,0.12), 0 24px 60px rgba(0,0,0,0.22)",
    scrim="rgba(0,0,0,0.16)", plate="rgba(0,0,0,0.04)",
    cable=("#0c9cc0", "#5b8df0", "#7a64e8"), cable_hi="255,255,255", spine="#6c8fd8",
)


def page(name, title, w, h, inner, extra_css=""):
    """One artboard file. `name` prefixes its keyframes, so two boards on one
    canvas never share an animation."""
    css = (
        "body{margin:0}\n"
        f"@keyframes {name}Out{{from{{background-position:0 0,0 0}}to{{background-position:56px 0,0 0}}}}\n"
        f"@keyframes {name}In{{from{{background-position:56px 0,0 0}}to{{background-position:0 0,0 0}}}}\n"
        f"@keyframes {name}Breath{{0%,100%{{box-shadow:0 0 0 5px rgba(VAR_GLOW,0.16),0 0 16px rgba(VAR_GLOW,0.35)}}"
        f"50%{{box-shadow:0 0 0 8px rgba(VAR_GLOW,0.22),0 0 26px rgba(VAR_GLOW,0.55)}}}}\n"
        "@media (prefers-reduced-motion: reduce){[data-motion]{animation:none !important}}\n"
        + extra_css)
    html = f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>{title}</title>
<script src="./support.js"></script>
</head>
<body>
<x-dc>
<helmet>
<style>
{css}</style>
</helmet>
{inner}
</x-dc>
<script type="text/x-dc" data-dc-script data-props='{{"$preview":{{"width":{w},"height":{h}}}}}'>
class Component extends DCLogic {{
renderVals() {{
return {{}};
}}
}}
</script>
</body>
</html>
"""
    return html


class Kit:
    def __init__(self, palette, name):
        self.p = palette
        self.name = name

    # ----- window chrome -----
    def window(self, w, h, body):
        p = self.p
        return (f'<div style="position: relative; width: {w}px; height: {h}px; box-sizing: border-box; display: flex; flex-direction: column; '
                f'background: {p["win"]}; color: {p["ink"]}; font-family: {SANS}; font-size: 13px; line-height: 16px; border-radius: 12px; overflow: hidden">\n'
                f'{body}\n</div>')

    def traffic(self):
        return ('<div style="display: flex; gap: 8px" aria-hidden="true">'
                '<span style="width: 12px; height: 12px; border-radius: 6px; background: #ff5f57"></span>'
                '<span style="width: 12px; height: 12px; border-radius: 6px; background: #febc2e"></span>'
                '<span style="width: 12px; height: 12px; border-radius: 6px; background: #28c840"></span></div>')

    def segmented(self, selected):
        p = self.p
        out = []
        for label in ("Map", "Monitoring"):
            on = label == selected
            style = (f'{p["seg_sel"]}; color: {p["ink"]}' if on
                     else f'background: transparent; color: {p["seg_off"]}')
            out.append(f'<button type="button" aria-pressed="{"true" if on else "false"}" style="width: 98px; height: 26px; padding: 0; border: none; '
                       f'border-radius: 13px; {style}; font: 500 13px {SANS}">{label}</button>')
        return (f'<div style="display: flex; gap: 2px; height: 30px; box-sizing: border-box; padding: 2px; border-radius: 15px; '
                f'background: {p["bar"]}; box-shadow: {p["bar_edge"]}; pointer-events: auto">{"".join(out)}</div>')

    def bar_button(self, label, icon=None, chevron=False, icon_only=False):
        p = self.p
        plus = ('<svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" aria-hidden="true">'
                '<path d="M8 3v10M3 8h10"></path></svg>')
        clock = ('<svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" aria-hidden="true">'
                 '<circle cx="8" cy="8" r="6.2"></circle><path d="M8 4.6V8l2.3 1.4"></path></svg>')
        glyph = {"plus": plus, "clock": clock, None: ""}[icon]
        chev = ('<svg width="9" height="9" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
                '<path d="M3.5 6 8 10.5 12.5 6"></path></svg>') if chevron else ""
        if icon_only:
            return (f'<button type="button" aria-label="{label}" style="display: flex; align-items: center; justify-content: center; width: 30px; height: 30px; padding: 0; border: none; '
                    f'border-radius: 15px; background: {p["bar"]}; box-shadow: {p["bar_edge"]}; color: {p["ink"]}">{glyph}</button>')
        return (f'<button type="button" style="display: flex; align-items: center; gap: 6px; height: 30px; padding: 0 13px 0 10px; border: none; border-radius: 15px; '
                f'background: {p["bar"]}; box-shadow: {p["bar_edge"]}; color: {p["ink"]}; font: 500 13px {SANS}; white-space: nowrap">{glyph}{label}{chev}</button>')

    def toolbar(self, selected, trailing=None, narrow=False):
        right = trailing if trailing is not None else self.bar_button("Share Folder…", "plus")
        title = ""
        return (f'<div style="position: relative; height: 52px; flex-shrink: 0; display: flex; align-items: center; justify-content: space-between; padding: 0 12px 0 14px">'
                f'<div style="display: flex; align-items: center; gap: 14px">{self.traffic()}{title}</div>'
                f'<div style="position: absolute; left: 0; right: 0; top: 11px; display: flex; justify-content: center; pointer-events: none">{self.segmented(selected)}</div>'
                f'<div style="display: flex; gap: 8px">{right}</div></div>')

    # ----- devices -----
    def studio(self, size=40, dim=False):
        p = self.p
        op = ' opacity="0.55"' if dim else ""
        return (f'<svg width="{size}" height="{size}" viewBox="0 0 40 40" aria-hidden="true"{op}><rect x="4" y="13" width="32" height="15" rx="4.5" fill="{p["studio_a"]}"></rect>'
                f'<rect x="4" y="13" width="32" height="6" rx="3" fill="{p["studio_b"]}"></rect><circle cx="9.5" cy="23.6" r="1" fill="{p["port"]}"></circle>'
                f'<circle cx="13" cy="23.6" r="1" fill="{p["port"]}"></circle><rect x="17" y="22.9" width="8" height="1.4" rx="0.7" fill="{p["port"]}"></rect></svg>')

    def macbook(self, size=40):
        p = self.p
        return (f'<svg width="{size}" height="{size}" viewBox="0 0 40 40" aria-hidden="true"><rect x="7" y="9" width="26" height="17.5" rx="2.4" fill="{p["bezel"]}"></rect>'
                f'<rect x="8.4" y="10.4" width="23.2" height="14.6" rx="1.1" fill="{p["screen"]}"></rect><rect x="3" y="26.6" width="34" height="2.8" rx="1.4" fill="{p["base"]}"></rect>'
                f'<rect x="16" y="26.6" width="8" height="1.1" rx="0.55" fill="{p["port"]}" opacity="0.55"></rect></svg>')

    # ----- small pieces -----
    def shield(self):
        p = self.p
        return (f'<svg width="18" height="18" viewBox="0 0 16 16" role="img" aria-label="Paired"><path d="M8 1.3 2.6 3.3v4.2c0 3.3 2.2 6 5.4 7.2 3.2-1.2 5.4-3.9 5.4-7.2V3.3z" fill="{p["green"]}"></path>'
                '<path d="M5.5 8.1 7.3 9.9l3.3-3.7" fill="none" stroke="#ffffff" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"></path></svg>')

    def info(self, who):
        p = self.p
        return (f'<button type="button" aria-label="Details for {who}" style="width: 22px; height: 22px; padding: 0; border: none; background: transparent; color: {p["sec"]}; display: flex; align-items: center; justify-content: center">'
                '<svg width="17" height="17" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.2" aria-hidden="true"><circle cx="8" cy="8" r="6.4"></circle>'
                '<path d="M8 7.2v4" stroke-linecap="round" stroke-width="1.4"></path><circle cx="8" cy="4.9" r="0.75" fill="currentColor" stroke="none"></circle></svg></button>')

    def more(self, what):
        p = self.p
        return (f'<button type="button" aria-label="Actions for {what}" style="width: 20px; height: 24px; flex-shrink: 0; padding: 0; border: none; background: transparent; color: {p["sec"]}; display: flex; align-items: center; justify-content: center">'
                '<svg width="15" height="15" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.2" aria-hidden="true"><circle cx="8" cy="8" r="6.4"></circle>'
                '<circle cx="5.2" cy="8" r="0.6" fill="currentColor"></circle><circle cx="8" cy="8" r="0.6" fill="currentColor"></circle><circle cx="10.8" cy="8" r="0.6" fill="currentColor"></circle></svg></button>')

    def switch(self, label, on=True):
        p = self.p
        bg = p["blue"] if on else p["ctl"]
        side = "right" if on else "left"
        return (f'<button type="button" role="switch" aria-checked="{"true" if on else "false"}" aria-label="{label}" style="width: 28px; height: 16px; margin-top: 4px; padding: 0; border: none; border-radius: 8px; '
                f'background: {bg}; position: relative; flex-shrink: 0"><span style="position: absolute; {side}: 1.5px; top: 1.5px; width: 13px; height: 13px; border-radius: 7px; background: {p["knob"]}; '
                'box-shadow: 0 0.5px 1.5px rgba(0,0,0,0.35)"></span></button>')

    def push(self, label, prominent=False, large=False, grow=False):
        p = self.p
        h, r, f = (30, 8, 13) if large else (22, 7, 12)
        bg, fg = (p["blue"], p["on_blue"]) if prominent else (p["ctl"], p["ink"])
        weight = "500 " if prominent else ""
        width = " flex-grow: 1;" if grow else ""
        return (f'<button type="button" style="height: {h}px; margin-top: {0 if large else 1}px; padding: 0 {14 if large else 9}px;{width} border: none; border-radius: {r}px; background: {bg}; color: {fg}; '
                f'font: {weight}{f}px {SANS}; white-space: nowrap">{label}</button>')

    def tile(self, kind):
        folder = '<path d="M1.5 4.2c0-.8.6-1.4 1.4-1.4h3.2l1.4 1.5h5.6c.8 0 1.4.6 1.4 1.4v6.1c0 .8-.6 1.4-1.4 1.4H2.9c-.8 0-1.4-.6-1.4-1.4z"></path>'
        drive = '<path d="M3.4 3.6h9.2l1.9 5.3v2.4c0 .7-.6 1.3-1.3 1.3H2.8c-.7 0-1.3-.6-1.3-1.3V8.9zM3 9.4v1.7h10V9.4zm8.3.5a.6.6 0 1 1 0 1.2.6.6 0 0 1 0-1.2z" fill-rule="evenodd"></path>'
        return ('<span style="width: 24px; height: 24px; flex-shrink: 0; border-radius: 6px; background: linear-gradient(180deg, #3d9aff, #0a6fe0); display: flex; align-items: center; justify-content: center" aria-hidden="true">'
                f'<svg width="13" height="13" viewBox="0 0 16 16" fill="#ffffff">{folder if kind == "folder" else drive}</svg></span>')

    def row(self, kind, name, lines, controls):
        p = self.p
        extra = "".join(f'<div style="font-size: 12px; color: {p["sec"]}">{line}</div>' for line in lines)
        return (f'<div style="display: flex; align-items: flex-start; gap: 10px; padding: 9px 0">{self.tile(kind)}'
                f'<div style="flex-grow: 1; min-width: 0; display: flex; flex-direction: column; gap: 1px"><div>{name}</div>{extra}</div>{controls}</div>')

    def rule(self):
        return f'<div style="height: 1px; margin-left: 34px; background: {self.p["rule"]}"></div>'

    def rows(self, items):
        return '<div style="display: flex; flex-direction: column; margin-top: 4px">' + self.rule().join(items) + '</div>'

    def section(self, text):
        return f'<div style="margin-top: 18px; font-size: 12px; font-weight: 600; color: {self.p["sec"]}">{text}</div>'

    def head(self, device, name, sub, trailing):
        p = self.p
        return (f'<div style="display: flex; align-items: center; gap: 12px">{device}'
                f'<div style="flex-grow: 1; min-width: 0; display: flex; flex-direction: column; gap: 2px"><div style="font-size: 15px; line-height: 20px; font-weight: 600">{name}</div>'
                f'<div style="font-size: 12px; color: {p["sec"]}">{sub}</div></div>'
                f'<div style="display: flex; align-items: center; gap: 8px; align-self: flex-start; padding-top: 1px">{trailing}</div></div>')

    def ready(self, text="Ready", color=None):
        p = self.p
        return (f'<div style="display: flex; align-items: center; gap: 6px; font-size: 12px; padding-top: 2px">'
                f'<span style="width: 7px; height: 7px; border-radius: 4px; background: {color or p["green"]}" aria-hidden="true"></span>{text}</div>')

    def card(self, inner, w=300, dashed=False, ring=False):
        p = self.p
        edge = (f'box-shadow: none; outline: 1px dashed {p["dash"]}; outline-offset: -1px' if dashed else f'box-shadow: {p["card_edge"]}')
        if ring:
            edge = f'box-shadow: 0 0 0 1.5px rgba({p["glow"]},0.7), 0 0 30px rgba({p["glow"]},0.35)'
        return (f'<div style="width: {w}px; box-sizing: border-box; padding: 18px 18px 14px 18px; border-radius: 20px; background: {p["card"]}; {edge}">{inner}</div>')

    def eject_hint(self):
        p = self.p
        return (f'<div style="display: flex; align-items: center; gap: 6px; margin-top: 8px; font-size: 12px; color: {p["sec"]}">'
                '<svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M8 2.6 13.4 9H2.6z"></path><rect x="2.6" y="10.8" width="10.8" height="2.2" rx="0.8"></rect></svg>'
                'Eject a folder in Finder to disconnect it.</div>')

    # ----- the link -----
    def cable(self, half, toward="out", speed="1.8s", width=None, inset=0, still=False):
        """One half of a Mac's cable: a single line in the icon's colours,
        cyan at This Mac and violet at the other, with a highlight
        travelling the way most of the data is going. A link made of two
        Thunderbolt cables is still one line; its label counts them."""
        p = self.p
        a, b, c = p["cable"]
        colours = f"{a}, {b}" if half == "left" else f"{b}, {c}"
        size = f"width: {width}px; flex-shrink: 0" if width is not None else "flex-grow: 1"
        anim = f'{self.name}{"Out" if toward == "out" else "In"}'
        if still:
            return f'<div style="{size}; margin-left: {inset}px; height: 4px; border-radius: 2px; background: linear-gradient(90deg, {colours})"></div>'
        return (f'<div data-motion="flow" style="{size}; margin-left: {inset}px; height: 4px; border-radius: 2px; '
                f'background-image: linear-gradient(90deg, rgba({p["cable_hi"]},0) 0%, rgba({p["cable_hi"]},0.9) 50%, rgba({p["cable_hi"]},0) 100%), linear-gradient(90deg, {colours}); '
                f'background-size: 56px 4px, 100% 4px; background-repeat: repeat-x, no-repeat; animation: {anim} {speed} linear infinite"></div>')

    def quiet_line(self, dashed=True):
        p = self.p
        style = (f'background-image: repeating-linear-gradient(90deg, {p["dash"]} 0, {p["dash"]} 5px, transparent 5px, transparent 10px)'
                 if dashed else f'background: {p["dash"]}')
        return f'<div style="flex-grow: 1; height: 2px; border-radius: 1px; {style}"></div>'

    def node(self, live=True, label="Thunderbolt link, moving data", size=44, glyph="bolt", breathing=True):
        p = self.p
        mark = {
            "bolt": '<path d="M9.4 1.2 3.6 9h3.6l-.8 5.8L12.4 7H8.7z"></path>',
            # Ethernet: three ports hanging off one line.
            "ethernet": '<path d="M7.2 1.8h1.6v3.4h4v3.2h1.4v5h-4.4v-5h1.4V6.8H4.8v1.6h1.4v5H1.8v-5h1.4V5.2h4z"></path>',
        }[glyph]
        g = round(size * 0.41)
        if live:
            motion = f'animation: {self.name}Breath 2.4s ease-in-out infinite' if breathing else f'box-shadow: 0 0 0 5px rgba({p["glow"]},0.14)'
            return (f'<div {"data-motion=" + chr(34) + "breath" + chr(34) if breathing else ""} style="width: {size}px; height: {size}px; flex-shrink: 0; border-radius: {size // 2}px; background: {p["node"]}; display: flex; align-items: center; justify-content: center; '
                    f'{motion}" role="img" aria-label="{label}"><svg width="{g}" height="{g}" viewBox="0 0 16 16" fill="{p["bolt"]}" aria-hidden="true">{mark}</svg></div>')
        return (f'<div style="width: {size}px; height: {size}px; flex-shrink: 0; box-sizing: border-box; border-radius: {size // 2}px; border: 1.5px dashed {p["dash"]}; display: flex; align-items: center; justify-content: center; color: {p["sec"]}" '
                f'role="img" aria-label="{label}"><svg width="{g}" height="{g}" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">{mark}</svg></div>')

    def arrow(self, series, size=11):
        p = self.p
        d = "M8 2.5v11M3.5 9 8 13.5 12.5 9" if series == "read" else "M8 13.5v-11M3.5 7 8 2.5 12.5 7"
        return (f'<svg width="{size}" height="{size}" viewBox="0 0 16 16" fill="none" stroke="{p[series]}" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="{d}"></path></svg>')

    def figure(self, series, value, unit, size=26):
        p = self.p
        word = "Read" if series == "read" else "Write"
        return ('<div style="display: flex; flex-direction: column; align-items: center; gap: 3px">'
                f'<div style="display: flex; align-items: baseline; gap: 4px"><span style="font: 600 {size}px/{size + 6}px {ROUND}; font-variant-numeric: tabular-nums">{value}</span>'
                f'<span style="font-size: 12px; color: {p["sec"]}">{unit}</span></div>'
                f'<div style="display: flex; align-items: center; gap: 4px; font-size: 12px; color: {p["sec"]}">{self.arrow(series)}{word}</div></div>')

    READ = [17, 15, 16, 14, 16, 15, 14, 16, 15, 14, 16, 15, 15]
    WRITE = [44, 43, 45, 43, 44, 42, 44, 43, 44, 43, 44, 43, 43]

    def spark(self, w=208, h=66, read=None, write=None):
        p = self.p
        read, write = read or self.READ, write or self.WRITE
        k = (h - 4) / 62.0
        xs = [round((w - 4) * i / (len(read) - 1), 1) for i in range(len(read))]

        def line(ys):
            return " ".join(f'{"M" if i == 0 else "L"}{x} {round(y * k, 1)}' for i, (x, y) in enumerate(zip(xs, ys)))
        base = h - 4
        return (f'<svg width="{w}" height="{h}" viewBox="0 0 {w} {h}" role="img" aria-label="Read and write rates over the last 60 seconds">'
                f'<path d="{line(read)} L{xs[-1]} {base} L0 {base} Z" fill="{p["wash"]}"></path>'
                f'<path d="M0 {base} H{w}" stroke="{p["axis"]}" stroke-width="1"></path>'
                f'<path d="{line(read)}" fill="none" stroke="{p["read"]}" stroke-width="2" stroke-linejoin="round" stroke-linecap="round"></path>'
                f'<path d="{line(write)}" fill="none" stroke="{p["write"]}" stroke-width="2" stroke-dasharray="4 3.5" stroke-linejoin="round"></path>'
                f'<circle cx="{xs[-1]}" cy="{round(read[-1] * k, 1)}" r="3" fill="{p["read"]}"></circle>'
                f'<circle cx="{xs[-1]}" cy="{round(write[-1] * k, 1)}" r="3" fill="{p["write"]}"></circle></svg>')

    def link_live(self, title="Thunderbolt · 2 links", read=("17.2", "GB/s"), write=("6.75", "GB/s")):
        p = self.p
        return ('<div style="width: 240px; display: flex; flex-direction: column; align-items: center; padding-top: 16px">'
                f'<div style="width: 240px; height: 44px; display: flex; align-items: center">{self.cable("left")}{self.node()}{self.cable("right")}</div>'
                f'<div style="margin-top: 10px; font-weight: 600">{title}</div>'
                f'<div style="margin-top: 14px; display: flex; gap: 22px">{self.figure("read", *read)}{self.figure("write", *write)}</div>'
                f'<div style="margin-top: 14px; display: flex">{self.spark()}</div>'
                f'<div style="margin-top: 6px; font-size: 11px; color: {p["sec"]}">Last 60 seconds</div></div>')

    def link_idle(self, title, sub):
        p = self.p
        return ('<div style="width: 240px; display: flex; flex-direction: column; align-items: center; padding-top: 16px">'
                f'<div style="width: 240px; height: 44px; display: flex; align-items: center">{self.cable("left", still=True)}{self.node(label=title + ", idle", breathing=False)}{self.cable("right", still=True)}</div>'
                f'<div style="margin-top: 10px; font-weight: 600">{title}</div>'
                f'<div style="margin-top: 4px; font-size: 12px; color: {p["sec"]}">{sub}</div></div>')

    def link_quiet(self, title, sub):
        p = self.p
        return ('<div style="width: 240px; display: flex; flex-direction: column; align-items: center; padding-top: 16px">'
                f'<div style="width: 240px; height: 44px; display: flex; align-items: center">{self.quiet_line()}{self.node(False, "Thunderbolt cable, not paired yet")}{self.quiet_line()}</div>'
                f'<div style="margin-top: 10px; font-weight: 600; color: {p["sec"]}">{title}</div>'
                f'<div style="margin-top: 4px; font-size: 12px; color: {p["sec"]}">{sub}</div></div>')

    # ----- more than one Mac -----
    def rates(self, read, write, size=17):
        """Both rates on one line, for a segment that shares the column with others."""
        p = self.p

        def one(series, pair):
            return (f'<span style="display: flex; align-items: baseline; gap: 4px">{self.arrow(series, 10)}'
                    f'<span style="font: 600 {size}px/{size + 2}px {ROUND}; font-variant-numeric: tabular-nums">{pair[0]}</span>'
                    f'<span style="font-size: 12px; color: {p["sec"]}">{pair[1]}</span></span>')
        return f'<div style="display: flex; gap: 14px; align-items: baseline">{one("read", read)}{one("write", write)}</div>'

    def elbow(self, x, reach, gap):
        """The spine turning into one Mac's cable."""
        p = self.p
        return (f'<div style="position: absolute; left: {x}px; top: -{gap}px; width: {reach}px; height: {40 + gap}px; box-sizing: border-box; border-left: 4px solid {p["spine"]}; '
                f'border-bottom: 4px solid {p["spine"]}; border-bottom-left-radius: 12px"></div>')

    def trunk(self, x, top, bottom):
        return f'<div style="position: absolute; left: {x}px; top: {top}px; bottom: {bottom}px; width: 4px; background: {self.p["spine"]}"></div>'

    def segment(self, title, read, write, first, last, glyph="bolt", gap=16):
        """One Mac's share of the link column: its cable, the link's name and
        its two rates. Further Macs hang off the first cable by a spine."""
        drop = 20  # how far from This Mac the spine leaves the first cable
        inset = 0 if first else drop + 18
        spine = ""
        if first and not last:
            spine = self.trunk(drop, 36, 0)
        if not first:
            spine = self.elbow(drop, 18, gap) + ("" if last else self.trunk(drop, -gap, 0))
        return (f'<div style="position: relative; align-self: stretch; width: 240px; display: flex; flex-direction: column; align-items: center; padding-top: 16px">{spine}'
                f'<div style="width: 240px; height: 44px; display: flex; align-items: center">{self.cable("left", width=98 - inset, inset=inset)}'
                f'{self.node(glyph=glyph, label=title + ", moving data")}{self.cable("right")}</div>'
                f'<div style="margin-top: 8px; font-weight: 600">{title}</div><div style="margin-top: 6px">{self.rates(read, write)}</div></div>')

    def client(self, device, name, sub, body="", w=300):
        return self.card(self.head(device, name, sub, self.shield() + self.info(name)) + body, w)

    def quiet(self, text):
        return f'<div style="margin-top: 12px; font-size: 12px; color: {self.p["sec"]}">{text}</div>'

    # ----- the two cards of the everyday Map -----
    def this_mac(self, w=300, in_use=True, notes=None):
        first, second = notes or ("MacBook Pro is using it.", "MacBook Pro is using it.")
        rows = self.rows([
            self.row("folder", "Downloads", ["Read &amp; write"] + ([first] if in_use else []), self.more("Downloads") + self.switch("Share Downloads")),
            self.row("folder", "Models", ["Read only"] + ([second] if in_use else []), self.more("Models") + self.switch("Share Models")),
        ])
        return self.card(self.head(self.studio(), "Mac Studio", "This Mac", self.ready()) + self.section("Shared from this Mac") + rows, w)

    def other_mac(self, w=300):
        rows = self.rows([
            self.row("drive", "Downloads", ["Read &amp; write"], self.more("Downloads on MacBook Pro") + self.push("Show in Finder")),
            self.row("drive", "Scratch", ["Read only"], self.more("Scratch on MacBook Pro") + self.push("Connect")),
        ])
        return self.card(self.head(self.macbook(), "MacBook Pro", "Paired since Nov 8", self.shield() + self.info("MacBook Pro"))
                         + self.section("Folders on MacBook Pro") + rows + self.eject_hint(), w)

    def map_body(self, left, link, right):
        return ('<div style="flex-grow: 1; display: flex; align-items: center; justify-content: center; padding-bottom: 14px">'
                f'<div style="display: flex; align-items: flex-start">{left}{link}{right}</div></div>')


def write(name, title, w, h, kit, inner, extra_css=""):
    text = page(kit.name, title, w, h, inner, extra_css).replace("VAR_GLOW", kit.p["glow"])
    with open(os.path.join(HERE, name), "w") as handle:
        handle.write(text)
    print("wrote", name, w, h)


# ---------- Map, dark and light ----------
for file, pal, key in (("Main.dc.html", DARK, "rfsMain"), ("MapLight.dc.html", LIGHT, "rfsLight")):
    k = Kit(pal, key)
    write(file, "RotorFS Map", 900, 520, k,
          k.window(900, 520, k.toolbar("Map") + k.map_body(k.this_mac(), k.link_live(), k.other_mac())))

# ---------- Map with three Macs ----------
THREE = [
    ("macbook", "MacBook Pro", "Paired since Nov 8", "Thunderbolt · 2 links", ("17.2", "GB/s"), ("6.75", "GB/s"), "bolt"),
    ("studio", "render-mini", "Paired since Oct 30", "Thunderbolt", ("4.10", "GB/s"), ("0", "B/s"), "bolt"),
    ("macbook", "edit-air", "Paired since Sep 14", "Ethernet", ("112", "MB/s"), ("9.40", "MB/s"), "ethernet"),
]
NOTES = ("MacBook Pro is using it.", "3 Macs are using it.")


def three_bodies(k):
    """What each of the three cards holds under its header."""
    scratch = k.rows([k.row("drive", "Scratch", ["Read only"], k.more("Scratch on MacBook Pro") + k.push("Connect"))])
    out = []
    for kind, name, sub, title, rd, wr, glyph in THREE:
        body = ""
        if name == "MacBook Pro":
            body += k.section("Folders on MacBook Pro") + scratch
        else:
            body += k.quiet(f"{name} shares no folders yet.")
        out.append(body)
    return out


k = Kit(DARK, "rfsThree")
rows = []
for i, ((kind, name, sub, title, rd, wr, glyph), body) in enumerate(zip(THREE, three_bodies(k))):
    device = k.macbook() if kind == "macbook" else k.studio()
    rows.append(f'<div style="display: flex; align-items: flex-start">{k.segment(title, rd, wr, i == 0, i == len(THREE) - 1, glyph)}{k.client(device, name, sub, body)}</div>')
three_body = ('<div style="flex-grow: 1; display: flex; align-items: center; justify-content: center; padding-bottom: 14px">'
              f'<div style="display: flex; align-items: flex-start">{k.this_mac(notes=NOTES)}'
              f'<div style="display: flex; flex-direction: column; gap: 16px">{"".join(rows)}</div></div></div>')
write("MapThree.dc.html", "RotorFS Map with three Macs", 900, 580, k, k.window(900, 580, k.toolbar("Map") + three_body))

# ---------- Monitoring ----------
k = Kit(DARK, "rfsMon")
p = k.p
BOARD_H = 730
CW, CH = 566, 250
READ_BIG = [38, 30, 33, 29, 32, 30, 28, 31, 29, 30, 28, 31, 29, 30, 27, 30, 28, 29, 30, 28, 29]
WRITE_BIG = [128, 126, 130, 125, 128, 124, 129, 126, 127, 125, 128, 126, 124, 127, 126, 122, 125, 124, 126, 123, 124]
fit = lambda ys: [round(y * CH / 190.0, 1) for y in ys]
READ_BIG, WRITE_BIG = fit(READ_BIG), fit(WRITE_BIG)
xs = [round(CW * i / (len(READ_BIG) - 1), 1) for i in range(len(READ_BIG))]
path = lambda ys: " ".join(f'{"M" if i == 0 else "L"}{x} {y}' for i, (x, y) in enumerate(zip(xs, ys)))
ticks = [round(CH * i / 4.0, 1) for i in range(5)]
grid = "".join(f'<path d="M0 {y} H{CW}" stroke="{p["grid"]}" stroke-width="1"></path>' for y in ticks[:-1])
chart = (f'<svg width="{CW}" height="{CH + 1}" viewBox="0 0 {CW} {CH + 1}" role="img" aria-label="Read and write rates over the last minute, read near 17 and write near 7 gigabytes per second">'
         f'<defs><linearGradient id="rfsMonWash" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{p["read"]}" stop-opacity="0.26"></stop><stop offset="1" stop-color="{p["read"]}" stop-opacity="0.02"></stop></linearGradient></defs>'
         f'{grid}<path d="{path(READ_BIG)} L{CW} {CH} L0 {CH} Z" fill="url(#rfsMonWash)"></path>'
         f'<path d="M0 {CH} H{CW}" stroke="{p["axis"]}" stroke-width="1"></path>'
         f'<path d="{path(READ_BIG)}" fill="none" stroke="{p["read"]}" stroke-width="2" stroke-linejoin="round" stroke-linecap="round"></path>'
         f'<path d="{path(WRITE_BIG)}" fill="none" stroke="{p["write"]}" stroke-width="2" stroke-dasharray="5 4" stroke-linejoin="round"></path>'
         f'<circle cx="{CW - 1}" cy="{READ_BIG[-1]}" r="3.5" fill="{p["read"]}"></circle><circle cx="{CW - 1}" cy="{WRITE_BIG[-1]}" r="3.5" fill="{p["write"]}"></circle></svg>')
ylabels = "".join(f'<div style="position: absolute; left: 0; top: {y - 7}px; white-space: nowrap">{t}</div>' for y, t in zip(ticks, ("20 GB/s", "15", "10", "5", "0")))
xlabels = "".join(f'<span>{t}</span>' for t in ("60 s ago", "45 s", "30 s", "15 s", "now"))


def gauge(series, value, unit, share, peak):
    """One of the page's two gauges: a three-quarter ring that fills
    towards the range's own peak for that series, with the rate inside it.
    Each has a reference of its own, so a write far below the read is
    still a readable arc."""
    size, stroke = 104, 9
    r, c = (size - stroke) / 2.0, size / 2.0

    def point(turn):
        angle = math.radians(135 + 270 * turn)
        return round(c + r * math.cos(angle), 2), round(c + r * math.sin(angle), 2)
    x0, y0 = point(0)
    x1, y1 = point(1)
    xv, yv = point(share)
    word = "Read" if series == "read" else "Write"
    ring = (f'<svg width="{size}" height="{size}" viewBox="0 0 {size} {size}" role="img" aria-label="{word} {value} {unit}, {round(share * 100)} percent of the peak in this range">'
            f'<path d="M{x0} {y0} A{r} {r} 0 1 1 {x1} {y1}" fill="none" stroke="{p["ctl"]}" stroke-width="{stroke}" stroke-linecap="round"></path>'
            f'<path d="M{x0} {y0} A{r} {r} 0 {1 if share * 270 > 180 else 0} 1 {xv} {yv}" fill="none" stroke="{p[series]}" stroke-width="{stroke}" stroke-linecap="round"></path></svg>')
    inside = (f'<div style="position: absolute; left: 0; right: 0; top: 30px; display: flex; flex-direction: column; align-items: center">'
              f'<span style="font: 600 22px/26px {ROUND}; font-variant-numeric: tabular-nums">{value}</span>'
              f'<span style="font-size: 11px; line-height: 14px; color: {p["sec"]}">{unit}</span></div>')
    return ('<div style="display: flex; flex-direction: column; align-items: center; gap: 2px">'
            f'<div style="position: relative; width: {size}px; height: {size}px">{ring}{inside}</div>'
            f'<div style="display: flex; align-items: center; gap: 5px; font-size: 13px; margin-top: -8px">{k.arrow(series, 12)}{word}</div>'
            f'<div style="font-size: 11px; color: {p["sec"]}">{peak}</div></div>')


gauges = (f'<div style="width: 150px; flex-shrink: 0; display: flex; flex-direction: column; align-items: center; justify-content: space-between; height: {CH + 22}px">'
          f'{gauge("read", "17.3", "GB/s", 0.955, "of 18.1 GB/s peak")}{gauge("write", "6.71", "GB/s", 0.93, "of 7.21 GB/s peak")}</div>')
plot = (f'<div style="display: flex; gap: 10px"><div style="display: flex; flex-direction: column; gap: 6px">{chart}'
        f'<div style="display: flex; justify-content: space-between; font-size: 11px; color: {p["sec"]}">{xlabels}</div></div>'
        f'<div style="position: relative; width: 52px; height: {CH}px; font-size: 11px; color: {p["sec"]}">{ylabels}</div></div>')
activity = (f'<div style="box-sizing: border-box; padding: 20px 18px 14px 18px; border-radius: 20px; background: {p["card"]}; box-shadow: {p["card_edge"]}">'
            f'<div style="display: flex; gap: 18px; align-items: flex-start">{gauges}'
            f'<div style="width: 1px; align-self: stretch; background: {p["rule"]}"></div>{plot}</div>'
            f'<div style="margin-top: 12px; font-size: 12px; color: {p["sec"]}">1.02 TB read and 393 GB written in the last minute.</div></div>')
cell = lambda text, w, color=None: f'<div style="width: {w}px; flex-shrink: 0; color: {color or p["ink"]}">{text}</div>'
rate = lambda series, text: f'<span style="display: flex; align-items: center; gap: 4px; font-variant-numeric: tabular-nums">{k.arrow(series)}{text}</span>'
by_mac = (f'<div style="box-sizing: border-box; padding: 6px 18px; border-radius: 20px; background: {p["card"]}; box-shadow: {p["card_edge"]}">'
          f'<div style="display: flex; align-items: center; gap: 12px; padding: 8px 0">{k.macbook(32)}'
          f'<div style="width: 190px; display: flex; flex-direction: column; gap: 1px"><div>MacBook Pro</div><div style="font-size: 12px; color: {p["sec"]}">Thunderbolt · 2 links</div></div>'
          f'{k.spark(170, 34)}<div style="flex-grow: 1; display: flex; gap: 22px; justify-content: center">{rate("read", "17.3 GB/s")}{rate("write", "6.71 GB/s")}</div>'
          f'<div style="display: flex; flex-direction: column; align-items: flex-end; gap: 1px; font-size: 12px; color: {p["sec"]}; font-variant-numeric: tabular-nums"><div>1.02 TB read</div><div>393 GB written</div></div></div></div>')
session = lambda folder, access: (f'<div style="display: flex; align-items: center; gap: 10px; padding: 9px 0">{k.tile("folder")}{cell(folder, 250)}{cell("MacBook Pro", 220)}'
                                  f'{cell(access, 150, p["sec"])}<div style="flex-grow: 1; text-align: right; color: {p["sec"]}">Thunderbolt</div></div>')
sorted_up = ('<svg width="8" height="8" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
             '<path d="M3.5 10.5 8 6l4.5 4.5"></path></svg>')
heading = lambda text, w: f'<div style="width: {w}px; flex-shrink: 0">{text}</div>'
headings = (f'<div style="display: flex; align-items: center; gap: 10px; padding: 9px 0 7px 0; font-size: 11px; font-weight: 600; color: {p["sec"]}"><div style="width: 24px; flex-shrink: 0"></div>'
            f'<div style="width: 250px; flex-shrink: 0; display: flex; align-items: center; gap: 5px">Folder{sorted_up}</div>{heading("Mac", 220)}{heading("Access", 150)}'
            '<div style="flex-grow: 1; text-align: right">Link</div></div>'
            f'<div style="height: 1px; background: {p["rule"]}"></div>')
sessions = (f'<div style="box-sizing: border-box; padding: 2px 18px 4px 18px; border-radius: 20px; background: {p["card"]}; box-shadow: {p["card_edge"]}">'
            f'{headings}{session("Downloads", "Read &amp; write")}{k.rule()}{session("Models", "Read only")}</div>')
label = lambda text: f'<div style="font-size: 12px; font-weight: 600; color: {p["sec"]}; padding: 0 2px">{text}</div>'
mon_body = ('<div style="flex-grow: 1; display: flex; flex-direction: column; gap: 12px; padding: 10px 30px 0 30px">'
            f'{activity}<div style="height: 4px"></div>{label("By Mac")}{by_mac}<div style="height: 4px"></div>{label("Using this Mac’s folders now")}{sessions}</div>')
mon_tools = k.bar_button("1 minute", "clock", chevron=True) + k.bar_button("Share Folder…", "plus")
write("Monitoring.dc.html", "RotorFS Monitoring", 900, BOARD_H, k, k.window(900, BOARD_H, k.toolbar("Monitoring", mon_tools) + mon_body))

# ---------- A new Mac on the cable ----------
k = Kit(DARK, "rfsNew")
p = k.p
code = (f'<div style="margin-top: 14px; padding: 12px 0 14px 0; border-radius: 12px; background: {p["plate"]}; display: flex; flex-direction: column; align-items: center; gap: 6px">'
        f'<div style="font-size: 12px; color: {p["sec"]}">Check that both Macs show this code.</div>'
        f'<div style="font: 600 32px/36px {ROUND}; letter-spacing: 3px" aria-label="Pairing code W Z D, D C 8">WZD<span style="color: {p["sec"]}; padding: 0 6px" aria-hidden="true">·</span>DC8</div></div>')
new_card = k.card(
    k.head(k.macbook(), "MacBook Pro", "On the cable · Not paired yet", "")
    + f'<div style="margin-top: 16px">Pair once, and either Mac can open the folders the other shares.</div>'
    + code + f'<div style="display: flex; margin-top: 14px">{k.push("Pair…", prominent=True, large=True, grow=True)}</div>', dashed=True)
write("NewMac.dc.html", "A new Mac on the cable", 900, 520, k,
      k.window(900, 520, k.toolbar("Map") + k.map_body(k.this_mac(in_use=False), k.link_quiet("Thunderbolt", "Cable connected"), new_card)))

# ---------- Just paired ----------
k = Kit(DARK, "rfsPaired")
p = k.p
offer_head = (f'<div style="margin-top: 16px; display: flex; align-items: center; justify-content: space-between">'
              f'<div style="font-size: 12px; font-weight: 600; color: {p["sec"]}">Folders on MacBook Pro</div>{k.push("Connect All")}</div>')
paired_right = k.card(k.head(k.macbook(), "MacBook Pro", "Paired just now", k.shield() + k.info("MacBook Pro")) + offer_head
                      + k.rows([k.row("drive", "Projects", ["Read &amp; write"], k.more("Projects on MacBook Pro") + k.push("Connect")),
                                k.row("drive", "Renders", ["Read only"], k.more("Renders on MacBook Pro") + k.push("Connect"))]), ring=True)
write("Paired.dc.html", "Two Macs, just paired", 900, 520, k,
      k.window(900, 520, k.toolbar("Map") + k.map_body(k.this_mac(in_use=False), k.link_idle("Thunderbolt", "No folders open"), paired_right)))


# ---------- The app icon ----------
# The icon is artwork: its own colours in both appearances, on the board's
# own backdrop. It draws App/AppIcon.icon itself, the fill and then every
# layer from the back, so the two cannot drift apart: a glass porthole whose
# rim is the rotor's three arcs, with the floor and the bolt inside. Icon
# Composer's glass (specular edges, translucency and shadows) is drawn by
# macOS, not here.
ICON_DIR = os.path.join(HERE, "..", "..", "App", "AppIcon.icon")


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
    # and close every element the way the other boards do.
    body = re.sub(r'id="([^"]+)"', lambda m: f'id="{prefix}{m[1]}"', body)
    body = re.sub(r"url\(#([^)]+)\)", lambda m: f"url(#{prefix}{m[1]})", body)
    return re.sub(r"<([a-zA-Z]+)([^<>]*?)\s*/>", r"<\1\2></\1>", body)


with open(os.path.join(ICON_DIR, "icon.json")) as handle:
    icon_doc = json.load(handle)
icon_top, icon_bottom = (icon_color(c) for c in icon_doc["fill-specializations"][0]["value"]["linear-gradient"])
icon_art = "".join(icon_layer(layer["image-name"], f'icon-{layer["name"]}-')
                   for group in reversed(icon_doc["groups"]) for layer in reversed(group["layers"]))
ICON_BODY = "M56 8h144c26.5 0 48 21.5 48 48v144c0 26.5-21.5 48-48 48H56c-26.5 0-48-21.5-48-48V56C8 29.5 29.5 8 56 8z"
icon = (f'<div style="width: 320px; height: 320px; display: flex; align-items: center; justify-content: center; background: {DARK["win"]}">'
        '<svg width="256" height="256" viewBox="0 0 256 256" xmlns="http://www.w3.org/2000/svg">'
        f'<defs><linearGradient id="icon-fill" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{icon_top}"></stop><stop offset="1" stop-color="{icon_bottom}"></stop></linearGradient>'
        f'<clipPath id="icon-body"><path d="{ICON_BODY}"></path></clipPath></defs>'
        f'<path d="{ICON_BODY}" fill="url(#icon-fill)"></path>'
        f'<g clip-path="url(#icon-body)"><g transform="translate(8 8) scale(0.234375)">{icon_art}</g></g>'
        '</svg></div>')
write("Icon.dc.html", "RotorFS app icon", 320, 320, Kit(DARK, "rfsIcon"), icon)

# ---------- The canvas ----------
canvas = {
    "artboards": [
        {"file": "Main.dc.html", "x": 0, "y": 0, "w": 900, "h": 520, "title": "Map"},
        {"file": "MapLight.dc.html", "x": 980, "y": 0, "w": 900, "h": 520, "title": "Map, light"},
        {"file": "MapThree.dc.html", "x": 1960, "y": 0, "w": 900, "h": 580, "title": "Map, three Macs"},
        {"file": "Monitoring.dc.html", "x": 0, "y": 760, "w": 900, "h": BOARD_H, "title": "Monitoring"},
        {"file": "NewMac.dc.html", "x": 980, "y": 760, "w": 900, "h": 520, "title": "A new Mac on the cable"},
        {"file": "Paired.dc.html", "x": 1960, "y": 760, "w": 900, "h": 520, "title": "Just paired"},
        {"file": "Icon.dc.html", "x": 980, "y": 1560, "w": 320, "h": 320, "title": "App icon"},
    ],
    "annotations": [
        {"id": "note-map", "x": 0, "y": -190, "w": 480, "text": "The Map is the window: This Mac's card on the left, the link in the middle, the other Mac on the right, and Map and Monitoring in the toolbar's switcher. With one Mac the link is the centre of the window: its two rates are the largest type, the last 60 seconds are drawn under them, and the cable is one line in the app icon's colours whatever the number of Thunderbolt cables under it; the label counts them. A highlight travels along the cable the way most of the data is going. Two Macs pair; folders connect."},
        {"id": "note-light", "x": 980, "y": -190, "w": 480, "text": "The same Map in the light appearance. The cable, its node and the read and write series keep the app's own colours, in their light values; switches, selection and folder tiles follow the system accent, as Finder's do. Cards have a hairline edge; the row's menu is always visible; a shared folder says who is using it; a paired card shows no pairing code and its rows no /Volumes path."},
        {"id": "note-three", "x": 1960, "y": -190, "w": 480, "text": "A Mac that serves several others. Each Mac keeps its own cable, link name and rates beside its card, and the further Macs hang off the first cable by a spine, so the picture is a star from This Mac. With more than one Mac the rates are a size smaller and the history is Monitoring's to draw."},
        {"id": "note-monitoring", "x": 0, "y": 1530, "w": 480, "text": "Monitoring: two gauges, Read and Write, beside a wider chart. Each gauge fills towards the peak its own direction reached in the range shown and says so under it, so a write far below the read is still a readable arc; they wear the link's colours. One sentence under the chart gives the totals at three significant digits. Under it the range per Mac, and the sessions table, sortable, headed Using this Mac’s folders now. The time range is a toolbar menu and a View menu command."},
        {"id": "note-new", "x": 980, "y": 1300, "w": 480, "text": "A Mac found on the cable: a dashed card with one sentence, the pairing code on a plate with what to do with it, and Pair… the width of the card. The link is a grey dashed line until the two Macs pair."},
        {"id": "note-paired", "x": 1960, "y": 1300, "w": 480, "text": "Just paired. The sheet has closed: pairing ends on the Map. The cable draws solid, the card wears a ring for a few seconds and reads Paired just now, and Connect All sits beside Folders on MacBook Pro while two or more folders could be opened and none is."},
        {"id": "note-icon", "x": 1340, "y": 1560, "w": 320, "text": "The app icon: a glass porthole whose rim is the rotor's three arcs, with the Thunderbolt bolt inside, drawn from App/AppIcon.icon. The arcs and the bolt, without the glass, are the menu bar template symbol."},
    ],
    "launch": {"view": "canvas"},
}
with open(os.path.join(HERE, "canvas.json"), "w") as handle:
    json.dump(canvas, handle, indent=2)
    handle.write("\n")
print("generated", len(canvas["artboards"]), "artboards")
