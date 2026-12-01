package com.lite.iptv

import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.KeyEvent
import android.view.View
import android.view.WindowManager
import android.widget.ImageView
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import androidx.appcompat.app.AlertDialog
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.ui.PlayerView
import androidx.recyclerview.widget.LinearLayoutManager
import androidx.recyclerview.widget.RecyclerView
import coil.dispose
import coil.load
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors

/**
 * Lecteur plein écran sans boutons.
 *  - Haut / CH+ : chaîne suivante      - Bas / CH- : chaîne précédente
 *  - 0-9        : numéro de chaîne (position dans la liste affichée), OK pour valider
 *  - OK         : affiche les bandeaux (numéro/nom en haut, EPG en bas)
 *  - Gauche     : panneau des chaînes (haut/bas + OK ; gauche/droite = groupe ; appui long = favori ; Retour = fermer)
 *  - MENU / Rouge : ajoute ou retire la chaîne des favoris
 */
@androidx.annotation.OptIn(UnstableApi::class)
class PlayerActivity : AppCompatActivity() {

    private var player: ExoPlayer? = null
    private lateinit var view: PlayerView
    private lateinit var info: TextView
    private lateinit var bar: View
    private lateinit var epgNow: TextView
    private lateinit var epgNext: TextView
    private lateinit var pb: ProgressBar
    private lateinit var panel: View
    private lateinit var panelTitle: TextView
    private lateinit var panelList: RecyclerView
    private lateinit var panelA: Adapter<Pair<Int, Item>>
    private lateinit var db: Db
    private val io = Executors.newSingleThreadExecutor()
    private val ui = Handler(Looper.getMainLooper())
    private val fmt = SimpleDateFormat("HH:mm", Locale.getDefault())

    private var sid = 0L
    private var group: String? = null
    private var query = ""
    private var pos = 0
    private var total = 0
    private var url = ""
    private var name = ""
    private var tvg = ""
    private var curLogo = ""
    private var retries = 0
    private var typed = ""
    private var solo = false

    // panneau
    private val all = "★ Tout"
    private var pGroups: List<String> = emptyList()
    private var pGroupIdx = 0
    private var pGroup: String? = null
    private var pQuery = ""
    private var pEnd = false
    private var pLoading = false
    @Volatile private var favs = HashSet<String>()

    private val hideInfo = Runnable {
        info.visibility = View.GONE
        bar.visibility = View.GONE
    }
    private val commit = Runnable { goToTyped() }
    private val autoClose = Runnable { closePanel() }

    // ------------------------------------------------ Films et séries (VOD)
    private var vod = false
    private lateinit var vodBar: View
    private lateinit var vodTime: TextView
    private lateinit var vodPb: ProgressBar

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        setContentView(R.layout.activity_player)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        view = findViewById(R.id.player)
        info = findViewById(R.id.info)
        bar = findViewById(R.id.epg_bar)
        epgNow = findViewById(R.id.epg_now)
        epgNext = findViewById(R.id.epg_next)
        pb = findViewById(R.id.epg_pb)
        panel = findViewById(R.id.panel)
        panelTitle = findViewById(R.id.panel_title)
        panelList = findViewById(R.id.panel_list)
        vodBar = findViewById(R.id.vod_bar)
        vodTime = findViewById(R.id.vod_time)
        vodPb = findViewById(R.id.vod_pb)
        vodPb.max = 1000
        db = Db(this)

        url = intent.getStringExtra("url") ?: ""
        name = intent.getStringExtra("name") ?: ""
        tvg = intent.getStringExtra("tvg") ?: ""
        curLogo = intent.getStringExtra("logo") ?: ""
        sid = intent.getLongExtra("sid", 0)
        group = intent.getStringExtra("group")
        query = intent.getStringExtra("query") ?: ""
        pos = intent.getIntExtra("pos", 0)
        solo = pos < 0
        vod = solo || intent.getBooleanExtra("vod", false) ||
            group == Db.MOVIES || group == Db.SERIES_TAB || Db.isVod(group ?: "")

        panelA = Adapter<Pair<Int, Item>>(R.layout.row_item, { v, d ->
            val idx = d.first
            val row = d.second
            v.findViewById<TextView>(R.id.name).text =
                "${idx + 1}  " + (if (row.url in favs) "★ " else "") + row.name
            val img = v.findViewById<ImageView>(R.id.logo)
            if (row.logo.isNotEmpty()) img.load(row.logo) { size(96); placeholder(R.drawable.ic_placeholder); error(R.drawable.ic_placeholder) } else { img.dispose(); img.setImageResource(R.drawable.ic_placeholder) }
        }, { d -> panelMenu(d.first, d.second) }) { d -> selectFromPanel(d.first, d.second) }

