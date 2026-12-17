#!/usr/bin/env python3
"""Live speaker labels for subtitles: tells apart the voices in successive speech chunks.

usage: live_speakers.py <embedding.onnx> [num_speakers]   (runs in the diarization venv)

Protocol (stdin/stdout, like parakeet-worker serve): prints "ready", then for each request
(uint32 n, then n float32 samples, 16 kHz mono) prints one line: the speaker number (1, 2, ...)
or 0 if the chunk was too short to tell. n = 0 exits.

Online clustering: each chunk's voice embedding is compared with the running average of every
speaker heard so far; close enough joins that speaker, otherwise a new one starts. Coarser than the
after-the-meeting diarization (a chunk with two voices gets one label), which still runs for -t.
Env: LIVE_SPEAKERS_THRESHOLD (cosine similarity to join a speaker, default 0.5).
"""
import os
import struct
import sys

import numpy as np
import sherpa_onnx

RATE = 16_000
MIN_ANY = 1.0     # seconds: shorter chunks keep the previous label
MIN_NEW = 2.0     # seconds: shorter chunks never start a new speaker


def main():
    model = sys.argv[1]
    max_n = int(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2].isdigit() else 0
    threshold = float(os.environ.get("LIVE_SPEAKERS_THRESHOLD", "0.5"))
    cfg = sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=model, num_threads=2)
    if not cfg.validate():
        sys.exit(f"invalid embedding model: {model}")
    ex = sherpa_onnx.SpeakerEmbeddingExtractor(cfg)
    out = sys.stdout
    out.write("ready\n"); out.flush()

    sums = []   # per speaker: sum of unit embeddings (its direction is the speaker's centroid)
    last = 0
    inp = sys.stdin.buffer
    while True:
        head = inp.read(4)
        if len(head) < 4:
            break
        (n,) = struct.unpack("<I", head)
        if n == 0:
            break
        raw = inp.read(4 * n)
        if len(raw) < 4 * n:
            break
        samples = np.frombuffer(raw, dtype="<f4")
        dur = n / RATE
        if dur < MIN_ANY:
            out.write(f"{last}\n"); out.flush()
            continue
        s = ex.create_stream()
        s.accept_waveform(sample_rate=RATE, waveform=samples)
        s.input_finished()
        if not ex.is_ready(s):
            out.write(f"{last}\n"); out.flush()
            continue
        e = np.asarray(ex.compute(s), dtype=np.float32)
        e /= np.linalg.norm(e) + 1e-9

        best, sim = -1, -1.0
        for i, v in enumerate(sums):
            c = float(np.dot(v / (np.linalg.norm(v) + 1e-9), e))
            if c > sim:
                best, sim = i, c
        full = max_n and len(sums) >= max_n
        if best >= 0 and (sim >= threshold or full or dur < MIN_NEW):
            sums[best] += e
            last = best + 1
        else:
            sums.append(e.copy())
            last = len(sums)
        out.write(f"{last}\n"); out.flush()


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, BrokenPipeError):
        pass
