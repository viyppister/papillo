#!/usr/bin/env bash
# =============================================================================
#  patch_epg.sh  -  à lancer à la RACINE du repository (papillo)
#  - bandeau numéro + nom de chaîne en haut au centre
#  - bandeau EPG en bas (programme en cours + suivant + barre de progression)
#  - EPG XMLTV : https://xmltvfr.fr/xmltv/xmltv.xml.gz
#       * téléchargement + analyse en arrière-plan (streaming, RAM constante)
#       * mise à jour au plus 1 fois / 24 h, requête conditionnelle (ETag)
#       * correspondance des noms de chaînes très tolérante (tvg-id + noms normalisés)
#  Prérequis : fix_keys.sh / patch_zapping.sh déjà appliqué (dispatchKeyEvent présent)
# =============================================================================
set -euo pipefail

PKG="app/src/main/java/com/lite/iptv"
RES="app/src/main/res"

[ -f "$PKG/PlayerActivity.kt" ] || { echo "❌ Lancez ce script à la racine du repository (dossier contenant app/)."; exit 1; }
grep -q "dispatchKeyEvent" "$PKG/PlayerActivity.kt" || { echo "❌ Appliquez d'abord fix_keys.sh (zapping)."; exit 1; }

# =============================================================================
# Db.kt (version 2 : colonne tvg + tables EPG)
# =============================================================================
cat > $PKG/Db.kt <<'EOF'
package com.lite.iptv

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper

data class Source(val id: Long, val name: String, val type: Int, val url: String, val user: String, val pass: String)
data class Item(val name: String, val logo: String, val url: String, val group: String, val tvg: String = "")
class Prog(val ch: String, val start: Long, val stop: Long, val title: String)

/**
 * Chaînes et EPG stockés dans SQLite (disque) : la RAM reste constante.
 * Mode WAL activé : la lecture reste fluide pendant l'import de l'EPG.
 */
class Db(c: Context) : SQLiteOpenHelper(c, "iptv.db", null, 2) {

    init { setWriteAheadLoggingEnabled(true) }

    override fun onCreate(d: SQLiteDatabase) {
        d.execSQL("CREATE TABLE sources(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT,type INTEGER,url TEXT,user TEXT,pass TEXT)")
        d.execSQL("CREATE TABLE items(id INTEGER PRIMARY KEY AUTOINCREMENT,sid INTEGER,grp TEXT,name TEXT,logo TEXT,url TEXT,tvg TEXT DEFAULT '')")
        d.execSQL("CREATE INDEX idx_items ON items(sid,grp)")
        createEpg(d)
    }

    private fun createEpg(d: SQLiteDatabase) {
        d.execSQL("CREATE TABLE IF NOT EXISTS epg(ch TEXT,t0 INTEGER,t1 INTEGER,title TEXT,gen INTEGER)")
        d.execSQL("CREATE INDEX IF NOT EXISTS idx_epg ON epg(ch,t0)")
        d.execSQL("CREATE TABLE IF NOT EXISTS epg_ch(norm TEXT,id TEXT)")
        d.execSQL("CREATE INDEX IF NOT EXISTS idx_epg_ch ON epg_ch(norm)")
    }

    override fun onUpgrade(d: SQLiteDatabase, o: Int, n: Int) {
        if (o < 2) {
            try { d.execSQL("ALTER TABLE items ADD COLUMN tvg TEXT DEFAULT ''") } catch (_: Exception) {}
            createEpg(d)
        }
    }

    // ------------------------------------------------------------ Sources / chaînes
    @Synchronized
    fun sources(): List<Source> {
        val r = ArrayList<Source>()
        readableDatabase.rawQuery("SELECT id,name,type,url,user,pass FROM sources ORDER BY id", null).use {
            while (it.moveToNext()) r += Source(it.getLong(0), it.getString(1), it.getInt(2), it.getString(3), it.getString(4), it.getString(5))
        }
        return r
    }

    @Synchronized
    fun addSource(name: String, type: Int, url: String, user: String, pass: String): Long =
        writableDatabase.insert("sources", null, ContentValues().apply {
            put("name", name); put("type", type); put("url", url); put("user", user); put("pass", pass)
        })

    @Synchronized
    fun deleteSource(id: Long) {
        val d = writableDatabase
        d.delete("items", "sid=?", arrayOf(id.toString()))
        d.delete("sources", "id=?", arrayOf(id.toString()))
    }

    @Synchronized
    fun clearItems(sid: Long) {
        writableDatabase.delete("items", "sid=?", arrayOf(sid.toString()))
    }

    @Synchronized
    fun insert(sid: Long, batch: List<Item>) {
        val d = writableDatabase
        d.beginTransaction()
        try {
            val st = d.compileStatement("INSERT INTO items(sid,grp,name,logo,url,tvg) VALUES(?,?,?,?,?,?)")
            for (i in batch) {
                st.clearBindings()
                st.bindLong(1, sid)
                st.bindString(2, i.group)
                st.bindString(3, i.name)
                st.bindString(4, i.logo)
                st.bindString(5, i.url)
                st.bindString(6, i.tvg)
                st.executeInsert()
            }
            d.setTransactionSuccessful()
        } finally {
            d.endTransaction()
        }
    }

