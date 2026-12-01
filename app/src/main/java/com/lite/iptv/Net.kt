package com.lite.iptv

import android.content.Context
import okhttp3.Credentials
import okhttp3.OkHttpClient
import java.net.InetSocketAddress
import java.net.Proxy
import java.util.concurrent.TimeUnit

/**
 * Point unique du réseau : listes, EPG, logos et flux passent tous par ici.
 * Proxy activé + configuration invalide = exception (jamais de connexion directe).
 */
object Net {
    private const val PREFS = "proxy"
    private lateinit var app: Context
    @Volatile private var cached: OkHttpClient? = null

    class Cfg(
        val enabled: Boolean, val type: String, val host: String,
        val port: Int, val user: String, val pass: String
    )

    fun init(ctx: Context) { app = ctx.applicationContext }

    fun cfg(): Cfg {
        val p = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        return Cfg(
            p.getString("host", "")?.isNotBlank() == true && p.getInt("port", 0) in 1..65535,
            p.getString("type", "http") ?: "http",
            p.getString("host", "") ?: "",
            p.getInt("port", 0),
            p.getString("user", "") ?: "",
            p.getString("pass", "") ?: ""
        )
    }

    fun save(c: Cfg) {
        app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putBoolean("on", c.enabled)
            .putString("type", c.type)
            .putString("host", c.host)
            .putInt("port", c.port)
            .putString("user", c.user)
            .putString("pass", c.pass)
            .apply()
        cached = null
    }

    /** Code PIN proxy : stocké en SHA-256 + sel, jamais en clair. */
    fun pinSet(): Boolean = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).contains("pinh")

    private fun hashPin(pin: String, salt: String): String {
        val d = java.security.MessageDigest.getInstance("SHA-256")
        return d.digest((salt + ":" + pin).toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
    }

    /** Vrai si aucun code n'est défini, ou si le code donné est correct. */
    fun checkPin(pin: String): Boolean {
        val p = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val salt = p.getString("pins", null) ?: return true
        val h = p.getString("pinh", null) ?: return true
        return java.security.MessageDigest.isEqual(
            hashPin(pin, salt).toByteArray(), h.toByteArray()
        )
    }

    /** Définit (ou supprime si newPin est vide) le code. Faux si le code courant est incorrect. */
    fun setPin(current: String, newPin: String): Boolean {
        if (!checkPin(current)) return false
        val e = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
        if (newPin.isEmpty()) {
            e.remove("pinh").remove("pins")
        } else {
            val salt = java.util.UUID.randomUUID().toString()
            e.putString("pins", salt).putString("pinh", hashPin(newPin, salt))
        }
        e.apply()
        return true
    }

    /** Client HTTP partagé. Lève IllegalArgumentException si le proxy est activé mais incomplet. */
    fun client(): OkHttpClient {
        cached?.let { return it }
        synchronized(this) {
            cached?.let { return it }
            val b = OkHttpClient.Builder()
                .connectTimeout(20, TimeUnit.SECONDS)
                .readTimeout(120, TimeUnit.SECONDS)
            val c = cfg()
            if (c.enabled) {
                require(c.host.isNotBlank() && c.port in 1..65535) {
                    "Proxy activé mais adresse ou port invalide"
                }
                val socks = c.type == "socks5"
                require(!(socks && c.user.isNotEmpty())) {
                    "SOCKS5 avec identifiant non pris en charge"
                }
                val type = if (socks) Proxy.Type.SOCKS else Proxy.Type.HTTP
                b.proxy(Proxy(type, InetSocketAddress.createUnresolved(c.host, c.port)))
                if (!socks && c.user.isNotEmpty()) {
                    val cred = Credentials.basic(c.user, c.pass)
                    b.proxyAuthenticator { _, r ->
                        r.request.newBuilder().header("Proxy-Authorization", cred).build()
                    }
                }
            }
            return b.build().also { cached = it }
        }
    }
}
