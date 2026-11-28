#!/usr/bin/env bash
# =============================================================================
#  patch_zapping.sh  -  à lancer à la RACINE du repository (papillo)
#  - supprime les boutons du lecteur (lecture/pause...)
#  - haut/bas (ou CH+/CH-) = chaîne suivante / précédente
#  - touches 0-9 = saisie du numéro de chaîne (OK ou 2 s d'attente pour valider)
# =============================================================================
set -euo pipefail

PKG="app/src/main/java/com/lite/iptv"
RES="app/src/main/res"

[ -f "$PKG/PlayerActivity.kt" ] || { echo "❌ Lancez ce script à la racine du repository (dossier contenant app/)."; exit 1; }

# ----------------------------------------------------------------- Layout
cat > $RES/layout/activity_player.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<FrameLayout xmlns:android="http://schemas.android.com/apk/res/android"
    xmlns:app="http://schemas.android.com/apk/res-auto"
    android:layout_width="match_parent" android:layout_height="match_parent"
    android:background="#000000">

    <androidx.media3.ui.PlayerView
        android:id="@+id/player"
        android:layout_width="match_parent" android:layout_height="match_parent"
        android:focusable="false"
        app:resize_mode="fit"
        app:show_buffering="when_playing"
        app:use_controller="false" />

    <TextView
        android:id="@+id/info"
        android:layout_width="wrap_content" android:layout_height="wrap_content"
        android:layout_gravity="top|end"
        android:layout_margin="32dp"
        android:background="#99000000"
        android:padding="14dp"
        android:textColor="#FFFFFF"
        android:textSize="28sp"
        android:visibility="gone" />
</FrameLayout>
EOF

# ----------------------------------------------------------------- Player
cat > $PKG/PlayerActivity.kt <<'EOF'
package com.lite.iptv

import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.KeyEvent
import android.view.View
import android.view.WindowManager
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
import java.util.concurrent.Executors

/**
 * Lecteur plein écran sans boutons.
 *  - Haut / CH+  : chaîne suivante      - Bas / CH-  : chaîne précédente
 *  - 0-9         : numéro de chaîne (position dans la liste affichée), OK pour valider
 *  - OK          : affiche le numéro et le nom de la chaîne
 */
@androidx.annotation.OptIn(UnstableApi::class)
class PlayerActivity : AppCompatActivity() {

    private var player: ExoPlayer? = null
    private lateinit var view: PlayerView
    private lateinit var info: TextView
    private lateinit var db: Db
    private val io = Executors.newSingleThreadExecutor()
    private val ui = Handler(Looper.getMainLooper())

    private var sid = 0L
    private var group: String? = null
    private var query = ""
    private var pos = 0
    private var total = 0
    private var url = ""
    private var name = ""
    private var retries = 0
    private var typed = ""

    private val hideInfo = Runnable { info.visibility = View.GONE }
    private val commit = Runnable { goToTyped() }

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        setContentView(R.layout.activity_player)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        view = findViewById(R.id.player)
        info = findViewById(R.id.info)
        db = Db(this)

        url = intent.getStringExtra("url") ?: ""
        name = intent.getStringExtra("name") ?: ""
        sid = intent.getLongExtra("sid", 0)
        group = intent.getStringExtra("group")
        query = intent.getStringExtra("query") ?: ""
        pos = intent.getIntExtra("pos", 0)

        io.execute { total = db.count(sid, group, query) }
        showInfo("${pos + 1}  $name")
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
                showInfo("${pos + 1}  $name")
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
            load(np, null)
        }
    }

    /** Aller à l'index (0-based) ; [label] = texte affiché si la chaîne n'existe pas. */
    private fun goTo(index: Int, label: String) {
        io.execute {
            if (total == 0) total = db.count(sid, group, query)
            if (index < 0 || index >= total) {
                ui.post { showInfo("$label : introuvable") }
            } else {
                load(index, label)
            }
        }
    }

    private fun load(index: Int, @Suppress("UNUSED_PARAMETER") label: String?) {
        val it = db.items(sid, group, query, 1, index).firstOrNull() ?: return
        ui.post {
            pos = index
            url = it.url
            name = it.name
            retries = 0
            player?.let { p ->
                p.setMediaItem(MediaItem.fromUri(url))
                p.prepare()
                p.playWhenReady = true
            }
            showInfo("${pos + 1}  $name")
        }
    }

    private fun showInfo(text: String) {
        info.text = text
        info.visibility = View.VISIBLE
        ui.removeCallbacks(hideInfo)
        ui.postDelayed(hideInfo, 3000)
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
EOF

# ----------------------------------------------------------------- Patches
python3 - <<'PY'
import sys

# --- Db.kt : ajout de count()
p = "app/src/main/java/com/lite/iptv/Db.kt"
s = open(p, encoding="utf-8").read()
if "fun count(" not in s:
    marker = "    @Synchronized\n    fun items("
    if marker not in s:
        sys.exit("❌ Db.kt : point d'insertion introuvable")
    add = '''    @Synchronized
    fun count(sid: Long, group: String?, q: String): Int {
        val sb = StringBuilder("SELECT COUNT(*) FROM items WHERE sid=?")
        val args = arrayListOf(sid.toString())
        if (group != null) { sb.append(" AND grp=?"); args += group }
        if (q.isNotEmpty()) { sb.append(" AND name LIKE ?"); args += "%$q%" }
        readableDatabase.rawQuery(sb.toString(), args.toTypedArray()).use {
            return if (it.moveToFirst()) it.getInt(0) else 0
        }
    }

'''
    s = s.replace(marker, add + marker, 1)
    open(p, "w", encoding="utf-8").write(s)
    print("✔ Db.kt mis à jour")
else:
    print("• Db.kt déjà à jour")

# --- ChannelsActivity.kt : transmettre le contexte de la liste au lecteur
p = "app/src/main/java/com/lite/iptv/ChannelsActivity.kt"
s = open(p, encoding="utf-8").read()
old = 'startActivity(Intent(this, PlayerActivity::class.java).putExtra("url", i.url).putExtra("name", i.name))'
new = '''startActivity(
                Intent(this, PlayerActivity::class.java)
                    .putExtra("url", i.url)
                    .putExtra("name", i.name)
                    .putExtra("sid", sid)
                    .putExtra("group", group)
                    .putExtra("query", query)
                    .putExtra("pos", itemsA.data.indexOfFirst { x -> x === i })
            )'''
if old in s:
    s = s.replace(old, new, 1)
    open(p, "w", encoding="utf-8").write(s)
    print("✔ ChannelsActivity.kt mis à jour")
elif '.putExtra("pos"' in s:
    print("• ChannelsActivity.kt déjà à jour")
else:
    sys.exit("❌ ChannelsActivity.kt : ligne startActivity introuvable (fichier modifié ?)")
PY

sed -i 's/versionCode = [0-9]*/versionCode = 2/; s/versionName = "[0-9.]*"/versionName = "1.1"/' app/build.gradle.kts

echo ""
echo "✅ Patch appliqué. Étapes suivantes :"
echo "  git add -A && git commit -m 'Zapping + saisie numerique + lecteur sans boutons' && git push"
