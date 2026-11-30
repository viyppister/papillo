#!/usr/bin/env bash
# =============================================================================
#  patch_web.sh  -  à lancer à la RACINE du repository (papillo)
#  Interface web de gestion depuis un PC (réseau local) :
#   - listes M3U / Xtream : ajouter, modifier, supprimer, actualiser, envoyer un fichier M3U
#   - chaînes : parcourir, rechercher, masquer / réafficher par lots, favoris, lire sur la TV
#   - groupes : masquer / réafficher
#   - EPG : actualiser et voir l'état
#  Léger : ServerSocket + org.json (inclus dans Android), 2 threads, désactivé par défaut,
#  protégé par un PIN affiché sur la TV. Page HTML unique d'environ 14 Ko, aucun framework.
#  Prérequis : patch_hide.sh déjà appliqué.
# =============================================================================
set -euo pipefail

PKG="app/src/main/java/com/lite/iptv"
RES="app/src/main/res"

[ -f "$PKG/Db.kt" ] || { echo "❌ Lancez ce script à la racine du repository (dossier contenant app/)."; exit 1; }
grep -q "hideChannel" "$PKG/Db.kt" || { echo "❌ Appliquez d'abord patch_hide.sh."; exit 1; }

mkdir -p app/src/main/assets

cat > $PKG/Web.kt <<'EOF_X'
package com.lite.iptv

import android.content.Context
import android.content.Intent
import android.os.Process
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.Inet4Address
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.net.URLDecoder
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * Mini serveur web (réseau local uniquement) pour gérer l'appli depuis un PC.
 *  - Aucune librairie : ServerSocket + org.json (inclus dans Android).
 *  - 2 threads maximum, corps JSON limité à 1 Mo, fichiers M3U envoyés en flux vers le disque.
 *  - Désactivé par défaut ; protégé par un PIN affiché sur la TV (5 essais puis blocage 60 s).
 *  - Les mots de passe Xtream ne sont jamais renvoyés au navigateur.
 */
object Web {
    const val PORT = 8080

    @Volatile var running = false
        private set
    @Volatile private var importing = false
    @Volatile private var importMsg = ""
    @Volatile private var epgMsg = ""

    private var ss: ServerSocket? = null
    private var pool: ExecutorService? = null
    private lateinit var app: Context
    private lateinit var db: Db
    private var pin = ""
    private val tokens = ArrayList<String>()
    private var fails = 0
    private var lockUntil = 0L
    private val rnd = SecureRandom()

    fun pin(): String = pin
    fun newPin(): String = (1000 + SecureRandom().nextInt(9000)).toString()

    fun ip(): String {
        try {
            for (ni in NetworkInterface.getNetworkInterfaces().toList()) {
                if (!ni.isUp || ni.isLoopback) continue
                for (a in ni.inetAddresses.toList()) {
                    if (a is Inet4Address && !a.isLoopbackAddress) {
                        val h = a.hostAddress
                        if (h != null) return h
                    }
                }
            }
        } catch (_: Exception) {
        }
        return "IP-de-la-box"
    }

    @Synchronized
    fun start(ctx: Context, pinCode: String) {
        if (running) return
        app = ctx.applicationContext
        db = Db(app)
        pin = pinCode
        synchronized(tokens) { tokens.clear() }
        fails = 0
        lockUntil = 0
        val s = ServerSocket(PORT, 4)
        ss = s
        pool = Executors.newFixedThreadPool(2)
        running = true
        val t = Thread {
            while (running) {
                try {
                    val c = s.accept()
                    pool?.execute {
                        try { handle(c) } catch (_: Throwable) {} finally { try { c.close() } catch (_: Throwable) {} }
                    }
                } catch (e: Exception) {
                    if (!running) break
                }
            }
        }
        t.isDaemon = true
        t.name = "web"
        t.start()
    }

    @Synchronized
    fun stop() {
        running = false
        try { ss?.close() } catch (_: Exception) {}
        ss = null
        pool?.shutdownNow()
        pool = null
        synchronized(tokens) { tokens.clear() }
    }

    // ----------------------------------------------------------------- HTTP
    private fun readLine(i: InputStream): String? {
        val sb = StringBuilder()
        while (true) {
            val c = i.read()
            if (c < 0) return if (sb.isEmpty()) null else sb.toString()
            if (c == '\n'.code) break
            if (c != '\r'.code) {
                sb.append(c.toChar())
                if (sb.length > 8192) return null
            }
        }
        return sb.toString()
    }

    private fun readFully(i: InputStream, b: ByteArray) {
        var o = 0
        while (o < b.size) {
            val n = i.read(b, o, b.size - o)
            if (n < 0) throw IOException("Connexion interrompue")
            o += n
        }
    }

    private fun send(out: OutputStream, code: Int, type: String, body: ByteArray) {
        val st = when (code) {
            200 -> "OK"; 400 -> "Bad Request"; 401 -> "Unauthorized"; 404 -> "Not Found"
            409 -> "Conflict"; 413 -> "Payload Too Large"; 429 -> "Too Many Requests"; else -> "Error"
        }
        val h = "HTTP/1.1 $code $st\r\nContent-Type: $type\r\nContent-Length: ${body.size}\r\n" +
            "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
        out.write(h.toByteArray(Charsets.ISO_8859_1))
        out.write(body)
        out.flush()
    }

    private fun json(out: OutputStream, code: Int, o: Any) =
        send(out, code, "application/json; charset=utf-8", o.toString().toByteArray(Charsets.UTF_8))

    private fun err(out: OutputStream, code: Int, msg: String) = json(out, code, JSONObject().put("error", msg))
    private fun ok(out: OutputStream) = json(out, 200, JSONObject().put("ok", true))

    private fun parseQuery(q: String): Map<String, String> {
        val m = HashMap<String, String>()
        if (q.isEmpty()) return m
        for (p in q.split('&')) {
            val i = p.indexOf('=')
            if (i > 0) m[URLDecoder.decode(p.substring(0, i), "UTF-8")] = URLDecoder.decode(p.substring(i + 1), "UTF-8")
        }
        return m
    }