    @Synchronized
    fun groups(sid: Long): List<String> {
        val r = ArrayList<String>()
        readableDatabase.rawQuery("SELECT DISTINCT grp FROM items WHERE sid=? ORDER BY grp", arrayOf(sid.toString())).use {
            while (it.moveToNext()) r += it.getString(0)
        }
        return r
    }

    @Synchronized
    fun count(sid: Long, group: String?, q: String): Int {
        val sb = StringBuilder("SELECT COUNT(*) FROM items WHERE sid=?")
        val args = arrayListOf(sid.toString())
        if (group != null) { sb.append(" AND grp=?"); args += group }
        if (q.isNotEmpty()) { sb.append(" AND name LIKE ?"); args += "%$q%" }
        readableDatabase.rawQuery(sb.toString(), args.toTypedArray()).use {
            return if (it.moveToFirst()) it.getInt(0) else 0
        }
    }

    @Synchronized
    fun items(sid: Long, group: String?, q: String, limit: Int, offset: Int): List<Item> {
        val sb = StringBuilder("SELECT name,logo,url,grp,tvg FROM items WHERE sid=?")
        val args = arrayListOf(sid.toString())
        if (group != null) { sb.append(" AND grp=?"); args += group }
        if (q.isNotEmpty()) { sb.append(" AND name LIKE ?"); args += "%$q%" }
        sb.append(" ORDER BY id LIMIT $limit OFFSET $offset")
        val r = ArrayList<Item>(limit)
        readableDatabase.rawQuery(sb.toString(), args.toTypedArray()).use {
            while (it.moveToNext()) r += Item(
                it.getString(0) ?: "", it.getString(1) ?: "", it.getString(2) ?: "",
                it.getString(3) ?: "", it.getString(4) ?: ""
            )
        }
        return r
    }

    // ------------------------------------------------------------------------ EPG
    @Synchronized
    fun epgCount(): Int {
        readableDatabase.rawQuery("SELECT COUNT(*) FROM epg", null).use {
            return if (it.moveToFirst()) it.getInt(0) else 0
        }
    }

    @Synchronized
    fun epgSetChannels(l: List<Pair<String, String>>) {
        val d = writableDatabase
        d.beginTransaction()
        try {
            d.delete("epg_ch", null, null)
            val st = d.compileStatement("INSERT INTO epg_ch(norm,id) VALUES(?,?)")
            for ((n, id) in l) {
                if (n.isEmpty()) continue
                st.clearBindings()
                st.bindString(1, n)
                st.bindString(2, id)
                st.executeInsert()
            }
            d.setTransactionSuccessful()
        } finally {
            d.endTransaction()
        }
    }

    @Synchronized
    fun epgInsert(l: List<Prog>, gen: Long) {
        val d = writableDatabase
        d.beginTransaction()
        try {
            val st = d.compileStatement("INSERT INTO epg(ch,t0,t1,title,gen) VALUES(?,?,?,?,?)")
            for (p in l) {
                st.clearBindings()
                st.bindString(1, p.ch)
                st.bindLong(2, p.start)
                st.bindLong(3, p.stop)
                st.bindString(4, p.title)
                st.bindLong(5, gen)
                st.executeInsert()
            }
            d.setTransactionSuccessful()
        } finally {
            d.endTransaction()
        }
    }

    /** Supprime les anciennes générations une fois la nouvelle importée (l'ancien EPG reste utilisable pendant l'import). */
    @Synchronized
    fun epgPurge(gen: Long) {
        writableDatabase.delete("epg", "gen<>?", arrayOf(gen.toString()))
    }

    /** Programme en cours + suivant (ou les 2 prochains si rien n'est en cours). */
    @Synchronized
    fun epgNowNext(ch: String, now: Long): List<Prog> {
        val r = ArrayList<Prog>(2)
        readableDatabase.rawQuery(
            "SELECT t0,t1,title FROM epg WHERE ch=? AND t1>? GROUP BY t0 ORDER BY t0 LIMIT 2",
            arrayOf(ch, now.toString())
        ).use {
            while (it.moveToNext()) r += Prog(ch, it.getLong(0), it.getLong(1), it.getString(2) ?: "")
        }
        return r
    }

    /** Trouve l'identifiant XMLTV d'une chaîne : tvg-id d'abord, puis nom normalisé (exact, puis approchant). */
    @Synchronized
    fun epgResolve(tvg: String, name: String): String? {
        val d = readableDatabase
        fun one(sql: String, vararg a: String): String? =
            d.rawQuery(sql, arrayOf(*a)).use { if (it.moveToFirst()) it.getString(0) else null }

        val t = tvg.substringBefore('@').trim()
        if (t.isNotEmpty()) {
            one("SELECT id FROM epg_ch WHERE id COLLATE NOCASE = ? LIMIT 1", t)?.let { return it }
            val nt = Epg.norm(Epg.stripTld(t))
            if (nt.isNotEmpty()) one("SELECT id FROM epg_ch WHERE norm=? LIMIT 1", nt)?.let { return it }
        }
        val n = Epg.norm(name)
        if (n.isEmpty()) return null
        one("SELECT id FROM epg_ch WHERE norm=? LIMIT 1", n)?.let { return it }
        if (n.length >= 4) {
            one(
                "SELECT id FROM epg_ch WHERE length(norm)>=4 AND ? LIKE norm||'%' AND length(?)-length(norm)<=3 ORDER BY length(norm) DESC LIMIT 1",
                n, n
            )?.let { return it }
            one(
                "SELECT id FROM epg_ch WHERE norm LIKE ?||'%' AND length(norm)-length(?)<=3 ORDER BY length(norm) LIMIT 1",
                n, n
            )?.let { return it }
        }
        return null
    }
}
EOF

