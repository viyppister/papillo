#!/usr/bin/env bash
# =============================================================================
#  patch_v2.sh  -  à lancer à la RACINE du repository (papillo)
#  Nouveautés (version 1.4) :
#   - Flèche GAUCHE pendant la lecture : liste des chaînes à gauche (naviguer + OK)
#       dans le panneau : gauche/droite = changer de groupe, appui long = favori
#   - Favoris : appui long sur une chaîne (liste ou panneau) ou touche MENU / ROUGE en lecture
#   - Dernière chaîne mémorisée + reprise automatique au lancement (désactivable)
#   - Séries Xtream (liste des séries -> épisodes)
#  Prérequis : patch_epg.sh + fix_launch.sh déjà appliqués.
# =============================================================================
set -euo pipefail

PKG="app/src/main/java/com/lite/iptv"
RES="app/src/main/res"

[ -f "$PKG/Epg.kt" ] || { echo "❌ Lancez ce script à la racine du repository (après patch_epg.sh)."; exit 1; }
grep -q "crash.txt" "$PKG/App.kt" || { echo "❌ Appliquez d'abord fix_launch.sh."; exit 1; }

# =============================================================================
# Adapter.kt (ajout de l'appui long)
# =============================================================================
cat > $PKG/Adapter.kt <<'EOF'
package com.lite.iptv

import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import androidx.recyclerview.widget.RecyclerView

/** Adaptateur générique minimaliste (groupes, chaînes, panneau de lecture). */
class Adapter<T>(
    private val layout: Int,
    private val bind: (View, T) -> Unit,
    private val longClick: ((T) -> Unit)? = null,
    private val click: (T) -> Unit
) : RecyclerView.Adapter<Adapter.VH>() {

    val data = ArrayList<T>()

    class VH(v: View) : RecyclerView.ViewHolder(v)

    override fun onCreateViewHolder(p: ViewGroup, t: Int) = VH(LayoutInflater.from(p.context).inflate(layout, p, false))
    override fun getItemCount() = data.size
    override fun onBindViewHolder(h: VH, i: Int) {
        val d = data[i]
        bind(h.itemView, d)
        h.itemView.setOnClickListener { click(d) }
        val lc = longClick
        if (lc != null) h.itemView.setOnLongClickListener { lc(d); true } else h.itemView.setOnLongClickListener(null)
    }

    fun set(l: List<T>) { data.clear(); data.addAll(l); notifyDataSetChanged() }
    fun add(l: List<T>) { val s = data.size; data.addAll(l); notifyItemRangeInserted(s, l.size) }
}
EOF

# =============================================================================
# Db.kt (version 3 : favoris)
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
 * Chaînes, favoris et EPG stockés dans SQLite (disque) : la RAM reste constante.
 * Mode WAL activé : la lecture reste fluide pendant l'import de l'EPG.
 */
class Db(c: Context) : SQLiteOpenHelper(c, "iptv.db", null, 3) {

    companion object {
        /** Nom du groupe virtuel des favoris. */
        const val FAV = "★ Favoris"
    }

    init { setWriteAheadLoggingEnabled(true) }

    override fun onCreate(d: SQLiteDatabase) {
        d.execSQL("CREATE TABLE sources(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT,type INTEGER,url TEXT,user TEXT,pass TEXT)")
        d.execSQL("CREATE TABLE items(id INTEGER PRIMARY KEY AUTOINCREMENT,sid INTEGER,grp TEXT,name TEXT,logo TEXT,url TEXT,tvg TEXT DEFAULT '')")
        d.execSQL("CREATE INDEX idx_items ON items(sid,grp)")
        createEpg(d)
        createFav(d)
    }

    private fun createEpg(d: SQLiteDatabase) {
        d.execSQL("CREATE TABLE IF NOT EXISTS epg(ch TEXT,t0 INTEGER,t1 INTEGER,title TEXT,gen INTEGER)")
        d.execSQL("CREATE INDEX IF NOT EXISTS idx_epg ON epg(ch,t0)")
        d.execSQL("CREATE TABLE IF NOT EXISTS epg_ch(norm TEXT,id TEXT)")
        d.execSQL("CREATE INDEX IF NOT EXISTS idx_epg_ch ON epg_ch(norm)")
    }

