"""Prints the Homebrew cask of a RotorFS release.

    python3 script/release/cask.py --version <version> --build <build> \\
        --dmg dist/RotorFS-<version>-<build>.dmg [--output rotorfs.rb]
    python3 script/release/cask.py --version <version> --build <build> \\
        --sha256 <the disk image's SHA-256> [--output rotorfs.rb]

The cask installs RotorFS.app from the release's disk image and links the
rotorfs command onto the path. A release publishes its image as
RotorFS-<version>-<build>.dmg under the tag v<version>, so the cask's version
carries the build after a comma and its download address takes the two apart
again with version.csv. Its livecheck block reads the newest version and build
from the names of the disk images in GitHub's list of releases, betas
included. Without the block, Homebrew reads only the tags, which carry no
build number, and leaves out every beta. The hash is the image's: --dmg
computes it from the image, whose file name must be the one the address names,
and --sha256 takes it from the release's SHA256SUMS. The cask goes to standard
output, or to the file --output names. Every input is checked before anything
is written, and a value that does not fit exits 1 with nothing written.
"""
import argparse
import hashlib
import os
import re
import stat
import sys

# A release's version, as its tag names it without the v: X.Y.Z, or
# X.Y.Z-beta.N for a beta of X.Y.Z.
VERSION = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+(-beta\.[1-9][0-9]*)?")
BUILD = re.compile(r"[0-9]+")
SHA256 = re.compile(r"[0-9a-f]{64}")

CASK = r"""cask "rotorfs" do
  version "%(version)s,%(build)s"
  sha256 "%(sha256)s"

  url "https://github.com/dev7a/rotorfs/releases/download/v#{version.csv.first}/RotorFS-#{version.csv.first}-#{version.csv.second}.dmg"
  name "RotorFS"
  desc "Fast shared folders between Mac computers over Thunderbolt 5"
  homepage "https://dev7a.github.io/rotorfs/"

  livecheck do
    url :url
    regex(/^RotorFS-(\d+(?:\.\d+)+(?:-beta\.\d+)?)-(\d+)\.dmg$/)
    strategy :github_releases do |json, regex|
      json.flat_map do |release|
        next [] if release["draft"]

        release["assets"].filter_map do |asset|
          match = asset["name"].match(regex)
          "#{match[1]},#{match[2]}" if match
        end
      end
    end
  end

  depends_on macos: :golden_gate

  app "RotorFS.app"
  binary "#{appdir}/RotorFS.app/Contents/Helpers/rotorfs"
end
"""


def fail(message):
    sys.exit("cask.py: " + message)


def image_name(version, build):
    """The disk image's file name, as the release publishes it."""
    return "RotorFS-%s-%s.dmg" % (version, build)


def image_sha256(path):
    """The SHA-256 of the regular file at path, read without following a
    symbolic link."""
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError as error:
        fail("cannot read the disk image %s: %s" % (path, error.strerror))
    if not stat.S_ISREG(os.fstat(descriptor).st_mode):
        os.close(descriptor)
        fail("the disk image is not a regular file: %s" % path)
    digest = hashlib.sha256()
    with open(descriptor, "rb") as image:
        while chunk := image.read(1 << 20):
            digest.update(chunk)
    return digest.hexdigest()


def cask(version, build, sha256):
    """The cask's text for a checked version, build and hash."""
    return CASK % {"version": version, "build": build, "sha256": sha256}


def main(arguments=None):
    parser = argparse.ArgumentParser(
        prog="cask.py", description="Prints the Homebrew cask of a RotorFS release.")
    parser.add_argument("--version", required=True,
                        help="the release's version, such as 1.2.3 or 1.2.3-beta.4")
    parser.add_argument("--build", required=True,
                        help="the release's build number, such as 9")
    image = parser.add_mutually_exclusive_group(required=True)
    image.add_argument("--sha256", help="the disk image's SHA-256, in lowercase")
    image.add_argument("--dmg", help="the disk image, whose SHA-256 is computed")
    parser.add_argument("--output", help="the file to write instead of standard output")
    options = parser.parse_args(arguments)

    if not VERSION.fullmatch(options.version):
        fail("not a release version: %r" % options.version)
    if not BUILD.fullmatch(options.build):
        fail("not a build number: %r" % options.build)
    if options.dmg is not None:
        expected = image_name(options.version, options.build)
        if os.path.basename(options.dmg) != expected:
            fail("the disk image must be named %s, as the cask downloads it: %s"
                 % (expected, options.dmg))
        sha256 = image_sha256(options.dmg)
    elif SHA256.fullmatch(options.sha256):
        sha256 = options.sha256
    else:
        fail("not a SHA-256 of 64 lowercase hexadecimal digits: %r" % options.sha256)

    text = cask(options.version, options.build, sha256)
    if options.output is None:
        sys.stdout.write(text)
    else:
        with open(options.output, "w", encoding="utf-8") as output:
            output.write(text)


if __name__ == "__main__":
    main()
