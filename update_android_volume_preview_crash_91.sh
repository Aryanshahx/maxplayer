#!/usr/bin/env bash
# Android 1.0.1+90 -> +91 : volume, scrub-preview and crash-hardening fixes
#
# Three reported problems, fixed at their code roots:
#
# 1) VOLUME follows the phone volume again / in-app boost does nothing.
#    The in-app 0..200% scale is only absolute while (a) the Android media
#    stream sits at max and (b) mpv's `volume-max=200` ceiling survives.
#    Both were asserted exactly ONCE per session, and queue-next bypassed
#    them entirely. This patch re-asserts both on every play transition,
#    in every error-recovery path, on queue-next (now routed through the
#    normal _open), and for every audio track.
#
# 2) SEEK-BAR PREVIEW loads very slowly.
#    The native strip builder extracted all 36 frames before Dart got the
#    directory, writing each JPEG straight to its final name (half-written
#    files), and re-extracting everything when a strip was incomplete.
#    Now: the directory is handed to Dart after frame 0, frames are
#    written atomically (tmp + rename), existing frames are kept, and the
#    Dart bubble kicks off generation on scrub if it has not started.
#
# 3) CRASH-RATE hardening (Play "user-perceived crashes" > 1.09%).
#    Auditable crash risks removed: two racing engine opens (queue-next
#    vs _open) now share one generation-guarded path; engine calls after
#    a superseded/disposed open are dropped; full-resolution frame grabs
#    (4K bitmaps, OOM on low-end devices) are replaced with scaled-only
#    grabs; volume-key holds no longer hammer SharedPreferences.
#    NOTE: the Play crash metric is a rolling window — it falls as the
#    fixed build replaces the old one, it does not drop overnight. For
#    the exact top stack trace: Play Console -> Android vitals ->
#    Crashes, and that stack is what pinpoints any remaining crash.
#
# Usage — run from your repository root:
#   bash update_android_volume_preview_crash_91.sh --check   # dry run, writes nothing
#   bash update_android_volume_preview_crash_91.sh           # apply (backs up first)
#
# After applying:
#   flutter pub get
#   flutter analyze --no-fatal-infos
#   flutter test
#   git add -A
#   git commit -m "1.0.1+91: absolute volume re-asserted, instant scrub preview, crash hardening"
#   git push origin main
set -euo pipefail
command -v python3 >/dev/null || { echo 'Python 3 is required'; exit 1; }
python3 - "$@" <<'FIX91_PY'
import pathlib, re, shutil, sys, datetime

CHECK = "--check" in sys.argv[1:]
root = pathlib.Path.cwd()

PLAYER = root / "lib/screens/player_screen_impl.dart"
APPVOL = root / "lib/utils/app_volume.dart"
AUDIOP  = root / "lib/utils/audio_player.dart"
MAIN_KT = root / "android/app/src/main/kotlin/com/hypertechlabs/maxplayer/MainActivity.kt"
PUBSPEC = root / "pubspec.yaml"

for f in (PLAYER, APPVOL, AUDIOP, MAIN_KT):
    if not f.exists():
        sys.exit(f"error: {f.relative_to(root)} not found — run from the repo root")

player = PLAYER.read_text()
appvol = APPVOL.read_text()
audio  = AUDIOP.read_text()
kt     = MAIN_KT.read_text()

# ---- idempotency guard ----------------------------------------------------
if "_openGen" in player or "scaledFrameAt" in kt:
    sys.exit("error: this patch is already applied (markers found) — nothing to do")

def rep(text, old, new, label, count=1):
    n = text.count(old)
    if n != count:
        sys.exit(f"error: anchor '{label}' found {n}x (expected {count}x) — "
                 f"file layout differs from expected, nothing written")
    return text.replace(old, new)

# ============================ player_screen_impl.dart =======================
# A1: generation counter field
player = rep(player,
    "  bool _volumeMaxArmed = false;\n",
    "  /// Guards _open against superseded async completions (queue-next\n"
    "  /// racing a normal open): only the newest generation may touch\n"
    "  /// the engine after an await. (Replaces the old one-shot\n"
    "  /// _volumeMaxArmed flag: the ceiling is now re-asserted on every\n"
    "  /// play transition, so no latch is needed.)\n"
    "  int _openGen = 0;\n",
    "A1 openGen field")

# A2: capture generation + drop stale completions
player = rep(player,
    "    CrashLog.crumb('player.open', {'path': path});\n"
    "    _volumeMaxArmed = false;\n"
    "    try {\n"
    "      await _player.open(_mediaFor(path), play: true);\n",
    "    CrashLog.crumb('player.open', {'path': path});\n"
    "    final gen = ++_openGen;\n"
    "    try {\n"
    "      await _player.open(_mediaFor(path), play: true);\n"
    "      if (!mounted || gen != _openGen) return; // superseded/disposed mid-open\n",
    "A2 open generation guard")