    private fun handle(s: Socket) {
        s.soTimeout = 20000
        val ra = s.inetAddress
        // Réseau local uniquement
        if (!(ra.isSiteLocalAddress || ra.isLoopbackAddress || ra.isLinkLocalAddress)) return
        val inp = BufferedInputStream(s.getInputStream(), 8192)
        val out = BufferedOutputStream(s.getOutputStream(), 8192)

        val reqLine = readLine(inp) ?: return
        val parts = reqLine.split(' ')
        if (parts.size < 2) return
        val method = parts[0]
        val target = parts[1]
        var len = 0L
        var token = ""
        var n = 0
        while (true) {
            val h = readLine(inp) ?: return
            if (h.isEmpty()) break
            if (++n > 60) return
            val i = h.indexOf(':')
            if (i > 0) {
                val k = h.substring(0, i).trim().lowercase()
                val v = h.substring(i + 1).trim()
                if (k == "content-length") len = v.toLongOrNull() ?: 0L
                if (k == "x-token") token = v
            }
        }
        val qi = target.indexOf('?')
        val path = if (qi < 0) target else target.substring(0, qi)
        val qs: Map<String, String> = if (qi < 0) HashMap<String, String>() else parseQuery(target.substring(qi + 1))

        try {
            when {
                method == "GET" && (path == "/" || path == "/index.html") ->
                    send(out, 200, "text/html; charset=utf-8", app.assets.open("web.html").use { it.readBytes() })
                method == "POST" && path == "/api/login" -> login(out, inp, len)
                path.startsWith("/api/") -> {
                    if (!authorized(token)) err(out, 401, "Non autorisé") else api(method, path, qs, inp, len, out)
                }
                else -> err(out, 404, "Introuvable")
            }
        } catch (e: Exception) {
            try { err(out, 500, e.message ?: "Erreur") } catch (_: Exception) {}
        }
    }

    // ----------------------------------------------------------------- Auth
    private fun hex(n: Int): String {
        val b = ByteArray(n)
        rnd.nextBytes(b)
        val sb = StringBuilder()
        for (x in b) sb.append(String.format("%02x", x))
        return sb.toString()
    }

    private fun authorized(t: String): Boolean {
        if (t.isEmpty()) return false
        synchronized(tokens) { return t in tokens }
    }

    private fun login(out: OutputStream, inp: InputStream, len: Long) {
        if (len <= 0 || len > 1000) { err(out, 400, "Requête invalide"); return }
        val b = ByteArray(len.toInt())
        readFully(inp, b)
        val given = JSONObject(String(b, Charsets.UTF_8)).optString("pin")
        val now = System.currentTimeMillis()
        synchronized(tokens) {
            if (now < lockUntil) {
                err(out, 429, "Trop d'essais, patientez une minute")
                return
            }
            if (MessageDigest.isEqual(given.toByteArray(), pin.toByteArray())) {
                fails = 0
                val t = hex(16)
                tokens.add(t)
                if (tokens.size > 5) tokens.removeAt(0)
                json(out, 200, JSONObject().put("token", t))
            } else {
                fails++
                if (fails >= 5) { lockUntil = now + 60000; fails = 0 }
                err(out, 401, "PIN incorrect")
            }
        }
    }

    // ------------------------------------------------------------------ API
    private fun ids(b: JSONObject): List<Long> {
        val a = b.optJSONArray("ids") ?: JSONArray()
        return List(a.length()) { a.optLong(it) }
    }

    private fun api(method: String, path: String, qs: Map<String, String>, inp: InputStream, len: Long, out: OutputStream) {
        if (method == "POST" && path == "/api/upload") { upload(qs, inp, len, out); return }
        val body: JSONObject = if (method == "POST" && len > 0) {
            if (len > 1_000_000) { err(out, 413, "Requête trop grosse"); return }
            val b = ByteArray(len.toInt())
            readFully(inp, b)
            JSONObject(String(b, Charsets.UTF_8))
        } else JSONObject()

        when (path) {
            "/api/status" -> json(
                out, 200, JSONObject()
                    .put("importing", importing).put("importMsg", importMsg)
                    .put("epgRunning", Epg.running).put("epgMsg", epgMsg)
            )
            "/api/sources" -> {
                val a = JSONArray()
                for (s in db.sources()) {
                    a.put(
                        JSONObject().put("id", s.id).put("name", s.name).put("type", s.type)
                            .put("url", s.url).put("user", s.user).put("count", db.itemCount(s.id))
                            .put("file", s.url.startsWith("/"))
                    )
                }
                json(out, 200, a)
            }
            "/api/source/add" -> {
                val url = body.optString("url").trim()
                if (url.isEmpty()) { err(out, 400, "URL vide"); return }
                val id = db.addSource(
                    body.optString("name").trim().ifEmpty { "Liste" }, body.optInt("type", 0), url,
                    body.optString("user").trim(), body.optString("pass").trim()
                )
                db.source(id)?.let { startImport(it) }
                json(out, 200, JSONObject().put("id", id))
            }
            "/api/source/update" -> {
                val pass = body.optString("pass")
                db.updateSource(
                    body.optLong("id"), body.optString("name").trim(), body.optString("url").trim(),
                    body.optString("user").trim(), if (pass.isEmpty()) null else pass
                )
                ok(out)
            }
            "/api/source/delete" -> {
                val id = body.optLong("id")
                val s = db.source(id)
                db.deleteSource(id)
                if (s != null && s.url.startsWith(app.filesDir.absolutePath)) File(s.url).delete()
                ok(out)
            }
            "/api/source/refresh" -> {
                val s = db.source(body.optLong("id"))
                if (s == null) err(out, 404, "Liste introuvable")
                else if (!startImport(s)) err(out, 409, "Un import est déjà en cours")
                else ok(out)
            }
            "/api/groups" -> {
                val a = JSONArray()
                for ((n, c, h) in db.groupCounts(qs["sid"]?.toLongOrNull() ?: 0L)) {
                    a.put(JSONObject().put("n", n).put("c", c).put("h", h))
                }
                json(out, 200, a)
            }
            "/api/items" -> {
                val sid = qs["sid"]?.toLongOrNull() ?: 0L
                val g = qs["g"]?.takeIf { it.isNotEmpty() }
                val q = qs["q"] ?: ""
                val only = qs["only"] ?: ""
                val off = qs["off"]?.toIntOrNull() ?: 0
                val lim = (qs["lim"]?.toIntOrNull() ?: 100).coerceIn(1, 200)
                val a = JSONArray()
                for (r in db.webItems(sid, g, q, only, lim, off)) {
                    a.put(JSONObject().put("id", r.id).put("n", r.name).put("g", r.grp).put("f", r.fav).put("h", r.hid))
                }
                json(
                    out, 200, JSONObject()
                        .put("total", if (off == 0) db.webCount(sid, g, q, only) else -1)
                        .put("rows", a)
                )
            }
            "/api/hide" -> {
                db.setHidden(body.optLong("sid"), ids(body), body.optBoolean("hide", true))
                ok(out)
            }
            "/api/hide_match" -> {
                val n = db.setHiddenMatch(
                    body.optLong("sid"), body.optString("g").takeIf { it.isNotEmpty() },
                    body.optString("q"), body.optString("only"), body.optBoolean("hide", true)
                )
                json(out, 200, JSONObject().put("n", n))
            }
            "/api/fav" -> {
                db.setFav(body.optLong("sid"), ids(body), body.optBoolean("fav", true))
                ok(out)
            }
            "/api/group_hide" -> {
                db.setGroupHidden(body.optLong("sid"), body.optString("g"), body.optBoolean("hide", true))
                ok(out)
            }
            "/api/epg/refresh" -> {
                Epg.update(app, true) { m -> epgMsg = m }
                ok(out)
            }
            "/api/play" -> play(body, out)
            else -> err(out, 404, "Introuvable")
        }
    }