    private fun createFav(d: SQLiteDatabase) {
        d.execSQL("CREATE TABLE IF NOT EXISTS favs(id INTEGER PRIMARY KEY AUTOINCREMENT,sid INTEGER,grp TEXT,name TEXT,logo TEXT,url TEXT,tvg TEXT)")
        d.execSQL("CREATE INDEX IF NOT EXISTS idx_favs ON favs(sid,url)")
    }

    override fun onUpgrade(d: SQLiteDatabase, o: Int, n: Int) {
        if (o < 2) {
            try { d.execSQL("ALTER TABLE items ADD COLUMN tvg TEXT DEFAULT ''") } catch (_: Exception) {}
            createEpg(d)
        }
        if (o < 3) createFav(d)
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
    fun source(id: Long): Source? = sources().firstOrNull { it.id == id }

    @Synchronized
    fun addSource(name: String, type: Int, url: String, user: String, pass: String): Long =
        writableDatabase.insert("sources", null, ContentValues().apply {
            put("name", name); put("type", type); put("url", url); put("user", user); put("pass", pass)
        })

    @Synchronized
    fun deleteSource(id: Long) {
        val d = writableDatabase
        d.delete("items", "sid=?", arrayOf(id.toString()))
        d.delete("favs", "sid=?", arrayOf(id.toString()))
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
        val fav = group == FAV
        val sb = StringBuilder("SELECT COUNT(*) FROM ${if (fav) "favs" else "items"} WHERE sid=?")
        val args = arrayListOf(sid.toString())
        if (group != null && !fav) { sb.append(" AND grp=?"); args += group }
        if (q.isNotEmpty()) { sb.append(" AND name LIKE ?"); args += "%$q%" }
        readableDatabase.rawQuery(sb.toString(), args.toTypedArray()).use {
            return if (it.moveToFirst()) it.getInt(0) else 0
        }
    }

    @Synchronized
    fun items(sid: Long, group: String?, q: String, limit: Int, offset: Int): List<Item> {
        val fav = group == FAV
        val sb = StringBuilder("SELECT name,logo,url,grp,tvg FROM ${if (fav) "favs" else "items"} WHERE sid=?")
        val args = arrayListOf(sid.toString())
        if (group != null && !fav) { sb.append(" AND grp=?"); args += group }
        if (q.isNotEmpty()) { sb.append(" AND name LIKE ?"); args += "%$q%" }
        sb.append(" ORDER BY id LIMIT $limit OFFSET $offset")
        val r = ArrayList<Item>(minOf(limit, 1000))
        readableDatabase.rawQuery(sb.toString(), args.toTypedArray()).use {
            while (it.moveToNext()) r += Item(
                it.getString(0) ?: "", it.getString(1) ?: "", it.getString(2) ?: "",
                it.getString(3) ?: "", it.getString(4) ?: ""
            )
        }
        return r
    }

    // --------------------------------------------------------------------- Favoris
    @Synchronized
    fun favUrls(sid: Long): HashSet<String> {
        val r = HashSet<String>()
        readableDatabase.rawQuery("SELECT url FROM favs WHERE sid=?", arrayOf(sid.toString())).use {
            while (it.moveToNext()) r.add(it.getString(0) ?: "")
        }
        return r
    }

    /** Ajoute ou retire des favoris. Retourne true si la chaîne est maintenant en favoris. */
    @Synchronized
    fun toggleFav(sid: Long, i: Item): Boolean {
        val d = writableDatabase
        val n = d.delete("favs", "sid=? AND url=?", arrayOf(sid.toString(), i.url))
        if (n > 0) return false
        d.insert("favs", null, ContentValues().apply {
            put("sid", sid); put("grp", i.group); put("name", i.name)
            put("logo", i.logo); put("url", i.url); put("tvg", i.tvg)
        })
        return true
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

    @Synchronized
    fun epgPurge(gen: Long) {
        writableDatabase.delete("epg", "gen<>?", arrayOf(gen.toString()))
    }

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
# Importer.kt (ajout des séries Xtream)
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

class Ep(val title: String, val url: String)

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
EOF

# =============================================================================
# Layouts
# =============================================================================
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
    </LinearLayout>
</LinearLayout>
EOF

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

    <!-- Panneau gauche : liste des chaînes -->
    <LinearLayout
        android:id="@+id/panel"
        android:layout_width="360dp" android:layout_height="match_parent"
        android:layout_gravity="start"
        android:background="#E6000000"
        android:orientation="vertical"
        android:visibility="gone">

        <TextView
            android:id="@+id/panel_title"
            android:layout_width="match_parent" android:layout_height="wrap_content"
            android:ellipsize="end" android:maxLines="1"
            android:padding="16dp"
            android:textColor="#FFFFFF" android:textSize="20sp" android:textStyle="bold" />

        <androidx.recyclerview.widget.RecyclerView
            android:id="@+id/panel_list"
            android:layout_width="match_parent" android:layout_height="0dp"
            android:layout_weight="1" />
    </LinearLayout>
</FrameLayout>
EOF

# =============================================================================
# MainActivity.kt
# =============================================================================
cat > $PKG/MainActivity.kt <<'EOF'
package com.lite.iptv

import android.content.Intent
import android.content.SharedPreferences
import android.os.Bundle
import android.view.View
import android.widget.ArrayAdapter
import android.widget.Button
import android.widget.EditText
import android.widget.ListView
import android.widget.RadioButton
import android.widget.TextView
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import java.util.concurrent.Executors

class MainActivity : AppCompatActivity() {

    private lateinit var db: Db
    private lateinit var list: ListView
    private lateinit var status: TextView
    private val io = Executors.newSingleThreadExecutor()
    private var sources = listOf<Source>()
    private var pickTarget: EditText? = null

    private val picker = registerForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) {
            try { contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) } catch (_: Exception) {}
            pickTarget?.setText(uri.toString())
        }
    }

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        val crash = java.io.File(filesDir, "crash.txt")
        if (crash.exists()) {
            val tv = TextView(this)
            tv.text = "Dernier plantage (photographiez cet ecran) :\n\n" + crash.readText().take(2500)
            tv.textSize = 12f
            tv.setPadding(24, 24, 24, 24)
            setContentView(android.widget.ScrollView(this).apply { addView(tv) })
            crash.delete()
            return
        }
        setContentView(R.layout.activity_main)
        db = Db(this)
        list = findViewById(R.id.list)
        status = findViewById(R.id.status)
        findViewById<Button>(R.id.btn_add).setOnClickListener { showAdd() }
        list.setOnItemClickListener { _, _, pos, _ -> showActions(sources[pos]) }
        refresh()

