"""Reports where the agent docs break their size and readability rules (AGENTS.md, Documentation).

Warnings only: a doc fix should not block a code change. Lists each long sentence with its
line; --summary prints one line per file instead (make check uses it).
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUDGETS = {"AGENTS.md": 1200, "docs/ARCHITECTURE.md": 10000, "docs/PROJECT.md": 6000}
# The rule says about 35 words; the check leaves some slack so it flags only clear cases.
MAX_SENTENCE_WORDS = 40

ABBREVIATIONS = re.compile(r"\b(e\.g|i\.e|etc|vs|approx)\.", re.IGNORECASE)
SENTENCE_END = re.compile(r"(?<=[.!?])\s+(?=[A-Z*`(\"'])")
LIST_ITEM = re.compile(r"^\s*(?:[-*+]|\d+\.)\s+")


def blocks(text):
    """Yields (first line number, text) for each paragraph or list item outside code and tables."""
    current, start, in_code = [], 0, False
    for number, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if stripped.startswith("```"):
            in_code = not in_code
            continue
        prose = not in_code and stripped and not stripped.startswith(("#", "|", "<!--"))
        if not prose or LIST_ITEM.match(line):
            if current:
                yield start, " ".join(current)
            current = []
        if prose:
            if not current:
                start = number
            current.append(LIST_ITEM.sub("", stripped))
    if current:
        yield start, " ".join(current)


def findings(text):
    for line, block in blocks(text):
        protected = ABBREVIATIONS.sub(lambda m: m.group(0).replace(".", "\0"), block)
        for sentence in SENTENCE_END.split(protected):
            sentence = sentence.replace("\0", ".")
            words = len(sentence.split())
            if words > MAX_SENTENCE_WORDS:
                yield line, words, sentence


def main():
    summary = "--summary" in sys.argv[1:]
    for path, budget in BUDGETS.items():
        text = (ROOT / path).read_text()
        words = len(text.split())
        found = list(findings(text))
        budget_note = f"{words:,} words, budget about {budget:,}" + (" (over)" if words > budget else "")
        if summary:
            if words > budget or found:
                print(f"Docs: {path}: {budget_note}; {len(found)} sentences over "
                      f"{MAX_SENTENCE_WORDS} words (python3 scripts/check_docs.py lists them).")
            continue
        print(f"{path}: {budget_note}")
        for line, count, sentence in found:
            preview = " ".join(sentence.split()[:10])
            print(f"  {path}:{line}: {count} words: {preview} …")
    if summary:
        return
    print("\nSentences stay under about 35 words. Over budget, delete what the code already says "
          "or raise the budget, rather than making sentences denser.")


if __name__ == "__main__":
    main()