        panelList.layoutManager = LinearLayoutManager(this)
        panelList.adapter = panelA
        panelList.setHasFixedSize(true)
        panelList.itemAnimator = null
        panelList.addOnScrollListener(object : RecyclerView.OnScrollListener() {
            override fun onScrolled(rv: RecyclerView, dx: Int, dy: Int) {
                if (!rv.canScrollVertically(1)) morePanel()
            }
        })

        if (!solo) {
            io.execute {
                total = db.count(sid, group, query)
                favs = db.favUrls(sid)
            }
            saveLast()
        }
        refreshBanner()
    }

    override fun onStart() { super.onStart(); start() }
    override fun onStop() { super.onStop(); release() }

    override fun onDestroy() {
        super.onDestroy()
        ui.removeCallbacksAndMessages(null)
        io.shutdown()
    }

    // ------------------------------------------------------------ Télécommande
    private fun digitOf(k: Int): Int = when (k) {
        in KeyEvent.KEYCODE_0..KeyEvent.KEYCODE_9 -> k - KeyEvent.KEYCODE_0
        in KeyEvent.KEYCODE_NUMPAD_0..KeyEvent.KEYCODE_NUMPAD_9 -> k - KeyEvent.KEYCODE_NUMPAD_0
        else -> -1
    }

    // ------------------------------------------------ Commandes films / séries
    private fun vodKey(e: KeyEvent): Boolean {
        val k = e.keyCode
        val mine = when (k) {
            KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER,
            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE, KeyEvent.KEYCODE_MEDIA_PLAY, KeyEvent.KEYCODE_MEDIA_PAUSE,
            KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_DPAD_RIGHT,
            KeyEvent.KEYCODE_MEDIA_REWIND, KeyEvent.KEYCODE_MEDIA_FAST_FORWARD,
            KeyEvent.KEYCODE_DPAD_UP, KeyEvent.KEYCODE_DPAD_DOWN,
            KeyEvent.KEYCODE_CHANNEL_UP, KeyEvent.KEYCODE_CHANNEL_DOWN -> true
            else -> false
        }
        if (!mine) return super.dispatchKeyEvent(e)
        if (e.action == KeyEvent.ACTION_DOWN) onVodKey(k, e.repeatCount)
        return true
    }

    private fun onVodKey(k: Int, repeat: Int) {
        val p = player ?: return
        when (k) {
            KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER,
            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE -> if (repeat == 0) p.playWhenReady = !p.playWhenReady
            KeyEvent.KEYCODE_MEDIA_PLAY -> p.playWhenReady = true
            KeyEvent.KEYCODE_MEDIA_PAUSE -> p.playWhenReady = false
            KeyEvent.KEYCODE_DPAD_LEFT -> seekBy(-10_000L)
            KeyEvent.KEYCODE_DPAD_RIGHT -> seekBy(10_000L)
            KeyEvent.KEYCODE_MEDIA_REWIND -> seekBy(-60_000L)
            KeyEvent.KEYCODE_MEDIA_FAST_FORWARD -> seekBy(60_000L)
            KeyEvent.KEYCODE_DPAD_UP, KeyEvent.KEYCODE_CHANNEL_UP -> seekBy(300_000L)
            KeyEvent.KEYCODE_DPAD_DOWN, KeyEvent.KEYCODE_CHANNEL_DOWN -> seekBy(-300_000L)
        }
        showVod()
    }

    private fun seekBy(delta: Long) {
        val p = player ?: return
        val d = p.duration
        var t = (p.currentPosition + delta).coerceAtLeast(0L)
        if (d > 0) t = t.coerceAtMost(d)
        p.seekTo(t)
    }

    private val vodTick = object : Runnable {
        override fun run() {
            updateVod()
            if (vodBar.visibility == View.VISIBLE) ui.postDelayed(this, 500)
        }
    }

    private val vodHide = Runnable {
        if (player?.isPlaying == true) vodBar.visibility = View.GONE
    }

    private fun showVod() {
        vodBar.visibility = View.VISIBLE
        updateVod()
        ui.removeCallbacks(vodTick)
        ui.postDelayed(vodTick, 500)
        ui.removeCallbacks(vodHide)
        ui.postDelayed(vodHide, 5000)
    }

    private fun updateVod() {
        val p = player ?: return
        val d = p.duration
        val cur = p.currentPosition
        val icon = if (p.playWhenReady) "▶" else "❚❚"
        vodTime.text = "$icon  ${hms(cur)}  /  ${if (d > 0) hms(d) else "--:--"}"
        if (d > 0) vodPb.progress = (cur * 1000 / d).toInt().coerceIn(0, 1000)
    }

    private fun hms(ms: Long): String {
        val s = (ms / 1000).coerceAtLeast(0L)
        val h = s / 3600
        val m = (s % 3600) / 60
        val sec = s % 60
        return if (h > 0) String.format(Locale.US, "%d:%02d:%02d", h, m, sec)
        else String.format(Locale.US, "%02d:%02d", m, sec)
    }

    /** Intercepte les touches AVANT toutes les vues (le lecteur ne peut plus les absorber). */
    override fun dispatchKeyEvent(e: KeyEvent): Boolean {
        if (vod) return vodKey(e)
        if (panel.visibility == View.VISIBLE) return panelKey(e)
        val k = e.keyCode
        val mine = digitOf(k) >= 0 || k == KeyEvent.KEYCODE_DPAD_UP || k == KeyEvent.KEYCODE_DPAD_DOWN ||
            k == KeyEvent.KEYCODE_DPAD_LEFT ||
            k == KeyEvent.KEYCODE_CHANNEL_UP || k == KeyEvent.KEYCODE_CHANNEL_DOWN ||
            k == KeyEvent.KEYCODE_DPAD_CENTER || k == KeyEvent.KEYCODE_ENTER || k == KeyEvent.KEYCODE_NUMPAD_ENTER ||
            k == KeyEvent.KEYCODE_MENU || k == KeyEvent.KEYCODE_PROG_RED
        if (!mine) return super.dispatchKeyEvent(e)
        if (e.action == KeyEvent.ACTION_DOWN && e.repeatCount == 0) onRemoteKey(k)
        return true
    }

    /** Panneau ouvert : Retour = fermer, gauche/droite = groupe, le reste est géré par la liste. */
    private fun panelKey(e: KeyEvent): Boolean {
        val k = e.keyCode
        ui.removeCallbacks(autoClose)
        ui.postDelayed(autoClose, 10000)
        when (k) {
            KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_ESCAPE -> {
                if (e.action == KeyEvent.ACTION_UP) closePanel()
                return true
            }
            KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_DPAD_RIGHT -> {
                if (e.action == KeyEvent.ACTION_DOWN && e.repeatCount == 0) {
                    changeGroup(if (k == KeyEvent.KEYCODE_DPAD_LEFT) -1 else 1)
                }
                return true
            }
        }
        return super.dispatchKeyEvent(e)
    }

    private fun onRemoteKey(k: Int) {
        if (solo) {
            if (k == KeyEvent.KEYCODE_DPAD_CENTER || k == KeyEvent.KEYCODE_ENTER) showInfo(name)
            return
        }
        val digit = digitOf(k)
        if (digit >= 0) {
            if (typed.length < 4) typed += digit
            showInfo(typed)
            ui.removeCallbacks(commit)
            ui.postDelayed(commit, 2000)
            return
        }
        when (k) {
            KeyEvent.KEYCODE_DPAD_UP, KeyEvent.KEYCODE_CHANNEL_UP -> zap(+1)
            KeyEvent.KEYCODE_DPAD_DOWN, KeyEvent.KEYCODE_CHANNEL_DOWN -> zap(-1)
            KeyEvent.KEYCODE_DPAD_LEFT -> openPanel()
            KeyEvent.KEYCODE_MENU, KeyEvent.KEYCODE_PROG_RED -> toggleFavItem(Item(name, curLogo, url, group ?: "", tvg))
            else -> if (typed.isNotEmpty()) {
                ui.removeCallbacks(commit)
                goToTyped()
            } else {
                refreshBanner()
            }
        }
    }

    private fun goToTyped() {
        val n = typed.toIntOrNull()
        typed = ""
        if (n != null) goTo(n - 1, n.toString())
    }

    /** Chaîne suivante (+1) ou précédente (-1), avec retour au début/à la fin de la liste. */
    private fun zap(delta: Int) {
        io.execute {
            if (total == 0) total = db.count(sid, group, query)
            if (total == 0) {
                ui.post { showInfo("Zapping indisponible (liste vide)") }
                return@execute
            }
            var np = pos + delta
            if (np >= total) np = 0
            if (np < 0) np = total - 1
            load(np)
        }
    }

    /** Aller à l'index (0-based) ; [label] = texte affiché si la chaîne n'existe pas. */
    private fun goTo(index: Int, label: String) {
        io.execute {
            if (total == 0) total = db.count(sid, group, query)
            if (index < 0 || index >= total) {
                ui.post { showInfo("$label : introuvable") }
            } else {
                load(index)
            }
        }
    }

    private fun load(index: Int) {
        val item = db.items(sid, group, query, 1, index).firstOrNull() ?: return
        ui.post { playItem(item, index) }
    }

    private fun playItem(item: Item, index: Int) {
        pos = index
        url = item.url
        name = item.name
        tvg = item.tvg
        curLogo = item.logo
        retries = 0
        player?.let { p ->
            p.setMediaItem(MediaItem.fromUri(url))
            p.prepare()
            p.playWhenReady = true
        }
        saveLast()
        refreshBanner()
    }

    /** Mémorise la chaîne pour la reprise automatique au prochain lancement. */
    private fun saveLast() {
        if (solo) return
        getSharedPreferences("last", MODE_PRIVATE).edit()
            .putLong("sid", sid)
            .putString("group", group)
            .putString("query", query)
            .putInt("pos", pos)
            .putString("url", url)
            .putString("name", name)
            .putString("tvg", tvg)
            .putString("logo", curLogo)
            .apply()
    }

    // ---------------------------------------------------------- Favoris
    private fun toggleFavItem(item: Item) {
        io.execute {
            val now = db.toggleFav(sid, item)
            favs = db.favUrls(sid)
            ui.post {
                showInfo(if (now) "★ Ajoutée aux favoris" else "Retirée des favoris")
                panelA.notifyDataSetChanged()
            }
        }
    }

    /** Appui long dans le panneau : favori ou masquer la chaîne. */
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

    // ---------------------------------------------------------- Panneau gauche
    private fun openPanel() {
        ui.removeCallbacks(hideInfo)
        info.visibility = View.GONE
        bar.visibility = View.GONE
        panel.visibility = View.VISIBLE
        ui.removeCallbacks(autoClose)
        ui.postDelayed(autoClose, 10000)
        io.execute {
            if (pGroups.isEmpty()) pGroups = listOf(all, Db.FAV) + db.groups(sid)
            val g = group
            val q = query
            ui.post {
                pGroupIdx = pGroups.indexOf(g ?: all).coerceAtLeast(0)
                loadPanel(g, q, pos)
            }
        }
    }

    private fun closePanel() {
        ui.removeCallbacks(autoClose)
        panel.visibility = View.GONE
    }

    private fun changeGroup(d: Int) {
        if (pGroups.isEmpty()) return
        pGroupIdx = (pGroupIdx + d + pGroups.size) % pGroups.size
        val label = pGroups[pGroupIdx]
        loadPanel(if (label == all) null else label, "", 0)
    }

    private fun loadPanel(g: String?, q: String, focusIdx: Int) {
        pGroup = g
        pQuery = q
        pLoading = true
        pEnd = false
        panelTitle.text = "◀  " + (g ?: "Toutes les chaînes") + "  ▶"
        val n = maxOf(focusIdx + 120, 150)
        io.execute {
            val l = db.items(sid, g, q, n, 0)
            ui.post {
                if (g == pGroup && q == pQuery) {
                    panelA.set(l.mapIndexed { i, row -> Pair(i, row) })
                    pEnd = l.size < n
                    val idx = if (focusIdx < l.size) focusIdx else 0
                    (panelList.layoutManager as LinearLayoutManager).scrollToPositionWithOffset(idx, 120)
                    panelList.postDelayed({ panelList.findViewHolderForAdapterPosition(idx)?.itemView?.requestFocus() }, 150)
                }
                pLoading = false
            }
        }
    }

    private fun morePanel() {
        if (pLoading || pEnd) return
        pLoading = true
        val g = pGroup
        val q = pQuery
        val off = panelA.data.size
        io.execute {
            val l = db.items(sid, g, q, 200, off)
            ui.post {
                if (g == pGroup && q == pQuery) {
                    panelA.add(l.mapIndexed { i, row -> Pair(off + i, row) })
                    if (l.size < 200) pEnd = true
                }
                pLoading = false
            }
        }
    }

    private fun selectFromPanel(idx: Int, item: Item) {
        group = pGroup
        query = pQuery
        total = 0
        io.execute { total = db.count(sid, group, query) }
        closePanel()
        playItem(item, idx)
    }

    // --------------------------------------------------------------- Bandeaux
    private fun showInfo(text: String) {
        info.text = text
        info.visibility = View.VISIBLE
        ui.removeCallbacks(hideInfo)
        ui.postDelayed(hideInfo, 6000)
    }

    private fun hm(sec: Long): String = fmt.format(Date(sec * 1000))

    /** Bandeau haut (numéro + nom) immédiat, puis bandeau EPG dès que la base répond. */
    private fun refreshBanner() {
        if (solo || vod) {
            showInfo(name)
            return
        }
        val p = pos
        val nm = name
        val tv = tvg
        showInfo("${p + 1}  $nm")
        io.execute {
            val ch = db.epgResolve(tv, nm)
            val now = System.currentTimeMillis() / 1000
            val progs = if (ch != null) db.epgNowNext(ch, now) else emptyList()
            ui.post { if (p == pos && panel.visibility != View.VISIBLE) showEpg(progs, ch != null, now) }
        }
    }

    private fun showEpg(progs: List<Prog>, matched: Boolean, now: Long) {
        if (progs.isEmpty()) {
            epgNow.text = when {
                Epg.running -> "EPG en cours de chargement…"
                matched -> "Aucun programme disponible"
                else -> "Pas de guide pour cette chaîne"
            }
            epgNext.text = ""
            pb.visibility = View.GONE
        } else {
            val a = progs[0]
            if (a.start <= now) {
                epgNow.text = "${hm(a.start)} - ${hm(a.stop)}   ${a.title}"
                pb.visibility = View.VISIBLE
                pb.progress = ((now - a.start) * 100 / (a.stop - a.start).coerceAtLeast(1)).toInt()
                val b = progs.getOrNull(1)
                epgNext.text = if (b != null) "Ensuite  ${hm(b.start)}   ${b.title}" else ""
            } else {
                epgNow.text = "À suivre  ${hm(a.start)}   ${a.title}"
                pb.visibility = View.GONE
                epgNext.text = ""
            }
        }
        bar.visibility = View.VISIBLE
        ui.removeCallbacks(hideInfo)
        ui.postDelayed(hideInfo, 6000)
    }

    // ------------------------------------------------------------------ Lecteur
    private fun start() {
        val okClient = try { Net.client() } catch (e: IllegalArgumentException) {
            Toast.makeText(this, e.message, Toast.LENGTH_LONG).show()
            finish()
            return
        }
        val http = OkHttpDataSource.Factory(okClient)
            .setUserAgent("VLC/3.0.20 LibVLC/3.0.20")

        val loadControl = DefaultLoadControl.Builder()
            .setBufferDurationsMs(10000, 25000, 2000, 4000)
            .setTargetBufferBytes(12 * 1024 * 1024)
            .setPrioritizeTimeOverSizeThresholds(false)
            .build()

        val renderers = DefaultRenderersFactory(this).setEnableDecoderFallback(true)

        val p = ExoPlayer.Builder(this, renderers)
            .setMediaSourceFactory(DefaultMediaSourceFactory(http))
            .setLoadControl(loadControl)
            .build()

        p.addListener(object : Player.Listener {
            override fun onPlayerError(error: PlaybackException) {
                if (retries++ < 3) {
                    p.prepare()
                } else {
                    Toast.makeText(this@PlayerActivity, "Lecture impossible : ${error.errorCodeName}" + (if (Net.cfg().enabled) " (proxy activé : vérifie l'adresse)" else ""), Toast.LENGTH_LONG).show()
                }
            }
            override fun onPlaybackStateChanged(state: Int) {
                if (state == Player.STATE_READY) retries = 0
                if (vod && state == Player.STATE_READY) showVod()
            }
        })

        view.player = p
        p.setMediaItem(MediaItem.fromUri(url))
        p.prepare()
        p.playWhenReady = true
        player = p
    }

    private fun release() {
        view.player = null
        player?.release()
        player = null
    }
}
