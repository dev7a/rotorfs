"""Check that the product is Swift and Rust, with nothing compiled as C.

The files a commit of this tree would hold are the tracked and new ones that
are not ignored and are on disk. The only C-family files among them are
Core/RotorFSCore.h and Core/module.modulemap, the one module that holds it,
through which Swift imports the Rust core. That header only declares. Every
target compiles Swift alone, and no target or configuration of the project,
nor any xcconfig, sets a C compiler setting, a header search path or a
bridging header, for every condition or none. No script, workflow or
project file runs a C compiler, imports an Objective-C header into Swift or
names a bridging header, and the Rust core has no build script. Each rule is
first shown to catch a sample. The words the rules look for are spelled apart
here, so that this file does not name them.

With --sources TARGET it prints the files the target compiles instead, one per
line, for the gate's own builds of the product.
"""

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import unittest


ROOT = Path(__file__).resolve().parents[1]
HEADER = "Core/RotorFSCore.h"
MODULE_MAP = "Core/module.modulemap"

C_SOURCE = re.compile(r"\.(c|c" + r"c|cpp|cxx|m|mm|inc|s|S|asm)$")
OTHER_HEADER = re.compile(r"\.(h|hh|hpp|hxx|pch)$")
# GCC_*, CLANG_* and the other C-family compiler, header and bridging
# settings. ALWAYS_SEARCH_USER_PATHS may only turn the deprecated
# traditional header map off.
C_SETTING = re.compile(
    r"^(GCC_\w+|CLANG_\w+|ENABLE_NS_ASSERTIONS|OTHER_CFLAGS|OTHER_CPLUSPLUSFLAGS"
    r"|WARNING_CFLAGS|(USER_)?HEADER_SEARCH_PATHS|SWIFT_OBJC_BRIDGING" + "_HEADER)$")
XCCONFIG_SETTING = re.compile(r"^\s*(\w+)\s*((?:\[[^]]*\]\s*)*)=\s*(.*?)\s*$")
SCRIPT = re.compile(
    r"(\.(sh|bash|zsh|command|py|rb|pl|yml|yaml|pbxproj|xcconfig|xcscheme)$"
    r"|(^|/)Makefile$)")
COMPILER_NAME = r"cl" + r"ang(\+\+)?|g" + "c" + r"c|g\+\+|c" + r"c|c\+\+"
COMPILER = re.compile(r"(?<![\w.+-])(" + COMPILER_NAME + r")(?![\w.+-])")
# A compiler named as a parameter's default, assigned or alternate value
# (after ":-", "-", ":=", "=", ":+" or "+"), and any expansion of the C or
# C++ compiler variable.
COMPILER_PARAMETER = re.compile(
    r"\$\{\w+:?[-=+](" + COMPILER_NAME + r")(?![\w.+-])|\$\{?C(C|XX)\b")
BRIDGING = re.compile(
    "-import-objc" + "-header|" + "BRIDGING" + "_HEADER|[Bb]ridging-" + "[Hh]eader")
FUNCTION_LIKE_MACRO = re.compile(r"^\s*#\s*define\s+\w+\(")
STORAGE = re.compile(r"\b(static|inline|__inline|__inline__)\b")
PARENTHESIZED = re.compile(r"\b(__attribute__|__asm__|__asm|asm)\s*\(")


def tree_files():
    listed = subprocess.run(
        ["/usr/bin/git", "-C", str(ROOT), "ls-files", "-z",
         "--cached", "--others", "--exclude-standard"],
        check=True, capture_output=True).stdout.split(b"\0")
    paths = {path.decode() for path in listed if path}
    return sorted(path for path in paths if os.path.lexists(ROOT / path))


def project():
    return json.loads(subprocess.run(
        ["/usr/bin/plutil", "-convert", "json", "-o", "-",
         str(ROOT / "RotorFS.xcodeproj/project.pbxproj")],
        check=True, capture_output=True).stdout)


