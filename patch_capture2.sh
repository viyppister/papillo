#!/usr/bin/env bash
# patch_capture2.sh : capture de la vidéo en plein écran (TextureView)
set -euo pipefail
cd "$(dirname "$0")"
if grep -q 'findTexture' app/src/main/java/com/lite/iptv/Web.kt 2>/dev/null; then
  echo "Patch déjà appliqué."; exit 0
fi
if git rev-parse --git-dir >/dev/null 2>&1 && ! git diff --quiet; then
  echo "Des modifications non commitées existent. Fais un commit d'abord."; exit 1
fi

python3 - <<'PY'
import pathlib, sys
W = pathlib.Path("app/src/main/java/com/lite/iptv/Web.kt")
L = pathlib.Path("app/src/main/res/layout/activity_player.xml")
ws = W.read_text(encoding="utf-8"); ls = L.read_text(encoding="utf-8")
errors = []

def rep(s, old, new, label):
    n = s.count(old)
    if n != 1:
        errors.append(f"{label} : {n} occurrence(s)")
        return s
    return s.replace(old, new)

HELPERS = '''    private fun findTexture(v: android.view.View): android.view.TextureView? {
        if (v is android.view.TextureView && v.isAvailable && v.isShown) return v
        if (v is android.view.ViewGroup) {
            for (i in 0 until v.childCount) findTexture(v.getChildAt(i))?.let { return it }
        }
        return null
    }

    private fun toJpeg(b: Bitmap): ByteArray {
        val o = ByteArrayOutputStream(256 * 1024)
        b.compress(Bitmap.CompressFormat.JPEG, 85, o)
        return o.toByteArray()
    }

    /** Si une vidéo est affichée, son image est lue directement (PixelCopy ne la voit pas). */
    fun capture(): ByteArray? {
'''
ws = rep(ws, "    fun capture(): ByteArray? {\n", HELPERS, "entête capture")
ws = rep(ws,
    "        if (dv.width <= 0 || dv.height <= 0) return null\n",
    "        if (dv.width <= 0 || dv.height <= 0) return null\n"
    "        findTexture(dv)?.let { tv -> tv.bitmap?.let { return toJpeg(it) } }\n",
    "lecture vidéo")

ls = rep(ls, "<androidx.media3.ui.PlayerView",
    '<androidx.media3.ui.PlayerView\n        app:surface_type="texture_view"', "PlayerView")
if 'xmlns:app=' not in ls:
    errors.append("xmlns:app absent de activity_player.xml")

if errors:
    print("ÉCHEC, aucun fichier modifié :")
    for e in errors: print("  - " + e)
    sys.exit(1)

W.write_text(ws, encoding="utf-8")
L.write_text(ls, encoding="utf-8")
print("OK : Web.kt et activity_player.xml modifiés.")
PY

echo "Puis : git add -A && git commit -m 'capture video TextureView' && git push"
