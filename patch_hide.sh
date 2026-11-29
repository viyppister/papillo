#!/usr/bin/env bash
# =============================================================================
#  patch_hide.sh  -  à lancer à la RACINE du repository (papillo)
#  Masquer des chaînes / groupes (réversible, conservé après chaque actualisation) :
#   - Appui long sur une chaîne : favori, masquer la chaîne, masquer son groupe,
#     masquer toutes les chaînes d'une recherche
#   - Appui long sur un groupe : masquer / réafficher le groupe (marqué ✕, en fin de liste)
#   - Groupe « ✕ Masquées » : retrouver et réafficher les chaînes masquées
#   - Appui long dans le panneau de lecture (flèche gauche) : favori ou masquer
#  Léger : 2 petites tables SQLite indexées, le filtrage est fait par SQLite (RAM inchangée).
#  Prérequis : patch_v2.sh + patch_style.sh déjà appliqués.
# =============================================================================
set -euo pipefail

PKG="app/src/main/java/com/lite/iptv"

[ -f "$PKG/PlayerActivity.kt" ] || { echo "❌ Lancez ce script à la racine du repository (dossier contenant app/)."; exit 1; }
grep -q "openPanel" "$PKG/PlayerActivity.kt" || { echo "❌ Appliquez d'abord patch_v2.sh."; exit 1; }
grep -q "ic_placeholder" "$PKG/PlayerActivity.kt" || { echo "❌ Appliquez d'abord patch_style.sh."; exit 1; }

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
class Db(c: Context) : SQLiteOpenHelper(c, "iptv.db", null, 4) {

    companion object {
        /** Nom du groupe virtuel des favoris. */
        const val FAV = "★ Favoris"

        /** Nom du groupe virtuel des chaînes masquées. */
        const val HIDDEN = "✕ Masquées"
    }

    init { setWriteAheadLoggingEnabled(true) }

