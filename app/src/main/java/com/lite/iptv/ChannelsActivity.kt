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
            if (i.logo.isNotEmpty()) img.load(i.logo) { size(96); placeholder(R.drawable.ic_placeholder); error(R.drawable.ic_placeholder) } else { img.dispose(); img.setImageResource(R.drawable.ic_placeholder) }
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
