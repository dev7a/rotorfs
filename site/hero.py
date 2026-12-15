"""The home page's hero: a drafting plan of the path that file data takes from one Mac to another.

On the left, a cut-away piece of the board in the Mac that shares a folder, with an M.2 NVMe drive; in
the middle, two Thunderbolt 5 cables with USB-C plugs; on the right, a piece of the board in the Mac that
opens the folder, with its memory. The boards and their parts are generic and fictitious, and the plugs
carry no logo. One path of light per cable runs from the drive's socket to the memory.

drawing() writes the markup and paints nothing: every element has a class, and styles.css paints and
animates those classes under .lab-art, so the page's dark and light themes, the README's copies and the
link preview all come from the same rules (build.py). Positions come from one table per layout, WIDE for
wider screens and TALL for phones, which is the same scene turned upright. Standard library only.
"""
import math

# What the drawing shows, for its accessible name, the page's caption and the README's alt text.
LABEL = ("Two Thunderbolt 5 cables run from NVMe storage in one Mac to memory in another. "
         "One cable reads at about 9 GB/s, two at about 17.5 GB/s.")

# Positions on the wide layout: the left board from L0 to its edge EL, the right board from its edge ER to
# R1, both from Y0 to Y1; the two cables at the heights in ys; the drive from sx0 to sx1; the memory from mem.
WIDE = {"L0": 20, "EL": 400, "ER": 800, "R1": 1180, "Y0": 92, "Y1": 468, "ys": (220, 340),
        "sx0": 64, "sx1": 316, "mem": 930}
# The tall layout draws the scene from this table turned a quarter turn, scaled by TALL_SCALE.
TALL = {"L0": 40, "EL": 400, "ER": 700, "R1": 1070, "Y0": 92, "Y1": 468, "ys": (220, 340),
        "sx0": 70, "sx1": 322, "mem": 800}
TALL_SCALE = .68
TALL_TOP = 78
WIDE_SIZE = (1200, 560)
TALL_SIZE = (390, round(TALL_TOP + (TALL["R1"] - TALL["L0"]) * TALL_SCALE + 78))

# Where the dive lands the screenshot of the app's window (site.js, SCREEN): its top-left, top-right and
# bottom-left corners on the right board of the wide layout, in the window's shape (1490 by 1013).
DIVE_FACE = [(836, 168.5), (1164, 168.5), (836, 391.5)]
# The part of the wide layout that the link preview shows (tools/og.html): the boards and both cables,
# above the end-on view of the plug.
OG_VIEWBOX = (0, 22, 1200, 404)


def n(v):
    s = f"{v:.1f}"
    return s[:-2] if s.endswith(".0") else s


def line(ps):
    return "M" + " L".join(f"{n(x)} {n(y)}" for x, y in ps)


def offset(ps, d):
    """A polyline moved sideways by d, with mitred corners."""
    segs = []
    for (x0, y0), (x1, y1) in zip(ps, ps[1:]):
        length = math.hypot(x1 - x0, y1 - y0)
        segs.append((-(y1 - y0) / length, (x1 - x0) / length))
    out = []
    for i, (x, y) in enumerate(ps):
        if i in (0, len(ps) - 1):
            (nx, ny), m = segs[0 if i == 0 else -1], 1
        else:
            (ax, ay), (bx, by) = segs[i - 1], segs[i]
            nx, ny = ax + bx, ay + by
            length = math.hypot(nx, ny)
            nx, ny = nx / length, ny / length
            m = 1 / (nx * ax + ny * ay)
        out.append((x + nx * d * m, y + ny * d * m))
    return out


def text_width(text, size):
    """About how wide a line of Geist Mono is at `size`, with its 1.2px letter spacing."""
    return len(text) * (size * .6 + 1.2)


def label(x, y, name, role, anchor="start"):
    a = f' text-anchor="{anchor}"' if anchor != "start" else ""
    return (f'<text class="name" x="{n(x)}" y="{n(y)}"{a}>{name}</text>'
            f'<text class="role" x="{n(x)}" y="{n(y + 18)}"{a}>{role}</text>')


def leader(ps):
    x, y = ps[0]
    return f'<path class="leader" d="{line(ps)}"/><circle class="dot" cx="{n(x)}" cy="{n(y)}" r="2.6"/>'


def pill(cx, cy, text):
    w = text_width(text, 11) + 26
    return (f'<rect class="pill" x="{n(cx - w / 2)}" y="{n(cy - 12.5)}" width="{n(w)}" height="25" rx="3"/>'
            f'<text class="pill-text" x="{n(cx)}" y="{n(cy + 4)}" text-anchor="middle">{text}</text>')


