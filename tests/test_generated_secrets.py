"""Every value this chart generates has at least 32 characters and comes from a cryptographic source."""
import pathlib, re, unittest

CHART = pathlib.Path(__file__).resolve().parents[1] / "helm/child-sso-federation"
SOURCES = sorted(p for d in ("templates", "files") for p in (CHART / d).rglob("*") if p.is_file() and "__pycache__" not in p.parts)
CALL = re.compile(r"\brand(?:AlphaNum|Alpha|Ascii|Numeric|Bytes)\b[ \t]*(\S*)")
SHELL = re.compile(r"/dev/u?random\b.*")


def too_short(text):
    """-> (how many generators the text has, the ones that are shorter than 32 characters or whose length can't be read)."""
    found, bad = 0, []
    for line in text.splitlines():
        if line.lstrip().startswith("#"):
            continue
        for m in CALL.finditer(line):
            found += 1
            if not (m.group(1).isdigit() and int(m.group(1)) >= 32): bad.append(line.strip())
        if SHELL.search(line):
            found += 1
            chars = re.search(r"head -c ?(\d+)", line)
            hexed = re.search(r"od -An -v -tx1 -N ?(\d+)", line)   # two characters a byte
            n = int(chars.group(1)) if chars else 2 * int(hexed.group(1)) if hexed else 0
            if n < 32: bad.append(line.strip())
    return found, bad


class GeneratedSecrets(unittest.TestCase):
    def test_none_is_shorter_than_32_characters(self):
        found = 0
        for p in SOURCES:
            n, bad = too_short(p.read_text()); found += n
            self.assertEqual(bad, [], p.relative_to(CHART))
        self.assertEqual(found, 7, "a generator was added or removed: check its length and its source, then change this number")

    def test_the_check_sees_a_short_one(self):
        for line in ("{{- $pw = randAlphaNum 31 }}", "{{- $pw = randAlphaNum $n }}", "{{- $pw = randNumeric 6 }}",
                     "tr -dc 'A-Za-z0-9' </dev/urandom | head -c 31 > pw", "x=$(od -An -v -tx1 -N15 /dev/urandom)", "cat /dev/urandom | base64 | cut -b1-8"):
            self.assertEqual(too_short(line), (1, [line]), line)

    def test_no_weak_source(self):
        for p in SOURCES:
            self.assertIsNone(re.search(r"\$\{?RANDOM\b|\bsrand\(|\bimport random\b|\bshuf\b", p.read_text()), p.relative_to(CHART))


if __name__ == "__main__":
    unittest.main()
