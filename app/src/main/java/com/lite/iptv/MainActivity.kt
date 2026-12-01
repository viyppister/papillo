package com.lite.iptv

import android.content.Intent
import android.content.SharedPreferences
import android.os.Bundle
import android.view.View
import android.view.ViewGroup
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
        try {
            Toast.makeText(this, "Papillo v" + packageManager.getPackageInfo(packageName, 0).versionName, Toast.LENGTH_SHORT).show()
        } catch (_: Exception) {}
        status = findViewById(R.id.status)
        findViewById<Button>(R.id.btn_add).setOnClickListener { showAdd() }
        // Bouton Proxy à côté de « Ajouter une liste » (à styler plus tard)
        (findViewById<Button>(R.id.btn_add).parent as ViewGroup).let { row ->
            val add = findViewById<Button>(R.id.btn_add)
            val px = Button(this)
            // Même apparence que « Ajouter une liste » (thème orangé de l'app)
            px.background = add.background?.constantState?.newDrawable()?.mutate() ?: add.background
            px.setTextColor(add.textColors)
            px.textSize = add.textSize / resources.displayMetrics.scaledDensity
            px.typeface = add.typeface
            px.setPadding(add.paddingLeft, add.paddingTop, add.paddingRight, add.paddingBottom)
            px.minHeight = add.minHeight
            px.minimumWidth = add.minimumWidth
            px.layoutParams = add.layoutParams
            fun lbl() {
                val c = Net.cfg()
                px.text = if (c.enabled) "Proxy : OUI" else "Proxy : NON"
            }
            lbl()
            px.setOnClickListener { showProxy { lbl() } }
            row.addView(px, row.indexOfChild(add) + 1)
        }
        // Appui simple : ouvre la liste. Appui long (OK maintenu) : menu Ouvrir / Actualiser / Supprimer
        list.setOnItemClickListener { _, _, pos, _ ->
            startActivity(Intent(this, ChannelsActivity::class.java).putExtra("sid", sources[pos].id))
        }
        list.setOnItemLongClickListener { _, _, pos, _ -> showActions(sources[pos]); true }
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
        // Interface web (désactivée par défaut)
        val webBtn = findViewById<Button>(R.id.btn_web)
        val webStatus = findViewById<TextView>(R.id.web_status)
        fun webLabel() {
            webBtn.text = "Web : " + (if (Web.running) "OUI" else "NON")
            webStatus.text = if (Web.running) "Interface web :  http://" + Web.ip() + ":" + Web.PORT + "     PIN : " + Web.pin() else ""
        }
        if (prefs.getBoolean("web", false)) {
            try {
                val saved = prefs.getString("pin", null)
                val pin = if (saved != null) saved else Web.newPin()
                prefs.edit().putString("pin", pin).apply()
                Web.start(this, pin)
            } catch (t: Throwable) {
            }
        }
        webLabel()
        webBtn.setOnClickListener {
            if (Web.running) {
                Web.stop()
                prefs.edit().putBoolean("web", false).apply()
            } else {
                val pin = Web.newPin()
                prefs.edit().putBoolean("web", true).putString("pin", pin).apply()
                try {
                    Web.start(this, pin)
                } catch (t: Throwable) {
                    Toast.makeText(this, "Serveur web impossible : " + t.message, Toast.LENGTH_LONG).show()
                }
            }
            webLabel()
        }

        if (b == null && prefs.getBoolean("auto", true)) resume(prefs)
    }

    override fun onResume() {
        super.onResume()
        if (::db.isInitialized) refresh()
    }

    override fun onDestroy() { super.onDestroy(); io.shutdown() }

    private fun resume(p: SharedPreferences) {
        val url = p.getString("url", null) ?: return
        val sid = p.getLong("sid", 0)
        if (sources.none { it.id == sid }) return
        if (db.lockedUrls(sid).contains(url)) return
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
        list.adapter = ArrayAdapter(this, R.layout.row_source, sources.map { it.name })
        if (sources.isEmpty()) status.text = "Aucune liste. Appuyez sur « Ajouter une liste »."
    }

    private fun showProxy(after: () -> Unit = {}) {
        if (!Net.pinSet()) { showProxyForm(after); return }
        val input = EditText(this).apply {
            hint = "Code PIN proxy"
            inputType = android.text.InputType.TYPE_CLASS_NUMBER or
                android.text.InputType.TYPE_NUMBER_VARIATION_PASSWORD
        }
        AlertDialog.Builder(this)
            .setTitle("Code PIN proxy")
            .setView(input)
            .setNegativeButton("Annuler", null)
            .setPositiveButton("OK") { _, _ ->
                if (Net.checkPin(input.text.toString())) showProxyForm(after)
                else Toast.makeText(this, "Code PIN incorrect", Toast.LENGTH_LONG).show()
            }
            .show()
    }

    private fun showProxyForm(after: () -> Unit = {}) {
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
            text = "Proxy activé (tout le trafic)"; isChecked = true; visibility = android.view.View.GONE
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
                after()
            }
            .show()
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
