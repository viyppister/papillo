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
