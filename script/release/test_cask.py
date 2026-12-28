"""Exercise the Homebrew cask generator against fixtures, with no network.

script/release/cask.py writes the cask that installs a release's disk image and
links the rotorfs command onto the path. What it decides is checked here: the
cask's text, the download address its version expands to, the hash of the
image, and every input it refuses, with nothing written for a refused one.
"""
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parent / "cask.py"
IMAGE_BYTES = b"not really a disk image"
SHA = "0123456789abcdef" * 4

EXPECTED = r"""cask "rotorfs" do
  version "1.2.3-beta.4,8"
  sha256 "%s"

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


def run_cask(*arguments):
    return subprocess.run([sys.executable, str(SCRIPT), *arguments],
                          capture_output=True, text=True)


def download_address(text):
    """The url line with Homebrew's version.csv expanded, as brew reads it."""
    version = next(line for line in text.splitlines()
                   if line.startswith('  version "'))[len('  version "'):-1]
    first, second = version.split(",")
    url = next(line for line in text.splitlines()
               if line.startswith('  url "'))[len('  url "'):-1]
    return (url.replace("#{version.csv.first}", first)
            .replace("#{version.csv.second}", second))


class CaskTests(unittest.TestCase):
    def directory(self):
        directory = tempfile.mkdtemp(prefix="rotorfs-cask-test.")
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", directory], check=True))
        return Path(directory)

    def test_writes_the_cask_from_a_hash(self):
        result = run_cask("--version", "1.2.3-beta.4", "--build", "8", "--sha256", SHA)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, EXPECTED % SHA)
        self.assertEqual(result.stderr, "")

    def test_the_address_is_the_asset_a_release_publishes(self):
        # A beta's disk image, as GitHub lists a release's assets.
        result = run_cask("--version", "1.2.3-beta.4", "--build", "8", "--sha256", SHA)
        self.assertEqual(
            download_address(result.stdout),
            "https://github.com/dev7a/rotorfs/releases/download/v1.2.3-beta.4/"
            "RotorFS-1.2.3-beta.4-8.dmg")
        result = run_cask("--version", "1.2.3", "--build", "9", "--sha256", SHA)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            download_address(result.stdout),
            "https://github.com/dev7a/rotorfs/releases/download/v1.2.3/RotorFS-1.2.3-9.dmg")

    def test_hashes_the_disk_image(self):
        image = self.directory() / "RotorFS-1.2.3-beta.4-8.dmg"
        image.write_bytes(IMAGE_BYTES)
        result = run_cask("--version", "1.2.3-beta.4", "--build", "8", "--dmg", str(image))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, EXPECTED % hashlib.sha256(IMAGE_BYTES).hexdigest())

    def test_writes_the_output_file(self):
        output = self.directory() / "rotorfs.rb"
        result = run_cask("--version", "1.2.3-beta.4", "--build", "8", "--sha256", SHA,
                          "--output", str(output))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertEqual(output.read_text(encoding="utf-8"), EXPECTED % SHA)

    def assert_refused(self, arguments, message, status=1):
        output = self.directory() / "rotorfs.rb"
        result = run_cask(*arguments, "--output", str(output))
        self.assertEqual(result.returncode, status, (arguments, result.stderr))
        self.assertIn(message, result.stderr, arguments)
        self.assertEqual(result.stdout, "", arguments)
        self.assertFalse(os.path.lexists(output), arguments)

    def test_refuses_a_version_a_release_cannot_have(self):
        for version in ["0.1", "v0.1.0", "0.1.0-beta.0", "0.1.0-beta.01", "0.1.0-rc.1",
                        "0.1.0-beta", "0.1.0-beta.1,2", "0.1.0\n", " 0.1.0", "0.1.0/x", ""]:
            self.assert_refused(["--version", version, "--build", "9", "--sha256", SHA],
                                "not a release version")
        for version in ["0.1.0", "10.20.30-beta.12"]:
            result = run_cask("--version", version, "--build", "1", "--sha256", SHA)
            self.assertEqual(result.returncode, 0, (version, result.stderr))

    def test_refuses_a_build_that_is_not_digits(self):
        for build in ["", "17a", "-1", "1 7", "9\n", "+5", "\u0669"]:
            self.assert_refused(["--version", "0.1.0", "--build", build, "--sha256", SHA],
                                "not a build number")

    def test_refuses_a_hash_that_is_not_sha256(self):
        for sha in [SHA[:-1], SHA + "0", SHA.upper(), "g" + SHA[1:], " " + SHA[1:], ""]:
            self.assert_refused(["--version", "0.1.0", "--build", "1", "--sha256", sha],
                                "not a SHA-256")

    def test_refuses_an_image_the_cask_does_not_download(self):
        directory = self.directory()
        misnamed = directory / "RotorFS-1.2.3-beta.4-7.dmg"
        misnamed.write_bytes(IMAGE_BYTES)
        self.assert_refused(["--version", "1.2.3-beta.4", "--build", "8",
                             "--dmg", str(misnamed)], "must be named RotorFS-1.2.3-beta.4-8.dmg")
        missing = directory / "missing" / "RotorFS-1.2.3-9.dmg"
        self.assert_refused(["--version", "1.2.3", "--build", "9", "--dmg", str(missing)],
                            "cannot read the disk image")
        folder = directory / "folder" / "RotorFS-1.2.3-9.dmg"
        folder.mkdir(parents=True)
        self.assert_refused(["--version", "1.2.3", "--build", "9", "--dmg", str(folder)],
                            "not a regular file")
        link = directory / "link" / "RotorFS-1.2.3-9.dmg"
        link.parent.mkdir()
        link.symlink_to(misnamed)
        self.assert_refused(["--version", "1.2.3", "--build", "9", "--dmg", str(link)],
                            "cannot read the disk image")

    def test_takes_one_source_of_the_hash(self):
        image = self.directory() / "RotorFS-0.1.0-1.dmg"
        image.write_bytes(IMAGE_BYTES)
        self.assert_refused(["--version", "0.1.0", "--build", "1", "--sha256", SHA,
                             "--dmg", str(image)], "not allowed with argument", status=2)
        self.assert_refused(["--version", "0.1.0", "--build", "1"],
                            "one of the arguments --sha256 --dmg is required", status=2)
        self.assert_refused(["--build", "1", "--sha256", SHA],
                            "the following arguments are required: --version", status=2)


if __name__ == "__main__":
    unittest.main()