def target_sources(pbx):
    """Each target's name and the paths of the files its build phases
    compile and copy as headers, as the project resolves them."""
    objects = pbx["objects"]
    parent = {}
    for key, item in objects.items():
        if item.get("isa") in ("PBXGroup", "PBXVariantGroup"):
            for child in item.get("children", []):
                parent[child] = key

    def resolve(key):
        item = objects[key]
        tree = item.get("sourceTree")
        if tree == "<group>":
            base = resolve(parent[key]) if key in parent else str(ROOT)
        elif tree == "SOURCE_ROOT":
            base = str(ROOT)
        else:
            raise ValueError("%s is outside the source tree" % item.get("path"))
        return os.path.normpath(os.path.join(base, item.get("path", "")))

    sources = {}
    for key in objects[pbx["rootObject"]]["targets"]:
        target = objects[key]
        paths = sources.setdefault(target["name"], [])
        for phase in target.get("buildPhases", []):
            if objects[phase]["isa"] in ("PBXSourcesBuildPhase", "PBXHeadersBuildPhase"):
                paths += [resolve(objects[item]["fileRef"])
                          for item in objects[phase]["files"]]
    return sources


def c_family_problems(paths):
    problems = []
    for path in paths:
        name = path.rsplit("/", 1)[-1]
        if C_SOURCE.search(path):
            problems.append(path + ": a C-family source")
        elif OTHER_HEADER.search(path) and path != HEADER:
            problems.append(path + ": a header other than " + HEADER)
        elif name.endswith(".modulemap") and path != MODULE_MAP:
            problems.append(path + ": a module map other than " + MODULE_MAP)
        elif name == "build.rs":
            problems.append(path + ": a Cargo build script")
    return problems


def without_parenthesized(code):
    """The code without attributes and asm labels, which end in a closing
    parenthesis without being a parameter list."""
    kept, index = [], 0
    while True:
        match = PARENTHESIZED.search(code, index)
        if match is None:
            kept.append(code[index:])
            return "".join(kept)
        kept.append(code[index:match.start()])
        depth, index = 1, match.end()
        while depth and index < len(code):
            depth += {"(": 1, ")": -1}.get(code[index], 0)
            index += 1


def declaration_problems(text):
    """What in a header's text is more than a declaration: a function body, a
    function-like macro, or anything static or inline."""
    text = text.replace("\\\n", " ")

    def blank(match):
        token = match.group(0)
        return token[0] * 2 if token[0] in "\"'" else " "

    text = re.sub(r"/\*.*?\*/|//[^\n]*|\"(\\.|[^\"\\\n])*\"|'(\\.|[^'\\\n])*'",
                  blank, text, flags=re.S)
    problems, code = [], []
    for line in text.split("\n"):
        if line.lstrip().startswith("#"):
            if FUNCTION_LIKE_MACRO.match(line):
                problems.append("a function-like macro: " + line.strip())
        else:
            code.append(line)
    code = "\n".join(code)
    problems += ["a " + word + " declaration" for word in STORAGE.findall(code)]
    stripped = without_parenthesized(code)
    for match in re.finditer(r"\)\s*\{", stripped):
        line = stripped.count("\n", 0, match.start()) + 1
        problems.append("a function body near code line %d" % line)
    return problems


def module_map_problems(text):
    modules = re.findall(
        r"^\s*(?:explicit\s+)?(?:framework\s+)?module\s+(\w+)", text, re.M)
    headers = re.findall(r"\bheader\s+\"([^\"]+)\"", text)
    problems = []
    if modules != ["RotorFSCore"]:
        problems.append("modules %s, not RotorFSCore alone" % modules)
    if headers != ["RotorFSCore.h"]:
        problems.append("headers %s, not RotorFSCore.h alone" % headers)
    return problems


def setting_problems(owner, settings):
    """What a set of build settings sets that is C's, under any condition:
    a key such as "HEADER_SEARCH_PATHS[sdk=macosx*]" is the setting for some
    SDKs, architectures or configurations."""
    problems = []
    for key, value in settings.items():
        setting = key.split("[", 1)[0].strip()
        if C_SETTING.match(setting):
            problems.append("%s sets %s" % (owner, key))
        elif setting == "ALWAYS_SEARCH_USER_PATHS" and value != "NO":
            problems.append("%s sets %s to %s" % (owner, key, value))
    return problems


def configuration_files(paths):
    """The xcconfig files among paths, wherever they are: a target can take
    any of them as its base configuration, or include it from another."""
    return [path for path in paths if path.endswith(".xcconfig")]


def xcconfig_problems(path, text):
    problems = []
    for line in text.split("\n"):
        match = XCCONFIG_SETTING.match(line.split("//", 1)[0])
        if match:
            problems += setting_problems(
                path, {match.group(1) + match.group(2).replace(" ", ""): match.group(3)})
    return problems


