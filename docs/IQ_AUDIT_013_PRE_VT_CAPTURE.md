# IQ-AUDIT-013: Pre-VideoToolbox HEVC Access-Unit Capture

Stand: 24.12.2026. Read-only + einmalige Diagnose-Aufnahme mit separatem Branch-Build; **Shipping 6573 wurde danach wiederhergestellt und verifiziert**. Kein Training, keine Bild-/Shader-/Renderer-/MetalFX-/Store-Änderung; Diagnose nur opt-in `px.preVtAuDump=0/1`.

## 1. Durchführung

- Diagnose-Code auf Branch `diag-iq013`: `ios/Pylux/Bridge/VideoDecoder.m` (Parser `px.preVtAuDump`, Capture in `feedSample` unmittelbar vor `VTDecompressionSessionDecodeFrame`) und `lib/src/videoreceiver.c` (`g_iq013_last_frame_index` = `frame_index_cur`). Default aus; keine Änderung an Klassifikation, Mailbox, Decode, PTS, MetalFX, HDR, Store oder Shipping-Prefs.
- Diagnose-Build über PlayNation CI (Run `51675158552`, BUILD SUCCEEDED, Build-Nummer 6573, gleiche Bundle-ID `com.playnation.app.H73JD7H62N`), zsign mit vorhandenem Profil/Zertifikat, In-Place-Update. Original signierte 6573-IPA vorher gesichert (SHA256 `105E5ED0EA108037E3233260D2D146006244367083A6E1C7CC74CD4C65205E50`, 31.214.219 Bytes; unsigned Backup 14.552.424 Bytes separat).
- Capture mit `px.preVtAuDump=1` vor Verbindungsaufbau, ~5 s nach Streamstart Dump vorhanden (12-s-Start am ersten IDR); danach `px.preVtAuDump=0`, Dump gesichert, Original-6573-IPA installiert, App gestartet, Stream verifiziert.

## 2. Capture-Ergebnis (`dump/meta.json`, `manifest.jsonl`, `access_units.bin`)

| Feld | Wert |
|---|---:|
| Records / Original-AU-Bytes | **586 / 33.480.346 B** |
| Frame-Index | **1..586** (585 Deltas = 1, lückenlos) |
| Dauer / Rate | **9,7702 s / 59,876 AUs/s** |
| Keyframes | 1 (Record 0, NAL-Typ 20 IDR); danach 585× NAL-Typ 1 (TRAIL_R) |
| frames_lost / recovered | **0 / 0** |
| Größe mean/min/max | 57.133,7 / 584 / 176.333 B |
| Ankunftsintervall mean/median/P95/max | 16,658 / 16,260 / 28,070 / 52,634 ms |
| Größenlimit | 32 MiB bei 9,77 s erreicht → `complete=false`, `overflow=true` (ehrlich als unvollständig markiert; 586 AUs gültig) |
| Codec-Konfiguration | `codec_config.bin` 103 B (VPS/SPS/PPS separat, nicht als Frame gezählt) |
| Integrität | **OK** (586/586 Offsets lückenlos, alle SHA256 stimmen, 0 Fehler); SHA256 access_units.bin in `au_integrity.json` |

Codec-Config getrennt gespeichert; AU-Datei enthält unveränderte Annex-B-Bytes; Manifest JSONL mit record/offset/payload_size/frame_index/arrival_monotonic_ns/frames_lost/recovered/keyframe/nal_types/slice_type(null, nicht geparst)/sha256. Keine Pairing-Keys/Zugangsdaten/Netzwerkgeheimnisse.

## 3. Unabhängige Auswertung (`ffmpeg_decode.json`, `source_unique_analysis.json`)

FFmpeg decodiert `codec_config.bin + access_units.bin`: **586/586 Frames, 0 Fehler**, 59,876 decoded fps. Auf 342×192-Grausthumbs (gleiche Methode/Schwellen wie IQ-010):

| Schwelle | Duplikate | Anteil | Unique fps |
|---|---:|---:|---:|
| <0,15 Codes | 288 | 49,23 % | 30,50 |
| **<0,35 Codes** | **302 / 585** | **51,62 %** | **29,07** |
| <0,50 | 305 | 52,14 % | 28,76 |
| <1,00 | 309 | 52,82 % | 28,35 |

Mittlere Diff-Codes mean/P50/P95/max = 3,116 / 0,218 / 11,08 / 13,08; Autokorrelation Lag1 **−0,678**, Lag2 **+0,989** → klare 2-Frame-Wiederholungsperiode.

## 4. Vergleich mit iPad-VideoToolbox/Display (`vt_comparison.json`, `cadence_attribution.json`)

| Ebene | Rate / Unique |
|---|---|
| Komprimierte HEVC-AUs vor VT | **59,876 AUs/s** |
| FFmpeg-Decode derselben AUs | **29,07 Unique-Bilder/s** (51,62 % Repeat-Paare <0,35) |
| iPad VideoToolbox Callbacks (Runtime) | ~59,96/s |
| App-Pixelklassifikator `uniqProc` (vor MetalFX) | ~29,98/s |
| Displaystream A (IQ-010) | ~30,09 Unique/s, 49,45 % low |

**Befund:** Die ~30 Unique-Bilder/s sind **bereits im komprimierten HEVC-Eingang vor VideoToolbox** enthalten (2-Frame-Wiederholpaare). Der iPad-Decoder, die App-Duplikatklassifikation, MetalFX, Store und Display sind damit als Ursprung **ausgeschlossen**. Da die AUs lückenlos/verlustfrei sind, liegt die Bildduplikation upstream (PS5-Spiel/Präsentation oder PS5-Remote-Play-Encoder/Transport/Reassembly); die exakte Trennung Spiel vs. Encoder braucht PS5-seitige Pre-Encode-Daten (nicht vorhanden). Kein iPad-Pipeline-Fix kann aus diesem Stream 60 unabhängige Bilder/s machen.

## 5. Wiederherstellung und Status (`go_no_go.json`, `iq013_run3.json`)

- Original signierte 6573-IPA erneut installiert (rc=0), Version **6573** verifiziert, Stream aktiv, Prefs: `chromaPhaseFix=1`, `freeze=0`, `a61Minimal=1`, `scalerMode=1`, `hdrLinear=1`, `easu=0`, `preVtAuDump=0`; Runtime rP50 ≈ 8,38 ms, decFps ≈ 59,99, uniqProc ≈ 29,99/s, thermal 0.
- Diagnose-Code liegt nur auf Branch `diag-iq013`; Shipping-Quelle/6573 unverändert. Gates: production_training/model_training/build_install/new_capture/HDR/ipad/SR **false**; nur Audit abgeschlossen.
- Fazit: Ursache eingegrenzt: **Pre-VT schon 30 fps**. Temporale Rekonstruktion am iPad bringt nichts; nächster echter Hebel nur upstream/PS5-Referenz oder 4K/HDR/Pre-MetalFX-Originalpfad.