def pulse(d, delay):
    """Light moving along a cable: a core over four faint, wider strokes, which add up to a glow without a
    blur filter, which Safari would draw again on every frame."""
    glow = "".join(f'<path class="pulse-glow" stroke-width="{w}" stroke-opacity="{o}" pathLength="100" d="{d}"/>'
                   for w, o in ((14, .03), (10, .05), (7, .08), (4.5, .13)))
    return f'<g class="pulse" style="--pulse-delay: {n(delay)}s">{glow}<path class="pulse-core" pathLength="100" d="{d}"/></g>'


def lit(d):
    """A lit path: a core over three wider, fainter strokes."""
    glow = "".join(f'<path class="lit-glow" stroke-width="{w}" opacity="{o}" d="{d}"/>'
                   for w, o in ((10, .22), (6, .35), (3.4, .6)))
    return f'{glow}<path class="lit" d="{d}"/>'


def pair(ps, gap=2.6):
    """A differential pair of copper traces along a path."""
    return f'<path class="trace" d="{line(offset(ps, gap))} {line(offset(ps, -gap))}"/>'


def board(x0, x1, y0, y1, edge):
    """A cut piece of a circuit board: its real edge on one side ("r" or "l"), break lines where it's cut."""
    ex, cx = (x1, x0) if edge == "r" else (x0, x1)
    m, v = (x0 + x1) / 2, (y0 + y1) / 2
    cuts = (f"M{x0} {y0} H{n(m - 10)} l4 -7 l6 14 l4 -7 H{x1} M{x0} {y1} H{n(m - 10)} l4 -7 l6 14 l4 -7 H{x1} "
            f"M{cx} {y0} V{n(v - 10)} l-7 4 l14 6 l-7 4 V{y1}")
    return (f'<rect class="board" x="{x0}" y="{y0}" width="{x1 - x0}" height="{y1 - y0}"/>'
            f'<path class="break" d="{cuts}"/><path class="board-edge" d="M{ex} {y0} V{y1}"/>')


def chip(x, y, w, h, ids, text=None):
    out = (f'<rect class="edge" x="{n(x)}" y="{n(y)}" width="{n(w)}" height="{n(h)}" rx="2" fill="url(#{ids}-body)"/>'
           f'<circle class="via" cx="{n(x + 6)}" cy="{n(y + 6)}" r="1.6"/>')
    if text:
        out += f'<text class="mark" x="{n(x + w / 2)}" y="{n(y + h / 2 + 3)}" text-anchor="middle">{text}</text>'
    return out


def m2_drive(sx0, sx1, cy, ids, h=68):
    """An M.2 2280 NVMe drive seen from above: screw notch, flash, controller, keyed gold fingers in a socket."""
    y0, y1, r = cy - h / 2, cy + h / 2, 8
    outline = (f"M{n(sx0)} {n(y0)} H{n(sx1)} V{n(cy + 8)} H{n(sx1 - 9)} V{n(cy + 14)} H{n(sx1)} V{n(y1)} H{n(sx0)} "
               f"V{n(cy + r)} A{r} {r} 0 0 0 {n(sx0)} {n(cy - r)} Z")
    out = [f'<path class="edge" d="{outline}" fill="url(#{ids}-pane)"/>',
           f'<circle class="edge-soft" cx="{n(sx0)}" cy="{n(cy)}" r="6" fill="url(#{ids}-body)"/>'
           f'<path class="edge-faint" d="M{n(sx0 - 3)} {n(cy)} h6 M{n(sx0)} {n(cy - 3)} v6"/>',
           chip(sx0 + 26, cy - 24, 66, 48, ids, "NAND") + chip(sx0 + 100, cy - 24, 66, 48, ids, "NAND")
           + chip(sx0 + 176, cy - 21, 42, 42, ids)]
    fingers, yy = [], y0 + 6
    while yy < y1 - 4:
        if not cy + 6 < yy < cy + 16:
            fingers.append(f"M{n(sx1 - 24)} {n(yy)} H{n(sx1 - 4)}")
        yy += 3.2
    out.append(f'<path class="pins" d="{" ".join(fingers)}"/>')
    out.append(f'<rect class="edge" x="{n(sx1 - 9)}" y="{n(y0 - 8)}" width="26" height="{n(h + 16)}" rx="2" '
               f'fill="url(#{ids}-body)"/><path class="edge-faint" d="M{n(sx1 + 4)} {n(y0 - 2)} V{n(y1 + 2)}"/>')
    out.append(f'<text class="silk" x="{n(sx0 + 22)}" y="{n(y1 + 18)}">M.2 NVME</text>')
    return "".join(out)


