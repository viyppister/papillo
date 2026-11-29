#!/usr/bin/env bash
set -euo pipefail
PKG=app/src/main/java/com/lite/iptv
[ -f "$PKG/Epg.kt" ] || { echo "Lancez ce script a la racine du repository (apres patch_epg.sh)"; exit 1; }

python3 - <<'PY'
import re
PKG = "app/src/main/java/com/lite/iptv/"

# 1) Epg.kt : suppression de la regex des crochets (incompatible possible avec Android) -> fonction manuelle
p = PKG + "Epg.kt"
s = open(p, encoding="utf-8").read()
if "fun stripBrackets" not in s:
    lines = s.split("\n")
    out = []
    for l in lines:
        if l.startswith("    private val brackets"):
            continue
        out.append(l)
    s = "\n".join(out)
    s = s.replace('s = brackets.replace(s, " ")', 's = stripBrackets(s)')
    func = '''    private fun stripBrackets(s: String): String {
        val sb = StringBuilder(s.length)
        var depth = 0
        for (c in s) {
            if (c == '[' || c == '(' || c == '{') { depth++; sb.append(' ') }
            else if ((c == ']' || c == ')' || c == '}') && depth > 0) depth--
            else if (c == '|') sb.append(' ')
            else if (depth == 0) sb.append(c)
        }
        return sb.toString()
    }

    /** "FR: BEIN'''
    s = s.replace('    /** "FR: BEIN', func, 1)
    open(p, "w", encoding="utf-8").write(s)
    print("Epg.kt corrige")
else:
    print("Epg.kt deja corrige")

# 2) App.kt : enregistre les plantages dans un fichier
p = PKG + "App.kt"
s = open(p, encoding="utf-8").read()
if "crash.txt" not in s:
    s = s.replace("    override fun newImageLoader()", '''    override fun onCreate() {
        super.onCreate()
        val prev = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { t, e ->
            try { java.io.File(filesDir, "crash.txt").writeText(android.util.Log.getStackTraceString(e)) } catch (_: Throwable) {}
            prev?.uncaughtException(t, e)
        }
    }

    override fun newImageLoader()''', 1)
    open(p, "w", encoding="utf-8").write(s)
    print("App.kt corrige")

# 3) MainActivity.kt : affiche le dernier plantage + EPG jamais bloquant
p = PKG + "MainActivity.kt"
s = open(p, encoding="utf-8").read()
if "crash.txt" not in s:
    s = s.replace("        super.onCreate(b)\n        setContentView(R.layout.activity_main)", '''        super.onCreate(b)
        val crash = java.io.File(filesDir, "crash.txt")
        if (crash.exists()) {
            val tv = TextView(this)
            tv.text = "Dernier plantage (photographiez cet ecran) :\\n\\n" + crash.readText().take(2500)
            tv.textSize = 12f
            tv.setPadding(24, 24, 24, 24)
            setContentView(android.widget.ScrollView(this).apply { addView(tv) })
            crash.delete()
            return
        }
        setContentView(R.layout.activity_main)''', 1)
    s = s.replace("setOnClickListener { Epg.update(this, true, say) }",
                  "setOnClickListener { try { Epg.update(this, true, say) } catch (t: Throwable) { epgStatus.text = \"EPG indisponible\" } }", 1)
    s = s.replace("        Epg.updateIfNeeded(this, say)",
                  "        try { Epg.updateIfNeeded(this, say) } catch (t: Throwable) { epgStatus.text = \"EPG indisponible\" }", 1)
    open(p, "w", encoding="utf-8").write(s)
    print("MainActivity.kt corrige")

p = "app/build.gradle.kts"
s = open(p, encoding="utf-8").read()
s = re.sub(r"versionCode = \d+", "versionCode = 4", s)
s = re.sub(r'versionName = "[0-9.]+"', 'versionName = "1.3"', s)
open(p, "w", encoding="utf-8").write(s)
PY

echo "--- Verification ---"
grep -c "stripBrackets" $PKG/Epg.kt
grep -c "crash.txt" $PKG/App.kt $PKG/MainActivity.kt
grep "versionName" app/build.gradle.kts
echo "OK : git add -A && git commit -m 'Fix lancement' && git pull --rebase origin main && git push"
