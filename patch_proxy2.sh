#!/usr/bin/env bash
# patch_proxy2.sh : bouton Proxy au style de l'app, état affiché, message d'erreur lecteur
set -euo pipefail
cd "$(dirname "$0")"
J=app/src/main/java/com/lite/iptv
M="$J/MainActivity.kt"; P="$J/PlayerActivity.kt"
[ -f "$M" ] && [ -f "$P" ] || { echo "Fichiers introuvables"; exit 1; }
if grep -q 'Proxy : OUI' "$M"; then echo "Patch déjà appliqué."; exit 0; fi
if git rev-parse --git-dir >/dev/null 2>&1 && ! git diff --quiet; then
  echo "Des modifications non commitées existent. Fais un commit d'abord."; exit 1
fi

python3 - <<'PY'
import pathlib, sys
J = pathlib.Path("app/src/main/java/com/lite/iptv")
M = J / "MainActivity.kt"; P = J / "PlayerActivity.kt"
ms = M.read_text(encoding="utf-8"); ps = P.read_text(encoding="utf-8")
errors = []

def rep(s, old, new, label):
    n = s.count(old)
    if n != 1:
        errors.append(f"{label} : {n} occurrence(s)")
        return s
    return s.replace(old, new)

OLD_BTN = """        (findViewById<Button>(R.id.btn_add).parent as ViewGroup).let { row ->
            val px = Button(this).apply { text = "Proxy"; setOnClickListener { showProxy() } }
            row.addView(px, row.indexOfChild(findViewById<Button>(R.id.btn_add)) + 1)
        }
"""
NEW_BTN = """        (findViewById<Button>(R.id.btn_add).parent as ViewGroup).let { row ->
            val add = findViewById<Button>(R.id.btn_add)
            val px = Button(this)
            // Même apparence que « Ajouter une liste » (thème orangé de l'app)
            px.background = add.background?.constantState?.newDrawable()?.mutate() ?: add.background
            px.setTextColor(add.textColors)
            px.textSize = add.textSize / resources.displayMetrics.scaledDensity
            px.typeface = add.typeface
            px.setPadding(add.paddingLeft, add.paddingTop, add.paddingRight, add.paddingBottom)
            px.minHeight = add.minHeight
            px.minimumWidth = add.minimumWidth
            px.layoutParams = add.layoutParams
            fun lbl() {
                val c = Net.cfg()
                px.text = if (c.enabled) "Proxy : OUI" else "Proxy : NON"
            }
            lbl()
            px.setOnClickListener { showProxy { lbl() } }
            row.addView(px, row.indexOfChild(add) + 1)
        }
"""
ms = rep(ms, OLD_BTN, NEW_BTN, "bloc bouton")
ms = rep(ms, "    private fun showProxy() {", "    private fun showProxy(after: () -> Unit = {}) {", "signature showProxy")
ms = rep(ms,
    '                status.text = if (on.isChecked) "Proxy activé : ${host.text}:${port.text}" else "Proxy désactivé"\n',
    '                status.text = if (on.isChecked) "Proxy activé : ${host.text}:${port.text}" else "Proxy désactivé"\n                after()\n',
    "callback après enregistrement")
ps = rep(ps,
    'Toast.makeText(this@PlayerActivity, "Lecture impossible : ${error.errorCodeName}", Toast.LENGTH_LONG).show()',
    'Toast.makeText(this@PlayerActivity, "Lecture impossible : ${error.errorCodeName}" + (if (Net.cfg().enabled) " (proxy activé : vérifie l\'adresse)" else ""), Toast.LENGTH_LONG).show()',
    "message lecteur")

if errors:
    print("ÉCHEC, aucun fichier modifié :")
    for e in errors: print("  - " + e)
    sys.exit(1)

M.write_text(ms, encoding="utf-8")
P.write_text(ps, encoding="utf-8")
print("OK : MainActivity.kt et PlayerActivity.kt modifiés.")
PY

echo "Puis : git add -A && git commit -m 'proxy : style et etat' && git push"