    override fun onCreate(d: SQLiteDatabase) {
        d.execSQL("CREATE TABLE sources(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT,type INTEGER,url TEXT,user TEXT,pass TEXT)")
        d.execSQL("CREATE TABLE items(id INTEGER PRIMARY KEY AUTOINCREMENT,sid INTEGER,grp TEXT,name TEXT,logo TEXT,url TEXT,tvg TEXT DEFAULT '')")
        d.execSQL("CREATE INDEX idx_items ON items(sid,grp)")
        createEpg(d)
        createFav(d)
        createHide(d)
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

    private fun createHide(d: SQLiteDatabase) {
        d.execSQL("CREATE TABLE IF NOT EXISTS hid(sid INTEGER,url TEXT)")
        d.execSQL("CREATE INDEX IF NOT EXISTS idx_hid ON hid(sid,url)")
        d.execSQL("CREATE TABLE IF NOT EXISTS hgrp(sid INTEGER,grp TEXT)")
        d.execSQL("CREATE INDEX IF NOT EXISTS idx_hgrp ON hgrp(sid,grp)")
    }

    override fun onUpgrade(d: SQLiteDatabase, o: Int, n: Int) {
        if (o < 2) {
            try { d.execSQL("ALTER TABLE items ADD COLUMN tvg TEXT DEFAULT ''") } catch (_: Exception) {}
            createEpg(d)
        }
        if (o < 3) createFav(d)
        if (o < 4) createHide(d)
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
        d.delete("hid", "sid=?", arrayOf(id.toString()))
        d.delete("hgrp", "sid=?", arrayOf(id.toString()))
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

    /** Groupes de la liste ; les groupes masqués sont exclus sauf si [includeHidden]. */
    @Synchronized
    fun groups(sid: Long, includeHidden: Boolean = false): List<String> {
        val r = ArrayList<String>()
        val sql = if (includeHidden) "SELECT DISTINCT grp FROM items WHERE sid=? ORDER BY grp"
        else "SELECT DISTINCT grp FROM items WHERE sid=? AND grp NOT IN (SELECT grp FROM hgrp WHERE sid=?) ORDER BY grp"
        val args = if (includeHidden) arrayOf(sid.toString()) else arrayOf(sid.toString(), sid.toString())
        readableDatabase.rawQuery(sql, args).use {
            while (it.moveToNext()) r += it.getString(0)
        }
        return r
    }

    /**
     * "FROM ... WHERE ..." selon le contexte : liste normale (chaînes et groupes masqués exclus),
     * favoris, ou chaînes masquées. Le filtrage est fait par SQLite (index), rien n'est gardé en RAM.
     */
    private fun from(sid: Long, group: String?, q: String, args: ArrayList<String>): String {
        val sb = StringBuilder()
        when (group) {
            FAV -> {
                sb.append("FROM favs WHERE sid=?")
                args += sid.toString()
            }
            HIDDEN -> {
                sb.append("FROM items WHERE sid=? AND EXISTS(SELECT 1 FROM hid h WHERE h.sid=items.sid AND h.url=items.url)")
                args += sid.toString()
            }
            else -> {
                sb.append("FROM items WHERE sid=? AND NOT EXISTS(SELECT 1 FROM hid h WHERE h.sid=items.sid AND h.url=items.url)")
                args += sid.toString()
                if (group != null) {
                    sb.append(" AND grp=?")
                    args += group
                } else {
                    sb.append(" AND grp NOT IN (SELECT grp FROM hgrp WHERE sid=?)")
                    args += sid.toString()
                }
            }
        }
        if (q.isNotEmpty()) {
            sb.append(" AND name LIKE ?")
            args += "%$q%"
        }
        return sb.toString()
    }

    @Synchronized
    fun count(sid: Long, group: String?, q: String): Int {
        val args = ArrayList<String>()
        val sql = "SELECT COUNT(*) " + from(sid, group, q, args)
        readableDatabase.rawQuery(sql, args.toTypedArray()).use {
            return if (it.moveToFirst()) it.getInt(0) else 0
        }
    }

    @Synchronized
    fun items(sid: Long, group: String?, q: String, limit: Int, offset: Int): List<Item> {
        val args = ArrayList<String>()
        val sql = "SELECT name,logo,url,grp,tvg " + from(sid, group, q, args) + " ORDER BY id LIMIT $limit OFFSET $offset"
        val r = ArrayList<Item>(minOf(limit, 1000))
        readableDatabase.rawQuery(sql, args.toTypedArray()).use {
            while (it.moveToNext()) r += Item(
                it.getString(0) ?: "", it.getString(1) ?: "", it.getString(2) ?: "",
                it.getString(3) ?: "", it.getString(4) ?: ""
            )
        }
        return r
    }

    // ------------------------------------------------------------------- Masquage
    @Synchronized
    fun hideChannel(sid: Long, url: String) {
        val d = writableDatabase
        d.delete("hid", "sid=? AND url=?", arrayOf(sid.toString(), url))
        d.insert("hid", null, ContentValues().apply { put("sid", sid); put("url", url) })
    }

    @Synchronized
    fun unhideChannel(sid: Long, url: String) {
        writableDatabase.delete("hid", "sid=? AND url=?", arrayOf(sid.toString(), url))
    }

    @Synchronized
    fun hiddenGroups(sid: Long): HashSet<String> {
        val r = HashSet<String>()
        readableDatabase.rawQuery("SELECT grp FROM hgrp WHERE sid=?", arrayOf(sid.toString())).use {
            while (it.moveToNext()) r.add(it.getString(0) ?: "")
        }
        return r
    }

    /** Masque ou réaffiche un groupe entier. Retourne true s'il est maintenant masqué. */
    @Synchronized
    fun toggleGroupHidden(sid: Long, grp: String): Boolean {
        val d = writableDatabase
        if (d.delete("hgrp", "sid=? AND grp=?", arrayOf(sid.toString(), grp)) > 0) return false
        d.insert("hgrp", null, ContentValues().apply { put("sid", sid); put("grp", grp) })
        return true
    }

    @Synchronized
    fun hideGroup(sid: Long, grp: String) {
        val d = writableDatabase
        d.delete("hgrp", "sid=? AND grp=?", arrayOf(sid.toString(), grp))
        d.insert("hgrp", null, ContentValues().apply { put("sid", sid); put("grp", grp) })
    }

    /** Masque d'un coup toutes les chaînes visibles qui correspondent à la recherche. */
    @Synchronized
    fun hideSearch(sid: Long, group: String?, q: String): Int {
        if (q.isEmpty() || group == FAV || group == HIDDEN) return 0
        val args = ArrayList<String>()
        val sql = "INSERT INTO hid(sid,url) SELECT sid,url " + from(sid, group, q, args)
        val st = writableDatabase.compileStatement(sql)
        for (i in args.indices) st.bindString(i + 1, args[i])
        return st.executeUpdateDelete()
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

/** Ligne de la liste des groupes (hidden = groupe masqué, special = ★ Tout / Favoris / Masquées). */
class GRow(val name: String, val hidden: Boolean = false, val special: Boolean = false)

/**
 * Liste paginée (200 par 200) : groupes à gauche, chaînes à droite, recherche en haut.
 * Appui long sur une chaîne : favori / masquer (chaîne, groupe, résultats de recherche).
 * Appui long sur un groupe : masquer / réafficher le groupe.
 * Le filtrage des éléments masqués est fait par SQLite : aucune charge mémoire en plus.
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
    private lateinit var groupsA: Adapter<GRow>
    private val searchRun = Runnable { reload() }

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        setContentView(R.layout.activity_channels)
        db = Db(this)
        sid = intent.getLongExtra("sid", 0)

        groupsA = Adapter<GRow>(R.layout.row_group, { v, g ->
            (v as TextView).text = (if (g.hidden) "✕ " else "") + g.name
            v.alpha = if (g.hidden) 0.55f else 1f
        }, { g -> if (!g.special) toggleGroup(g) }) { g ->
            group = if (g.name == all) null else g.name
            reload()
        }

        itemsA = Adapter<Item>(R.layout.row_item, { v, i ->
            v.findViewById<TextView>(R.id.name).text = (if (i.url in favs) "★ " else "") + i.name
            val img = v.findViewById<ImageView>(R.id.logo)
            if (i.logo.isNotEmpty()) {
                img.load(i.logo) { size(96); placeholder(R.drawable.ic_placeholder); error(R.drawable.ic_placeholder) }
            } else {
                img.dispose()
                img.setImageResource(R.drawable.ic_placeholder)
            }
        }, { i -> itemMenu(i) }) { i -> open(i) }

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

        loadGroups()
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

    // ------------------------------------------------------------------ Groupes
    private fun loadGroups() {
        io.execute {
            val hid = db.hiddenGroups(sid)
            val names = db.groups(sid, true)
            val rows = ArrayList<GRow>()
            rows.add(GRow(all, special = true))
            rows.add(GRow(Db.FAV, special = true))
            rows.add(GRow(Db.HIDDEN, special = true))
            for (g in names) if (g !in hid) rows.add(GRow(g))
            for (g in names) if (g in hid) rows.add(GRow(g, hidden = true))
            favs = db.favUrls(sid)
            ui.post {
                groupsA.set(rows)
                itemsA.notifyDataSetChanged()
            }
        }
    }

    private fun toggleGroup(g: GRow) {
        io.execute {
            val now = db.toggleGroupHidden(sid, g.name)
            ui.post {
                Toast.makeText(this, if (now) "Groupe masqué" else "Groupe réaffiché", Toast.LENGTH_SHORT).show()
                loadGroups()
                if (group == null) reload()
            }
        }
    }

    // ------------------------------------------------------------------- Menu
    private fun itemMenu(i: Item) {
        val labels = ArrayList<String>()
        val acts = ArrayList<() -> Unit>()
        if (group == Db.HIDDEN) {
            labels.add("Réafficher cette chaîne")
            acts.add { unhide(i) }
        } else {
            labels.add(if (i.url in favs) "Retirer des favoris" else "★ Ajouter aux favoris")
            acts.add { toggleFav(i) }
            if (group != Db.FAV) {
                labels.add("Masquer cette chaîne")
                acts.add { hide(i) }
                if (i.group.isNotEmpty()) {
                    labels.add("Masquer le groupe « ${i.group} »")
                    acts.add { hideGroupOf(i.group) }
                }
                if (query.isNotEmpty()) {
                    labels.add("Masquer toutes les chaînes de cette recherche")
                    acts.add { hideResults() }
                }
            }
        }
        AlertDialog.Builder(this)
            .setTitle(i.name)
            .setItems(labels.toTypedArray()) { _, w -> acts[w]() }
            .show()
    }

    private fun removeFromList(i: Item) {
        val idx = itemsA.data.indexOfFirst { x -> x === i }
        if (idx >= 0) {
            itemsA.data.removeAt(idx)
            itemsA.notifyItemRemoved(idx)
        }
    }

    private fun hide(i: Item) {
        io.execute {
            db.hideChannel(sid, i.url)
            ui.post {
                removeFromList(i)
                Toast.makeText(this, "Chaîne masquée (retrouvez-la dans « ${Db.HIDDEN} »)", Toast.LENGTH_SHORT).show()
            }
        }
    }

    private fun unhide(i: Item) {
        io.execute {
            db.unhideChannel(sid, i.url)
            ui.post {
                removeFromList(i)
                Toast.makeText(this, "Chaîne réaffichée", Toast.LENGTH_SHORT).show()
            }
        }
    }

    private fun hideGroupOf(g: String) {
        io.execute {
            db.hideGroup(sid, g)
            ui.post {
                Toast.makeText(this, "Groupe masqué", Toast.LENGTH_SHORT).show()
                loadGroups()
                if (group == null || group == g) {
                    group = null
                    reload()
                }
            }
        }
    }

    private fun hideResults() {
        val g = group
        val q = query
        io.execute {
            val n = db.hideSearch(sid, g, q)
            ui.post {
                Toast.makeText(this, "$n chaînes masquées", Toast.LENGTH_SHORT).show()
                reload()
            }
        }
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

    // ------------------------------------------------------------ Ouverture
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

    // ------------------------------------------------------------- Pagination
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

python3 - <<'PY'
p = "app/src/main/java/com/lite/iptv/PlayerActivity.kt"
s = open(p, encoding="utf-8").read()
if "fun panelMenu" in s:
    print("• PlayerActivity.kt déjà à jour")
else:
    old = "{ d -> toggleFavItem(d.second) }"
    if old not in s:
        raise SystemExit("❌ PlayerActivity.kt : point d'insertion introuvable (appui long du panneau)")
    s = s.replace(old, "{ d -> panelMenu(d.first, d.second) }", 1)

    imp = "import androidx.appcompat.app.AppCompatActivity\n"
    if imp not in s:
        raise SystemExit("❌ PlayerActivity.kt : import introuvable")
    s = s.replace(imp, imp + "import androidx.appcompat.app.AlertDialog\n", 1)

    marker = "    // ---------------------------------------------------------- Panneau gauche"
    if marker not in s:
        raise SystemExit("❌ PlayerActivity.kt : repère du panneau introuvable")
    add = '''    /** Appui long dans le panneau : favori ou masquer la chaîne. */
    private fun panelMenu(idx: Int, item: Item) {
        val isFav = item.url in favs
        AlertDialog.Builder(this)
            .setTitle(item.name)
            .setItems(arrayOf(if (isFav) "Retirer des favoris" else "★ Ajouter aux favoris", "Masquer cette chaîne")) { _, w ->
                if (w == 0) toggleFavItem(item) else hideFromPanel(idx, item)
            }.show()
    }

    private fun hideFromPanel(idx: Int, item: Item) {
        io.execute {
            db.hideChannel(sid, item.url)
            ui.post {
                if (pGroup == group && pQuery == query && idx <= pos && pos > 0) pos--
                total = 0
                showInfo("Chaîne masquée")
                loadPanel(pGroup, pQuery, maxOf(idx - 1, 0))
            }
        }
    }

'''
    s = s.replace(marker, add + marker, 1)
    open(p, "w", encoding="utf-8").write(s)
    print("✔ PlayerActivity.kt mis à jour")
PY

sed -i 's/versionCode = [0-9]*/versionCode = 7/; s/versionName = "[0-9.]*"/versionName = "1.6"/' app/build.gradle.kts

echo ""
echo "--- Vérification ---"
grep -c "hideChannel" $PKG/Db.kt | sed 's/^/hideChannel (Db) : /'
grep -c "itemMenu" $PKG/ChannelsActivity.kt | sed 's/^/itemMenu : /'
grep -c "panelMenu" $PKG/PlayerActivity.kt | sed 's/^/panelMenu : /'
grep "versionName" app/build.gradle.kts
echo ""
echo "✅ Masquage appliqué. Étapes suivantes :"
echo "  git add -A && git commit -m 'Masquer chaines et groupes' && git pull --rebase origin main && git push"