# =============================================================================
# Epg.kt (téléchargement + analyse XMLTV en streaming)
# =============================================================================
cat > $PKG/Epg.kt <<'EOF'
package com.lite.iptv

import android.content.Context
import android.os.Process
import android.util.Xml
import okhttp3.OkHttpClient
import okhttp3.Request
import org.xmlpull.v1.XmlPullParser
import java.io.BufferedInputStream
import java.io.IOException
import java.io.InputStream
import java.text.Normalizer
import java.util.concurrent.TimeUnit
import java.util.zip.GZIPInputStream

/**
 * EPG XMLTV.
 *  - Format .xml.gz : GZIP est natif Android (aucune librairie), décompression en flux.
 *  - Analyse en streaming (XmlPullParser) : on ne charge jamais le fichier en mémoire.
 *  - On ne garde que les programmes à venir (60 h) : base légère, lecture instantanée.
 *  - Mise à jour au plus 1 fois / 24 h, avec requête conditionnelle (ETag / Last-Modified).
 */
object Epg {
    const val URL = "https://xmltvfr.fr/xmltv/xmltv.xml.gz"
    private const val UA = "Mozilla/5.0 (Linux; Android 13) IPTVLite"
    private const val MIN_INTERVAL_MS = 24L * 3600 * 1000
    private const val HORIZON_S = 60L * 3600
    private const val BATCH = 2000

    @Volatile var running = false

    private val http = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(120, TimeUnit.SECONDS)
        .build()

    // -------------------------------------------------------------- Normalisation
    private val brackets = Regex("\\[[^\\]]*]|\\([^)]*\\)|\\{[^}]*}|\\|[^|]*\\|")
    private val marks = Regex("\\p{Mn}+")
    private val nonAlnum = Regex("[^a-z0-9]+")
    private val suffix = Regex("(fhd|uhd|hd)$")
    private val drop = hashSetOf(
        "fr", "fra", "vf", "vo", "us", "uk", "hd", "fhd", "uhd", "sd", "4k", "8k", "hevc", "h264", "h265",
        "raw", "hq", "lq", "vip", "multi", "backup", "bkp", "1080p", "720p", "2160p", "50fps", "60fps",
        "fps", "fullhd", "ultrahd", "hdtv"
    )

    /** "FR: BEIN SPORTS 1 ᴴᴰ [4K]" et "beIN SPORTS 1" -> "beinsport1". */
    fun norm(raw: String): String {
        var s = Normalizer.normalize(raw, Normalizer.Form.NFKD).lowercase()
        s = s.replace("+", "plus")
        s = brackets.replace(s, " ")
        s = marks.replace(s, "")
        s = nonAlnum.replace(s, " ")
        val sb = StringBuilder()
        for (t in s.split(' ')) if (t.isNotEmpty() && t !in drop) sb.append(t)
        var r = sb.toString()
        if (r.length > 4) r = suffix.replace(r, "")
        return r.replace("sports", "sport")
    }

    /** "TF1.fr" -> "TF1" */
    fun stripTld(id: String): String {
        val i = id.lastIndexOf('.')
        return if (i > 0 && id.length - i <= 4) id.substring(0, i) else id
    }

    // ------------------------------------------------------------------ Dates
    private fun num(s: String, i: Int, n: Int): Int {
        var v = 0
        for (k in i until i + n) {
            val c = s[k]
            if (c < '0' || c > '9') throw NumberFormatException()
            v = v * 10 + (c - '0')
        }
        return v
    }

    private fun days(y0: Int, m: Int, d: Int): Long {
        val y = if (m <= 2) y0 - 1 else y0
        val era = (if (y >= 0) y else y - 399) / 400
        val yoe = y - era * 400
        val doy = (153 * (m + (if (m > 2) -3 else 9)) + 2) / 5 + d - 1
        val doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146097L + doe - 719468
    }

    /** "20261129200000 +0100" -> secondes epoch UTC (0 si invalide). */
    private fun ts(s: String?): Long {
        if (s == null || s.length < 12) return 0
        return try {
            val sec = if (s.length >= 14 && s[12] in '0'..'9') num(s, 12, 2) else 0
            var t = days(num(s, 0, 4), num(s, 4, 2), num(s, 6, 2)) * 86400 +
                num(s, 8, 2) * 3600L + num(s, 10, 2) * 60L + sec
            val i = s.indexOfFirst { it == '+' || it == '-' }
            if (i > 0 && s.length >= i + 5) {
                val off = num(s, i + 1, 2) * 3600L + num(s, i + 3, 2) * 60L
                t -= if (s[i] == '+') off else -off
            }
            t
        } catch (e: Exception) {
            0
        }
    }

    // ------------------------------------------------------------------- API
    fun updateIfNeeded(ctx: Context, say: (String) -> Unit) {
        val pr = ctx.getSharedPreferences("epg", Context.MODE_PRIVATE)
        val age = System.currentTimeMillis() - pr.getLong("last", 0)
        if (age < MIN_INTERVAL_MS) {
            say("EPG : à jour")
            return
        }
        update(ctx, false, say)
    }

