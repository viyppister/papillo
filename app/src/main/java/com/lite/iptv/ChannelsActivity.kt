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
    @Volatile private var locked = HashSet<String>()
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
        }, { g -> if (!g.special) groupMenu(g) }) { g ->
            group = if (g.name == all) null else g.name
            reload()
        }

        itemsA = Adapter<Item>(R.layout.row_item, { v, i ->
            v.findViewById<TextView>(R.id.name).text = (if (i.url in locked) "🔒 " else "") + (if (i.url in favs) "★ " else "") + i.name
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
            locked = db.lockedUrls(sid)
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
            rows.add(GRow(Db.MOVIES, special = true))
            rows.add(GRow(Db.SERIES_TAB, special = true))
            for (g in names) if (g !in hid && !Db.isVod(g)) rows.add(GRow(g))
            for (g in names) if (g in hid && !Db.isVod(g)) rows.add(GRow(g, hidden = true))
            favs = db.favUrls(sid)
            locked = db.lockedUrls(sid)
            ui.post {
                groupsA.set(rows)
                itemsA.notifyDataSetChanged()
            }
        }
    }

    /** Appui long sur une catégorie : masquer / réafficher, ou supprimer définitivement. */
    private fun groupMenu(g: GRow) {
        val labels = arrayOf(
            if (g.hidden) "Réafficher la catégorie" else "Masquer la catégorie",
            "Supprimer définitivement"
        )
        AlertDialog.Builder(this)
            .setTitle(g.name)
            .setItems(labels) { _, w -> if (w == 0) toggleGroup(g) else confirmDelete(g) }
            .show()
    }

    private fun confirmDelete(g: GRow) {
        io.execute {
            val n = db.countGroup(sid, g.name)
            ui.post {
                AlertDialog.Builder(this)
                    .setTitle("Supprimer « ${g.name} » ?")
                    .setMessage("$n chaîne(s) seront retirées de cette liste.\n\nUn rafraîchissement de la liste les fera réapparaître.")
                    .setNegativeButton("Annuler", null)
                    .setPositiveButton("Supprimer") { _, _ -> doDelete(g.name) }
                    .show()
            }
        }
    }

    private fun doDelete(name: String) {
        io.execute {
            db.deleteGroup(sid, name)
            ui.post {
                Toast.makeText(this, "« $name » supprimée", Toast.LENGTH_SHORT).show()
                if (group == name) group = null
                loadGroups()
                reload()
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
            labels.add(if (i.url in locked) "Déverrouiller (retirer le PIN)" else "🔒 Verrouiller par PIN")
            acts.add { toggleLock(i) }
            if (group != Db.FAV) {
                labels.add("Masquer cette chaîne")
                acts.add { hide(i) }
                if (i.group.isNotEmpty()) {
                    labels.add("Masquer le groupe « ${i.group} »")
                    acts.add { hideGroupOf(i.group) }
                    labels.add("Supprimer la catégorie « ${i.group} »")
                    acts.add { confirmDelete(GRow(i.group)) }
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

    // -------------------------------------------------------- Verrouillage PIN
    private fun askPin(then: () -> Unit) {
        val input = EditText(this).apply {
            hint = "Code PIN"
            inputType = android.text.InputType.TYPE_CLASS_NUMBER or
                android.text.InputType.TYPE_NUMBER_VARIATION_PASSWORD
        }
        AlertDialog.Builder(this)
            .setTitle("Code PIN")
            .setView(input)
            .setNegativeButton("Annuler", null)
            .setPositiveButton("OK") { _, _ ->
                if (Net.checkPin(input.text.toString())) then()
                else Toast.makeText(this, "Code PIN incorrect", Toast.LENGTH_LONG).show()
            }
            .show()
    }

    private fun askNewPin(then: () -> Unit) {
        val input = EditText(this).apply {
            hint = "Nouveau code (4 à 8 chiffres)"
            inputType = android.text.InputType.TYPE_CLASS_NUMBER or
                android.text.InputType.TYPE_NUMBER_VARIATION_PASSWORD
        }
        AlertDialog.Builder(this)
            .setTitle("Créer un code PIN")
            .setMessage("Ce code protège aussi le proxy.")
            .setView(input)
            .setNegativeButton("Annuler", null)
            .setPositiveButton("Créer") { _, _ ->
                val p = input.text.toString().trim()
                if (!Regex("^[0-9]{4,8}$").matches(p)) {
                    Toast.makeText(this, "Le code doit faire 4 à 8 chiffres", Toast.LENGTH_LONG).show()
                } else {
                    Net.setPin("", p)
                    then()
                }
            }
            .show()
    }

    private fun toggleLock(i: Item) {
        val on = i.url !in locked
        val act: () -> Unit = { doLock(i, on) }
        if (on && !Net.pinSet()) askNewPin(act) else askPin(act)
    }

    private fun doLock(i: Item, on: Boolean) {
        io.execute {
            db.setLocked(sid, i.url, on)
            locked = db.lockedUrls(sid)
            ui.post {
                Toast.makeText(this, if (on) "Chaîne verrouillée" else "Chaîne déverrouillée", Toast.LENGTH_SHORT).show()
                val idx = itemsA.data.indexOfFirst { x -> x === i }
                if (idx >= 0) itemsA.notifyItemChanged(idx)
            }
        }
    }

    // ------------------------------------------------------------ Ouverture
    private fun open(i: Item) {
        if (i.url in locked) { askPin { open0(i) }; return }
        open0(i)
    }

    private fun open0(i: Item) {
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
                .putExtra("vod", Db.isVod(i.group))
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
