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