    fun update(ctx: Context, force: Boolean, say: (String) -> Unit) {
        if (running) return
        running = true
        val app = ctx.applicationContext
        Thread {
            Process.setThreadPriority(Process.THREAD_PRIORITY_BACKGROUND)
            try {
                doUpdate(app, force, say)
            } catch (e: Exception) {
                say("EPG : erreur (${e.message})")
            } finally {
                running = false
            }
        }.start()
    }

    private fun doUpdate(ctx: Context, force: Boolean, say: (String) -> Unit) {
        val db = Db(ctx)
        val pr = ctx.getSharedPreferences("epg", Context.MODE_PRIVATE)
        val full = force || db.epgCount() == 0
        val rb = Request.Builder().url(URL).header("User-Agent", UA)
        if (!full) {
            pr.getString("etag", null)?.let { rb.header("If-None-Match", it) }
            pr.getString("lm", null)?.let { rb.header("If-Modified-Since", it) }
        }
        say("EPG : téléchargement…")
        http.newCall(rb.build()).execute().use { resp ->
            if (resp.code == 304) {
                pr.edit().putLong("last", System.currentTimeMillis()).apply()
                say("EPG : à jour")
                return
            }
            if (!resp.isSuccessful) throw IOException("HTTP ${resp.code}")
            val n = parse(db, resp.body!!.byteStream(), say)
            pr.edit()
                .putLong("last", System.currentTimeMillis())
                .putString("etag", resp.header("ETag"))
                .putString("lm", resp.header("Last-Modified"))
                .apply()
            say("EPG : prête ($n programmes)")
        }
    }

    private fun parse(db: Db, ins: InputStream, say: (String) -> Unit): Int {
        val bin = BufferedInputStream(ins, 65536)
        bin.mark(2)
        val b1 = bin.read()
        val b2 = bin.read()
        bin.reset()
        // GZIP détecté par ses 2 octets magiques (fonctionne aussi si le serveur envoie du XML brut)
        val src: InputStream = if (b1 == 0x1f && b2 == 0x8b) GZIPInputStream(bin, 65536) else bin

        val nowS = System.currentTimeMillis() / 1000
        val gen = nowS
        val p = Xml.newPullParser()
        p.setInput(src, null)

        val chans = ArrayList<Pair<String, String>>()
        val buf = ArrayList<Prog>(BATCH)
        var curCh = ""
        var flushed = false
        var n = 0
        var seen = 0

        var ev = p.eventType
        while (ev != XmlPullParser.END_DOCUMENT) {
            if (ev == XmlPullParser.START_TAG) {
                when (p.name) {
                    "channel" -> {
                        curCh = p.getAttributeValue(null, "id") ?: ""
                        if (curCh.isNotEmpty()) chans.add(norm(stripTld(curCh.substringBefore('@'))) to curCh)
                    }
                    "display-name" -> if (curCh.isNotEmpty()) {
                        chans.add(norm(p.nextText()) to curCh)
                    }
                    "programme" -> {
                        if (!flushed) {
                            db.epgSetChannels(chans)
                            chans.clear()
                            flushed = true
                        }
                        val start = ts(p.getAttributeValue(null, "start"))
                        val stop = ts(p.getAttributeValue(null, "stop"))
                        val ch = p.getAttributeValue(null, "channel") ?: ""
                        var title = ""
                        var e2 = p.next()
                        while (e2 != XmlPullParser.END_DOCUMENT && !(e2 == XmlPullParser.END_TAG && p.name == "programme")) {
                            if (e2 == XmlPullParser.START_TAG && p.name == "title" && title.isEmpty()) {
                                title = p.nextText().trim()
                            }
                            e2 = p.next()
                        }
                        seen++
                        if (ch.isNotEmpty() && title.isNotEmpty() && start > 0 && stop > nowS && start < nowS + HORIZON_S) {
                            buf.add(Prog(ch, start, stop, if (title.length > 120) title.substring(0, 120) else title))
                            n++
                            if (buf.size >= BATCH) {
                                db.epgInsert(buf, gen)
                                buf.clear()
                            }
                        }
                        if (seen % 20000 == 0) say("EPG : traitement… ($seen)")
                    }
                }
            }
            ev = p.next()
        }
        if (!flushed) db.epgSetChannels(chans)
        if (buf.isNotEmpty()) db.epgInsert(buf, gen)
        db.epgPurge(gen)
        return n
    }
}
EOF

# =============================================================================
# Importer.kt (ajout de tvg-id / epg_channel_id)
# =============================================================================
cat > $PKG/Importer.kt <<'EOF'
package com.lite.iptv

import android.content.Context
import android.net.Uri
import android.util.JsonReader
import android.util.JsonToken
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream
import java.io.InputStreamReader
import java.net.URLEncoder
import java.util.concurrent.TimeUnit

/**
 * Import en STREAMING : le fichier M3U / la réponse JSON n'est jamais chargé entièrement
 * en mémoire. Les entrées sont insérées en base par lots de 500.
 */
object Importer {
    private const val BATCH = 500
    private const val UA = "VLC/3.0.20 LibVLC/3.0.20"

    private val http = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(90, TimeUnit.SECONDS)
        .build()

