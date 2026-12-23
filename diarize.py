#!/usr/bin/env python3
"""Speaker diarization for the 'Them' track using sherpa-onnx (runs in its own venv).

usage: diarize.py <16k mono s16 wav> <segmentation.onnx> <embedding.onnx> <out.csv> [num_speakers] [threads]
Writes CSV: start,end,speaker (milliseconds).
"""
import csv
import os
import sys
import wave

import numpy as np
import sherpa_onnx

# Clustering threshold when the number of speakers isn't given: higher merges more. It depends on
# the voice model. Measured on six 5-minute excerpts of real earnings calls (Earnings-21, 1 to 5
# speakers each): at sherpa-onnx's default of 0.5 both models split one voice into several
# speakers (14 found where 3 spoke), and these values got the counts right or within one.
THRESHOLDS = {"campplus_sv_en_voxceleb": 0.75, "eres2net_base_sv_zh-cn": 0.8}


def threshold_for(model_path):
    name = os.path.basename(model_path)
    return next((t for key, t in THRESHOLDS.items() if key in name), 0.5)


def main():
    wav, seg_model, emb_model, out = sys.argv[1:5]
    num = int(sys.argv[5]) if len(sys.argv) > 5 and sys.argv[5] else -1
    threads = int(sys.argv[6]) if len(sys.argv) > 6 and sys.argv[6].isdigit() and int(sys.argv[6]) > 0 else 4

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
        clustering=sherpa_onnx.FastClusteringConfig(num_clusters=num, threshold=threshold_for(emb_model)),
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
