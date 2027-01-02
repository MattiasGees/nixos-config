"""Repair broken symbols and translations in the .srt files next to the videos.

Some releases ship subtitles with "â™ª" for "♪" or "fiancÃ©" for "fiancé". Bazarr
repairs that in what it downloads, but not in files that come with a release
(Sonarr's "Import Extra Files", or copied in by hand), and translations made from
such a file get the same symbols.

Only replaces sequences that can't be anything else: "É…" and "AMANHÃ…" look broken
too, but are real Portuguese.

The translation model sometimes writes a line break or the end of italics as half a
code: "hem\\op", "uit.\\i0}</i>". In front of an N, that can also cost the N: "não"
becomes "ão" on the next line. Only files that Bazarr marked as translated are checked
for that.

Takes the folders to go through as arguments, and logs the files it changes. Skips
"Subs" folders, so the originals of a release stay.
"""

import os
import re
import shutil
import sys

SYMBOLS = {"â™ª": "♪", "ÃƒÂ©": "é", "Ã©": "é", "Ã\u00ad": "í"}
# After a capital, "Ã" and a soft hyphen can be real: "AMANHÃ-", with the soft hyphen as a dash.
BROKEN = re.compile("|".join(SYMBOLS).replace("Ã\u00ad", "(?<![A-ZÀ-Ü])Ã\u00ad"))

TRANSLATED = "# Subtitles translated with "  # Bazarr's first line in a translation
# Complete codes, like {\an8}, match first and stay.
BROKEN_CODE = re.compile(r"(?P<code>\{[^{}\n]*\})|(?P<end>(?:\\(?:[ibu][01]?)?\}?)+(?=</[ibu]>|\r?$))|\\+>? *", re.MULTILINE)

# "não" and "nenhum(a)" without their N; what is left isn't a word in Portuguese or Dutch.
LOST_N = re.compile(r"^(?:ão|enhuma?|ÃO|ENHUMA?)\b", re.MULTILINE)


def repair_code(match):
    if match["code"]:
        return match["code"]
    return "" if match["end"] else "\n"


def repair(path):
    """Returns the number of symbols and codes repaired."""
    try:
        with open(path, encoding="utf-8", newline="") as f:
            text = f.read()
    except UnicodeDecodeError:  # another encoding, so not broken in this way
        return 0
    text, count = BROKEN.subn(lambda match: SYMBOLS[match[0]], text)
    if TRANSLATED in text[:500]:
        count += sum(not match["code"] for match in BROKEN_CODE.finditer(text))
        text = BROKEN_CODE.sub(repair_code, text)
        text, lost = LOST_N.subn(lambda match: ("N" if match[0].isupper() else "n") + match[0], text)
        count += lost
    if count:
        # A new file instead of writing into the old one: that can be a hard link
        # to the download, and a crash halfway would leave half a subtitle.
        tmp = f"{path}.tmp"
        try:
            with open(tmp, "w", encoding="utf-8", newline="") as f:
                f.write(text)
            shutil.copymode(path, tmp)
            os.replace(tmp, path)
        except OSError:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise
    return count


def main(roots):
    errors = []
    for root in roots:
        for folder, folders, files in os.walk(root, onerror=errors.append):
            folders[:] = [name for name in folders if name.lower() != "subs"]
            for path in (os.path.join(folder, name) for name in sorted(files) if name.lower().endswith(".srt")):
                if os.path.islink(path):
                    continue
                try:
                    count = repair(path)
                except OSError as error:
                    errors.append(error)
                    continue
                if count:
                    print(f"repaired {path!r}: {count} places", flush=True)  # !r: a name may not be valid UTF-8
    for error in errors:
        print(error, file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
