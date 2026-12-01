"""Conservative transcript stitching for overlapping final voice windows."""

import re
import unicodedata

WORD = re.compile(r"[^\W_]+(?:['’][^\W_]+)*", re.UNICODE)
# Punctuation the decoder attaches to the end of a word.
TRAILING = re.compile(r"^[,.;:!?…]+")


def normalized_words(text: str) -> list[str]:
    return [word.lower() for word in WORD.findall(unicodedata.normalize("NFC", text))]


def stitch_transcript(committed: str, tail: str, *, minimum_overlap: int = 2) -> str | None:
    """Stitch where a verified overlap follows unstable leading tail words."""
    left, right = normalized_words(committed), normalized_words(tail)
    tail = unicodedata.normalize("NFC", tail)
    matches = list(WORD.finditer(tail))
    max_leading_words = min(8, len(right) - minimum_overlap)
    for size in range(min(len(left), len(right)), minimum_overlap - 1, -1):
        for start in range(max_leading_words + 1):
            if left[-size:] == right[start : start + size]:
                suffix = tail[matches[start + size - 1].end() :]
                return join_at_seam(committed, suffix)
    return None


def join_at_seam(committed: str, suffix: str) -> str:
    """Append the text after the seam word without doubling its punctuation.

    The suffix starts right after the shared seam word, so punctuation the
    tail decode put on that word comes first (``", the lock"``). The
    committed copy of the word already carries its own (#2442): keep that,
    or adopt the tail's when the committed word has none.
    """
    left = committed.strip()
    mark = TRAILING.match(suffix.lstrip())
    rest = suffix.lstrip()[mark.end() :].strip() if mark else suffix.strip()
    if mark and left and not TRAILING.match(left[-1]):
        left += mark.group()
    return " ".join(part for part in (left, rest) if part)


def timed_words(tokens, timestamps, offset=0.0):
    """onnx-asr's timestamped pieces grouped into (start seconds, word); a piece that begins
    with a space starts a word, as in the library's own text."""
    words, boundary = [], True
    for piece, start in zip(tokens, timestamps, strict=True):
        text = piece.strip()
        if text and (boundary or piece[0].isspace()):
            words.append([start + offset, text])
        elif text:
            words[-1][1] += text
        boundary = not text or piece[-1].isspace()
    return [(start, word) for start, word in words]


def merge_windows(kept, window, overlap_start, overlap_end):
    """Join two overlapping windows' timed words at the widest gap inside the overlap.

    Text stitching could not find a seam when the windows decoded the overlap differently,
    and then repeated or dropped whole sentences. Times agree between the windows to within a
    frame or two, so a cut at a pause (the widest gap between word starts, away from the
    window edges, where context is thinnest) keeps each word once.
    """
    if not kept or not window:
        return kept + window
    low, high = overlap_start + 0.5, overlap_end - 0.5
    gaps = [
        (after[0] - before[0], (before[0] + after[0]) / 2)
        for before, after in zip(window, window[1:], strict=False)
        if low <= before[0] and after[0] <= high
    ]
    cut = max(gaps)[1] if gaps else (overlap_start + overlap_end) / 2
    return [word for word in kept if word[0] < cut] + [word for word in window if word[0] >= cut]
