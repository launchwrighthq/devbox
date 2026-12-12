"""The reply that ends a turn: read it, and find what the `operator-report` rule refuses in it.

`last_reply` reads the reply from a Stop payload. `findings` names each row ID that stands with no
words, and each table cell that points at another row in place of its own text. The test is one
of shape, so a token such as `S3` can be a finding too: the hook that calls it holds a turn once
per `flagged` set.
"""

from __future__ import annotations

import json
import os
import re
from typing import Any

# How much of the transcript's end `last_reply` reads when the payload carries no reply.
TAIL_BYTES = 1024 * 1024

# One capital and one to three digits. Not a part of a version, a path or a longer name.
ROW_ID = re.compile(r"(?<![\w./+#@$])[A-Z]\d{1,3}(?![\w/]|\.\d)")
WORD = re.compile(r"[A-Za-z][A-Za-z'-]+")
# Words that join two IDs and say nothing about a row.
JOINERS = frozenset({"to", "and", "or", "the", "row", "rows"})
PARENS = re.compile(r"\(([^()]*)\)")
FENCE = re.compile(r"^\s*(```|~~~)")
CODE_SPAN = re.compile(r"`([^`\n]*)`")
BLOCK_START = re.compile(r"^\s*([-*+]|\d+[.)]|#{1,6}|>)\s+")
# "e.g." ends no sentence.
SENTENCE_END = re.compile(r"(?<=[.!?])(?<![eE]\.[gG]\.)\s+")
TABLE_RULE = re.compile(r"^\s*\|?\s*:?-{2,}")
# A cell that sends the reader to another row.
POINTER = re.compile(r"(same(\s+as\b|\s*[:.,;(]|$)|ditto\b|(see|as)\s+above\b)", re.IGNORECASE)
# The end of the text before an ID that gives the ID as an example, not as a row.
EXAMPLE = re.compile(r"(?<![\w.])(such\s+as|for\s+example|e\.g\.|like)\s*,?\s*$", re.IGNORECASE)
EXCERPT = 80
MAX_FINDINGS = 8


def text_of(content: object) -> str:
    """The words of one transcript message, with every other block left behind."""
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return ""
    return "\n".join(
        str(block.get("text") or "")
        for block in content
        if isinstance(block, dict) and block.get("type") == "text"
    )


def last_reply(payload: dict[str, Any]) -> str:
    """The reply that ends this turn, from the payload, else from the transcript's end."""
    message = payload.get("last_assistant_message")
    if isinstance(message, str):
        return message
    raw = payload.get("transcript_path")
    if not isinstance(raw, str):
        return ""
    try:
        with open(raw, "rb") as handle:
            size = handle.seek(0, os.SEEK_END)
            handle.seek(max(0, size - TAIL_BYTES))
            tail = handle.read().decode("utf-8", errors="replace")
    except OSError:
        return ""
    for line in reversed(tail.split("\n")):
        try:
            record = json.loads(line)
        except ValueError:
            continue
        if not isinstance(record, dict) or record.get("type") != "assistant":
            continue
        text = text_of((record.get("message") or {}).get("content"))
        if text.strip():
            return text
    return ""


def _span_text(span: re.Match[str]) -> str:
    """A code span that is one ID stays as that ID. Any other span is code, and it goes."""
    inner = span.group(1).strip()
    return inner if ROW_ID.fullmatch(inner) else " "


def _blocks(text: str) -> list[str]:
    """The paragraphs, list items and table rows of a reply, with fenced code left out."""
    blocks: list[str] = []
    fenced = False
    open_block = False
    for line in text.split("\n"):
        if FENCE.match(line):
            fenced = not fenced
            open_block = False
            continue
        if fenced or not line.strip():
            open_block = False
            continue
        line = CODE_SPAN.sub(_span_text, line)
        table = line.lstrip().startswith("|")
        if open_block and not table and not BLOCK_START.match(line):
            blocks[-1] += " " + line.strip()
            continue
        blocks.append(line.strip())
        open_block = not table
    return blocks


def _words(text: str) -> int:
    return sum(1 for word in WORD.findall(text) if word.lower() not in JOINERS)


def _excerpt(unit: str) -> str:
    return unit if len(unit) <= EXCERPT else unit[: EXCERPT - 3] + "..."


def _bare_ids(unit: str) -> list[str]:
    """Each ID of one sentence or cell that is not in parentheses after two words or more, and
    not right after an example marker."""
    glossed = [
        (span.start(), span.end())
        for span in PARENS.finditer(unit)
        if _words(unit[: span.start()]) >= 2
    ]
    bare: list[str] = []
    for found in ROW_ID.finditer(unit):
        inside = any(start < found.start() < end for start, end in glossed)
        example = EXAMPLE.search(unit[: found.start()]) is not None
        if not inside and not example and found.group() not in bare:
            bare.append(found.group())
    return bare


# A finding: the flagged token, and the line that names it.
Finding = tuple[str, str]


def _sentence_findings(block: str) -> list[Finding]:
    out: list[Finding] = []
    for sentence in SENTENCE_END.split(block):
        shown = _excerpt(sentence)
        out += [(row, f'"{row}" has no words before it in: {shown}') for row in _bare_ids(sentence)]
    return out


def _row_findings(row: str) -> list[Finding]:
    """The findings of one table row. A cell that is one ID is the ID column of a described row.

    A pointer cell holds no ID, so its line is its token.
    """
    cells = [cell.strip(" *_") for cell in row.strip().strip("|").split("|")]
    out: list[Finding] = []
    for at, cell in enumerate(cells):
        if POINTER.match(cell):
            line = f"the table cell points at another row: {_excerpt(cell)}"
            out.append((line, line))
        if not ROW_ID.fullmatch(cell):
            out += _sentence_findings(cell)
        elif not any(_words(other) >= 2 for i, other in enumerate(cells) if i != at):
            out.append((cell, f'"{cell}" has no words in its table row: {_excerpt(row)}'))
    return out


def _all_findings(text: str) -> list[Finding]:
    out: list[Finding] = []
    for block in _blocks(text):
        if not block.startswith("|"):
            out += _sentence_findings(block)
        elif not TABLE_RULE.match(block):
            out += _row_findings(block)
    return out


def flagged(text: str) -> list[str]:
    """The tokens of every finding of a reply, sorted and each once."""
    return sorted({token for token, _ in _all_findings(text)})


def findings(text: str) -> list[str]:
    """What the row ID rule refuses in a reply, one line per ID and place, in reply order."""
    unique = list(dict.fromkeys(line for _, line in _all_findings(text)))
    extra = len(unique) - MAX_FINDINGS
    return unique if extra <= 0 else [*unique[:MAX_FINDINGS], f"and {extra} more"]
