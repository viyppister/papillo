#!/usr/bin/env bash
# patch_proxypin.sh : code PIN pour modifier / supprimer le proxy (webif + TV)
set -euo pipefail
cd "$(dirname "$0")"
J=app/src/main/java/com/lite/iptv
if grep -q 'pinSet' "$J/Net.kt" 2>/dev/null; then
  echo "Patch déjà appliqué."; exit 0
fi
[ -f "$J/Net.kt" ] && [ -f "$J/Web.kt" ] && [ -f "$J/MainActivity.kt" ] && [ -f app/src/main/assets/web.html ] || { echo "Fichiers introuvables : applique patch_proxy et patch_proxy3 d'abord"; exit 1; }
if git rev-parse --git-dir >/dev/null 2>&1 && ! git diff --quiet; then
  echo "Des modifications non commitées existent. Fais un commit d'abord."; exit 1
fi

python3 - <<'PY'
import pathlib, sys
J = pathlib.Path("app/src/main/java/com/lite/iptv")
files = {
    "net": J / "Net.kt",
    "main": J / "MainActivity.kt",
    "web": J / "Web.kt",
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

# 1. Net.kt : stockage et vérification du code PIN
PIN_FUNS = r'''    /** Code PIN proxy : stocké en SHA-256 + sel, jamais en clair. */
    fun pinSet(): Boolean = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).contains("pinh")

    private fun hashPin(pin: String, salt: String): String {
        val d = java.security.MessageDigest.getInstance("SHA-256")
        return d.digest((salt + ":" + pin).toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
    }

    /** Vrai si aucun code n'est défini, ou si le code donné est correct. */
    fun checkPin(pin: String): Boolean {
        val p = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val salt = p.getString("pins", null) ?: return true
        val h = p.getString("pinh", null) ?: return true
        return java.security.MessageDigest.isEqual(
            hashPin(pin, salt).toByteArray(), h.toByteArray()
        )
    }

    /** Définit (ou supprime si newPin est vide) le code. Faux si le code courant est incorrect. */
    fun setPin(current: String, newPin: String): Boolean {
        if (!checkPin(current)) return false
        val e = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
        if (newPin.isEmpty()) {
            e.remove("pinh").remove("pins")
        } else {
            val salt = java.util.UUID.randomUUID().toString()
            e.putString("pins", salt).putString("pinh", hashPin(newPin, salt))
        }
        e.apply()
        return true
    }

'''
rep("net", "    /** Client HTTP partagé.", PIN_FUNS + "    /** Client HTTP partagé.", "Net PIN")

# 2. MainActivity : demander le code avant d'ouvrir le formulaire proxy
rep("main", "    private fun showProxy(after: () -> Unit = {}) {\n",
'''    private fun showProxy(after: () -> Unit = {}) {
        if (!Net.pinSet()) { showProxyForm(after); return }
        val input = EditText(this).apply {
            hint = "Code PIN proxy"
            inputType = android.text.InputType.TYPE_CLASS_NUMBER or
                android.text.InputType.TYPE_NUMBER_VARIATION_PASSWORD
        }
        AlertDialog.Builder(this)
            .setTitle("Code PIN proxy")
            .setView(input)
            .setNegativeButton("Annuler", null)
            .setPositiveButton("OK") { _, _ ->
                if (Net.checkPin(input.text.toString())) showProxyForm(after)
                else Toast.makeText(this, "Code PIN incorrect", Toast.LENGTH_LONG).show()
            }
            .show()
    }

    private fun showProxyForm(after: () -> Unit = {}) {
''', "MainActivity showProxy")

# 3. Web.kt : contrôle du PIN sur enregistrement, effacement, suppression, et route de changement
rep("web", '                val h = body.optString("host").trim()\n',
'''                if (!Net.checkPin(body.optString("ppin"))) { err(out, 403, "Code PIN proxy incorrect"); return }
                val h = body.optString("host").trim()
''', "PIN save")
rep("web", '                val c = Net.cfg()\n                json(out, 200, JSONObject().put("host", c.host)',
    '                val c = Net.cfg()\n                json(out, 200, JSONObject().put("host", c.host)', "noop GET anchor")
rep("web", '.put("active", c.enabled))', '.put("active", c.enabled).put("pinSet", Net.pinSet()))', "GET pinSet")
rep("web", '            "/api/proxy/clear" -> {\n',
'''            "/api/proxy/pin" -> {
                val nw = body.optString("new").trim()
                if (nw.isNotEmpty() && !Regex("^[0-9]{4,8}$").matches(nw)) {
                    err(out, 400, "Le code doit faire 4 à 8 chiffres"); return
                }
                if (!Net.setPin(body.optString("ppin"), nw)) err(out, 403, "Code PIN proxy incorrect")
                else ok(out)
            }
            "/api/proxy/clear" -> {
''', "route pin")
rep("web", '                Net.save(Net.Cfg(false, "http", "", 0, "", ""))\n',
'''                if (!Net.checkPin(body.optString("ppin"))) { err(out, 403, "Code PIN proxy incorrect"); return }
                Net.save(Net.Cfg(false, "http", "", 0, "", ""))
''', "PIN clear")

# 4. web.html : champ code PIN dans le formulaire proxy + gestion du code
rep("html", '<input id="px-pass" type="password" placeholder="Mot de passe (vide = inchangé)">',
    '<input id="px-pass" type="password" placeholder="Mot de passe (vide = inchangé)">\n'
    '        <input id="px-ppin" type="password" inputmode="numeric" placeholder="Code PIN proxy (si défini)">',
    "champ ppin")
rep("html", '<button class="dg" id="px-clear" type="button">Supprimer le proxy</button>',
'''<button class="dg" id="px-clear" type="button">Supprimer le proxy</button>
        </div>
        <div class="row" style="grid-column:1/-1">
          <input id="px-newpin" type="password" inputmode="numeric" maxlength="8" placeholder="Nouveau code PIN (4 à 8 chiffres, vide = supprimer)">
          <button class="sec" id="px-setpin" type="button">Définir le code PIN</button>''',
    "bloc PIN html")
rep("html", "  const p=$('#px-pass').value; if(p) b.pass=p;",
    "  const p=$('#px-pass').value; if(p) b.pass=p;\n  b.ppin=$('#px-ppin').value;", "save ppin")
rep("html", "await act('/api/proxy',{nopass:true,",
    "await act('/api/proxy',{ppin:$('#px-ppin').value,nopass:true,", "nopass ppin")
rep("html", "await act('/api/proxy/clear',{})",
    "await act('/api/proxy/clear',{ppin:$('#px-ppin').value})", "clear ppin")
PINJS = r'''$('#px-setpin').onclick=async()=>{
  const n=$('#px-newpin').value.trim();
  if(n&&!/^\d{4,8}$/.test(n)){alert('Le code doit faire 4 à 8 chiffres');return}
  if(await act('/api/proxy/pin',{ppin:$('#px-ppin').value,new:n})){
    alert(n?'Code PIN défini':'Code PIN supprimé');
    $('#px-newpin').value='';$('#px-ppin').value='';pxLoad()
  }
};
</script></body></html>'''
rep("html", "</script></body></html>", PINJS, "js PIN")

if errors:
    print("ÉCHEC, aucun fichier modifié :")
    for e in errors: print("  - " + e)
    sys.exit(1)

for k, p in files.items():
    p.write_text(src[k], encoding="utf-8")
print("OK : Net.kt, MainActivity.kt, Web.kt, web.html modifiés.")
PY

echo "Puis : git add -A && git commit -m 'code PIN proxy' && git push"