def receptacle(edge, yc, s, ids):
    """A USB-C receptacle soldered at the board's edge, its mouth facing direction s (1 right, -1 left)."""
    a, b = edge - s * 26, edge + s * 5
    tab = min(edge - s * 22, edge - s * 12)
    inner = min(edge - s * 18, b)
    return (f'<rect class="edge-soft" x="{n(tab)}" y="{yc - 21}" width="10" height="5" rx="1"/>'
            f'<rect class="edge-soft" x="{n(tab)}" y="{yc + 16}" width="10" height="5" rx="1"/>'
            f'<rect class="edge" x="{n(min(a, b))}" y="{yc - 16}" width="31" height="32" rx="4" fill="url(#{ids}-body)"/>'
            f'<rect class="hidden-line" x="{n(inner)}" y="{yc - 10.5}" width="{n(abs(b - (edge - s * 18)))}" height="21" rx="2.5"/>')


def plug(at, yc, s, ids):
    """A USB-C plug whose metal shell enters a receptacle at `at`, its cable leaving in direction s.
    Returns the drawing and the x where the cable's jacket starts."""
    def box(a, b, half, rx, cls, fill=True):
        f = f' fill="url(#{ids}-body)"' if fill else ""
        return (f'<rect class="{cls}" x="{n(min(a, b))}" y="{n(yc - half)}" width="{n(abs(b - a))}" '
                f'height="{n(2 * half)}" rx="{rx}"{f}/>')
    r0, r1 = at + s * 74, at + s * 100
    out = [box(at, at + s * 9, 10.5, 2.5, "edge"), box(at + s * 9, at + s * 74, 18, 5, "edge"),
           box(at + s * 14, at + s * 69, 13.5, 3, "edge-faint", False),
           f'<path class="edge" d="M{n(r0)} {yc - 13} Q{n(r0 + s * 10)} {yc - 13} {n(r1)} {yc - 8.5} V{yc + 8.5} '
           f'Q{n(r0 + s * 10)} {yc + 13} {n(r0)} {yc + 13} Z" fill="url(#{ids}-pane)"/>',
           f'<path class="edge-faint" d="M{n(r0 + s * 8)} {yc - 12} v24 M{n(r0 + s * 15)} {yc - 11} v22 '
           f'M{n(r0 + s * 22)} {yc - 10} v20"/>']
    return "".join(out), r1


def plug_end(cx, cy, w, ids):
    """Detail A: a USB-C plug seen end on, its shell and its two rows of twelve contacts."""
    h = w * 2.56 / 8.34
    iw, ih = w - 10, h - 10
    out = [f'<rect class="edge" x="{n(cx - w / 2)}" y="{n(cy - h / 2)}" width="{n(w)}" height="{n(h)}" '
           f'rx="{n(h / 2)}" fill="url(#{ids}-body)"/>',
           f'<rect class="edge-soft knock" x="{n(cx - iw / 2)}" y="{n(cy - ih / 2)}" width="{n(iw)}" '
           f'height="{n(ih)}" rx="{n(ih / 2)}"/>']
    pitch = (iw - 24) / 12
    for k in range(12):
        x = cx - iw / 2 + 12 + pitch * (k + .5) - 1.6
        out.append(f'<rect class="edge-soft" x="{n(x)}" y="{n(cy - ih / 2 + 2)}" width="3.2" height="5"/>'
                   f'<rect class="edge-soft" x="{n(x)}" y="{n(cy + ih / 2 - 7)}" width="3.2" height="5"/>')
    return "".join(out)


