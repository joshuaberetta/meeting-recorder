#!/usr/bin/env python3
"""Speaker diarization for the 'Them' track using sherpa-onnx (runs in its own venv).

usage: diarize.py <16k mono s16 wav> <segmentation.onnx> <embedding.onnx> <out.csv> [num_speakers]
Writes CSV: start,end,speaker (milliseconds).
"""
import csv
import os
import sys
import wave

import numpy as np
import sherpa_onnx


def main():
    wav, seg_model, emb_model, out = sys.argv[1:5]
    num = int(sys.argv[5]) if len(sys.argv) > 5 and sys.argv[5] else -1
    threads = 4

    with wave.open(wav) as w:
        if w.getframerate() != 16000 or w.getnchannels() != 1 or w.getsampwidth() != 2:
            sys.exit("expected 16 kHz mono 16-bit wav")
        samples = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32) / 32768

    config = sherpa_onnx.OfflineSpeakerDiarizationConfig(
        segmentation=sherpa_onnx.OfflineSpeakerSegmentationModelConfig(
            pyannote=sherpa_onnx.OfflineSpeakerSegmentationPyannoteModelConfig(model=seg_model),
            num_threads=threads,
        ),
        embedding=sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=emb_model, num_threads=threads),
        clustering=sherpa_onnx.FastClusteringConfig(num_clusters=num, threshold=0.5),
        min_duration_on=0.3,
        min_duration_off=0.5,
    )
    if not config.validate():
        sys.exit("invalid diarization config (check model paths)")

    sd = sherpa_onnx.OfflineSpeakerDiarization(config)
    result = sd.process(samples).sort_by_start_time()

    with open(out, "w", newline="") as f:
        wr = csv.writer(f)
        wr.writerow(["start", "end", "speaker"])
        for r in result:
            wr.writerow([int(r.start * 1000), int(r.end * 1000), r.speaker])


if __name__ == "__main__":
    main()