        val epgStatus = findViewById<TextView>(R.id.epg_status)
        val say: (String) -> Unit = { m -> runOnUiThread { epgStatus.text = m } }
        findViewById<Button>(R.id.btn_epg).setOnClickListener {
            try { Epg.update(this, true, say) } catch (t: Throwable) { epgStatus.text = "EPG indisponible" }
        }
        try { Epg.updateIfNeeded(this, say) } catch (t: Throwable) { epgStatus.text = "EPG indisponible" }

        // Reprise automatique de la dernière chaîne
        val prefs = getSharedPreferences("last", MODE_PRIVATE)
        val auto = findViewById<Button>(R.id.btn_auto)
        fun label() { auto.text = "Reprise auto : " + (if (prefs.getBoolean("auto", true)) "OUI" else "NON") }
        label()
        auto.setOnClickListener {
            prefs.edit().putBoolean("auto", !prefs.getBoolean("auto", true)).apply()
            label()
        }
        if (b == null && prefs.getBoolean("auto", true)) resume(prefs)
    }

    override fun onDestroy() { super.onDestroy(); io.shutdown() }

    private fun resume(p: SharedPreferences) {
        val url = p.getString("url", null) ?: return
        val sid = p.getLong("sid", 0)
        if (sources.none { it.id == sid }) return
        startActivity(
            Intent(this, PlayerActivity::class.java)
                .putExtra("url", url)
                .putExtra("name", p.getString("name", "") ?: "")
                .putExtra("tvg", p.getString("tvg", "") ?: "")
                .putExtra("logo", p.getString("logo", "") ?: "")
                .putExtra("sid", sid)
                .putExtra("group", p.getString("group", null))
                .putExtra("query", p.getString("query", "") ?: "")
                .putExtra("pos", p.getInt("pos", 0))
        )
    }

    private fun refresh() {
        sources = db.sources()
        list.adapter = ArrayAdapter(this, android.R.layout.simple_list_item_1, sources.map { it.name })
        if (sources.isEmpty()) status.text = "Aucune liste. Appuyez sur « Ajouter une liste »."
    }

    private fun showAdd() {
        val v = layoutInflater.inflate(R.layout.dialog_add, null)
        val name = v.findViewById<EditText>(R.id.et_name)
        val url = v.findViewById<EditText>(R.id.et_url)
        val user = v.findViewById<EditText>(R.id.et_user)
        val pass = v.findViewById<EditText>(R.id.et_pass)
        val file = v.findViewById<Button>(R.id.btn_file)
        val xt = v.findViewById<RadioButton>(R.id.rb_xt)
        v.findViewById<RadioButton>(R.id.rb_m3u).setOnCheckedChangeListener { _, on ->
            file.visibility = if (on) View.VISIBLE else View.GONE
            user.visibility = if (on) View.GONE else View.VISIBLE
            pass.visibility = if (on) View.GONE else View.VISIBLE
            url.hint = if (on) "URL M3U (http://...)" else "Serveur (http://host:port)"
        }
        file.setOnClickListener {
            pickTarget = url
            try { picker.launch(arrayOf("*/*")) } catch (_: Exception) {
                Toast.makeText(this, "Aucun gestionnaire de fichiers : utilisez une URL", Toast.LENGTH_LONG).show()
            }
        }
        AlertDialog.Builder(this)
            .setTitle("Nouvelle liste")
            .setView(v)
            .setNegativeButton("Annuler", null)
            .setPositiveButton("Ajouter") { _, _ ->
                val u = url.text.toString().trim()
                if (u.isEmpty()) return@setPositiveButton
                val n = name.text.toString().trim().ifEmpty { "Liste ${sources.size + 1}" }
                val type = if (xt.isChecked) 1 else 0
                val id = db.addSource(n, type, u, user.text.toString().trim(), pass.text.toString().trim())
                refresh()
                importSource(sources.first { it.id == id })
            }.show()
    }

    private fun showActions(s: Source) {
        AlertDialog.Builder(this)
            .setTitle(s.name)
            .setItems(arrayOf("Ouvrir", "Actualiser", "Supprimer")) { _, w ->
                when (w) {
                    0 -> startActivity(Intent(this, ChannelsActivity::class.java).putExtra("sid", s.id))
                    1 -> importSource(s)
                    2 -> { db.deleteSource(s.id); refresh(); status.text = "Liste supprimée" }
                }
            }.show()
    }

    private fun importSource(s: Source) {
        status.text = "Chargement de « ${s.name} »…"
        io.execute {
            try {
                val n = Importer.load(this, db, s) { c -> runOnUiThread { status.text = "Chargement… $c" } }
                runOnUiThread { status.text = "« ${s.name} » : $n entrées" }
            } catch (e: Exception) {
                runOnUiThread { status.text = "Erreur : ${e.message}" }
            }
        }
    }
}
EOF

