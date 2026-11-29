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
