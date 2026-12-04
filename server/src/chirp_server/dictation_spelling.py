"""Licensed spelling edits for Transcribe's ordered word alignment."""

import re
import unicodedata
from collections.abc import Iterator

SPELLING_RULE = """Collapse at least three separate letters only when they exactly repeat the
preceding word or follow an explicit name or word cue. Keep the letters if ambiguous, quoted,
or part of an initialism, a literal list or an identifier. Do not guess a different spelling.
"Send it to Smith S M I T H" -> Send it to Smith.
"My name is Z A R A" -> My name is Zara.
"The word is O R C H I D" -> The word is orchid.
"Check the A P I docs" -> Check the A P I docs."""

NAME_OR_WORD_CUE = re.compile(
    r"\b(?:(?:(?:my|your|his|her|our|their) name|(?:first|last|given|family|full|middle) name|"
    r"surname) is|the word (?:is|spelled))[ \t,:]*\Z",
    re.I,
)
HORIZONTAL_SPACE = re.compile(r"[ \t]+")
REPEATED_WORD_SEPARATOR = re.compile(r"[ \t,]+")
SENTENCE_END = re.compile(r"[.!?;\r\n]")
IDENTIFIER_EDGE = frozenset("_/@#=+\\-<>")
IDENTIFIER_PREFIX = IDENTIFIER_EDGE | {"."}
LITERAL_CONTEXT = re.compile(
    r"\b(?:acronym|initialism|abbreviation|initials|letters|characters|literal(?:ly)?|list|verbatim|"
    r"quote|unquote|identifier|variable|function|method|constant|flag|command|file(?:name)?|folder|"
    r"directory|path|user\s?name|handle|domain|branch|password|serial|product code|git|spell out|"
    r"underscore|slash|dash|hyphen|dot)\b",
    re.I,
)
QUOTED = re.compile(
    r""""[^"]*(?:"|\Z)|“[^”]*(?:”|\Z)|`[^`]*(?:`|\Z)|"""
    r"(?<!\w)'(?:[^']|(?<=\w)'(?=\w))*(?:'(?!\w)|\Z)|"
    r"‘(?:[^’]|(?<=\w)’(?=\w))*(?:’(?!\w)|\Z)|"
    r"\b(?:open quote|quote)\b.*?(?:\b(?:end quote|close quote|unquote)\b|\Z)",
    re.I | re.S,
)
# Short initialisms can look pronounceable in lowercase transcripts.
INITIALISMS = frozenset(
    "abc api ascii cpu css dns diy fbi fyi gpu gui html http https ibm idk ios ipa jpeg json "
    "nasa nba nfl oauth ocr pdf png ram rna sdk sms sql ssh tcp tls udp ui ux uri url usa usb "
    "usps utc utf uuid xml".split()
)


def letter_runs(raw: str, matches: list[re.Match[str]]) -> Iterator[tuple[int, int]]:
    """Maximal runs of single letters separated by horizontal space."""
    end = 0
    while end < len(matches):
        start = end
        while end < len(matches):
            letter = matches[end].group()
            if len(letter) != 1 or not letter.isalpha() or len(letter.casefold()) != 1:
                break
            if end > start and not HORIZONTAL_SPACE.fullmatch(
                raw[matches[end - 1].end() : matches[end].start()]
            ):
                break
            end += 1
        if end - start >= 3:
            yield start, end
        if end == start:
            end += 1


def spelling_edits(raw: str, matches: list[re.Match[str]]) -> dict[int, tuple[int, str]]:
    """Map a source token offset to the end and exact replacement of a licensed span."""
    runs = list(letter_runs(raw, matches))
    if not runs:
        return {}
    quoted = list(QUOTED.finditer(raw))
    edits = {}
    for start, end in runs:
        word = "".join(match.group().casefold() for match in matches[start:end])
        if word in INITIALISMS or not any(
            c in "aeiouy" for c in unicodedata.normalize("NFD", word)
        ):
            continue
        first, last = matches[start].start(), matches[end - 1].end()
        before = matches[start - 1] if start else None
        offset = start
        if (
            before is not None
            and before.group().casefold() == word
            and (before.group().islower() or before.group().istitle())
            and REPEATED_WORD_SEPARATOR.fullmatch(raw[before.end() : first])
        ):
            offset = start - 1
            first = before.start()
        # An adjacent symbol can make even an explicitly named span part of an identifier.
        if (
            (first and raw[first - 1] in IDENTIFIER_PREFIX)
            or raw[last : last + 1] in IDENTIFIER_EDGE
            or (raw[last : last + 1] == "." and raw[last + 1 : last + 2].isalnum())
            or any(span.start() < last and span.end() > first for span in quoted)
        ):
            continue
        before_text = SENTENCE_END.split(raw[:first])[-1]
        after_text = SENTENCE_END.split(raw[last:], maxsplit=1)[0]
        if LITERAL_CONTEXT.search(before_text) or LITERAL_CONTEXT.search(after_text):
            continue
        if offset == start:
            if not NAME_OR_WORD_CUE.search(before_text):
                continue
            # A trailing A or I may start the next phrase when the recognizer left out punctuation.
            if (
                end < len(matches)
                and matches[end - 1].group().casefold() in {"a", "i"}
                and HORIZONTAL_SPACE.fullmatch(raw[last : matches[end].start()])
            ):
                continue
        edits[offset] = end, word
    return edits
