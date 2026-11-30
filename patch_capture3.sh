#!/usr/bin/env bash
# patch_capture3 : vidéo + bandeau/contrôles superposés dans la capture
set -euo pipefail
cd "$(dirname "$0")"
W=app/src/main/java/com/lite/iptv/Web.kt
if grep -q 'compositeVideo' "$W" 2>/dev/null; then
  echo "Patch déjà appliqué."; exit 0
fi
[ -f "$W" ] || { echo "Web.kt introuvable"; exit 1; }
if git rev-parse --git-dir >/dev/null 2>&1 && ! git diff --quiet; then
  echo "Des modifications non commitées existent. Fais un commit d'abord."; exit 1
fi

python3 - <<'PY'
import pathlib, re, sys
W = pathlib.Path("app/src/main/java/com/lite/iptv/Web.kt")
s = W.read_text(encoding="utf-8")

NEW = '''    /** Vidéo + interface : si une vidéo est affichée, on superpose le bandeau sur l'image vidéo. */
    fun capture(): ByteArray? {
        val act = top?.get() ?: return null
        if (act.isFinishing || act.isDestroyed) return null
        val win = act.window ?: return null
        val dv = win.decorView
        if (dv.width <= 0 || dv.height <= 0) return null
        val tv = findTexture(dv)
        if (tv != null) return compositeVideo(dv, tv)
        return pixelCopy(win, dv.width, dv.height)
    }

    private fun compositeVideo(dv: android.view.View, tv: android.view.TextureView): ByteArray? {
        val video = tv.bitmap ?: return null
        val w = dv.width
        val h = dv.height
        // 1. Interface seule, sans fond : la vidéo doit rester visible dessous
        val ui = android.graphics.Bitmap.createBitmap(w, h, android.graphics.Bitmap.Config.ARGB_8888)
        val latch = CountDownLatch(1)
        val failed = AtomicInteger(0)
        Handler(Looper.getMainLooper()).post {
            val saved = ArrayList<Pair<android.view.View, android.graphics.drawable.Drawable?>>()
            try {
                clearBackgrounds(dv, saved)
                dv.draw(android.graphics.Canvas(ui))
            } catch (_: Throwable) {
                failed.set(1)
            } finally {
                for ((v, bg) in saved) v.background = bg
                latch.countDown()
            }
        }
        if (!latch.await(4, TimeUnit.SECONDS) || failed.get() != 0) { ui.recycle(); return null }
        // 2. Vidéo à sa place, puis interface par-dessus
        val res = android.graphics.Bitmap.createBitmap(w, h, android.graphics.Bitmap.Config.ARGB_8888)
        try {
            val c = android.graphics.Canvas(res)
            val a = IntArray(2)
            val b = IntArray(2)
            tv.getLocationInWindow(a)
            dv.getLocationInWindow(b)
            val x = (a[0] - b[0]).toFloat()
            val y = (a[1] - b[1]).toFloat()
            c.drawBitmap(video, null, android.graphics.RectF(x, y, x + tv.width, y + tv.height), null)
            c.drawBitmap(ui, 0f, 0f, null)
            return toJpeg(res)
        } finally {
            ui.recycle()
            res.recycle()
        }
    }

    private fun clearBackgrounds(v: android.view.View, saved: MutableList<Pair<android.view.View, android.graphics.drawable.Drawable?>>) {
        if (v.background != null) {
            saved.add(Pair(v, v.background))
            v.background = null
        }
        if (v is android.view.ViewGroup) {
            for (i in 0 until v.childCount) clearBackgrounds(v.getChildAt(i), saved)
        }
    }

    private fun pixelCopy(win: android.view.Window, w: Int, h: Int): ByteArray? {
        val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        try {
            val latch = CountDownLatch(1)
            val res = AtomicInteger(-1)
            PixelCopy.request(win, bmp, PixelCopy.OnPixelCopyFinishedListener { code ->
                res.set(code)
                latch.countDown()
            }, Handler(Looper.getMainLooper()))
            if (!latch.await(4, TimeUnit.SECONDS) || res.get() != PixelCopy.SUCCESS) return null
            return toJpeg(bmp)
        } finally {
            bmp.recycle()
        }
    }

'''

pat = re.compile(r"    /\*\* Si une vidéo[\s\S]*?(?=    private fun readLine\(i: InputStream\))")
found = pat.findall(s)
if len(found) != 1:
    print(f"ÉCHEC : bloc de capture trouvé {len(found)} fois, aucun fichier modifié.")
    sys.exit(1)
s = pat.sub(lambda m: NEW, s)
W.write_text(s, encoding="utf-8")
print("OK : Web.kt modifié (capture vidéo + interface).")
PY

echo "Puis : git add -A && git commit -m 'capture video + bandeau' && git push"