def script_problems(path, text):
    problems = []
    for number, line in enumerate(text.split("\n"), 1):
        if COMPILER.search(line) or COMPILER_PARAMETER.search(line):
            problems.append("%s:%d runs a C compiler: %s" % (path, number, line.strip()))
        if BRIDGING.search(line):
            problems.append("%s:%d brings back a bridging header: %s"
                            % (path, number, line.strip()))
    return problems


class SwiftAndRustOnlyTests(unittest.TestCase):
    def test_the_rules_catch_their_samples(self):
        self.assertEqual(c_family_problems(
            ["Core/RotorFSCore.h", "Core/module.modulemap", "Agent/a.swift",
             "CoreRust/src/lib.rs", "docs/x.md"]), [])
        for path in ["Core/x.c", "Core/x.c" + "c", "Agent/x.m", "Agent/x.mm",
                     "Tests/x.inc", "Core/x.s", "Agent/A-Bridging-" + "Header.h",
                     "Core/Other.h", "Tests/x.hpp", "Tests/module.modulemap",
                     "CoreRust/build.rs"]:
            self.assertTrue(c_family_problems([path]), path)

        declarations = [
            "typedef struct __attribute__((packed)) { int a; } A;",
            "typedef enum : uint32_t { B = 1, C = B + 1 } D;",
            "int g(void) __attribute__((warn_unused_result));",
            "void h(void (*callback)(void *context), void *context);",
            "#define E (1u << 3)",
            "#define F \"a { string ) {\"",
            "/* static inline int f(void) { return 0; } */",
            "// int f(void) { }",
        ]
        for sample in declarations:
            self.assertEqual(declaration_problems(sample), [], sample)
        for sample in [
            "int f(void) { return 0; }",
            "int f(int x)\n{\n}",
            "int f(int x) __attribute__((unused)) { return x; }",
            "static inline int f(void);",
            "static const int g = 1;",
            "inline int f(void);",
            "#define F(x) ((x) + 1)",
            "#define F(x) \\\n  ((x) + 1)",
        ]:
            self.assertTrue(declaration_problems(sample), sample)

        self.assertEqual(module_map_problems(
            'module RotorFSCore {\n    header "RotorFSCore.h"\n    export *\n}\n'), [])
        self.assertTrue(module_map_problems(
            'module RotorFSCore {\n    header "RotorFSCore.h"\n'
            '    header "Other.h"\n}\n'))
        self.assertTrue(module_map_problems(
            'module RotorFSCore {\n    header "RotorFSCore.h"\n}\n'
            'module Other {\n    header "RotorFSCore.h"\n}\n'))

        self.assertEqual(setting_problems("t", {
            "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG EXAMPLE_CONDITION",
            "SWIFT_INCLUDE_PATHS": "$(SRCROOT)/Core",
            "OTHER_LDFLAGS": "-lrdma",
            "ALWAYS_SEARCH_USER_PATHS": "NO"}), [])
        for key in ["GCC_PREPROCESSOR_DEFINITIONS", "GCC_OPTIMIZATION_LEVEL",
                    "CLANG_ENABLE_MODULES", "ENABLE_NS_ASSERTIONS",
                    "OTHER_CFLAGS", "HEADER_SEARCH_PATHS",
                    "USER_HEADER_SEARCH_PATHS", "SWIFT_OBJC_BRIDGING" + "_HEADER",
                    "HEADER_SEARCH_PATHS[sdk=macosx*]", "CLANG_ENABLE_MODULES[arch=*]",
                    "GCC_PREPROCESSOR_DEFINITIONS[config=Release][arch=arm64]"]:
            self.assertTrue(setting_problems("t", {key: "x"}), key)
        self.assertTrue(setting_problems("t", {"ALWAYS_SEARCH_USER_PATHS": "YES"}))
        self.assertTrue(setting_problems("t", {"ALWAYS_SEARCH_USER_PATHS[arch=*]": "YES"}))

        self.assertEqual(configuration_files(
            ["Version.xcconfig", "Config/Extra.xcconfig", "Agent/a.swift"]),
            ["Version.xcconfig", "Config/Extra.xcconfig"])
        self.assertEqual(xcconfig_problems("Config/Extra.xcconfig", "\n".join([
            "// GCC_OPTIMIZATION_LEVEL = 0",
            "#include \"Version.xcconfig\"",
            "SWIFT_ACTIVE_COMPILATION_CONDITIONS[config=Debug] = $(inherited) X",
            "ALWAYS_SEARCH_USER_PATHS = NO // the traditional header map"])), [])
        for line in ["GCC_PREPROCESSOR_DEFINITIONS = EXAMPLE_CONDITION=1",
                     "CLANG_ENABLE_MODULES[sdk=macosx*] [arch=arm64] = YES",
                     "HEADER_SEARCH_PATHS[config=Debug]=$(SRCROOT)/Core",
                     "ALWAYS_SEARCH_USER_PATHS[sdk=*] = YES"]:
            self.assertTrue(xcconfig_problems("Config/Extra.xcconfig", line), line)

        for line in ["xcrun swiftc -Xcc -DX x.swift", "cargo build --release",
                     "objects=(a.o b.o)", "echo accept", "x.c" + "c and libg" + "c" + "c"]:
            self.assertEqual(script_problems("s", line), [], line)
        for line in ["xcrun cl" + "ang -c x.c", "/usr/bin/c" + "c -o x x.c",
                     "CC=g" + "c" + "c make", "run([\"cl" + "ang++\", x])",
                     "x=$(xcrun --find c" + "c)",
                     "\"${C" + "C:-cl" + "ang}\" -c x.c -o x", "\"${C" + "C:-c" + "c}\" x.c",
                     "${C" + "C-c" + "c} x.c", "${COMPILER:=g" + "c" + "c} x.c",
                     "\"$C" + "C\" -c x.c", "${C" + "XX} x.cpp",
                     "swiftc -import-objc" + "-header B.h x.swift",
                     "SWIFT_OBJC_BRIDGING" + "_HEADER=B.h xcodebuild"]:
            self.assertTrue(script_problems("s", line), line)

    def test_only_the_core_header_and_module_map_are_c_family_files(self):
        self.assertEqual(c_family_problems(tree_files()), [])

    def test_the_core_header_only_declares(self):
        self.assertEqual(declaration_problems((ROOT / HEADER).read_text()), [])

    def test_one_module_holds_the_core_header(self):
        self.assertEqual(module_map_problems((ROOT / MODULE_MAP).read_text()), [])

    def test_every_target_compiles_swift_alone(self):
        sources = target_sources(project())
        self.assertIn("RotorFSAgent", sources)
        self.assertIn("RotorFSFileSystem", sources)
        self.assertIn("RotorFSCommand", sources)
        for target, paths in sources.items():
            self.assertTrue(paths, target)
            for path in paths:
                self.assertTrue(path.endswith(".swift") and os.path.isfile(path),
                                "%s compiles %s" % (target, path))

    def test_no_configuration_sets_a_c_setting(self):
        pbx = project()
        objects = pbx["objects"]
        root = objects[pbx["rootObject"]]
        owners = [("the project", root)] + [
            ("target " + objects[key]["name"], objects[key]) for key in root["targets"]]
        problems, configurations = [], 0
        for name, owner in owners:
            listing = objects[owner["buildConfigurationList"]]
            for key in listing["buildConfigurations"]:
                configuration = objects[key]
                configurations += 1
                problems += setting_problems(
                    "%s (%s)" % (name, configuration["name"]),
                    configuration["buildSettings"])
        self.assertGreater(configurations, 0)
        paths = configuration_files(tree_files())
        self.assertIn("Version.xcconfig", paths)
        for path in paths:
            problems += xcconfig_problems(path, (ROOT / path).read_text())
        self.assertEqual(problems, [])

    def test_no_script_runs_a_c_compiler_or_brings_back_a_bridging_header(self):
        problems, scripts = [], 0
        for path in tree_files():
            text = (ROOT / path).read_bytes().decode("utf-8", "replace")
            if SCRIPT.search(path) or text.startswith("#!"):
                scripts += 1
                problems += script_problems(path, text)
        self.assertGreater(scripts, 0)
        self.assertEqual(problems, [])

    def test_the_rust_core_has_no_build_script(self):
        manifest = (ROOT / "CoreRust/Cargo.toml").read_text()
        self.assertIsNone(re.search(r"^\s*build\s*=", manifest, re.M))
        self.assertFalse((ROOT / "CoreRust/build.rs").exists())


if __name__ == "__main__":
    if sys.argv[1:2] == ["--sources"] and len(sys.argv) == 3:
        print("\n".join(target_sources(project())[sys.argv[2]]))
    else:
        unittest.main()