def scene(G, state, ids):
    """Both boards and both cables, in the wide layout's coordinates. In the "loop" state, styles.css plugs
    the second cable in and out again (.plug-l, .plug-r, .second); in the "final" state both are in."""
    L0, EL, ER, R1, Y0, Y1, ys = G["L0"], G["EL"], G["ER"], G["R1"], G["Y0"], G["Y1"], G["ys"]
    cy = (ys[0] + ys[1]) / 2
    sx0, sx1, mx = G["sx0"], G["sx1"], G["mem"]
    out = [board(L0, EL, Y0, Y1, "r"), board(ER, R1, Y0, Y1, "l")]
    for hx, hy in ((L0 + 34, Y1 - 36), (R1 - 34, Y1 - 36)):
        out.append(f'<circle class="edge-soft" cx="{hx}" cy="{hy}" r="7"/><circle class="edge-faint" cx="{hx}" cy="{hy}" r="12"/>')
    # Each link: from the drive's socket to a port on the left board, and from the port on the right board to memory.
    sock = sx1 + 17
    left = [[(sock, cy - 18), (sock + 4, cy - 18), (EL - 26, ys[0]), (EL - 20, ys[0])],
            [(sock, cy + 18), (sock + 4, cy + 18), (EL - 26, ys[1]), (EL - 20, ys[1])]]
    right = [[(ER + 20, ys[0]), (ER + 50, ys[0]), (ER + 50 + (cy - 20 - ys[0]), cy - 20), (mx, cy - 20)],
             [(ER + 20, ys[1]), (ER + 50, ys[1]), (ER + 50 + (ys[1] - cy - 20), cy + 20), (mx, cy + 20)]]
    for path in left + right:
        out.append(pair(path))
    # A few more traces, parts and vias, so the boards read as boards.
    out.append(f'<path class="trace" d="M{sx0 + 160} {Y0 + 34} H{sx0 + 200} L{sx0 + 222} {Y0 + 56} V{cy - 46} '
               f'M{sx0 + 160} {Y0 + 44} H{sx0 + 192} L{sx0 + 206} {Y0 + 58} V{cy - 46} M{ER + 110} {Y0 + 34} '
               f'H{ER + 190} L{ER + 214} {Y0 + 58} V{cy - 46} M{ER + 110} {Y0 + 44} H{ER + 180} L{ER + 198} {Y0 + 62} V{cy - 46}"/>')
    out.append(chip(sx0 + 120, Y0 + 22, 40, 30, ids) + chip(ER + 62, Y0 + 22, 40, 30, ids))
    for x in (sx0 + 70, sx0 + 86, sx0 + 102, ER + 80, ER + 96):
        out.append(f'<rect class="edge-soft" x="{x}" y="{Y1 - 40}" width="9" height="5" rx="1"/>')
    for x, y in ((sock + 14, cy), (EL - 46, cy), (ER + 40, cy), (ER + 64, Y1 - 30)):
        out.append(f'<circle class="via" cx="{n(x)}" cy="{n(y)}" r="2.4"/>')
    out.append(m2_drive(sx0, sx1, cy, ids))
    k = 0
    while mx + k * 58 + 48 <= R1 - 18:
        out.append(chip(mx + k * 58, cy - 32, 48, 64, ids))
        k += 1
    out.append(f'<path class="trace" d="M{mx + 48} {cy - 20} H{mx + (k - 1) * 58} M{mx + 48} {cy + 20} H{mx + (k - 1) * 58}"/>')
    out.append(f'<text class="silk" x="{mx}" y="{n(cy + 50)}">MEMORY</text>')
    out.append("".join(f'<text class="silk" x="{x}" y="{ys[0] - 22}">J1</text><text class="silk" x="{x}" y="{ys[1] + 30}">J2</text>'
                       for x in (EL - 50, ER + 30)))
    # The cables' jackets, with break marks: the cables are longer than drawn.
    plugs = []
    for y in ys:
        pl, a = plug(EL + 5, y, 1, ids)
        pr, b = plug(ER - 5, y, -1, ids)
        mid = a + (b - a) * .25
        out.append(f'<rect class="jacket" x="{n(a)}" y="{y - 8.5}" width="{n(b - a)}" height="17" rx="2" fill="url(#{ids}-pane)"/>'
                   f'<path class="edge-soft" d="M{n(mid - 6)} {y - 13} l6 6 l-4 4 l6 8 M{n(mid + 4)} {y - 13} l6 6 l-4 4 l6 8"/>')
        plugs.append((pl, pr))
    # The light: one path per link, from the drive's socket through the cable to the memory.
    for i in range(2):
        d = line(left[i] + right[i])
        light = lit(d) + pulse(d, -.8 * i or 0)
        out.append(f'<g class="second">{light}</g>' if i == 1 and state == "loop" else light)
    for i, y in enumerate(ys):
        out.append(receptacle(EL, y, 1, ids) + receptacle(ER, y, -1, ids))
        pl, pr = plugs[i]
        out.append(f'<g class="plug-l">{pl}</g><g class="plug-r">{pr}</g>' if i == 1 and state == "loop" else pl + pr)
    return "".join(out)


def gradients(ids):
    return (f'<defs><linearGradient id="{ids}-body" x1="0" y1="0" x2="1" y2="1"><stop class="body-1" offset="0"/>'
            f'<stop class="body-2" offset="1"/></linearGradient><linearGradient id="{ids}-pane" x1="0" y1="0" x2="0" '
            f'y2="1"><stop class="pane-1" offset="0"/><stop class="pane-2" offset="1"/></linearGradient></defs>')