# A3: playing-transition hedge -> re-assert EVERY play (was one-shot)
player = rep(player,
    "        if (!_volumeMaxArmed) {\n"
    "          _volumeMaxArmed = true;\n"
    "          unawaited(_mpvSet('volume-max', '200').then((_) => _applyVolume()));\n"
    "        }\n",
    "        unawaited(\n"
    "          _mpvSet('volume-max', '200').then((_) {\n"
    "            _applyVolume();\n"
    "            // Re-assert the device stream at max on every play: the\n"
    "            // user may have lowered it via the shade/Bluetooth panel\n"
    "            // since the player opened, which silently re-caps the\n"
    "            // in-app scale at the system level (the +90 regression).\n"
    "            unawaited(NativeBridge.maxOutMediaVolume());\n"
    "          }),\n"
    "        );\n",
    "A3 play-transition volume re-assert")

# A4: recovery paths must re-apply ceiling + gain (were _ready=true only)
player = rep(player,
    "          setState(() => _ready = true);\n"
    "          _emitSnack('Trailer: switched to compatible quality');\n",
    "          setState(() => _ready = true);\n"
    "          unawaited(_mpvSet('volume-max', '200').then((_) => _applyVolume()));\n"
    "          _emitSnack('Trailer: switched to compatible quality');\n",
    "A4a trailer recovery volume")

player = rep(player,
    "        await _player.open(_mediaFor(_currentPath), play: true);\n"
    "        unawaited(_player.setRate(_settings.playbackRate));\n"
    "        if (mounted) setState(() => _ready = true);\n"
    "        return;\n"
    "      } catch (e2) {\n",
    "        await _player.open(_mediaFor(_currentPath), play: true);\n"
    "        unawaited(_player.setRate(_settings.playbackRate));\n"
    "        if (mounted) setState(() => _ready = true);\n"
    "        unawaited(_mpvSet('volume-max', '200').then((_) => _applyVolume()));\n"
    "        return;\n"
    "      } catch (e2) {\n",
    "A4b software-decode recovery volume")

player = rep(player,
    "        unawaited(_player.setRate(_settings.playbackRate));\n"
    "        if (mounted) setState(() => _ready = true);\n"
    "        return;\n"
    "      } catch (e3) {\n",
    "        unawaited(_player.setRate(_settings.playbackRate));\n"
    "        if (mounted) setState(() => _ready = true);\n"
    "        unawaited(_mpvSet('volume-max', '200').then((_) => _applyVolume()));\n"
    "        return;\n"
    "      } catch (e3) {\n",
    "A4c UA-fallback recovery volume")

# A5: queue-next routes through _open (was bare open: no volume ceiling,
#     no thumb strip, racing the normal open path)
player = rep(player,
    "      _title = asset?.title ?? 'Video';\n"
    "      if (mounted) setState(() {});\n"
    "      await _player.open(Media(file.path), play: true);\n"
    "      unawaited(_player.setRate(_settings.playbackRate));\n",
    "      _trailerAudioUrl = null;\n"
    "      _title = asset?.title ?? 'Video';\n"
    "      if (mounted) setState(() {});\n"
    "      // Route through _open (was a bare _player.open): queue-next now\n"
    "      // gets the volume-max ceiling, gain re-apply, generation guard\n"
    "      // and thumb-strip generation exactly like a normal open.\n"
    "      await _open(file.path, offerResume: false);\n",
    "A5 queue-next via _open")

# A6: scrub bubble kicks strip generation if not started / not ready
player = rep(player,
    "  String? _scrubThumbPath(double fraction) {\n"
    "    final dir = _thumbStripDir;\n"
    "    if (dir == null) return null;\n",
    "  String? _scrubThumbPath(double fraction) {\n"
    "    final dir = _thumbStripDir;\n"
    "    if (dir == null) {\n"
    "      // Strip not ready yet (still generating, or this file arrived\n"
    "      // via queue-next): kick generation now so frames appear\n"
    "      // mid-drag instead of the bubble staying blank all scrub.\n"
    "      if (!widget.isStream) unawaited(_ensureThumbStrip(_currentPath));\n"
    "      return null;\n"
    "    }\n",
    "A6 scrub kicks thumb strip")

# A7: bubble decode capped at display size (instant frame swaps)
player = rep(player,
    "                      fit: BoxFit.cover,\n"
    "                      gaplessPlayback: true,\n",
    "                      fit: BoxFit.cover,\n"
    "                      gaplessPlayback: true,\n"
    "                      cacheWidth: 260,\n",
    "A7 bubble cacheWidth")