# =============================================================================
# ChannelsActivity.kt
# =============================================================================
cat > $PKG/ChannelsActivity.kt <<'EOF'
package com.lite.iptv

import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.widget.EditText
import android.widget.ImageView
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.core.widget.doAfterTextChanged
import androidx.recyclerview.widget.LinearLayoutManager
import androidx.recyclerview.widget.RecyclerView
import coil.dispose
import coil.load
import java.util.concurrent.Executors

/**
 * Liste paginée (200 par 200) : groupes à gauche, chaînes à droite, recherche en haut.
 * Appui long sur une chaîne = ajouter / retirer des favoris.
 */
class ChannelsActivity : AppCompatActivity() {

    private lateinit var db: Db
    private val io = Executors.newSingleThreadExecutor()
    private val ui = Handler(Looper.getMainLooper())
    private var sid = 0L
    private var group: String? = null
    private var query = ""
    private var gen = 0
    private var loading = false
    private var end = false
    private val page = 200
    private val all = "★ Tout"
    @Volatile private var favs = HashSet<String>()
    private lateinit var itemsA: Adapter<Item>
    private lateinit var groupsA: Adapter<String>
    private val searchRun = Runnable { reload() }

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        setContentView(R.layout.activity_channels)
        db = Db(this)
        sid = intent.getLongExtra("sid", 0)

