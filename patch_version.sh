#!/usr/bin/env bash
# patch_version.sh : version affichée sur la box (toast) et dans le webif
set -euo pipefail
cd "$(dirname "$0")"
J=app/src/main/java/com/lite/iptv
G=app/build.gradle.kts
if grep -q 'versionName = "1.8"' "$G" 2>/dev/null && grep -q 'fun version()' "$J/Web.kt" 2>/dev/null; then
  echo "Patch déjà appliqué."; exit 0
fi
for f in "$G" "$J/Web.kt" "$J/MainActivity.kt" app/src/main/assets/web.html; do
  [ -f "$f" ] || { echo "Fichier introuvable : $f"; exit 1; }
done
if git rev-parse --git-dir >/dev/null 2>&1 && ! git diff --quiet; then
  echo "Des modifications non commitées existent. Fais un commit d'abord."; exit 1
fi

python3 - <<'PY'
import pathlib, re, sys
J = pathlib.Path("app/src/main/java/com/lite/iptv")
files = {
    "gradle": pathlib.Path("app/build.gradle.kts"),
    "web": J / "Web.kt",
    "main": J / "MainActivity.kt",
    "html": pathlib.Path("app/src/main/assets/web.html"),
}
src = {k: v.read_text(encoding="utf-8") for k, v in files.items()}
errors = []

def rep(key, old, new, label):
    n = src[key].count(old)
    if n != 1:
        errors.append(f"{label} : {n} occurrence(s)")
        return
    src[key] = src[key].replace(old, new)

# 1. Numéro de version : 1.7 (8) -> 1.8 (9)
g = src["gradle"]
g2, n1 = re.subn(r"versionCode\s*=\s*\d+", "versionCode = 9", g)
g3, n2 = re.subn(r'versionName\s*=\s*"[^"]*"', 'versionName = "1.8"', g2)
if n1 != 1 or n2 != 1:
    errors.append(f"build.gradle.kts : versionCode={n1}, versionName={n2}")
else:
    src["gradle"] = g3

# 2. Web.kt : fonction version() et champ version dans /api/status
rep("web", "    fun pin(): String = pin\n",
'''    fun pin(): String = pin

    /** Version installée, lue depuis le paquet (rien à maintenir à la main). */
    fun version(): String = try {
        app.packageManager.getPackageInfo(app.packageName, 0).versionName ?: "?"
    } catch (_: Exception) { "?" }
''', "fonction version")
rep("web", '.put("epgRunning", Epg.running).put("epgMsg", epgMsg)',
    '.put("epgRunning", Epg.running).put("epgMsg", epgMsg).put("version", version())',
    "status version")

# 3. MainActivity.kt : affichage au lancement
rep("main", "        db = Db(this)\n        list = findViewById(R.id.list)\n",
'''        db = Db(this)
        list = findViewById(R.id.list)
        try {
            Toast.makeText(this, "Papillo v" + packageManager.getPackageInfo(packageName, 0).versionName, Toast.LENGTH_SHORT).show()
        } catch (_: Exception) {}
''', "toast version")

# 4. web.html : version dans l'en-tête
rep("html", '<span id="st" class="mu"></span></header>',
    '<span id="st" class="mu"></span><span id="ver" class="mu"></span></header>', "span ver")
rep("html", "function showApp(){$('#login').hidden=true;$('#app').hidden=false;loadSources();poll();pxLoad()}",
    "function showApp(){$('#login').hidden=true;$('#app').hidden=false;loadSources();poll();pxLoad();verLoad()}\n"
    "async function verLoad(){try{const s=await api('/api/status');$('#ver').textContent='v'+s.version}catch(e){}}",
    "showApp version")

if errors:
    print("ÉCHEC, aucun fichier modifié :")
    for e in errors: print("  - " + e)
    sys.exit(1)

for k, p in files.items():
    p.write_text(src[k], encoding="utf-8")
print("OK : build.gradle.kts (1.8 / 9), Web.kt, MainActivity.kt, web.html modifiés.")
PY

echo "Puis : git add -A && git commit -m 'version 1.8' && git push"