# ============================ app_volume.dart ===============================
# B1: debounced prefs writes (volume-key holds fired dozens/sec)
appvol = rep(appvol,
    "  bool _loaded = false;\n",
    "  bool _loaded = false;\n"
    "  Timer? _saveTimer;\n",
    "B1 save timer field")

appvol = rep(appvol,
    "  Future<void> _save() async {\n"
    "    try {\n"
    "      final p = await SharedPreferences.getInstance();\n"
    "      await p.setDouble(_kLevel, level);\n"
    "      await p.setBool(_kMuted, muted);\n"
    "    } catch (_) {\n"
    "      // Persistence is best-effort; volume still works in-session.\n"
    "    }\n"
    "  }\n",
    "  Future<void> _save() async {\n"
    "    // Debounced: hardware-key holds and swipe drags fire dozens of\n"
    "    // steps a second; a SharedPreferences write per notch caused\n"
    "    // jank mid-drag. 400ms of quiet = one write.\n"
    "    _saveTimer?.cancel();\n"
    "    _saveTimer = Timer(const Duration(milliseconds: 400), () async {\n"
    "      try {\n"
    "        final p = await SharedPreferences.getInstance();\n"
    "        await p.setDouble(_kLevel, level);\n"
    "        await p.setBool(_kMuted, muted);\n"
    "      } catch (_) {\n"
    "        // Persistence is best-effort; volume still works in-session.\n"
    "      }\n"
    "    });\n"
    "  }\n",
    "B2 debounced _save")

# ============================ audio_player.dart =============================
# C1: every track re-maxs the device stream (was engine-create only)
audio = rep(audio,
    "      await _mpvSetProp(p, 'volume-max', '200');\n"
    "      currentIndex = index;\n",
    "      await _mpvSetProp(p, 'volume-max', '200');\n"
    "      unawaited(NativeBridge.maxOutMediaVolume());\n"
    "      currentIndex = index;\n",
    "C1 audio per-track stream max")

# ============================ MainActivity.kt ===============================
# D1: handler replies as soon as the strip directory exists (frame 0),
#     remaining frames keep generating on the executor thread.
kt = rep(kt,
    '                "thumbStripEnsure" -> {\n'
    '                    val p = call.argument<String>("path")\n'
    '                    executor.execute {\n'
    '                        val dir = thumbStripEnsureSync(p)\n'
    '                        mainHandler.post { result.success(dir) }\n'
    '                    }\n'
    '                }\n',
    '                "thumbStripEnsure" -> {\n'
    '                    val p = call.argument<String>("path")\n'
    '                    executor.execute {\n'
    '                        // Reply as soon as the strip directory exists\n'
    '                        // (after frame 0); the remaining frames keep\n'
    '                        // generating here and appear mid-scrub. Before\n'
    '                        // this, Dart waited for all 36 extractions.\n'
    '                        var replied = false\n'
    '                        val ready: (String?) -> Unit = { d ->\n'
    '                            if (!replied) {\n'
    '                                replied = true\n'
    '                                mainHandler.post { result.success(d) }\n'
    '                            }\n'
    '                        }\n'
    '                        try {\n'
    '                            thumbStripEnsureSync(p, ready)\n'
    '                        } catch (_: Throwable) {\n'
    '                            ready(null)\n'
    '                        }\n'
    '                    }\n'
    '                }\n',
    "D1 thumbStripEnsure early reply")