        groupsA = Adapter(R.layout.row_group, { v, g -> (v as TextView).text = g }) { g ->
            group = if (g == all) null else g
            reload()
        }
        itemsA = Adapter(R.layout.row_item, { v, i ->
            v.findViewById<TextView>(R.id.name).text = if (i.url in favs) "★ ${i.name}" else i.name
            val img = v.findViewById<ImageView>(R.id.logo)
            if (i.logo.isNotEmpty()) img.load(i.logo) { size(96) } else { img.dispose(); img.setImageDrawable(null) }
        }, { i -> toggleFav(i) }) { i -> open(i) }

        findViewById<RecyclerView>(R.id.groups).apply {
            layoutManager = LinearLayoutManager(this@ChannelsActivity)
            adapter = groupsA
            setHasFixedSize(true)
            itemAnimator = null
        }
        findViewById<RecyclerView>(R.id.items).apply {
            layoutManager = LinearLayoutManager(this@ChannelsActivity)
            adapter = itemsA
            setHasFixedSize(true)
            itemAnimator = null
            addOnScrollListener(object : RecyclerView.OnScrollListener() {
                override fun onScrolled(rv: RecyclerView, dx: Int, dy: Int) {
                    if (!rv.canScrollVertically(1)) more()
                }
            })
        }
        findViewById<EditText>(R.id.search).doAfterTextChanged {
            query = it.toString().trim()
            ui.removeCallbacks(searchRun)
            ui.postDelayed(searchRun, 350)
        }

        io.execute {
            val g = listOf(all, Db.FAV) + db.groups(sid)
            favs = db.favUrls(sid)
            ui.post {
                groupsA.set(g)
                itemsA.notifyDataSetChanged()
            }
        }
        reload()
    }

    override fun onResume() {
        super.onResume()
        io.execute {
            favs = db.favUrls(sid)
            ui.post { itemsA.notifyDataSetChanged() }
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        ui.removeCallbacksAndMessages(null)
        io.shutdown()
    }

    private fun toggleFav(i: Item) {
        io.execute {
            val now = db.toggleFav(sid, i)
            favs = db.favUrls(sid)
            ui.post {
                Toast.makeText(this, if (now) "★ Ajoutée aux favoris" else "Retirée des favoris", Toast.LENGTH_SHORT).show()
                if (group == Db.FAV) {
                    reload()
                } else {
                    val idx = itemsA.data.indexOfFirst { x -> x === i }
                    if (idx >= 0) itemsA.notifyItemChanged(idx)
                }
            }
        }
    }

    private fun open(i: Item) {
        if (i.url.startsWith("series://")) {
            showEpisodes(i)
            return
        }
        startActivity(
            Intent(this, PlayerActivity::class.java)
                .putExtra("url", i.url)
                .putExtra("name", i.name)
                .putExtra("tvg", i.tvg)
                .putExtra("logo", i.logo)
                .putExtra("sid", sid)
                .putExtra("group", group)
                .putExtra("query", query)
                .putExtra("pos", itemsA.data.indexOfFirst { x -> x === i })
        )
    }

    private fun showEpisodes(i: Item) {
        Toast.makeText(this, "Chargement des épisodes…", Toast.LENGTH_SHORT).show()
        io.execute {
            try {
                val s = db.source(sid) ?: throw Exception("Liste introuvable")
                val eps = Importer.episodes(this, s, i.url.removePrefix("series://"))
                ui.post {
                    if (eps.isEmpty()) {
                        Toast.makeText(this, "Aucun épisode trouvé", Toast.LENGTH_LONG).show()
                    } else {
                        AlertDialog.Builder(this)
                            .setTitle(i.name)
                            .setItems(eps.map { e -> e.title }.toTypedArray()) { _, w ->
                                startActivity(
                                    Intent(this, PlayerActivity::class.java)
                                        .putExtra("url", eps[w].url)
                                        .putExtra("name", i.name + "  " + eps[w].title)
                                        .putExtra("pos", -1)
                                )
                            }.show()
                    }
                }
            } catch (e: Exception) {
                ui.post { Toast.makeText(this, "Erreur : ${e.message}", Toast.LENGTH_LONG).show() }
            }
        }
    }

    private fun reload() {
        gen++
        end = false
        loading = false
        itemsA.set(emptyList())
        more()
    }

    private fun more() {
        if (loading || end) return
        loading = true
        val g = gen; val off = itemsA.data.size; val gr = group; val q = query
        io.execute {
            val r = db.items(sid, gr, q, page, off)
            ui.post {
                if (g == gen) {
                    itemsA.add(r)
                    if (r.size < page) end = true
                    loading = false
                }
            }
        }
    }
}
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
import android.widget.ImageView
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
import androidx.recyclerview.widget.LinearLayoutManager
import androidx.recyclerview.widget.RecyclerView
import coil.dispose
import coil.load
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors

