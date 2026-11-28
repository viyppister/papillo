package com.lite.iptv

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper

data class Source(val id: Long, val name: String, val type: Int, val url: String, val user: String, val pass: String)
data class Item(val name: String, val logo: String, val url: String, val group: String)

/**
 * Les chaînes sont stockées dans SQLite (disque) et lues par pages :
 * la RAM reste constante même avec 100 000 entrées.
 */
class Db(c: Context) : SQLiteOpenHelper(c, "iptv.db", null, 1) {

    override fun onCreate(d: SQLiteDatabase) {
        d.execSQL("CREATE TABLE sources(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT,type INTEGER,url TEXT,user TEXT,pass TEXT)")
        d.execSQL("CREATE TABLE items(id INTEGER PRIMARY KEY AUTOINCREMENT,sid INTEGER,grp TEXT,name TEXT,logo TEXT,url TEXT)")
        d.execSQL("CREATE INDEX idx_items ON items(sid,grp)")
    }

    override fun onUpgrade(d: SQLiteDatabase, o: Int, n: Int) {}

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
            val st = d.compileStatement("INSERT INTO items(sid,grp,name,logo,url) VALUES(?,?,?,?,?)")
            for (i in batch) {
                st.clearBindings()
                st.bindLong(1, sid)
                st.bindString(2, i.group)
                st.bindString(3, i.name)
                st.bindString(4, i.logo)
                st.bindString(5, i.url)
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
        val sb = StringBuilder("SELECT name,logo,url,grp FROM items WHERE sid=?")
        val args = arrayListOf(sid.toString())
        if (group != null) { sb.append(" AND grp=?"); args += group }
        if (q.isNotEmpty()) { sb.append(" AND name LIKE ?"); args += "%$q%" }
        sb.append(" ORDER BY id LIMIT $limit OFFSET $offset")
        val r = ArrayList<Item>(limit)
        readableDatabase.rawQuery(sb.toString(), args.toTypedArray()).use {
            while (it.moveToNext()) r += Item(it.getString(0), it.getString(1), it.getString(2), it.getString(3))
        }
        return r
    }
}