# D2: rewrite the strip builder (atomic writes, keep existing frames,
#     scaled-only grabs — no full-resolution fallback bitmaps)
NEW_STRIP_FN = '''    private fun thumbStripEnsureSync(path: String?, onReady: (String?) -> Unit) {
        if (path.isNullOrEmpty() || path.startsWith("http")) {
            onReady(null)
            return
        }
        val src = File(path)
        if (!src.exists()) {
            onReady(null)
            return
        }
        val count = 36
        val dir = File(cacheDir, "thumbstrip_" + md5(path))
        var replied = false
        fun replyOnce() {
            if (!replied) {
                replied = true
                onReady(dir.absolutePath)
            }
        }
        var retriever: MediaMetadataRetriever? = null
        try {
            if (dir.isDirectory) {
                val have =
                    dir.listFiles()?.count { it.name.endsWith(".jpg") } ?: 0
                if (have >= count) {
                    dir.setLastModified(System.currentTimeMillis())
                    replyOnce()
                    return
                }
            }
            val r = MediaMetadataRetriever()
            retriever = r
            r.setDataSource(path)
            val durMs = r.extractMetadata(
                MediaMetadataRetriever.METADATA_KEY_DURATION
            )?.toLongOrNull() ?: 0L
            if (durMs <= 0L) {
                onReady(null)
                return
            }
            dir.mkdirs()
            for (i in 0 until count) {
                val outFile = File(dir, "f_%03d.jpg".format(i))
                if (outFile.exists() && outFile.length() > 0) {
                    if (i == 0) replyOnce()
                    continue
                }
                val us = durMs * 1000L * i / (count - 1)
                val thumb = scaledFrameAt(r, us, 160, 90)
                if (thumb != null) {
                    // Atomic write: Dart never decodes a half-written JPEG.
                    val tmp = File(dir, "f_%03d.jpg.tmp".format(i))
                    FileOutputStream(tmp).use { out ->
                        thumb.compress(Bitmap.CompressFormat.JPEG, 65, out)
                    }
                    thumb.recycle()
                    tmp.renameTo(outFile)
                }
                if (i == 0) replyOnce()
            }
            replyOnce()
            pruneThumbStrips()
        } catch (_: Throwable) {
            if (!replied) onReady(null)
        } finally {
            try { retriever?.release() } catch (_: Throwable) {}
        }
    }

    /**
     * Scaled-only frame grab. The old fallback used getFrameAtTime, which
     * returns a FULL-resolution bitmap (a 4K frame is ~33 MB before the
     * inevitable second scaled copy) — an OOM crash risk on low-end
     * devices. Below API 27 there is no scaled grab, so return null
     * (callers show a placeholder) instead of risking the bitmap.
     */
    private fun scaledFrameAt(
        r: MediaMetadataRetriever,
        us: Long,
        w: Int,
        h: Int,
    ): Bitmap? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O_MR1) return null
        return try {
            r.getScaledFrameAtTime(
                us,
                MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                w,
                h,
            )
        } catch (_: Throwable) {
            null
        }
    }

'''
kt_new, n = re.subn(
    r"    private fun thumbStripEnsureSync\(path: String\?\): String\? \{.*?\n    \}\n",
    NEW_STRIP_FN, kt, count=1, flags=re.S)
if n != 1:
    sys.exit("error: anchor 'D2 thumbStripEnsureSync body' not found — nothing written")
kt = kt_new

# D3: vault thumbnails also scaled-only (same OOM risk)
kt = rep(kt,
    "            val frame = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {\n"
    "                try {\n"
    "                    retriever.getScaledFrameAtTime(\n"
    "                        seekUs,\n"
    "                        MediaMetadataRetriever.OPTION_CLOSEST_SYNC,\n"
    "                        320,\n"
    "                        180,\n"
    "                    )\n"
    "                } catch (_: Throwable) {\n"
    "                    retriever.getFrameAtTime(\n"
    "                        seekUs,\n"
    "                        MediaMetadataRetriever.OPTION_CLOSEST_SYNC,\n"
    "                    )\n"
    "                }\n"
    "            } else {\n"
    "                retriever.getFrameAtTime(\n"
    "                    seekUs,\n"
    "                    MediaMetadataRetriever.OPTION_CLOSEST_SYNC,\n"
    "                )\n"
    "            }\n",
    "            val frame = scaledFrameAt(retriever, seekUs, 320, 180)\n",
    "D3 vault thumbnail scaled-only")

# ============================ pubspec version ===============================
pub = PUBSPEC.read_text()
if re.search(r"^version: 1\.0\.1\+91$", pub, re.M):
    pub_new = pub
    ver_msg = "pubspec already 1.0.1+91 — left as is"
elif re.search(r"^version: 1\.0\.1\+90$", pub, re.M):
    pub_new = re.sub(r"^version: 1\.0\.1\+90$", "version: 1.0.1+91", pub, count=1, flags=re.M)
    ver_msg = "pubspec 1.0.1+90 -> 1.0.1+91"
else:
    pub_new = pub
    ver_msg = "WARNING: pubspec version is not 1.0.1+90 — bump the build number manually"

changed = [(PLAYER, player), (APPVOL, appvol), (AUDIOP, audio), (MAIN_KT, kt), (PUBSPEC, pub_new)]

print("volume/preview/crash fix 1.0.1+91 — anchors verified:")
for f, _ in changed:
    print(f"  {f.relative_to(root)}")
print(f"  {ver_msg}")

if CHECK:
    print("\ndry run only (--check). Re-run without --check to apply.")
    sys.exit(0)

stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
backup = root / ".fix91_backup" / stamp
for f, content in changed:
    dest = backup / f.relative_to(root)
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(f, dest)
    f.write_text(content)
print(f"\nbackup -> .fix91_backup/{stamp}")
print("done. next:")
print("  flutter pub get && flutter analyze --no-fatal-infos && flutter test")
print("  git add -A && git commit -m \"1.0.1+91: absolute volume re-asserted, instant scrub preview, crash hardening\"")
print("  git push origin main")
FIX91_PY
