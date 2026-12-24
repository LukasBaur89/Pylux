#!/usr/bin/env python3
"""IQ-013 pre-VT HEVC access-unit dump validator and FFmpeg reference analyzer.

Offline only. Reads the opt-in diagnostic dump produced by the separate
diagnostic build (px.preVtAuDump=1) from Documents/preVT_AU_dump/:
  access_units.bin, manifest.jsonl, meta.json, codec_config.bin
and writes integrity, cadence and duplicate analysis JSON.

Usage:
  python pre_vt_au_capture.py analyze DUMP_DIR --out OUT_DIR [--ffmpeg ffmpeg]
"""
import argparse, hashlib, json, math, subprocess, sys
from pathlib import Path
import numpy as np

def sha256_bytes(b):
    return hashlib.sha256(b).hexdigest()

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('dump_dir')
    ap.add_argument('--out', required=True)
    ap.add_argument('--ffmpeg', default='ffmpeg')
    a = ap.parse_args()
    d = Path(a.dump_dir); out = Path(a.out); out.mkdir(parents=True, exist_ok=True)
    meta = json.loads((d / 'meta.json').read_text())
    raw = (d / 'access_units.bin').read_bytes()
    cfg = (d / 'codec_config.bin').read_bytes()
    recs = [json.loads(l) for l in (d / 'manifest.jsonl').read_text().splitlines() if l.strip()]
    errors = []; cursor = 0
    for i, r in enumerate(recs):
        if r.get('record') != i: errors.append('record index mismatch at %d' % i)
        if r.get('offset') != cursor: errors.append('offset gap at %d' % i)
        b = raw[r['offset']:r['offset'] + r['payload_size']]
        if len(b) != r['payload_size']: errors.append('short payload at %d' % i)
        if sha256_bytes(b) != r['sha256']: errors.append('sha256 mismatch at %d' % i)
        cursor += r['payload_size']
    if cursor != len(raw): errors.append('trailing bytes')
    dur = float(meta.get('duration_s') or 0.0)
    fs = np.array([r['arrival_monotonic_ns'] for r in recs], dtype=np.int64)
    fi = np.array([r['frame_index'] for r in recs], dtype=np.int64)
    key = np.array([bool(r['keyframe']) for r in recs])
    lost = np.array([r['frames_lost'] for r in recs], dtype=np.int64)
    recov = np.array([bool(r['recovered']) for r in recs])
    deltas_ms = np.diff(fs) / 1e6 if len(fs) > 1 else np.array([])
    idx_deltas = np.diff(fi) & 0xFFFF if len(fi) > 1 else np.array([])
    integrity = {'source':'IQ-013 pre-VT AU dump', 'meta':meta, 'errors':errors, 'ok': len(errors)==0,
                 'record_count':len(recs), 'au_bytes':len(raw), 'codec_config_bytes':len(cfg),
                 'sha256_access_units_bin':sha256_bytes(raw), 'sha256_manifest_jsonl':sha256_bytes((d/'manifest.jsonl').read_bytes()),
                 'sha256_codec_config_bin':sha256_bytes(cfg)}
    (out/'au_integrity.json').write_text(json.dumps(integrity, indent=1))
    seq = {'record_count':len(recs), 'frame_index_first_last':[int(fi[0]),int(fi[-1])] if len(fi) else None,
           'frame_index_deltas_histogram':{str(int(k)):int(v) for k,v in zip(*np.unique(idx_deltas, return_counts=True))} if len(idx_deltas) else {},
           'non_unit_frame_index_deltas':int((idx_deltas != 1).sum()) if len(idx_deltas) else 0,
           'keyframe_count':int(key.sum()), 'keyframe_records':[int(i) for i in np.where(key)[0]],
           'frames_lost_max':int(lost.max()) if len(lost) else 0, 'frames_lost_sum':int(lost.sum()),
           'recovered_count':int(recov.sum()),
           'arrival_interval_ms_mean_median_p95_max':[round(float(np.mean(deltas_ms)),3),round(float(np.median(deltas_ms)),3),round(float(np.percentile(deltas_ms,95)),3),round(float(np.max(deltas_ms)),3)] if len(deltas_ms) else None,
           'capture_duration_s_meta':dur, 'au_rate_by_arrival_s':round((len(recs)-1)/dur,3) if dur>0 else None,
           'au_bytes_mean_min_max':[round(float(np.mean([r['payload_size'] for r in recs])),1),int(min(r['payload_size'] for r in recs)),int(max(r['payload_size'] for r in recs))] if recs else None}
    (out/'frame_index_sequence.json').write_text(json.dumps(seq, indent=1))
    # NAL analysis
    from collections import Counter
    nt = Counter(); nals_per_au = []
    for r in recs:
        ts = r.get('nal_types') or []
        nt.update(int(x) for x in ts); nals_per_au.append(len(ts))
    nal = {'nal_type_counts':{str(k):int(v) for k,v in sorted(nt.items())}, 'nals_per_au_mean':round(float(np.mean(nals_per_au)),3) if nals_per_au else None,
           'has_key_nal_16_21': any(k in nt for k in (16,17,18,19,20,21)), 'slice_type_note':'slice_type not parsed; keyframe derived from NAL types 16..21; config parameters in codec_config.bin'}
    (out/'nal_analysis.json').write_text(json.dumps(nal, indent=1))
    # independent FFmpeg decode: use codec config + AUs; output 342x192 gray for temporal diff (same IQ-010 method)
    stream = out/'stream.hevc'; stream.write_bytes(cfg + raw)
    cmd = [a.ffmpeg, '-v', 'error', '-f', 'hevc', '-i', str(stream), '-vf', 'scale=342:192:flags=area,format=gray', '-vsync', '0', '-f', 'rawvideo', '-']
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    prev = None; diffs = []; n = 0; fs_sz = 342*192
    while True:
        b = p.stdout.read(fs_sz)
        if len(b) < fs_sz: break
        fr = np.frombuffer(b, dtype=np.uint8).reshape(192,342).astype(np.float32)
        if prev is not None: diffs.append(float(np.abs(fr-prev).mean()))
        prev = fr; n += 1
    err = p.stderr.read().decode('utf-8','replace'); rc = p.wait(); p.stdout.close()
    diffarr = np.array(diffs) if diffs else np.array([])
    def thr_stats(th):
        m = diffarr < th
        return {'duplicates':int(m.sum()), 'fraction':round(float(m.mean()),4) if len(m) else None, 'unique_fps':round(float((n-int(m.sum()))/dur),3) if dur>0 else None}
    fh = []
    if len(diffarr) >= 11:
        ma = np.convolve(diffarr, np.ones(11)/11, mode='valid'); hp = diffarr[5:len(diffarr)-5] - ma
        fh = {'hp11_std':float(hp.std()), 'hp11_p95_abs':float(np.percentile(np.abs(hp),95))}
    ff = {'decoded_frames':n, 'errors':len([l for l in err.splitlines() if l.strip()]) + (0 if rc==0 else 1),
          'ffmpeg_rc':rc, 'duration_s':dur, 'decoded_fps':round(float((n-1)/dur),3) if dur>0 else None,
          'thumbnail_diff_mean_median_p95_max':[round(float(diffarr.mean()),4),round(float(np.median(diffarr)),4),round(float(np.percentile(diffarr,95)),4),round(float(diffarr.max()),4)] if len(diffarr) else None,
          'threshold_counts':{str(t):thr_stats(t) for t in (0.15,0.35,0.5,1.0)},
          'diff_autocorr_lag1_lag2':[round(float(np.corrcoef(diffarr[:-l],diffarr[l:])[0,1]),3) for l in (1,2)] if len(diffarr)>3 else None,
          'diff_flicker':fh, 'method':'FFmpeg decode of captured Annex-B AUs to 342x192 gray; mean abs consecutive diff; same thresholds as IQ-010'}
    (out/'ffmpeg_decode.json').write_text(json.dumps(ff, indent=1))
    (out/'source_unique_analysis.json').write_text(json.dumps({'au_records':len(recs),'au_rate_by_arrival_s':seq['au_rate_by_arrival_s'],
        'ffmpeg_decoded_frames':n,'ffmpeg_unique_fps_thr0.35':ff['threshold_counts']['0.35']['unique_fps'],
        'ffmpeg_unique_fps_thr0.15':ff['threshold_counts']['0.15']['unique_fps'],
        'ffmpeg_duplicate_fraction_thr0.35':ff['threshold_counts']['0.35']['fraction'],
        'note':'Source uniqueness measured on independently decoded captured AUs, and AU cadence measured on raw AU records.'}, indent=1))
    print('IQ013_ANALYZE_DONE', len(recs), n, ff['threshold_counts']['0.35'], ff['errors'])
if __name__ == '__main__': main()
