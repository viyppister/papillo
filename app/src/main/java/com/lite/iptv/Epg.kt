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
    private val marks = Regex("\\p{Mn}+")
    private val nonAlnum = Regex("[^a-z0-9]+")
    private val suffix = Regex("(fhd|uhd|hd)$")
    private val drop = hashSetOf(
        "fr", "fra", "vf", "vo", "us", "uk", "hd", "fhd", "uhd", "sd", "4k", "8k", "hevc", "h264", "h265",
        "raw", "hq", "lq", "vip", "multi", "backup", "bkp", "1080p", "720p", "2160p", "50fps", "60fps",
        "fps", "fullhd", "ultrahd", "hdtv"
    )

    private fun stripBrackets(s: String): String {
        val sb = StringBuilder(s.length)
        var depth = 0
        for (c in s) {
            if (c == '[' || c == '(' || c == '{') { depth++; sb.append(' ') }
            else if ((c == ']' || c == ')' || c == '}') && depth > 0) depth--
            else if (c == '|') sb.append(' ')
            else if (depth == 0) sb.append(c)
        }
        return sb.toString()
    }

    /** "FR: BEIN SPORTS 1 ᴴᴰ [4K]" et "beIN SPORTS 1" -> "beinsport1". */
    fun norm(raw: String): String {
        var s = Normalizer.normalize(raw, Normalizer.Form.NFKD).lowercase()
        s = s.replace("+", "plus")
        s = stripBrackets(s)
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