/**
 * Lecteur plein écran sans boutons.
 *  - Haut / CH+ : chaîne suivante      - Bas / CH- : chaîne précédente
 *  - 0-9        : numéro de chaîne (position dans la liste affichée), OK pour valider
 *  - OK         : affiche les bandeaux (numéro/nom en haut, EPG en bas)
 *  - Gauche     : panneau des chaînes (haut/bas + OK ; gauche/droite = groupe ; appui long = favori ; Retour = fermer)
 *  - MENU / Rouge : ajoute ou retire la chaîne des favoris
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
    private lateinit var panel: View
    private lateinit var panelTitle: TextView
    private lateinit var panelList: RecyclerView
    private lateinit var panelA: Adapter<Pair<Int, Item>>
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
    private var curLogo = ""
    private var retries = 0
    private var typed = ""
    private var solo = false

    // panneau
    private val all = "★ Tout"
    private var pGroups: List<String> = emptyList()
    private var pGroupIdx = 0
    private var pGroup: String? = null
    private var pQuery = ""
    private var pEnd = false
    private var pLoading = false
    @Volatile private var favs = HashSet<String>()

    private val hideInfo = Runnable {
        info.visibility = View.GONE
        bar.visibility = View.GONE
    }
    private val commit = Runnable { goToTyped() }
    private val autoClose = Runnable { closePanel() }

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
        panel = findViewById(R.id.panel)
        panelTitle = findViewById(R.id.panel_title)
        panelList = findViewById(R.id.panel_list)
        db = Db(this)

        url = intent.getStringExtra("url") ?: ""
        name = intent.getStringExtra("name") ?: ""
        tvg = intent.getStringExtra("tvg") ?: ""
        curLogo = intent.getStringExtra("logo") ?: ""
        sid = intent.getLongExtra("sid", 0)
        group = intent.getStringExtra("group")
        query = intent.getStringExtra("query") ?: ""
        pos = intent.getIntExtra("pos", 0)
        solo = pos < 0

        panelA = Adapter<Pair<Int, Item>>(R.layout.row_item, { v, d ->
            val idx = d.first
            val row = d.second
            v.findViewById<TextView>(R.id.name).text =
                "${idx + 1}  " + (if (row.url in favs) "★ " else "") + row.name
            val img = v.findViewById<ImageView>(R.id.logo)
            if (row.logo.isNotEmpty()) img.load(row.logo) { size(96) } else { img.dispose(); img.setImageDrawable(null) }
        }, { d -> toggleFavItem(d.second) }) { d -> selectFromPanel(d.first, d.second) }

        panelList.layoutManager = LinearLayoutManager(this)
        panelList.adapter = panelA
        panelList.setHasFixedSize(true)
        panelList.itemAnimator = null
        panelList.addOnScrollListener(object : RecyclerView.OnScrollListener() {
            override fun onScrolled(rv: RecyclerView, dx: Int, dy: Int) {
                if (!rv.canScrollVertically(1)) morePanel()
            }
        })

        if (!solo) {
            io.execute {
                total = db.count(sid, group, query)
                favs = db.favUrls(sid)
            }
            saveLast()
        }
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
        if (panel.visibility == View.VISIBLE) return panelKey(e)
        val k = e.keyCode
        val mine = digitOf(k) >= 0 || k == KeyEvent.KEYCODE_DPAD_UP || k == KeyEvent.KEYCODE_DPAD_DOWN ||
            k == KeyEvent.KEYCODE_DPAD_LEFT ||
            k == KeyEvent.KEYCODE_CHANNEL_UP || k == KeyEvent.KEYCODE_CHANNEL_DOWN ||
            k == KeyEvent.KEYCODE_DPAD_CENTER || k == KeyEvent.KEYCODE_ENTER || k == KeyEvent.KEYCODE_NUMPAD_ENTER ||
            k == KeyEvent.KEYCODE_MENU || k == KeyEvent.KEYCODE_PROG_RED
        if (!mine) return super.dispatchKeyEvent(e)
        if (e.action == KeyEvent.ACTION_DOWN && e.repeatCount == 0) onRemoteKey(k)
        return true
    }

    /** Panneau ouvert : Retour = fermer, gauche/droite = groupe, le reste est géré par la liste. */
    private fun panelKey(e: KeyEvent): Boolean {
        val k = e.keyCode
        ui.removeCallbacks(autoClose)
        ui.postDelayed(autoClose, 10000)
        when (k) {
            KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_ESCAPE -> {
                if (e.action == KeyEvent.ACTION_UP) closePanel()
                return true
            }
            KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_DPAD_RIGHT -> {
                if (e.action == KeyEvent.ACTION_DOWN && e.repeatCount == 0) {
                    changeGroup(if (k == KeyEvent.KEYCODE_DPAD_LEFT) -1 else 1)
                }
                return true
            }
        }
        return super.dispatchKeyEvent(e)
    }

    private fun onRemoteKey(k: Int) {
        if (solo) {
            if (k == KeyEvent.KEYCODE_DPAD_CENTER || k == KeyEvent.KEYCODE_ENTER) showInfo(name)
            return
        }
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
            KeyEvent.KEYCODE_DPAD_LEFT -> openPanel()
            KeyEvent.KEYCODE_MENU, KeyEvent.KEYCODE_PROG_RED -> toggleFavItem(Item(name, curLogo, url, group ?: "", tvg))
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
        ui.post { playItem(item, index) }
    }

    private fun playItem(item: Item, index: Int) {
        pos = index
        url = item.url
        name = item.name
        tvg = item.tvg
        curLogo = item.logo
        retries = 0
        player?.let { p ->
            p.setMediaItem(MediaItem.fromUri(url))
            p.prepare()
            p.playWhenReady = true
        }
        saveLast()
        refreshBanner()
    }

    /** Mémorise la chaîne pour la reprise automatique au prochain lancement. */
    private fun saveLast() {
        if (solo) return
        getSharedPreferences("last", MODE_PRIVATE).edit()
            .putLong("sid", sid)
            .putString("group", group)
            .putString("query", query)
            .putInt("pos", pos)
            .putString("url", url)
            .putString("name", name)
            .putString("tvg", tvg)
            .putString("logo", curLogo)
            .apply()
    }

    // ---------------------------------------------------------- Favoris
    private fun toggleFavItem(item: Item) {
        io.execute {
            val now = db.toggleFav(sid, item)
            favs = db.favUrls(sid)
            ui.post {
                showInfo(if (now) "★ Ajoutée aux favoris" else "Retirée des favoris")
                panelA.notifyDataSetChanged()
            }
        }
    }

    // ---------------------------------------------------------- Panneau gauche
    private fun openPanel() {
        ui.removeCallbacks(hideInfo)
        info.visibility = View.GONE
        bar.visibility = View.GONE
        panel.visibility = View.VISIBLE
        ui.removeCallbacks(autoClose)
        ui.postDelayed(autoClose, 10000)
        io.execute {
            if (pGroups.isEmpty()) pGroups = listOf(all, Db.FAV) + db.groups(sid)
            val g = group
            val q = query
            ui.post {
                pGroupIdx = pGroups.indexOf(g ?: all).coerceAtLeast(0)
                loadPanel(g, q, pos)
            }
        }
    }

    private fun closePanel() {
        ui.removeCallbacks(autoClose)
        panel.visibility = View.GONE
    }

    private fun changeGroup(d: Int) {
        if (pGroups.isEmpty()) return
        pGroupIdx = (pGroupIdx + d + pGroups.size) % pGroups.size
        val label = pGroups[pGroupIdx]
        loadPanel(if (label == all) null else label, "", 0)
    }

    private fun loadPanel(g: String?, q: String, focusIdx: Int) {
        pGroup = g
        pQuery = q
        pLoading = true
        pEnd = false
        panelTitle.text = "◀  " + (g ?: "Toutes les chaînes") + "  ▶"
        val n = maxOf(focusIdx + 120, 150)
        io.execute {
            val l = db.items(sid, g, q, n, 0)
            ui.post {
                if (g == pGroup && q == pQuery) {
                    panelA.set(l.mapIndexed { i, row -> Pair(i, row) })
                    pEnd = l.size < n
                    val idx = if (focusIdx < l.size) focusIdx else 0
                    (panelList.layoutManager as LinearLayoutManager).scrollToPositionWithOffset(idx, 120)
                    panelList.postDelayed({ panelList.findViewHolderForAdapterPosition(idx)?.itemView?.requestFocus() }, 150)
                }
                pLoading = false
            }
        }
    }

    private fun morePanel() {
        if (pLoading || pEnd) return
        pLoading = true
        val g = pGroup
        val q = pQuery
        val off = panelA.data.size
        io.execute {
            val l = db.items(sid, g, q, 200, off)
            ui.post {
                if (g == pGroup && q == pQuery) {
                    panelA.add(l.mapIndexed { i, row -> Pair(off + i, row) })
                    if (l.size < 200) pEnd = true
                }
                pLoading = false
            }
        }
    }

    private fun selectFromPanel(idx: Int, item: Item) {
        group = pGroup
        query = pQuery
        total = 0
        io.execute { total = db.count(sid, group, query) }
        closePanel()
        playItem(item, idx)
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
        if (solo) {
            showInfo(name)
            return
        }
        val p = pos
        val nm = name
        val tv = tvg
        showInfo("${p + 1}  $nm")
        io.execute {
            val ch = db.epgResolve(tv, nm)
            val now = System.currentTimeMillis() / 1000
            val progs = if (ch != null) db.epgNowNext(ch, now) else emptyList()
            ui.post { if (p == pos && panel.visibility != View.VISIBLE) showEpg(progs, ch != null, now) }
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

        val loadControl = DefaultLoadControl.Builder()
            .setBufferDurationsMs(10000, 25000, 2000, 4000)
            .setTargetBufferBytes(12 * 1024 * 1024)
            .setPrioritizeTimeOverSizeThresholds(false)
            .build()

        val renderers = DefaultRenderersFactory(this).setEnableDecoderFallback(true)

        val p = ExoPlayer.Builder(this, renderers)
            .setMediaSourceFactory(DefaultMediaSourceFactory(http))
            .setLoadControl(loadControl)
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

sed -i 's/versionCode = [0-9]*/versionCode = 5/; s/versionName = "[0-9.]*"/versionName = "1.4"/' app/build.gradle.kts

echo ""
echo "--- Vérification ---"
grep -c "openPanel" $PKG/PlayerActivity.kt | sed 's/^/openPanel : /'
grep -c "toggleFav" $PKG/Db.kt | sed 's/^/toggleFav (Db) : /'
grep -c "xtreamSeries" $PKG/Importer.kt | sed 's/^/xtreamSeries : /'
grep -c "btn_auto" $PKG/MainActivity.kt | sed 's/^/btn_auto : /'
grep "versionName" app/build.gradle.kts
echo ""
echo "✅ Patch v2 appliqué. Étapes suivantes :"
echo "  git add -A && git commit -m 'v1.4 panneau, favoris, reprise, series' && git pull --rebase origin main && git push"
