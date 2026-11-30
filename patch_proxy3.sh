#!/usr/bin/env bash
# patch_proxy3.sh : proxy sans case à cocher, éditable depuis le webif
set -euo pipefail
cd "$(dirname "$0")"
J=app/src/main/java/com/lite/iptv
if grep -q 'px-save' app/src/main/assets/web.html 2>/dev/null; then
  echo "Patch déjà appliqué."; exit 0
fi
[ -f "$J/Net.kt" ] || { echo "Net.kt introuvable : applique patch_proxy.sh d'abord"; exit 1; }
if git rev-parse --git-dir >/dev/null 2>&1 && ! git diff --quiet; then
  echo "Des modifications non commitées existent. Fais un commit d'abord."; exit 1
fi

python3 - <<'PY'
import pathlib, sys
J = pathlib.Path("app/src/main/java/com/lite/iptv")
NET = J / "Net.kt"; MAIN = J / "MainActivity.kt"; WEB = J / "Web.kt"
H = pathlib.Path("app/src/main/assets/web.html")
files = {"net": NET, "main": MAIN, "web": WEB, "html": H}
src = {k: v.read_text(encoding="utf-8") for k, v in files.items()}
errors = []

def rep(key, old, new, label):
    n = src[key].count(old)
    if n != 1:
        errors.append(f"{label} : {n} occurrence(s)")
        return
    src[key] = src[key].replace(old, new)

# 1. Net.kt : le proxy est actif dès qu'une adresse valide est enregistrée
rep("net", '            p.getBoolean("on", false),\n',
    '            p.getString("host", "")?.isNotBlank() == true && p.getInt("port", 0) in 1..65535,\n',
    "Net.cfg enabled")

# 2. MainActivity : la case disparaît (remplacée par la logique ci-dessus)
rep("main", 'text = "Proxy activé (tout le trafic)"; isChecked = c.enabled',
    'text = "Proxy activé (tout le trafic)"; isChecked = true; visibility = android.view.View.GONE',
    "case proxy")

# 3. Web.kt : routes GET/POST /api/proxy et POST /api/proxy/clear
rep("web", '            "/api/play" -> play(body, out)\n',
'''            "/api/play" -> play(body, out)
            "/api/proxy" -> if (method == "GET") {
                val c = Net.cfg()
                json(out, 200, JSONObject().put("host", c.host).put("port", c.port).put("type", c.type)
                    .put("user", c.user).put("hasPass", c.pass.isNotEmpty()).put("active", c.enabled))
            } else {
                val h = body.optString("host").trim()
                val p = body.optInt("port", 0)
                val t = body.optString("type", "http").trim().lowercase()
                val u = body.optString("user").trim()
                if (h.isNotEmpty() && p !in 1..65535) { err(out, 400, "Port invalide"); return }
                if (h.isNotEmpty() && t !in setOf("http", "https", "socks5")) { err(out, 400, "Type inconnu"); return }
                if (t == "socks5" && u.isNotEmpty()) { err(out, 400, "SOCKS5 avec identifiant non pris en charge"); return }
                val old = Net.cfg()
                val pass = when {
                    body.optBoolean("nopass") -> ""
                    body.has("pass") && body.optString("pass").isNotEmpty() -> body.optString("pass")
                    else -> old.pass
                }
                Net.save(Net.Cfg(h.isNotEmpty(), t, h, p, u, pass))
                ok(out)
            }
            "/api/proxy/clear" -> {
                Net.save(Net.Cfg(false, "http", "", 0, "", ""))
                ok(out)
            }
''', "routes proxy")

# 4. web.html : bloc d'édition dans l'onglet Listes
rep("html", "    </section>\n\n    <section id=\"t-ch\" hidden>",
'''      <div class="card" id="pxf" style="margin-top:16px">
        <h3 style="grid-column:1/-1;margin:0">Proxy (tout le trafic)</h3>
        <p class="mu" id="px-st" style="grid-column:1/-1"></p>
        <select id="px-type"><option value="http">HTTP</option><option value="https">HTTPS</option><option value="socks5">SOCKS5</option></select>
        <input id="px-host" placeholder="Adresse (IP ou nom)">
        <input id="px-port" placeholder="Port" inputmode="numeric">
        <input id="px-user" placeholder="Utilisateur (optionnel, pas SOCKS5)">
        <input id="px-pass" type="password" placeholder="Mot de passe (vide = inchangé)">
        <div class="row" style="grid-column:1/-1">
          <button id="px-save" type="button">Enregistrer le proxy</button>
          <button class="sec" id="px-nopass" type="button">Effacer le mot de passe</button>
          <button class="dg" id="px-clear" type="button">Supprimer le proxy</button>
        </div>
      </div>
    </section>

    <section id="t-ch" hidden>''', "bloc html proxy")

# 5. web.html : JavaScript
rep("html", "function showApp(){$('#login').hidden=true;$('#app').hidden=false;loadSources();poll()}",
    "function showApp(){$('#login').hidden=true;$('#app').hidden=false;loadSources();poll();pxLoad()}",
    "showApp")
PXJS = """async function pxLoad(){
  try{
    const c=await api('/api/proxy');
    $('#px-type').value=c.type;$('#px-host').value=c.host;$('#px-port').value=c.port||'';
    $('#px-user').value=c.user;$('#px-pass').value='';
    $('#px-st').textContent=c.active
      ?'Actif : '+c.host+':'+c.port+' ('+c.type+')'+(c.hasPass?', mot de passe enregistré':'')
      :'Aucun proxy : connexion directe';
  }catch(e){}
}
$('#px-save').onclick=async()=>{
  const b={type:$('#px-type').value,host:$('#px-host').value.trim(),
    port:parseInt($('#px-port').value,10)||0,user:$('#px-user').value.trim()};
  const p=$('#px-pass').value; if(p) b.pass=p;
  if(await act('/api/proxy',b)){alert('Proxy enregistré');pxLoad()}
};
$('#px-nopass').onclick=async()=>{
  if(await act('/api/proxy',{nopass:true,host:$('#px-host').value.trim(),
    port:parseInt($('#px-port').value,10)||0,type:$('#px-type').value,user:$('#px-user').value.trim()}))pxLoad()
};
$('#px-clear').onclick=async()=>{
  if(confirm('Supprimer le proxy ? Tout le trafic repassera en direct.')&&await act('/api/proxy/clear',{}))pxLoad()
};
</script></body></html>"""
rep("html", "</script></body></html>", PXJS, "js proxy")

if errors:
    print("ÉCHEC, aucun fichier modifié :")
    for e in errors: print("  - " + e)
    sys.exit(1)

for k, p in files.items():
    p.write_text(src[k], encoding="utf-8")
print("OK : Net.kt, MainActivity.kt, Web.kt, web.html modifiés.")
PY

echo "Puis : git add -A && git commit -m 'proxy editable depuis webif' && git push"