def rates(m, top, bottom, state):
    """The rate between the cables: one link, then two, with a dimension line across both."""
    c = (top + bottom) / 2
    two = (f'<path class="leader" d="M{n(m)} {top + 10} V{n(c - 16)} M{n(m)} {n(c + 16)} V{bottom - 10} '
           f'M{n(m - 4)} {top + 17} l4 -7 l4 7 M{n(m - 4)} {bottom - 17} l4 7 l4 -7"/>' + pill(m, c, "2 LINKS · ~17.5 GB/S"))
    if state == "final":
        return two
    return f'<g class="first">{pill(m, c, "1 LINK · ~9 GB/S")}</g><g class="second">{two}</g>'


def wide(state, ids):
    G, (W, H) = WIDE, WIDE_SIZE
    ys = G["ys"]
    out = [gradients(ids), scene(G, state, ids)]
    out.append(leader([(G["sx0"] + 59, 256), (G["sx0"] + 59, 44), (G["sx0"] + 73, 44)])
               + label(G["sx0"] + 79, 48, "MODELS", "ON NVME STORAGE"))
    mx = G["mem"] + 111
    out.append(leader([(mx, 248), (mx, 44), (mx - 14, 44)]) + label(mx - 20, 48, "MEMORY", "THE MODEL LANDS HERE", "end"))
    out.append(label((G["L0"] + G["EL"]) / 2, 506, "ONE MAC", "SHARES THE FOLDER", "middle"))
    out.append(label((G["ER"] + G["R1"]) / 2, 506, "ANOTHER MAC", "OPENS IT", "middle"))
    m = (G["EL"] + G["ER"]) / 2 + 26
    out.append(pill(m - 26, ys[0] - 44, "THUNDERBOLT 5 · RDMA") + rates(m, ys[0], ys[1], state))
    # Detail A: the plug end on, called out on the top cable's right plug.
    ax, dx, dy = G["ER"] - 40, (G["EL"] + G["ER"]) / 2, 452
    out.append(f'<circle class="hidden-line" cx="{ax}" cy="{ys[0]}" r="40"/>'
               f'<circle class="edge-soft knock" cx="{ax + 30}" cy="{ys[0] - 32}" r="10"/>'
               f'<text class="silk" x="{ax + 30}" y="{ys[0] - 29}" text-anchor="middle">A</text>')
    out.append(plug_end(dx, dy, 110, ids) + label(dx, dy + 54, "DETAIL A", "USB-C PLUG, END ON", "middle"))
    return "".join(out)


def tall(state, ids):
    """The wide scene turned a quarter turn: storage on top, the cables running down, memory below. The
    labels stay upright, outside the turned group; the end-on detail is left out."""
    G, k, (W, H) = TALL, TALL_SCALE, TALL_SIZE
    ys = G["ys"]
    cy = (ys[0] + ys[1]) / 2
    e, f = W / 2 + cy * k, TALL_TOP - G["L0"] * k
    out = [gradients(ids), f'<g transform="matrix(0 {k} {-k} 0 {n(e)} {n(f)})">{scene(G, state, ids)}</g>']
    out.append(label(22, 34, "ONE MAC", "SHARES MODELS FROM NVME"))
    out.append(label(W - 22, H - 40, "ANOTHER MAC", "READS THEM INTO MEMORY", "end"))
    xr = W / 2 + (cy - ys[0]) * k
    xl = W / 2 + (cy - ys[1]) * k
    ym = TALL_TOP + ((G["EL"] + G["ER"]) / 2 - G["L0"]) * k

    def two_lines(x, a, b, anchor="start"):
        t = f' text-anchor="{anchor}"' if anchor != "start" else ""
        return (f'<text class="role" x="{n(x)}" y="{n(ym - 6)}"{t}>{a}</text>'
                f'<text class="role" x="{n(x)}" y="{n(ym + 12)}"{t}>{b}</text>')
    two = two_lines(xr + 30, "2 LINKS", "~17.5 GB/S")
    out.append(two if state == "final" else
               f'<g class="first">{two_lines(xr + 30, "1 LINK", "~9 GB/S")}</g><g class="second">{two}</g>')
    out.append(two_lines(xl - 30, "THUNDERBOLT 5", "RDMA", "end"))
    return "".join(out)


def drawing(layout, state, ids):
    """The inside of the hero's <svg> for `layout` ("wide" or "tall") in `state` ("loop" or "final"), with
    `ids` before the ids of its gradients, so that two drawings can share a page."""
    return {"wide": wide, "tall": tall}[layout](state, ids)


def size(layout):
    return {"wide": WIDE_SIZE, "tall": TALL_SIZE}[layout]