    private fun play(body: JSONObject, out: OutputStream) {
        val id = body.optLong("id")
        val r = db.itemById(id)
        if (r == null) { err(out, 404, "Chaîne introuvable"); return }
        val sid = r.first
        val item = r.second
        if (item.url.startsWith("series://")) { err(out, 400, "Série : ouvrez-la depuis la TV (liste des épisodes)"); return }
        val i = Intent(app, PlayerActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            .putExtra("url", item.url)
            .putExtra("name", item.name)
            .putExtra("tvg", item.tvg)
            .putExtra("logo", item.logo)
            .putExtra("sid", sid)
            .putExtra("query", "")
            .putExtra("pos", db.positionOf(sid, id))
        app.startActivity(i)
        ok(out)
    }

    /** Fichier M3U envoyé depuis le PC : copié en flux vers le disque (jamais en mémoire). */
    private fun upload(qs: Map<String, String>, inp: InputStream, len: Long, out: OutputStream) {
        if (len <= 0) { err(out, 400, "Fichier vide"); return }
        if (len > 400L * 1024 * 1024) { err(out, 413, "Fichier trop gros (max 400 Mo)"); return }
        if (app.filesDir.usableSpace < len + 50L * 1024 * 1024) { err(out, 400, "Espace insuffisant sur la box"); return }
        val f = File(app.filesDir, "m3u_" + System.currentTimeMillis() + ".m3u")
        f.outputStream().use { o ->
            val buf = ByteArray(32768)
            var left = len
            while (left > 0) {
                val n = inp.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
                if (n < 0) { f.delete(); throw IOException("Envoi interrompu") }
                o.write(buf, 0, n)
                left -= n
            }
        }
        val sid = qs["sid"]?.toLongOrNull() ?: 0L
        val existing = if (sid > 0) db.source(sid) else null
        if (existing != null) {
            db.updateSource(sid, existing.name, f.absolutePath, "", null, 0)
            if (existing.url.startsWith(app.filesDir.absolutePath)) File(existing.url).delete()
            db.source(sid)?.let { startImport(it) }
        } else {
            val nm = (qs["name"] ?: "").trim().ifEmpty { "Liste " + f.name }
            val id = db.addSource(nm, 0, f.absolutePath, "", "")
            db.source(id)?.let { startImport(it) }
        }
        ok(out)
    }

    private fun startImport(s: Source): Boolean {
        if (importing) return false
        importing = true
        importMsg = "Import de « ${s.name} »…"
        Thread {
            Process.setThreadPriority(Process.THREAD_PRIORITY_BACKGROUND)
            try {
                val n = Importer.load(app, db, s) { c -> importMsg = "Import… $c" }
                importMsg = "« ${s.name} » : $n entrées"
            } catch (e: Exception) {
                importMsg = "Erreur : ${e.message}"
            } finally {
                importing = false
            }
        }.start()
        return true
    }
}
EOF_X

cat > app/src/main/assets/web.html <<'EOF_X'
<!doctype html>
<html lang="fr"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>papillo</title>
<style>
:root{--bg:#14110f;--sf:#221c17;--ac:#ff8a00;--al:#ffb04d;--mu:#c9b8a6;--dk:#1a1005;--bd:#3a2f26}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:#fff;font:15px system-ui,"Segoe UI",Arial,sans-serif}
header{display:flex;align-items:center;gap:16px;padding:10px 20px;background:var(--sf);position:sticky;top:0;z-index:5;flex-wrap:wrap}
h1{margin:0;font-size:22px;color:var(--ac)}
nav{display:flex;gap:6px}
button,select,input{font:inherit}
button{background:var(--ac);color:var(--dk);border:0;border-radius:8px;padding:7px 13px;font-weight:700;cursor:pointer}
button:hover{background:var(--al)}
button.sec{background:#3a2f26;color:#fff}
button.sec:hover{background:#4b3d31}
button.dg{background:#c0392b;color:#fff}
input,select{background:var(--sf);color:#fff;border:1px solid var(--bd);border-radius:8px;padding:7px 10px}
input:focus,select:focus{outline:2px solid var(--ac)}
main{padding:18px 20px;max-width:1300px;margin:auto}
.mu{color:var(--mu)}.err{color:#ff6b5b}
table{width:100%;border-collapse:collapse}
th,td{padding:8px 10px;text-align:left;border-bottom:1px solid var(--bd);vertical-align:middle}
th{color:var(--mu);font-weight:600}
tr.hid td.nm{opacity:.45;text-decoration:line-through}
.row{display:flex;gap:8px;flex-wrap:wrap;align-items:center;margin:10px 0}
.box{max-width:340px;margin:12vh auto;background:var(--sf);padding:26px;border-radius:14px;text-align:center}
.box input{width:100%;font-size:26px;text-align:center;letter-spacing:8px;margin:12px 0}
.cols{display:flex;gap:16px;align-items:flex-start}
#grp{width:280px;max-height:70vh;overflow:auto;background:var(--sf);border-radius:12px;padding:6px;flex:none}
#grp div{display:flex;gap:6px;align-items:center;padding:6px 8px;border-radius:8px;cursor:pointer}
#grp div:hover{background:#2e261f}
#grp div.sel{background:var(--ac);color:var(--dk)}
#grp .gn{flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
#grp .gh{opacity:.5}
#grp button{padding:2px 8px;font-size:12px}
#lst{flex:1;min-width:0}
.tag{font-size:12px;color:var(--mu)}
form.card{background:var(--sf);border-radius:12px;padding:14px;margin-top:16px;display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:10px}
@media(max-width:800px){.cols{flex-direction:column}#grp{width:100%;max-height:30vh}}
</style></head><body>

<div id="login" class="box">
  <h2 style="color:var(--ac);margin:0">&#129419; papillo</h2>
  <p class="mu">Saisissez le PIN affiché sur la TV</p>
  <input id="pin" inputmode="numeric" maxlength="4" autofocus>
  <button id="go">Entrer</button>
  <div id="lerr" class="err"></div>
</div>

<div id="app" hidden>
  <header><h1>&#129419; papillo</h1>
    <nav><button data-t="src">Listes</button><button class="sec" data-t="ch">Chaînes</button><button class="sec" data-t="epg">EPG</button></nav>
    <span id="st" class="mu"></span></header>
  <main>
    <section id="t-src">
      <table><thead><tr><th>Nom</th><th>Type</th><th>Source</th><th>Chaînes</th><th></th></tr></thead><tbody id="srcb"></tbody></table>
      <form class="card" id="sf" onsubmit="return false">
        <h3 id="sft" style="grid-column:1/-1;margin:0">Ajouter une liste</h3>
        <input id="f-name" placeholder="Nom">
        <select id="f-type"><option value="0">M3U (URL)</option><option value="1">Xtream</option></select>
        <input id="f-url" placeholder="URL (http://…)">
        <input id="f-user" placeholder="Utilisateur (Xtream)">
        <input id="f-pass" placeholder="Mot de passe (vide = inchangé)">
        <div class="row" style="grid-column:1/-1">
          <button id="f-save" type="button">Ajouter</button>
          <button class="sec" id="f-cancel" type="button" hidden>Annuler</button>
          <span class="tag">ou</span>
          <button class="sec" id="f-up" type="button">Envoyer un fichier M3U…</button>
          <input type="file" id="f-file" hidden>
        </div>
      </form>
    </section>

    <section id="t-ch" hidden>
      <div class="row">
        <select id="c-src"></select>
        <input id="c-q" placeholder="Rechercher…" size="24">
        <select id="c-only"><option value="">Toutes</option><option value="fav">Favoris</option><option value="hid">Masquées</option></select>
        <span id="c-info" class="mu"></span>
      </div>
      <div class="row" id="bar">
        <button class="sec" data-a="selall">Tout cocher</button>
        <button data-a="hide">Masquer la sélection</button>
        <button class="sec" data-a="show">Réafficher la sélection</button>
        <button data-a="fav">★ Favori +</button>
        <button class="sec" data-a="unfav">★ Favori −</button>
        <button class="dg" data-a="hideall">Masquer tout le résultat</button>
        <button class="sec" data-a="showall">Réafficher tout le résultat</button>
      </div>
      <div class="cols">
        <div id="grp"></div>
        <div id="lst"><table><tbody id="rows"></tbody></table>
          <div class="row"><button class="sec" id="more" hidden>Charger plus</button></div></div>
      </div>
    </section>

    <section id="t-epg" hidden>
      <p class="mu">Source : https://xmltvfr.fr/xmltv/xmltv.xml.gz (mise à jour automatique toutes les 24 h)</p>
      <div class="row"><button id="epg-go">Actualiser l'EPG maintenant</button></div>
      <p id="epg-st"></p>
    </section>
  </main>
</div>

<script>
const $=s=>document.querySelector(s),$$=s=>[...document.querySelectorAll(s)];
let tok=sessionStorage.getItem('t')||'',S={sid:0,g:'',q:'',only:'',off:0,total:0,sel:new Set()},editId=0,wasBusy=false,pt=0,SRC=[];

function el(t,p,...c){
  const e=document.createElement(t);
  if(p)for(const k in p){
    if(k==='on')for(const ev in p.on)e.addEventListener(ev,p.on[ev]);
    else if(k==='cls')e.className=p.cls;
    else e[k]=p[k]}
  for(const x of c)e.append(x);
  return e}

async function api(path,body){
  const o={headers:{'X-Token':tok}};
  if(body!==undefined){o.method='POST';o.headers['Content-Type']='application/json';o.body=JSON.stringify(body)}
  const r=await fetch(path,o);
  if(r.status===401&&path!=='/api/login'){tok='';sessionStorage.removeItem('t');showLogin();throw new Error('Session expirée')}
  const j=await r.json().catch(()=>({}));
  if(!r.ok)throw new Error(j.error||'Erreur '+r.status);
  return j}

async function act(p,b){try{await api(p,b);return true}catch(e){alert(e.message);return false}}

function showLogin(){$('#login').hidden=false;$('#app').hidden=true}
function showApp(){$('#login').hidden=true;$('#app').hidden=false;loadSources();poll()}

$('#go').onclick=async()=>{
  try{const j=await api('/api/login',{pin:$('#pin').value});tok=j.token;sessionStorage.setItem('t',tok);$('#lerr').textContent='';showApp()}
  catch(e){$('#lerr').textContent=e.message}};
$('#pin').addEventListener('keydown',e=>{if(e.key==='Enter')$('#go').click()});

$$('nav button').forEach(b=>b.onclick=()=>{
  $$('nav button').forEach(x=>x.className='sec');b.className='';
  ['src','ch','epg'].forEach(t=>$('#t-'+t).hidden=t!==b.dataset.t);
  if(b.dataset.t==='ch')openCh()});

/* ---------------- Listes ---------------- */
async function loadSources(){
  SRC=await api('/api/sources');
  const tb=$('#srcb');tb.textContent='';
  for(const s of SRC){
    tb.append(el('tr',0,
      el('td',{textContent:s.name}),
      el('td',{textContent:s.type?'Xtream':'M3U'}),
      el('td',{cls:'tag',textContent:s.file?'fichier envoyé':s.url}),
      el('td',{textContent:s.count}),
      el('td',0,
        el('button',{textContent:'Chaînes',on:{click:()=>{S.sid=s.id;$$('nav button')[1].click()}}}),' ',
        el('button',{cls:'sec',textContent:'Actualiser',on:{click:async()=>{if(await act('/api/source/refresh',{id:s.id}))poll()}}}),' ',
        el('button',{cls:'sec',textContent:'Modifier',on:{click:()=>edit(s)}}),' ',
        el('button',{cls:'sec',textContent:'Fichier…',on:{click:()=>{editId=s.id;$('#f-file').click()}}}),' ',
        el('button',{cls:'dg',textContent:'Supprimer',on:{click:()=>del(s)}}))))}}

async function del(s){
  if(!confirm('Supprimer la liste « '+s.name+' » et ses favoris ?'))return;
  if(await act('/api/source/delete',{id:s.id}))loadSources()}

function edit(s){
  editId=s.id;
  $('#sft').textContent='Modifier « '+s.name+' »';
  $('#f-name').value=s.name;$('#f-type').value=s.type;
  $('#f-url').value=s.file?'':s.url;$('#f-user').value=s.user;$('#f-pass').value='';
  $('#f-save').textContent='Enregistrer';$('#f-cancel').hidden=false;
  $('#sf').scrollIntoView()}

function resetForm(){
  editId=0;$('#sft').textContent='Ajouter une liste';
  for(const i of ['name','url','user','pass'])$('#f-'+i).value='';
  $('#f-type').value='0';$('#f-save').textContent='Ajouter';$('#f-cancel').hidden=true}

$('#f-cancel').onclick=resetForm;
$('#f-save').onclick=async()=>{
  const b={name:$('#f-name').value,type:+$('#f-type').value,url:$('#f-url').value,user:$('#f-user').value,pass:$('#f-pass').value};
  let ok;
  if(editId){b.id=editId;ok=await act('/api/source/update',b)}else ok=await act('/api/source/add',b);
  if(ok){resetForm();loadSources();poll()}};

$('#f-up').onclick=()=>$('#f-file').click();
$('#f-file').onchange=async()=>{
  const f=$('#f-file').files[0];if(!f)return;
  const name=$('#f-name').value||f.name.replace(/\.[^.]+$/,'');
  $('#st').textContent='Envoi du fichier…';
  try{
    const r=await fetch('/api/upload?name='+encodeURIComponent(name)+(editId?'&sid='+editId:''),{method:'POST',headers:{'X-Token':tok},body:f});
    const j=await r.json().catch(()=>({}));
    if(!r.ok)throw new Error(j.error||'Erreur '+r.status);
    resetForm();loadSources();poll()
  }catch(e){alert(e.message)}
  $('#f-file').value=''};

/* ---------------- Chaînes ---------------- */
async function openCh(){
  const sel=$('#c-src');sel.textContent='';
  for(const s of SRC)sel.append(el('option',{value:s.id,textContent:s.name}));
  if(!SRC.length){$('#c-info').textContent='Aucune liste';return}
  if(!SRC.some(s=>s.id===S.sid))S.sid=SRC[0].id;
  sel.value=S.sid;S.g='';
  loadGroups();loadItems(true)}

$('#c-src').onchange=e=>{S.sid=+e.target.value;S.g='';loadGroups();loadItems(true)};
let tm;
$('#c-q').oninput=e=>{clearTimeout(tm);tm=setTimeout(()=>{S.q=e.target.value.trim();loadItems(true)},350)};
$('#c-only').onchange=e=>{S.only=e.target.value;loadItems(true)};
$('#more').onclick=()=>loadItems(false);

async function loadGroups(){
  const a=await api('/api/groups?sid='+S.sid),box=$('#grp');
  box.textContent='';
  box.append(el('div',{cls:S.g===''?'sel':'',on:{click:()=>{S.g='';loadGroups();loadItems(true)}}},
    el('span',{cls:'gn',textContent:'★ Toutes les chaînes'})));
  for(const g of a){
    box.append(el('div',{cls:S.g===g.n?'sel':'',on:{click:()=>{S.g=g.n;loadGroups();loadItems(true)}}},
      el('span',{cls:'gn'+(g.h?' gh':''),textContent:g.n,title:g.n}),
      el('span',{cls:'tag',textContent:g.c}),
      el('button',{cls:'sec',textContent:g.h?'Afficher':'Masquer',on:{click:async e=>{
        e.stopPropagation();
        if(await act('/api/group_hide',{sid:S.sid,g:g.n,hide:!g.h}))loadGroups()}}})))}}

async function loadItems(reset){
  if(reset){S.off=0;S.sel.clear();$('#rows').textContent=''}
  const u='/api/items?sid='+S.sid+'&g='+encodeURIComponent(S.g)+'&q='+encodeURIComponent(S.q)+'&only='+S.only+'&off='+S.off+'&lim=100';
  const j=await api(u);
  if(reset)S.total=j.total;
  for(const r of j.rows)$('#rows').append(row(r));
  S.off+=j.rows.length;
  $('#more').hidden=S.off>=S.total;
  $('#c-info').textContent=S.off+' / '+S.total+' chaînes'}

function row(r){
  const cb=el('input',{type:'checkbox',checked:S.sel.has(r.id),on:{change:e=>{if(e.target.checked)S.sel.add(r.id);else S.sel.delete(r.id)}}});
  const nm=el('td',{cls:'nm',textContent:(r.f?'★ ':'')+r.n});
  const fv=el('button',{cls:'sec',textContent:r.f?'★−':'★+',title:'Favori'});
  const hd=el('button',{cls:'sec',textContent:r.h?'Afficher':'Masquer'});
  const tr=el('tr',{cls:r.h?'hid':''},
    el('td',0,cb),nm,el('td',{cls:'tag',textContent:r.g}),
    el('td',0,
      el('button',{cls:'sec',textContent:'▶',title:'Lire sur la TV',on:{click:()=>act('/api/play',{id:r.id})}}),' ',fv,' ',hd));
  fv.onclick=async()=>{if(await act('/api/fav',{sid:S.sid,ids:[r.id],fav:!r.f})){r.f=!r.f;nm.textContent=(r.f?'★ ':'')+r.n;fv.textContent=r.f?'★−':'★+'}};
  hd.onclick=async()=>{if(await act('/api/hide',{sid:S.sid,ids:[r.id],hide:!r.h})){r.h=!r.h;tr.className=r.h?'hid':'';hd.textContent=r.h?'Afficher':'Masquer'}};
  return tr}

$('#bar').onclick=async e=>{
  const a=e.target.dataset.a;if(!a)return;
  if(a==='selall'){$$('#rows input').forEach(c=>{if(!c.checked){c.checked=true;c.dispatchEvent(new Event('change'))}});return}
  if(['hide','show','fav','unfav'].includes(a)){
    const ids=[...S.sel];
    if(!ids.length){alert('Aucune chaîne cochée');return}
    const hideOp=a==='hide'||a==='show';
    const b={sid:S.sid,ids};
    if(hideOp)b.hide=a==='hide';else b.fav=a==='fav';
    if(await act(hideOp?'/api/hide':'/api/fav',b))loadItems(true);
    return}
  const hide=a==='hideall';
  if(!confirm((hide?'Masquer ':'Réafficher ')+S.total+' chaînes (tout le résultat) ?'))return;
  if(await act('/api/hide_match',{sid:S.sid,g:S.g,q:S.q,only:S.only,hide}))loadItems(true)};

/* ---------------- EPG + état ---------------- */
$('#epg-go').onclick=async()=>{if(await act('/api/epg/refresh',{}))poll()};

async function poll(){
  clearTimeout(pt);
  if(!tok)return;
  try{
    const s=await api('/api/status');
    const busy=s.importing||s.epgRunning;
    $('#st').textContent=s.importing?s.importMsg:(s.epgRunning?s.epgMsg:(s.importMsg||''));
    $('#epg-st').textContent=s.epgMsg||'';
    if(wasBusy&&!busy){loadSources();if(!$('#t-ch').hidden){loadGroups();loadItems(true)}}
    wasBusy=busy;
    pt=setTimeout(poll,busy?1200:4000)
  }catch(e){if(tok){$('#st').textContent='Hors ligne…';pt=setTimeout(poll,4000)}}}

if(tok)api('/api/status').then(showApp).catch(showLogin);else showLogin();
</script></body></html>
EOF_X

cat > $RES/layout/activity_main.xml <<'EOF_X'
<?xml version="1.0" encoding="utf-8"?>
<LinearLayout xmlns:android="http://schemas.android.com/apk/res/android"
    android:layout_width="match_parent" android:layout_height="match_parent"
    android:background="@color/bg"
    android:orientation="vertical" android:padding="32dp">

    <LinearLayout
        android:layout_width="wrap_content" android:layout_height="wrap_content"
        android:gravity="center_vertical" android:orientation="horizontal">

        <ImageView
            android:layout_width="56dp" android:layout_height="56dp"
            android:importantForAccessibility="no"
            android:src="@drawable/ic_butterfly" />

        <TextView
            android:layout_width="wrap_content" android:layout_height="wrap_content"
            android:layout_marginStart="14dp"
            android:text="papillo"
            android:textColor="@color/accent" android:textSize="34sp" android:textStyle="bold" />
    </LinearLayout>

    <TextView
        android:layout_width="wrap_content" android:layout_height="wrap_content"
        android:layout_marginTop="2dp"
        android:text="Vos listes IPTV  •  M3U et Xtream"
        android:textColor="@color/muted" android:textSize="14sp" />

    <ListView
        android:id="@+id/list"
        android:layout_width="match_parent" android:layout_height="0dp"
        android:layout_marginTop="18dp" android:layout_weight="1"
        android:divider="@android:color/transparent" android:dividerHeight="8dp"
        android:listSelector="@android:color/transparent"
        android:scrollbars="none" />

    <TextView
        android:id="@+id/status"
        android:layout_width="match_parent" android:layout_height="wrap_content"
        android:paddingTop="10dp" android:paddingBottom="2dp"
        android:textColor="@color/muted" android:textSize="16sp" />

    <TextView
        android:id="@+id/epg_status"
        android:layout_width="match_parent" android:layout_height="wrap_content"
        android:paddingBottom="12dp"
        android:textColor="@color/muted" android:textSize="14sp" />

    <TextView
        android:id="@+id/web_status"
        android:layout_width="match_parent" android:layout_height="wrap_content"
        android:paddingBottom="12dp"
        android:textColor="@color/accent_light" android:textSize="14sp" />

    <LinearLayout
        android:layout_width="match_parent" android:layout_height="wrap_content"
        android:orientation="horizontal">

        <Button
            android:id="@+id/btn_add"
            android:layout_width="wrap_content" android:layout_height="wrap_content"
            android:text="Ajouter une liste" />

        <Button
            android:id="@+id/btn_epg"
            android:layout_width="wrap_content" android:layout_height="wrap_content"
            android:layout_marginStart="12dp"
            android:text="Actualiser EPG" />

        <Button
            android:id="@+id/btn_auto"
            android:layout_width="wrap_content" android:layout_height="wrap_content"
            android:layout_marginStart="12dp"
            android:text="Reprise auto" />

        <Button
            android:id="@+id/btn_web"
            android:layout_width="wrap_content" android:layout_height="wrap_content"
            android:layout_marginStart="12dp"
            android:text="Web" />
    </LinearLayout>
</LinearLayout>
EOF_X

cat > /tmp/dbadd.kt <<'EOF_X'
    // ------------------------------------------------------------------ Interface web
    class Row(val id: Long, val name: String, val grp: String, val fav: Boolean, val hid: Boolean)

    @Synchronized
    fun itemCount(sid: Long): Int {
        readableDatabase.rawQuery("SELECT COUNT(*) FROM items WHERE sid=?", arrayOf(sid.toString())).use {
            return if (it.moveToFirst()) it.getInt(0) else 0
        }
    }

    /** type = -1 : inchangé ; pass = null : inchangé. */
    @Synchronized
    fun updateSource(id: Long, name: String, url: String, user: String, pass: String?, type: Int = -1) {
        val cv = ContentValues()
        cv.put("name", name.ifEmpty { "Liste" })
        cv.put("url", url)
        cv.put("user", user)
        if (pass != null) cv.put("pass", pass)
        if (type >= 0) cv.put("type", type)
        writableDatabase.update("sources", cv, "id=?", arrayOf(id.toString()))
    }

    @Synchronized
    fun groupCounts(sid: Long): List<Triple<String, Int, Boolean>> {
        val r = ArrayList<Triple<String, Int, Boolean>>()
        readableDatabase.rawQuery(
            "SELECT grp, COUNT(*), EXISTS(SELECT 1 FROM hgrp g WHERE g.sid=? AND g.grp=items.grp) FROM items WHERE sid=? GROUP BY grp ORDER BY grp",
            arrayOf(sid.toString(), sid.toString())
        ).use {
            while (it.moveToNext()) r.add(Triple(it.getString(0) ?: "", it.getInt(1), it.getInt(2) != 0))
        }
        return r
    }

    private fun webWhere(sid: Long, group: String?, q: String, only: String, args: ArrayList<String>): String {
        val sb = StringBuilder("FROM items WHERE items.sid=?")
        args.add(sid.toString())
        if (group != null) { sb.append(" AND items.grp=?"); args.add(group) }
        if (q.isNotEmpty()) { sb.append(" AND items.name LIKE ?"); args.add("%$q%") }
        when (only) {
            "fav" -> sb.append(" AND EXISTS(SELECT 1 FROM favs f WHERE f.sid=items.sid AND f.url=items.url)")
            "hid" -> sb.append(" AND EXISTS(SELECT 1 FROM hid h WHERE h.sid=items.sid AND h.url=items.url)")
        }
        return sb.toString()
    }

    @Synchronized
    fun webCount(sid: Long, group: String?, q: String, only: String): Int {
        val args = ArrayList<String>()
        val sql = "SELECT COUNT(*) " + webWhere(sid, group, q, only, args)
        readableDatabase.rawQuery(sql, args.toTypedArray()).use {
            return if (it.moveToFirst()) it.getInt(0) else 0
        }
    }

    @Synchronized
    fun webItems(sid: Long, group: String?, q: String, only: String, limit: Int, offset: Int): List<Row> {
        val args = ArrayList<String>()
        val w = webWhere(sid, group, q, only, args)
        val sql = "SELECT items.id, items.name, items.grp, " +
            "EXISTS(SELECT 1 FROM favs f WHERE f.sid=items.sid AND f.url=items.url), " +
            "EXISTS(SELECT 1 FROM hid h WHERE h.sid=items.sid AND h.url=items.url) " +
            w + " ORDER BY items.id LIMIT $limit OFFSET $offset"
        val r = ArrayList<Row>(limit)
        readableDatabase.rawQuery(sql, args.toTypedArray()).use {
            while (it.moveToNext()) r.add(Row(it.getLong(0), it.getString(1) ?: "", it.getString(2) ?: "", it.getInt(3) != 0, it.getInt(4) != 0))
        }
        return r
    }

    @Synchronized
    fun setHidden(sid: Long, ids: List<Long>, hide: Boolean) {
        if (ids.isEmpty()) return
        val l = ids.joinToString(",")
        val d = writableDatabase
        if (hide) {
            d.execSQL("INSERT INTO hid(sid,url) SELECT DISTINCT sid,url FROM items WHERE sid=$sid AND id IN ($l) AND NOT EXISTS(SELECT 1 FROM hid h WHERE h.sid=items.sid AND h.url=items.url)")
        } else {
            d.execSQL("DELETE FROM hid WHERE sid=$sid AND url IN (SELECT url FROM items WHERE sid=$sid AND id IN ($l))")
        }
    }

    /** Masque / réaffiche d'un coup tout le résultat d'un filtre (groupe, recherche, vue). */
    @Synchronized
    fun setHiddenMatch(sid: Long, group: String?, q: String, only: String, hide: Boolean): Int {
        val args = ArrayList<String>()
        val w = webWhere(sid, group, q, only, args)
        val bind = ArrayList<String>()
        val sql: String
        if (hide) {
            sql = "INSERT INTO hid(sid,url) SELECT DISTINCT items.sid,items.url $w AND NOT EXISTS(SELECT 1 FROM hid h2 WHERE h2.sid=items.sid AND h2.url=items.url)"
            bind.addAll(args)
        } else {
            sql = "DELETE FROM hid WHERE sid=? AND url IN (SELECT items.url $w)"
            bind.add(sid.toString())
            bind.addAll(args)
        }
        val st = writableDatabase.compileStatement(sql)
        for (i in bind.indices) st.bindString(i + 1, bind[i])
        return st.executeUpdateDelete()
    }

    @Synchronized
    fun setFav(sid: Long, ids: List<Long>, fav: Boolean) {
        if (ids.isEmpty()) return
        val l = ids.joinToString(",")
        val d = writableDatabase
        if (fav) {
            d.execSQL("INSERT INTO favs(sid,grp,name,logo,url,tvg) SELECT sid,grp,name,logo,url,tvg FROM items WHERE sid=$sid AND id IN ($l) AND NOT EXISTS(SELECT 1 FROM favs f WHERE f.sid=items.sid AND f.url=items.url)")
        } else {
            d.execSQL("DELETE FROM favs WHERE sid=$sid AND url IN (SELECT url FROM items WHERE sid=$sid AND id IN ($l))")
        }
    }

    @Synchronized
    fun setGroupHidden(sid: Long, grp: String, hide: Boolean) {
        if (hide) {
            hideGroup(sid, grp)
        } else {
            writableDatabase.delete("hgrp", "sid=? AND grp=?", arrayOf(sid.toString(), grp))
        }
    }

    @Synchronized
    fun itemById(id: Long): Pair<Long, Item>? {
        readableDatabase.rawQuery("SELECT sid,name,logo,url,grp,tvg FROM items WHERE id=?", arrayOf(id.toString())).use {
            return if (it.moveToFirst()) Pair(
                it.getLong(0),
                Item(it.getString(1) ?: "", it.getString(2) ?: "", it.getString(3) ?: "", it.getString(4) ?: "", it.getString(5) ?: "")
            ) else null
        }
    }

    /** Position de la chaîne dans la liste « Tout » (chaînes et groupes masqués exclus) pour le zapping. */
    @Synchronized
    fun positionOf(sid: Long, id: Long): Int {
        readableDatabase.rawQuery(
            "SELECT COUNT(*) FROM items WHERE sid=? AND id<? AND NOT EXISTS(SELECT 1 FROM hid h WHERE h.sid=items.sid AND h.url=items.url) AND grp NOT IN (SELECT grp FROM hgrp WHERE sid=?)",
            arrayOf(sid.toString(), id.toString(), sid.toString())
        ).use {
            return if (it.moveToFirst()) it.getInt(0) else 0
        }
    }

EOF_X

python3 - <<'PY'
import re, sys

# ---- Db.kt : fonctions pour l'interface web
p = "app/src/main/java/com/lite/iptv/Db.kt"
s = open(p, encoding="utf-8").read()
if "fun webItems" in s:
    print("• Db.kt déjà à jour")
else:
    marker = "    // ------------------------------------------------------------------------ EPG"
    if marker not in s:
        sys.exit("❌ Db.kt : repère introuvable")
    s = s.replace(marker, open("/tmp/dbadd.kt", encoding="utf-8").read() + marker, 1)
    open(p, "w", encoding="utf-8").write(s)
    print("✔ Db.kt mis à jour")

# ---- MainActivity.kt : bouton Web + rafraîchissement au retour
p = "app/src/main/java/com/lite/iptv/MainActivity.kt"
s = open(p, encoding="utf-8").read()
if "btn_web" in s:
    print("• MainActivity.kt déjà à jour")
else:
    a = '        if (b == null && prefs.getBoolean("auto", true)) resume(prefs)'
    c = '    override fun onDestroy() { super.onDestroy(); io.shutdown() }'
    if a not in s or c not in s:
        sys.exit("❌ MainActivity.kt : repères introuvables")
    web = '''        // Interface web (désactivée par défaut)
        val webBtn = findViewById<Button>(R.id.btn_web)
        val webStatus = findViewById<TextView>(R.id.web_status)
        fun webLabel() {
            webBtn.text = "Web : " + (if (Web.running) "OUI" else "NON")
            webStatus.text = if (Web.running) "Interface web :  http://" + Web.ip() + ":" + Web.PORT + "     PIN : " + Web.pin() else ""
        }
        if (prefs.getBoolean("web", false)) {
            try {
                val saved = prefs.getString("pin", null)
                val pin = if (saved != null) saved else Web.newPin()
                prefs.edit().putString("pin", pin).apply()
                Web.start(this, pin)
            } catch (t: Throwable) {
            }
        }
        webLabel()
        webBtn.setOnClickListener {
            if (Web.running) {
                Web.stop()
                prefs.edit().putBoolean("web", false).apply()
            } else {
                val pin = Web.newPin()
                prefs.edit().putBoolean("web", true).putString("pin", pin).apply()
                try {
                    Web.start(this, pin)
                } catch (t: Throwable) {
                    Toast.makeText(this, "Serveur web impossible : " + t.message, Toast.LENGTH_LONG).show()
                }
            }
            webLabel()
        }

'''
    s = s.replace(a, web + a, 1)
    s = s.replace(c, '''    override fun onResume() {
        super.onResume()
        if (::db.isInitialized) refresh()
    }

''' + c, 1)
    open(p, "w", encoding="utf-8").write(s)
    print("✔ MainActivity.kt mis à jour")
PY

sed -i 's/versionCode = [0-9]*/versionCode = 8/; s/versionName = "[0-9.]*"/versionName = "1.7"/' app/build.gradle.kts

echo ""
echo "--- Vérification ---"
ls -la app/src/main/assets/ | sed 's/^/  /'
grep -c "webItems" $PKG/Db.kt | sed 's/^/webItems (Db) : /'
grep -c "btn_web" $PKG/MainActivity.kt | sed 's/^/btn_web : /'
grep "versionName" app/build.gradle.kts
echo ""
echo "✅ Interface web ajoutée. Étapes suivantes :"
echo "  git add -A && git commit -m 'Interface web' && git pull --rebase origin main && git push"