    private fun open(ctx: Context, url: String): InputStream = when {
        url.startsWith("content://") -> ctx.contentResolver.openInputStream(Uri.parse(url)) ?: throw IOException("Fichier illisible")
        url.startsWith("/") -> FileInputStream(url)
        else -> {
            val resp = http.newCall(Request.Builder().url(url).header("User-Agent", UA).build()).execute()
            if (!resp.isSuccessful) { resp.close(); throw IOException("HTTP ${resp.code}") }
            resp.body!!.byteStream()
        }
    }

    fun load(ctx: Context, db: Db, s: Source, progress: (Int) -> Unit): Int {
        db.clearItems(s.id)
        return if (s.type == 0) m3u(ctx, db, s, progress) else xtream(ctx, db, s, progress)
    }

    // ----------------------------------------------------------------- M3U
    private fun attr(l: String, key: String): String {
        val i = l.indexOf(key)
        if (i < 0) return ""
        val st = i + key.length
        val e = l.indexOf('"', st)
        return if (e < 0) "" else l.substring(st, e)
    }

    private fun m3u(ctx: Context, db: Db, s: Source, progress: (Int) -> Unit): Int {
        val none = "Sans groupe"
        var n = 0
        val buf = ArrayList<Item>(BATCH)
        var name = ""; var logo = ""; var grp = none; var tvg = ""
        java.io.BufferedReader(java.io.InputStreamReader(open(ctx, s.url), Charsets.UTF_8), 32768).use { r ->
            var l = r.readLine()
            while (l != null) {
                l = l.trim()
                if (l.startsWith("#EXTINF")) {
                    logo = attr(l, "tvg-logo=\"")
                    tvg = attr(l, "tvg-id=\"")
                    val g = attr(l, "group-title=\"")
                    grp = if (g.isEmpty()) none else g
                    name = l.substring(l.lastIndexOf(',') + 1).trim()
                } else if (l.startsWith("#EXTGRP:")) {
                    grp = l.substring(8).trim().ifEmpty { none }
                } else if (l.isNotEmpty() && l[0] != '#') {
                    buf.add(Item(name.ifEmpty { l }, logo, l, grp, tvg))
                    n++
                    name = ""; logo = ""; grp = none; tvg = ""
                    if (buf.size >= BATCH) { db.insert(s.id, buf); buf.clear(); progress(n) }
                }
                l = r.readLine()
            }
        }
        if (buf.isNotEmpty()) db.insert(s.id, buf)
        return n
    }

    // -------------------------------------------------------------- Xtream
    private fun enc(v: String) = URLEncoder.encode(v, "UTF-8")

    private fun xtream(ctx: Context, db: Db, s: Source, progress: (Int) -> Unit): Int {
        val base = s.url.trim().trimEnd('/')
        val api = "$base/player_api.php?username=${enc(s.user)}&password=${enc(s.pass)}&action="
        var n = xtreamPart(ctx, db, s, base, api, "get_live_categories", "get_live_streams", "live", "", 0, progress)
        try {
            n = xtreamPart(ctx, db, s, base, api, "get_vod_categories", "get_vod_streams", "movie", "Film | ", n, progress)
        } catch (_: Exception) { /* VOD non disponible : on ignore */ }
        return n
    }

    private fun xtreamPart(
        ctx: Context, db: Db, s: Source, base: String, api: String,
        catAct: String, strAct: String, kind: String, prefix: String,
        start: Int, progress: (Int) -> Unit
    ): Int {
        val cats = HashMap<String, String>()
        readArray(open(ctx, api + catAct), setOf("category_id", "category_name")) {
            cats[it["category_id"] ?: ""] = it["category_name"] ?: ""
        }
        var n = start
        val buf = ArrayList<Item>(BATCH)
        readArray(
            open(ctx, api + strAct),
            setOf("name", "stream_icon", "stream_id", "category_id", "container_extension", "epg_channel_id")
        ) { m ->
            val id = m["stream_id"] ?: return@readArray
            val ext = if (kind == "live") "ts" else (m["container_extension"] ?: "mp4")
            val url = "$base/$kind/${s.user}/${s.pass}/$id.$ext"
            val g = prefix + (cats[m["category_id"] ?: ""] ?: "Autres")
            buf.add(Item(m["name"] ?: id, m["stream_icon"] ?: "", url, g, m["epg_channel_id"] ?: ""))
            n++
            if (buf.size >= BATCH) { db.insert(s.id, buf); buf.clear(); progress(n) }
        }
        if (buf.isNotEmpty()) db.insert(s.id, buf)
        return n
    }

    /** Lit un tableau JSON d'objets en streaming, en ne gardant que les clés utiles. */
    private fun readArray(ins: InputStream, keys: Set<String>, cb: (Map<String, String>) -> Unit) {
        JsonReader(InputStreamReader(ins, Charsets.UTF_8).buffered(32768)).use { r ->
            if (r.peek() != JsonToken.BEGIN_ARRAY) return
            r.beginArray()
            val m = HashMap<String, String>(8)
            while (r.hasNext()) {
                m.clear()
                r.beginObject()
                while (r.hasNext()) {
                    val k = r.nextName()
                    val t = r.peek()
                    if (k in keys && (t == JsonToken.STRING || t == JsonToken.NUMBER)) m[k] = r.nextString() else r.skipValue()
                }
                r.endObject()
                cb(m)
            }
            r.endArray()
        }
    }
}
EOF

