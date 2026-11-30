#!/usr/bin/env bash
# patch_proxy.sh : proxy global (HTTP / HTTPS / SOCKS5) pour tout le trafic
set -euo pipefail
cd "$(dirname "$0")"
J=app/src/main/java/com/lite/iptv

if grep -q "Net.client()" "$J/Importer.kt" 2>/dev/null; then
  echo "Patch déjà appliqué."; exit 0
fi
for f in "$J/Importer.kt" "$J/Epg.kt" "$J/PlayerActivity.kt" "$J/App.kt" "$J/MainActivity.kt" app/build.gradle.kts; do
  [ -f "$f" ] || { echo "Fichier introuvable : $f"; exit 1; }
done
# Sécurité : refuse si des modifications non commitées existent (retour arrière facile avec git)
if git rev-parse --git-dir >/dev/null 2>&1 && ! git diff --quiet; then
  echo "Des modifications non commitées existent. Fais un commit d'abord."; exit 1
fi

cat > "$J/Net.kt" <<'KT'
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
            p.getBoolean("on", false),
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
KT

python3 - <<'PY'
import re, pathlib, sys

J = pathlib.Path("app/src/main/java/com/lite/iptv")
files = {
    "Importer": J / "Importer.kt",
    "Epg": J / "Epg.kt",
    "Player": J / "PlayerActivity.kt",
    "App": J / "App.kt",
    "Main": J / "MainActivity.kt",
    "Gradle": pathlib.Path("app/build.gradle.kts"),
}
src = {k: v.read_text(encoding="utf-8") for k, v in files.items()}
errors = []

def sub(key, pattern, repl, n=1):
    s = src[key]
    found = len(re.findall(pattern, s))
    if found != n:
        errors.append(f"{files[key]} : {found} occurrence(s) au lieu de {n} pour {pattern[:60]!r}")
        return
    fn = repl if callable(repl) else (lambda m, r=repl: r)
    src[key] = re.sub(pattern, fn, s)

HTTP_BLOCK = r"private val http = OkHttpClient\.Builder\(\)[\s\S]*?\.build\(\)"
sub("Importer", HTTP_BLOCK, "private val http get() = Net.client()")
sub("Epg", HTTP_BLOCK, "private val http get() = Net.client()")

sub("Player",
    r"val http = DefaultHttpDataSource\.Factory\(\)[\s\S]*?\.setReadTimeoutMs\(20000\)",
    """val okClient = try { Net.client() } catch (e: IllegalArgumentException) {
            Toast.makeText(this, e.message, Toast.LENGTH_LONG).show()
            finish()
            return
        }
        val http = OkHttpDataSource.Factory(okClient)
            .setUserAgent("VLC/3.0.20 LibVLC/3.0.20")""")
sub("Player",
    r"(import androidx\.media3\.datasource\.DefaultHttpDataSource\n)",
    lambda m: m.group(1) + "import androidx.media3.datasource.okhttp.OkHttpDataSource\n")

sub("App", r"        super\.onCreate\(\)\n",
    lambda m: m.group(0) + "        Net.init(this)\n")
sub("App", r"        \.allowRgb565\(true\)\n",
    "        .okHttpClient { Net.client() }\n        .allowRgb565(true)\n")

BTN = """        // Bouton Proxy à côté de « Ajouter une liste » (à styler plus tard)
        (findViewById<Button>(R.id.btn_add).parent as ViewGroup).let { row ->
            val px = Button(this).apply { text = "Proxy"; setOnClickListener { showProxy() } }
            row.addView(px, row.indexOfChild(findViewById<Button>(R.id.btn_add)) + 1)
        }
"""
SHOW = """    private fun showProxy() {
        val c = Net.cfg()
        val box = android.widget.LinearLayout(this).apply {
            orientation = android.widget.LinearLayout.VERTICAL
            setPadding(48, 24, 48, 0)
        }
        fun field(hint: String, value: String, numeric: Boolean = false) = EditText(this).apply {
            this.hint = hint
            setText(value)
            inputType = if (numeric) android.text.InputType.TYPE_CLASS_NUMBER
                        else android.text.InputType.TYPE_CLASS_TEXT
        }
        val on = android.widget.CheckBox(this).apply {
            text = "Proxy activé (tout le trafic)"; isChecked = c.enabled
        }
        val type = field("Type : http, https ou socks5", c.type)
        val host = field("Adresse (IP ou nom)", c.host)
        val port = field("Port", if (c.port > 0) c.port.toString() else "", true)
        val user = field("Identifiant (optionnel, HTTP/HTTPS)", c.user)
        val pass = field("Mot de passe (optionnel)", c.pass)
        for (v in listOf<android.view.View>(on, type, host, port, user, pass)) box.addView(v)
        AlertDialog.Builder(this)
            .setTitle("Proxy")
            .setView(box)
            .setNegativeButton("Annuler", null)
            .setPositiveButton("Enregistrer") { _, _ ->
                val t = type.text.toString().trim().lowercase()
                val kind = when (t) { "socks5" -> "socks5"; "https" -> "https"; else -> "http" }
                Net.save(Net.Cfg(
                    on.isChecked, kind, host.text.toString().trim(),
                    port.text.toString().trim().toIntOrNull() ?: 0,
                    user.text.toString().trim(), pass.text.toString()
                ))
                status.text = if (on.isChecked) "Proxy activé : ${host.text}:${port.text}" else "Proxy désactivé"
            }
            .show()
    }

"""
sub("Main", r"(import android\.view\.View\n)",
    lambda m: m.group(1) + "import android.view.ViewGroup\n")
sub("Main", r"(        findViewById<Button>\(R\.id\.btn_add\)\.setOnClickListener \{ showAdd\(\) \}\n)",
    lambda m: m.group(1) + BTN)
sub("Main", r"(    private fun showAdd\(\) \{\n)", lambda m: SHOW + m.group(1))

sub("Gradle", r"([ \t]*implementation\(\"androidx\.media3:media3-ui:1\.3\.1\"\)\n)",
    lambda m: m.group(1) + '    implementation("androidx.media3:media3-datasource-okhttp:1.3.1")\n')

if errors:
    print("ÉCHEC, aucun fichier modifié :")
    for e in errors: print("  - " + e)
    sys.exit(1)

for k, p in files.items():
    p.write_text(src[k], encoding="utf-8")
print("Fichiers modifiés :", ", ".join(str(p) for p in files.values()))
PY

echo "OK. Vérifie : git diff --stat   puis   git add -A && git commit -m 'proxy global' && git push"
echo "Contrôle : grep -rn 'OkHttpClient.Builder\\|DefaultHttpDataSource' app/src/main/java  (ne doit rien montrer hors Net.kt)"
