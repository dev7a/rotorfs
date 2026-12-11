#!/usr/bin/env python3
"""Write the README's home-lab drawings, docs/images/lab-blueprint-dark.svg and lab-blueprint-light.svg.

    python3 site/tools/readme_lab.py

Each is the home page's hero as build.readme_drawing() makes it for that theme. Run this whenever
docs/images/lab-dark.svg, site/src/index.html's floor plan or pulses, or the drawing's rules in
site/src/styles.css change: site/check.py fails until the files match. Standard library only.
"""
import pathlib
import sys

sys.dont_write_bytecode = True  # no __pycache__ in the checkout
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
import build  # noqa: E402

for theme, path in build.README_DRAWINGS.items():
    path.write_bytes(build.readme_drawing(theme).encode("utf-8"))
    print(path.relative_to(build.REPO))
