#!/usr/bin/env bash
# patch_capture.sh : capture d'écran de la TV depuis l'interface web
set -euo pipefail
cd "$(dirname "$0")"
J=app/src/main/java/com/lite/iptv

if grep -q 'shot-go' app/src/main/assets/web.html 2>/dev/null; then
  echo "Patch déjà appliqué."; exit 0
fi
[ -f "$J/Web.kt" ] && [ -f "$J/App.kt" ] && [ -f app/src/main/assets/web.html ] || { echo "Fichiers introuvables"; exit 1; }
if git rev-parse --git-dir >/dev/null 2>&1 && ! git diff --quiet; then
  echo "Des modifications non commitées existent. Fais un commit d'abord."; exit 1
fi

python3 - <<'PY'
import pathlib, sys
J = pathlib.Path("app/src/main/java/com/lite/iptv")
W = J / "Web.kt"; A = J / "App.kt"; H = pathlib.Path("app/src/main/assets/web.html")
src = {"W": W.read_text(encoding="utf-8"), "A": A.read_text(encoding="utf-8"), "H": H.read_text(encoding="utf-8")}
errors = []

def rep(key, old, new, label):
    s = src[key]
    n = s.count(old)
    if n != 1:
        errors.append(f"{label} : {n} occurrence(s)")
        return
    src[key] = s.replace(old, new)

# --- App.kt : suivi de l'activité au premier plan
rep("A", "        Net.init(this)\n",
    "        Net.init(this)\n        registerActivityLifecycleCallbacks(Web.tracker)\n", "App onCreate")

# --- Web.kt : imports
rep("W", "import android.content.Context\n",
    "import android.app.Activity\n"
    "import android.app.Application\n"
    "import android.content.Context\n"
    "import android.graphics.Bitmap\n"
    "import android.os.Bundle\n"
    "import android.os.Handler\n"
    "import android.os.Looper\n"
    "import android.view.PixelCopy\n"
    "import java.io.ByteArrayOutputStream\n"
    "import java.lang.ref.WeakReference\n"
    "import java.util.concurrent.CountDownLatch\n"
    "import java.util.concurrent.TimeUnit\n"
    "import java.util.concurrent.atomic.AtomicInteger\n", "imports Web")

# --- Web.kt : suivi de l'activité + capture
CAPTURE = '''    // ------------------------------------------------------------ Capture écran
    @Volatile private var top: WeakReference<Activity>? = null

    /** Suit l'activité au premier plan, pour la capture. */
    val tracker = object : Application.ActivityLifecycleCallbacks {
        override fun onActivityResumed(a: Activity) { top = WeakReference(a) }
        override fun onActivityPaused(a: Activity) { if (top?.get() === a) top = null }
        override fun onActivityCreated(a: Activity, b: Bundle?) {}
        override fun onActivityStarted(a: Activity) {}
        override fun onActivityStopped(a: Activity) {}
        override fun onActivitySaveInstanceState(a: Activity, b: Bundle) {}
        override fun onActivityDestroyed(a: Activity) {}
    }

    /** Capture la fenêtre Papillo au premier plan, en JPEG. Null si rien n'est visible. */
    fun capture(): ByteArray? {
        val act = top?.get() ?: return null
        if (act.isFinishing || act.isDestroyed) return null
        val win = act.window ?: return null
        val dv = win.decorView
        if (dv.width <= 0 || dv.height <= 0) return null
        val bmp = Bitmap.createBitmap(dv.width, dv.height, Bitmap.Config.ARGB_8888)
        try {
            val latch = CountDownLatch(1)
            val res = AtomicInteger(-1)
            PixelCopy.request(win, bmp, PixelCopy.OnPixelCopyFinishedListener { code ->
                res.set(code)
                latch.countDown()
            }, Handler(Looper.getMainLooper()))
            if (!latch.await(4, TimeUnit.SECONDS) || res.get() != PixelCopy.SUCCESS) return null
            val out = ByteArrayOutputStream(256 * 1024)
            bmp.compress(Bitmap.CompressFormat.JPEG, 85, out)
            return out.toByteArray()
        } finally {
            bmp.recycle()
        }
    }

'''
rep("W", "    private fun readLine(i: InputStream): String? {\n",
    CAPTURE + "    private fun readLine(i: InputStream): String? {\n", "bloc capture")

# --- Web.kt : route
rep("W", '            "/api/play" -> play(body, out)\n',
    '            "/api/play" -> play(body, out)\n'
    '            "/api/screenshot" -> {\n'
    '                val jpg = capture()\n'
    '                if (jpg == null) err(out, 409, "Aucun écran à capturer : ouvrez l\'app sur la TV")\n'
    '                else send(out, 200, "image/jpeg", jpg)\n'
    '            }\n', "route screenshot")

# --- web.html : bouton dans la barre
rep("H", '<button class="sec" data-t="epg">EPG</button></nav>',
    '<button class="sec" data-t="epg">EPG</button><button class="sec" id="shot-go" type="button">📷 Capture TV</button></nav>',
    "bouton nav")

# --- web.html : zone d'affichage
rep("H", "  </main>\n</div>\n",
    '  </main>\n'
    '  <div id="shotbox" class="card" hidden>\n'
    '    <div class="row"><button id="shot-dl" type="button">Télécharger</button>\n'
    '      <button class="sec" id="shot-x" type="button">Fermer</button></div>\n'
    '    <img id="shotimg" alt="Capture TV" style="max-width:100%;border-radius:8px">\n'
    '  </div>\n'
    '</div>\n', "zone capture")

# --- web.html : JavaScript
JS = """$('#shot-go').onclick=async()=>{
  try{
    const r=await fetch('/api/screenshot',{headers:{'X-Token':tok}});
    if(r.status===401){showLogin();return}
    if(!r.ok){const j=await r.json().catch(()=>({}));alert(j.error||'Capture impossible');return}
    const b=await r.blob();
    if(window._shotUrl)URL.revokeObjectURL(window._shotUrl);
    window._shotUrl=URL.createObjectURL(b);
    $('#shotimg').src=window._shotUrl;
    $('#shot-dl').onclick=()=>{const a=document.createElement('a');a.href=window._shotUrl;a.download='papillo-'+Date.now()+'.jpg';a.click()};
    $('#shotbox').hidden=false;
  }catch(e){alert(e.message)}
};
$('#shot-x').onclick=()=>{$('#shotbox').hidden=true};
</script></body></html>"""
rep("H", "</script></body></html>", JS, "js capture")

if errors:
    print("ÉCHEC, aucun fichier modifié :")
    for e in errors: print("  - " + e)
    sys.exit(1)

W.write_text(src["W"], encoding="utf-8")
A.write_text(src["A"], encoding="utf-8")
H.write_text(src["H"], encoding="utf-8")
print("OK : Web.kt, App.kt, web.html modifiés.")
PY

echo "Puis : git add -A && git commit -m 'capture ecran TV' && git push"
