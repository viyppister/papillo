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

class Ep(val title: String, val url: String)

/**
 * Import en STREAMING : le fichier M3U / la réponse JSON n'est jamais chargé entièrement
 * en mémoire. Les entrées sont insérées en base par lots de 500.
 */
object Importer {
    private const val BATCH = 500
    private const val UA = "VLC/3.0.20 LibVLC/3.0.20"

    private val http get() = Net.client()

    private fun open(ctx: Context, url: String): InputStream = when {
        url.startsWith("content://") -> ctx.contentResolver.openInputStream(Uri.parse(url)) ?: throw IOException("Fichier illisible")
        url.startsWith("/") -> FileInputStream(url)
        else -> {
            val resp = http.newCall(Request.Builder().url(url).header("User-Agent", UA).build()).execute()
            if (!resp.isSuccessful) { resp.close(); throw IOException("HTTP ${resp.code}") }
            resp.body!!.byteStream()
        }
    }

    /**
     * Import atomique : les entrées sont écrites sous un identifiant temporaire négatif
     * (invisible de l'interface). L'ancienne liste n'est remplacée qu'à la fin.
     * En cas d'erreur (réseau, proxy, JSON invalide), la zone temporaire est vidée
     * et l'ancienne liste reste affichée.
     */
    fun load(ctx: Context, db: Db, s: Source, progress: (Int) -> Unit): Int {
        val stage = s.copy(id = -s.id)
        db.clearItems(stage.id)
        val n = try {
            if (s.type == 0) m3u(ctx, db, stage, progress) else xtream(ctx, db, stage, progress)
        } catch (e: Throwable) {
            db.clearItems(stage.id)
            throw e
        }
        db.commitItems(s.id, stage.id)
        return n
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

    private fun apiOf(s: Source): String {
        val base = s.url.trim().trimEnd('/')
        return "$base/player_api.php?username=${enc(s.user)}&password=${enc(s.pass)}&action="
    }

    private fun xtream(ctx: Context, db: Db, s: Source, progress: (Int) -> Unit): Int {
        val base = s.url.trim().trimEnd('/')
        val api = apiOf(s)
        var n = xtreamPart(ctx, db, s, base, api, "get_live_categories", "get_live_streams", "live", "", 0, progress)
        try {
            n = xtreamPart(ctx, db, s, base, api, "get_vod_categories", "get_vod_streams", "movie", "Film | ", n, progress)
        } catch (_: Exception) { /* VOD non disponible : on ignore */ }
        try {
            n = xtreamSeries(ctx, db, s, api, n, progress)
        } catch (_: Exception) { /* séries non disponibles : on ignore */ }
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

    /** Liste des séries (les épisodes sont chargés à la demande). url = "series://ID". */
    private fun xtreamSeries(ctx: Context, db: Db, s: Source, api: String, start: Int, progress: (Int) -> Unit): Int {
        val cats = HashMap<String, String>()
        readArray(open(ctx, api + "get_series_categories"), setOf("category_id", "category_name")) {
            cats[it["category_id"] ?: ""] = it["category_name"] ?: ""
        }
        var n = start
        val buf = ArrayList<Item>(BATCH)
        readArray(open(ctx, api + "get_series"), setOf("name", "series_id", "category_id", "cover")) { m ->
            val id = m["series_id"] ?: return@readArray
            val g = "Série | " + (cats[m["category_id"] ?: ""] ?: "Autres")
            buf.add(Item(m["name"] ?: id, m["cover"] ?: "", "series://$id", g, ""))
            n++
            if (buf.size >= BATCH) { db.insert(s.id, buf); buf.clear(); progress(n) }
        }
        if (buf.isNotEmpty()) db.insert(s.id, buf)
        return n
    }

    /** Épisodes d'une série Xtream (appelé à l'ouverture d'une série). */
    fun episodes(ctx: Context, s: Source, seriesId: String): List<Ep> {
        val base = s.url.trim().trimEnd('/')
        val out = ArrayList<Ep>()
        JsonReader(InputStreamReader(open(ctx, apiOf(s) + "get_series_info&series_id=" + enc(seriesId)), Charsets.UTF_8).buffered(32768)).use { r ->
            if (r.peek() != JsonToken.BEGIN_OBJECT) return out
            r.beginObject()
            while (r.hasNext()) {
                if (r.nextName() == "episodes") readEpisodes(r, base, s, out) else r.skipValue()
            }
            r.endObject()
        }
        return out
    }

    private fun readEpisodes(r: JsonReader, base: String, s: Source, out: ArrayList<Ep>) {
        when (r.peek()) {
            JsonToken.BEGIN_OBJECT -> {
                r.beginObject()
                while (r.hasNext()) {
                    val k = r.nextName()
                    readSeason(r, k, base, s, out)
                }
                r.endObject()
            }
            JsonToken.BEGIN_ARRAY -> {
                r.beginArray()
                var i = 1
                while (r.hasNext()) {
                    readSeason(r, i.toString(), base, s, out)
                    i++
                }
                r.endArray()
            }
            else -> r.skipValue()
        }
    }

    private fun readSeason(r: JsonReader, key: String, base: String, s: Source, out: ArrayList<Ep>) {
        if (r.peek() != JsonToken.BEGIN_ARRAY) { r.skipValue(); return }
        r.beginArray()
        while (r.hasNext()) {
            if (r.peek() != JsonToken.BEGIN_OBJECT) { r.skipValue(); continue }
            var id = ""; var title = ""; var ext = "mp4"; var num = ""; var season = ""
            r.beginObject()
            while (r.hasNext()) {
                val k = r.nextName()
                val t = r.peek()
                if (t == JsonToken.STRING || t == JsonToken.NUMBER) {
                    when (k) {
                        "id" -> id = r.nextString()
                        "title" -> title = r.nextString()
                        "container_extension" -> ext = r.nextString()
                        "episode_num" -> num = r.nextString()
                        "season" -> season = r.nextString()
                        else -> r.skipValue()
                    }
                } else {
                    r.skipValue()
                }
            }
            r.endObject()
            if (id.isNotEmpty()) {
                val sn = if (season.isEmpty()) key else season
                out.add(Ep("S$sn E$num  $title", "$base/series/${s.user}/${s.pass}/$id.$ext"))
            }
        }
        r.endArray()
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