# =============================================================================
# Layouts
# =============================================================================
cat > $RES/layout/activity_player.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<FrameLayout xmlns:android="http://schemas.android.com/apk/res/android"
    xmlns:app="http://schemas.android.com/apk/res-auto"
    android:layout_width="match_parent" android:layout_height="match_parent"
    android:background="#000000">

    <androidx.media3.ui.PlayerView
        android:id="@+id/player"
        android:layout_width="match_parent" android:layout_height="match_parent"
        android:focusable="false"
        app:resize_mode="fit"
        app:show_buffering="when_playing"
        app:use_controller="false" />

    <!-- Bandeau haut centré : numéro + nom -->
    <TextView
        android:id="@+id/info"
        android:layout_width="wrap_content" android:layout_height="wrap_content"
        android:layout_gravity="top|center_horizontal"
        android:layout_marginTop="24dp"
        android:background="#B3000000"
        android:maxLines="1" android:ellipsize="end"
        android:paddingStart="24dp" android:paddingEnd="24dp"
        android:paddingTop="10dp" android:paddingBottom="10dp"
        android:textColor="#FFFFFF" android:textSize="28sp" android:textStyle="bold"
        android:visibility="gone" />

    <!-- Bandeau bas : EPG -->
    <LinearLayout
        android:id="@+id/epg_bar"
        android:layout_width="match_parent" android:layout_height="wrap_content"
        android:layout_gravity="bottom"
        android:background="#CC000000"
        android:orientation="vertical"
        android:paddingStart="32dp" android:paddingEnd="32dp"
        android:paddingTop="14dp" android:paddingBottom="18dp"
        android:visibility="gone">

        <TextView
            android:id="@+id/epg_now"
            android:layout_width="match_parent" android:layout_height="wrap_content"
            android:ellipsize="end" android:maxLines="1"
            android:textColor="#FFFFFF" android:textSize="22sp" android:textStyle="bold" />

        <ProgressBar
            android:id="@+id/epg_pb"
            style="?android:attr/progressBarStyleHorizontal"
            android:layout_width="match_parent" android:layout_height="6dp"
            android:layout_marginTop="8dp" android:layout_marginBottom="8dp"
            android:max="100" />

        <TextView
            android:id="@+id/epg_next"
            android:layout_width="match_parent" android:layout_height="wrap_content"
            android:ellipsize="end" android:maxLines="1"
            android:textColor="#BBBBBB" android:textSize="18sp" />
    </LinearLayout>
</FrameLayout>
EOF

cat > $RES/layout/activity_main.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<LinearLayout xmlns:android="http://schemas.android.com/apk/res/android"
    android:layout_width="match_parent" android:layout_height="match_parent"
    android:orientation="vertical" android:padding="24dp">

    <TextView
        android:layout_width="wrap_content" android:layout_height="wrap_content"
        android:text="IPTV Lite" android:textSize="28sp" android:textStyle="bold" />

    <ListView
        android:id="@+id/list"
        android:layout_width="match_parent" android:layout_height="0dp"
        android:layout_weight="1" android:layout_marginTop="12dp" />

    <TextView
        android:id="@+id/status"
        android:layout_width="match_parent" android:layout_height="wrap_content"
        android:paddingTop="8dp" android:paddingBottom="4dp" android:textSize="16sp" />

    <TextView
        android:id="@+id/epg_status"
        android:layout_width="match_parent" android:layout_height="wrap_content"
        android:paddingBottom="8dp" android:textSize="14sp" />

    <Button
        android:id="@+id/btn_add"
        android:layout_width="wrap_content" android:layout_height="wrap_content"
        android:text="Ajouter une liste" />

    <Button
        android:id="@+id/btn_epg"
        android:layout_width="wrap_content" android:layout_height="wrap_content"
        android:text="Actualiser EPG" />
</LinearLayout>
EOF

# =============================================================================
# PlayerActivity.kt
# =============================================================================
cat > $PKG/PlayerActivity.kt <<'EOF'
package com.lite.iptv

import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.KeyEvent
import android.view.View
import android.view.WindowManager
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.ui.PlayerView
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors

/**
 * Lecteur plein écran sans boutons.
 *  - Haut / CH+ : chaîne suivante      - Bas / CH- : chaîne précédente
 *  - 0-9        : numéro de chaîne (position dans la liste affichée), OK pour valider
 *  - OK         : affiche les bandeaux (numéro/nom en haut, EPG en bas)
 */
@androidx.annotation.OptIn(UnstableApi::class)
class PlayerActivity : AppCompatActivity() {

    private var player: ExoPlayer? = null
    private lateinit var view: PlayerView
    private lateinit var info: TextView
    private lateinit var bar: View
    private lateinit var epgNow: TextView
    private lateinit var epgNext: TextView
    private lateinit var pb: ProgressBar
    private lateinit var db: Db
    private val io = Executors.newSingleThreadExecutor()
    private val ui = Handler(Looper.getMainLooper())
    private val fmt = SimpleDateFormat("HH:mm", Locale.getDefault())

    private var sid = 0L
    private var group: String? = null
    private var query = ""
    private var pos = 0
    private var total = 0
    private var url = ""
    private var name = ""
    private var tvg = ""
    private var retries = 0
    private var typed = ""

