#!/usr/bin/env python3
"""Merge whisper.cpp CSV output from the two tracks into one labelled transcript.

- "You" = mic track, "Them" = system audio track
- drops "You" lines that are just the meeting audio leaking into the mic (echo)
- optionally splits "Them" into Them 1, Them 2, ... using a speaker CSV from diarize.py
- inserts bookmarks (bookmarks.tsv: <ms>\t<note>)

Stdlib only.
"""
import argparse
import csv
import difflib
import os
import re
import sys


def ts(ms):
    s = max(0, int(ms)) // 1000
    return f"{s // 3600:02d}:{s // 60 % 60:02d}:{s % 60:02d}"


def read_segments(path):
    segs = []
    if not path or not os.path.exists(path):
        return segs
    with open(path, newline="", encoding="utf-8") as f:
        for r in csv.DictReader(f):
            text = " ".join(r["text"].replace(">>", " ").split())
            # skip empty output and whisper's non-speech tags like [BLANK_AUDIO] / (music)
            if not re.sub(r"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*", "", text).strip(" .,!?-"):
                continue
            segs.append({"start": int(r["start"]), "end": int(r["end"]), "text": text})
    return segs


def read_bookmarks(path):
    marks = []
    if path and os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            for line in f:
                ms, _, note = line.rstrip("\n").partition("\t")
                if ms.strip().isdigit():
                    marks.append((int(ms), note.strip()))
    return sorted(marks)


def words(text):
    return re.findall(r"\w+", text.lower())


def is_echo(you, them_segs, window_ms=2500):
    """True if this mic segment mostly repeats what the meeting audio said at the same time."""
    near = [t for t in them_segs
            if t["start"] - window_ms <= you["end"] and t["end"] + window_ms >= you["start"]]
    if not near:
        return False
    yw = words(you["text"])
    if len(yw) < 2:
        return False
    tw = words(" ".join(t["text"] for t in near))
    ratio = difflib.SequenceMatcher(None, yw, tw, autojunk=False).find_longest_match(0, len(yw), 0, len(tw)).size
    covered = sum(1 for w in yw if w in set(tw)) / len(yw)
    return ratio / len(yw) >= 0.6 or (covered >= 0.8 and len(yw) >= 4)


def assign_speakers(them_segs, path):
    """Label each 'Them' segment with the diarized speaker it overlaps most."""
    turns = []
    if path and os.path.exists(path):
        with open(path, newline="") as f:
            for r in csv.DictReader(f):
                turns.append((int(r["start"]), int(r["end"]), r["speaker"]))
    if len({t[2] for t in turns}) < 2:
        return
    order = {}
    for seg in them_segs:
        best, best_ov = None, 0
        for s, e, spk in turns:
            ov = min(e, seg["end"]) - max(s, seg["start"])
            if ov > best_ov:
                best, best_ov = spk, ov
        if best is not None:
            order.setdefault(best, len(order) + 1)
            seg["label"] = f"Them {order[best]}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--you")
    ap.add_argument("--them")
    ap.add_argument("--speakers")
    ap.add_argument("--bookmarks")
    a = ap.parse_args()

    you, them = read_segments(a.you), read_segments(a.them)
    marks = read_bookmarks(a.bookmarks)

    kept = [y for y in you if not is_echo(y, them)]
    if len(kept) < len(you):
        print(f"  removed {len(you) - len(kept)} echoed line(s) from the mic track", file=sys.stderr)
    for y in kept:
        y["label"] = "You"
    for t in them:
        t["label"] = "Them"
    assign_speakers(them, a.speakers)

    items = [(s["start"], 1, s["label"], s["text"]) for s in kept + them]
    items += [(ms, 0, "★", note) for ms, note in marks]
    items.sort()

    # Merge consecutive segments from the same speaker into paragraphs, but start a new one
    # after a pause or once a paragraph gets long, so a single presenter stays readable.
    ends = {(x["start"], x["text"]): x["end"] for x in kept + them}
    paras, last_end = [], 0
    for start, _, label, text in items:
        if (label != "★" and paras and paras[-1][1] == label
                and start - last_end < 2500 and start - paras[-1][0] < 90_000):
            paras[-1][2].append(text)
        else:
            paras.append([start, label, [text]])
        last_end = ends.get((start, text), start)

    with open(a.out, "w", encoding="utf-8") as f:
        if marks:
            f.write("Bookmarks:\n")
            for ms, note in marks:
                f.write(f"  [{ts(ms)}] {note or '(no note)'}\n")
            f.write("\n")
        for start, label, texts in paras:
            if label == "★":
                f.write(f"[{ts(start)}] ★ Bookmark: {texts[0] or '(no note)'}\n\n")
            else:
                f.write(f"[{ts(start)}] {label}: {' '.join(texts)}\n\n")


if __name__ == "__main__":
    main()
