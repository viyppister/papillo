package com.lite.iptv

import android.app.Activity
import android.app.Application
import android.content.Context
import android.graphics.Bitmap
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.PixelCopy
import java.io.ByteArrayOutputStream
import java.lang.ref.WeakReference
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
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

    /** Version installée, lue depuis le paquet (rien à maintenir à la main). */
    fun version(): String = try {
        app.packageManager.getPackageInfo(app.packageName, 0).versionName ?: "?"
    } catch (_: Exception) { "?" }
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
    // ------------------------------------------------------------ Capture écran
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
    private fun findTexture(v: android.view.View): android.view.TextureView? {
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

    /** Vidéo + interface : si une vidéo est affichée, on superpose le bandeau sur l'image vidéo. */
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
                    .put("epgRunning", Epg.running).put("epgMsg", epgMsg).put("version", version())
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
            "/api/move" -> {
                val moved = db.moveItem(body.optLong("sid"), body.optLong("id"), body.optBoolean("up"))
                if (moved) ok(out) else err(out, 409, "Impossible de déplacer : déjà en bout de groupe")
            }
            "/api/proxy" -> if (method == "GET") {
                val c = Net.cfg()
                json(out, 200, JSONObject().put("host", c.host).put("port", c.port).put("type", c.type)
                    .put("user", c.user).put("hasPass", c.pass.isNotEmpty()).put("active", c.enabled).put("pinSet", Net.pinSet()))
            } else {
                if (!Net.checkPin(body.optString("ppin"))) { err(out, 403, "Code PIN proxy incorrect"); return }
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
            "/api/proxy/pin" -> {
                val nw = body.optString("new").trim()
                if (nw.isNotEmpty() && !Regex("^[0-9]{4,8}$").matches(nw)) {
                    err(out, 400, "Le code doit faire 4 à 8 chiffres"); return
                }
                if (!Net.setPin(body.optString("ppin"), nw)) err(out, 403, "Code PIN proxy incorrect")
                else ok(out)
            }
            "/api/proxy/clear" -> {
                if (!Net.checkPin(body.optString("ppin"))) { err(out, 403, "Code PIN proxy incorrect"); return }
                Net.save(Net.Cfg(false, "http", "", 0, "", ""))
                ok(out)
            }
            "/api/screenshot" -> {
                val jpg = capture()
                if (jpg == null) err(out, 409, "Aucun écran à capturer : ouvrez l'app sur la TV")
                else send(out, 200, "image/jpeg", jpg)
            }
            else -> err(out, 404, "Introuvable")
        }
    }

    private fun play(body: JSONObject, out: OutputStream) {
        val id = body.optLong("id")
        val r = db.itemById(id)
        if (r == null) { err(out, 404, "Chaîne introuvable"); return }
        val sid = r.first
        val item = r.second
        if (db.lockedUrls(sid).contains(item.url)) { err(out, 403, "Chaîne verrouillée par PIN : ouvrez-la sur la TV"); return }
        if (item.url.startsWith("series://")) { err(out, 400, "Série : ouvrez-la depuis la TV (liste des épisodes)"); return }
        val i = Intent(app, PlayerActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            .putExtra("url", item.url)
            .putExtra("name", item.name)
            .putExtra("tvg", item.tvg)
            .putExtra("logo", item.logo)
            .putExtra("sid", sid)
            .putExtra("query", "")
            .putExtra("vod", Db.isVod(item.group))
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