    private val hideInfo = Runnable {
        info.visibility = View.GONE
        bar.visibility = View.GONE
    }
    private val commit = Runnable { goToTyped() }

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        setContentView(R.layout.activity_player)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        view = findViewById(R.id.player)
        info = findViewById(R.id.info)
        bar = findViewById(R.id.epg_bar)
        epgNow = findViewById(R.id.epg_now)
        epgNext = findViewById(R.id.epg_next)
        pb = findViewById(R.id.epg_pb)
        db = Db(this)

        url = intent.getStringExtra("url") ?: ""
        name = intent.getStringExtra("name") ?: ""
        tvg = intent.getStringExtra("tvg") ?: ""
        sid = intent.getLongExtra("sid", 0)
        group = intent.getStringExtra("group")
        query = intent.getStringExtra("query") ?: ""
        pos = intent.getIntExtra("pos", 0)

        io.execute { total = db.count(sid, group, query) }
        refreshBanner()
    }

    override fun onStart() { super.onStart(); start() }
    override fun onStop() { super.onStop(); release() }

    override fun onDestroy() {
        super.onDestroy()
        ui.removeCallbacksAndMessages(null)
        io.shutdown()
    }

    // ------------------------------------------------------------ Télécommande
    private fun digitOf(k: Int): Int = when (k) {
        in KeyEvent.KEYCODE_0..KeyEvent.KEYCODE_9 -> k - KeyEvent.KEYCODE_0
        in KeyEvent.KEYCODE_NUMPAD_0..KeyEvent.KEYCODE_NUMPAD_9 -> k - KeyEvent.KEYCODE_NUMPAD_0
        else -> -1
    }

    /** Intercepte les touches AVANT toutes les vues (le lecteur ne peut plus les absorber). */
    override fun dispatchKeyEvent(e: KeyEvent): Boolean {
        val k = e.keyCode
        val mine = digitOf(k) >= 0 || k == KeyEvent.KEYCODE_DPAD_UP || k == KeyEvent.KEYCODE_DPAD_DOWN ||
            k == KeyEvent.KEYCODE_CHANNEL_UP || k == KeyEvent.KEYCODE_CHANNEL_DOWN ||
            k == KeyEvent.KEYCODE_DPAD_CENTER || k == KeyEvent.KEYCODE_ENTER || k == KeyEvent.KEYCODE_NUMPAD_ENTER
        if (!mine) return super.dispatchKeyEvent(e)
        if (e.action == KeyEvent.ACTION_DOWN && e.repeatCount == 0) onRemoteKey(k)
        return true
    }

    private fun onRemoteKey(k: Int) {
        val digit = digitOf(k)
        if (digit >= 0) {
            if (typed.length < 4) typed += digit
            showInfo(typed)
            ui.removeCallbacks(commit)
            ui.postDelayed(commit, 2000)
            return
        }
        when (k) {
            KeyEvent.KEYCODE_DPAD_UP, KeyEvent.KEYCODE_CHANNEL_UP -> zap(+1)
            KeyEvent.KEYCODE_DPAD_DOWN, KeyEvent.KEYCODE_CHANNEL_DOWN -> zap(-1)
            else -> if (typed.isNotEmpty()) {
                ui.removeCallbacks(commit)
                goToTyped()
            } else {
                refreshBanner()
            }
        }
    }

    private fun goToTyped() {
        val n = typed.toIntOrNull()
        typed = ""
        if (n != null) goTo(n - 1, n.toString())
    }

    /** Chaîne suivante (+1) ou précédente (-1), avec retour au début/à la fin de la liste. */
    private fun zap(delta: Int) {
        io.execute {
            if (total == 0) total = db.count(sid, group, query)
            if (total == 0) {
                ui.post { showInfo("Zapping indisponible (liste vide)") }
                return@execute
            }
            var np = pos + delta
            if (np >= total) np = 0
            if (np < 0) np = total - 1
            load(np)
        }
    }

    /** Aller à l'index (0-based) ; [label] = texte affiché si la chaîne n'existe pas. */
    private fun goTo(index: Int, label: String) {
        io.execute {
            if (total == 0) total = db.count(sid, group, query)
            if (index < 0 || index >= total) {
                ui.post { showInfo("$label : introuvable") }
            } else {
                load(index)
            }
        }
    }

    private fun load(index: Int) {
        val item = db.items(sid, group, query, 1, index).firstOrNull() ?: return
        ui.post {
            pos = index
            url = item.url
            name = item.name
            tvg = item.tvg
            retries = 0
            player?.let { p ->
                p.setMediaItem(MediaItem.fromUri(url))
                p.prepare()
                p.playWhenReady = true
            }
            refreshBanner()
        }
    }

    // --------------------------------------------------------------- Bandeaux
    private fun showInfo(text: String) {
        info.text = text
        info.visibility = View.VISIBLE
        ui.removeCallbacks(hideInfo)
        ui.postDelayed(hideInfo, 6000)
    }

    private fun hm(sec: Long): String = fmt.format(Date(sec * 1000))

    /** Bandeau haut (numéro + nom) immédiat, puis bandeau EPG dès que la base répond. */
    private fun refreshBanner() {
        val p = pos
        val nm = name
        val tv = tvg
        showInfo("${p + 1}  $nm")
        io.execute {
            val ch = db.epgResolve(tv, nm)
            val now = System.currentTimeMillis() / 1000
            val progs = if (ch != null) db.epgNowNext(ch, now) else emptyList()
            ui.post { if (p == pos) showEpg(progs, ch != null, now) }
        }
    }

    private fun showEpg(progs: List<Prog>, matched: Boolean, now: Long) {
        if (progs.isEmpty()) {
            epgNow.text = when {
                Epg.running -> "EPG en cours de chargement…"
                matched -> "Aucun programme disponible"
                else -> "Pas de guide pour cette chaîne"
            }
            epgNext.text = ""
            pb.visibility = View.GONE
        } else {
            val a = progs[0]
            if (a.start <= now) {
                epgNow.text = "${hm(a.start)} - ${hm(a.stop)}   ${a.title}"
                pb.visibility = View.VISIBLE
                pb.progress = ((now - a.start) * 100 / (a.stop - a.start).coerceAtLeast(1)).toInt()
                val b = progs.getOrNull(1)
                epgNext.text = if (b != null) "Ensuite  ${hm(b.start)}   ${b.title}" else ""
            } else {
                epgNow.text = "À suivre  ${hm(a.start)}   ${a.title}"
                pb.visibility = View.GONE
                epgNext.text = ""
            }
        }
        bar.visibility = View.VISIBLE
        ui.removeCallbacks(hideInfo)
        ui.postDelayed(hideInfo, 6000)
    }

    // ------------------------------------------------------------------ Lecteur
    private fun start() {
        val http = DefaultHttpDataSource.Factory()
            .setUserAgent("VLC/3.0.20 LibVLC/3.0.20")
            .setAllowCrossProtocolRedirects(true)
            .setConnectTimeoutMs(15000)
            .setReadTimeoutMs(20000)

        val load = DefaultLoadControl.Builder()
            .setBufferDurationsMs(10000, 25000, 2000, 4000)
            .setTargetBufferBytes(12 * 1024 * 1024)
            .setPrioritizeTimeOverSizeThresholds(false)
            .build()

        val renderers = DefaultRenderersFactory(this).setEnableDecoderFallback(true)

        val p = ExoPlayer.Builder(this, renderers)
            .setMediaSourceFactory(DefaultMediaSourceFactory(http))
            .setLoadControl(load)
            .build()

        p.addListener(object : Player.Listener {
            override fun onPlayerError(error: PlaybackException) {
                if (retries++ < 3) {
                    p.prepare()
                } else {
                    Toast.makeText(this@PlayerActivity, "Lecture impossible : ${error.errorCodeName}", Toast.LENGTH_LONG).show()
                }
            }
            override fun onPlaybackStateChanged(state: Int) {
                if (state == Player.STATE_READY) retries = 0
            }
        })

        view.player = p
        p.setMediaItem(MediaItem.fromUri(url))
        p.prepare()
        p.playWhenReady = true
        player = p
    }

    private fun release() {
        view.player = null
        player?.release()
        player = null
    }
}
EOF

