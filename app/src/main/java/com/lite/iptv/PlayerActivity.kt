package com.lite.iptv

import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.KeyEvent
import android.view.View
import android.view.WindowManager
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.ui.PlayerView
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors

/**
 * Lecteur plein écran sans boutons.
 *  - Haut / CH+ : chaîne suivante      - Bas / CH- : chaîne précédente
 *  - 0-9        : numéro de chaîne (position dans la liste affichée), OK pour valider
 *  - OK         : affiche les bandeaux (numéro/nom en haut, EPG en bas)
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
    private var retries = 0
    private var typed = ""

    private val hideInfo = Runnable {
        info.visibility = View.GONE
        bar.visibility = View.GONE
    }
    private val commit = Runnable { goToTyped() }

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
        db = Db(this)

        url = intent.getStringExtra("url") ?: ""
        name = intent.getStringExtra("name") ?: ""
        tvg = intent.getStringExtra("tvg") ?: ""
        sid = intent.getLongExtra("sid", 0)
        group = intent.getStringExtra("group")
        query = intent.getStringExtra("query") ?: ""
        pos = intent.getIntExtra("pos", 0)

        io.execute { total = db.count(sid, group, query) }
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

    /** Intercepte les touches AVANT toutes les vues (le lecteur ne peut plus les absorber). */
    override fun dispatchKeyEvent(e: KeyEvent): Boolean {
        val k = e.keyCode
        val mine = digitOf(k) >= 0 || k == KeyEvent.KEYCODE_DPAD_UP || k == KeyEvent.KEYCODE_DPAD_DOWN ||
            k == KeyEvent.KEYCODE_CHANNEL_UP || k == KeyEvent.KEYCODE_CHANNEL_DOWN ||
            k == KeyEvent.KEYCODE_DPAD_CENTER || k == KeyEvent.KEYCODE_ENTER || k == KeyEvent.KEYCODE_NUMPAD_ENTER
        if (!mine) return super.dispatchKeyEvent(e)
        if (e.action == KeyEvent.ACTION_DOWN && e.repeatCount == 0) onRemoteKey(k)
        return true
    }

    private fun onRemoteKey(k: Int) {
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
        ui.post {
            pos = index
            url = item.url
            name = item.name
            tvg = item.tvg
            retries = 0
            player?.let { p ->
                p.setMediaItem(MediaItem.fromUri(url))
                p.prepare()
                p.playWhenReady = true
            }
            refreshBanner()
        }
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
        val p = pos
        val nm = name
        val tv = tvg
        showInfo("${p + 1}  $nm")
        io.execute {
            val ch = db.epgResolve(tv, nm)
            val now = System.currentTimeMillis() / 1000
            val progs = if (ch != null) db.epgNowNext(ch, now) else emptyList()
            ui.post { if (p == pos) showEpg(progs, ch != null, now) }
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
        val http = DefaultHttpDataSource.Factory()
            .setUserAgent("VLC/3.0.20 LibVLC/3.0.20")
            .setAllowCrossProtocolRedirects(true)
            .setConnectTimeoutMs(15000)
            .setReadTimeoutMs(20000)

        val load = DefaultLoadControl.Builder()
            .setBufferDurationsMs(10000, 25000, 2000, 4000)
            .setTargetBufferBytes(12 * 1024 * 1024)
            .setPrioritizeTimeOverSizeThresholds(false)
            .build()

        val renderers = DefaultRenderersFactory(this).setEnableDecoderFallback(true)

        val p = ExoPlayer.Builder(this, renderers)
            .setMediaSourceFactory(DefaultMediaSourceFactory(http))
            .setLoadControl(load)
            .build()

        p.addListener(object : Player.Listener {
            override fun onPlayerError(error: PlaybackException) {
                if (retries++ < 3) {
                    p.prepare()
                } else {
                    Toast.makeText(this@PlayerActivity, "Lecture impossible : ${error.errorCodeName}", Toast.LENGTH_LONG).show()
                }
            }
            override fun onPlaybackStateChanged(state: Int) {
                if (state == Player.STATE_READY) retries = 0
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