# =============================================================================
# Patches (ChannelsActivity : tvg ; MainActivity : lancement + bouton EPG)
# =============================================================================
python3 - <<'PY'
import sys

p = "app/src/main/java/com/lite/iptv/ChannelsActivity.kt"
s = open(p, encoding="utf-8").read()
if '.putExtra("tvg"' in s:
    print("• ChannelsActivity.kt déjà à jour")
else:
    old = '.putExtra("name", i.name)'
    if old not in s:
        sys.exit("❌ ChannelsActivity.kt : point d'insertion introuvable")
    s = s.replace(old, old + '\n                    .putExtra("tvg", i.tvg)', 1)
    open(p, "w", encoding="utf-8").write(s)
    print("✔ ChannelsActivity.kt mis à jour")

p = "app/src/main/java/com/lite/iptv/MainActivity.kt"
s = open(p, encoding="utf-8").read()
if "Epg.updateIfNeeded" in s:
    print("• MainActivity.kt déjà à jour")
else:
    old = "        refresh()\n    }\n\n    override fun onDestroy()"
    new = '''        refresh()

        val epgStatus = findViewById<TextView>(R.id.epg_status)
        val say: (String) -> Unit = { m -> runOnUiThread { epgStatus.text = m } }
        findViewById<Button>(R.id.btn_epg).setOnClickListener { Epg.update(this, true, say) }
        Epg.updateIfNeeded(this, say)
    }

    override fun onDestroy()'''
    if old not in s:
        sys.exit("❌ MainActivity.kt : point d'insertion introuvable")
    s = s.replace(old, new, 1)
    open(p, "w", encoding="utf-8").write(s)
    print("✔ MainActivity.kt mis à jour")
PY

sed -i 's/versionCode = [0-9]*/versionCode = 3/; s/versionName = "[0-9.]*"/versionName = "1.2"/' app/build.gradle.kts

echo ""
echo "--- Vérification ---"
grep -c "epgResolve" $PKG/PlayerActivity.kt | sed 's/^/epgResolve dans PlayerActivity : /'
grep -c "Epg.updateIfNeeded" $PKG/MainActivity.kt | sed 's/^/Epg dans MainActivity : /'
grep -c 'putExtra("tvg"' $PKG/ChannelsActivity.kt | sed 's/^/tvg dans ChannelsActivity : /'
grep "versionName" app/build.gradle.kts
echo ""
echo "✅ Patch EPG appliqué. Étapes suivantes :"
echo "  git add -A && git commit -m 'EPG + bandeaux' && git pull --rebase origin main && git push"
