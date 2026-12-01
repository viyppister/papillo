#!/usr/bin/env bash
# patch_lecteur_vod.sh : commandes lecture (pause, avance/retour) pour films et séries
set -euo pipefail
cd "$(dirname "$0")"
J=app/src/main/java/com/lite/iptv
L=app/src/main/res/layout/activity_player.xml
if grep -q 'vodKey' "$J/PlayerActivity.kt" 2>/dev/null; then
  echo "Patch déjà appliqué."; exit 0
fi
for f in "$J/PlayerActivity.kt" "$J/ChannelsActivity.kt" "$J/Web.kt" "$J/Db.kt" "$L"; do
  [ -f "$f" ] || { echo "Fichier introuvable : $f"; exit 1; }
done
grep -q 'isVod' "$J/Db.kt" || { echo "Applique d'abord patch_vod_onglets.sh"; exit 1; }
if git rev-parse --git-dir >/dev/null 2>&1 && ! git diff --quiet; then
  echo "Des modifications non commitées existent. Fais un commit d'abord."; exit 1
fi

python3 - <<'PY'
import pathlib, sys
J = pathlib.Path("app/src/main/java/com/lite/iptv")
files = {
    "pl": J / "PlayerActivity.kt",
    "ch": J / "ChannelsActivity.kt",
    "web": J / "Web.kt",
    "xml": pathlib.Path("app/src/main/res/layout/activity_player.xml"),
}
src = {k: v.read_text(encoding="utf-8") for k, v in files.items()}
errors = []

def rep(key, old, new, label):
    n = src[key].count(old)
    if n != 1:
        errors.append(f"{label} : {n} occurrence(s)")
        return
    src[key] = src[key].replace(old, new)

# ---------------- activity_player.xml : barre VOD (en bas, même style que l'EPG)
rep("xml", "    <!-- Panneau gauche : liste des chaînes -->\n",
'''    <!-- Barre VOD : temps et progression (films et séries uniquement) -->
    <LinearLayout
        android:id="@+id/vod_bar"
        android:layout_width="match_parent" android:layout_height="wrap_content"
        android:layout_gravity="bottom"
        android:background="@drawable/bg_epg"
        android:orientation="vertical"
        android:paddingStart="40dp" android:paddingEnd="40dp"
        android:paddingTop="30dp" android:paddingBottom="22dp"
        android:visibility="gone">

        <TextView
            android:id="@+id/vod_time"
            android:layout_width="match_parent" android:layout_height="wrap_content"
            android:textColor="#FFFFFF" android:textSize="22sp" android:textStyle="bold" />

        <ProgressBar
            android:id="@+id/vod_pb"
            style="?android:attr/progressBarStyleHorizontal"
            android:layout_width="match_parent" android:layout_height="6dp"
            android:layout_marginTop="8dp"
            android:max="1000"
            android:progressDrawable="@drawable/pb_epg" />
    </LinearLayout>

    <!-- Panneau gauche : liste des chaînes -->
''', "barre xml")

# ---------------- PlayerActivity.kt : champs
rep("pl", "    private val autoClose = Runnable { closePanel() }\n",
'''    private val autoClose = Runnable { closePanel() }

    // ------------------------------------------------ Films et séries (VOD)
    private var vod = false
    private lateinit var vodBar: View
    private lateinit var vodTime: TextView
    private lateinit var vodPb: ProgressBar
''', "champs vod")

# ---------------- PlayerActivity.kt : liaison des vues et détection VOD
rep("pl", "        panelList = findViewById(R.id.panel_list)\n",
'''        panelList = findViewById(R.id.panel_list)
        vodBar = findViewById(R.id.vod_bar)
        vodTime = findViewById(R.id.vod_time)
        vodPb = findViewById(R.id.vod_pb)
        vodPb.max = 1000
''', "liaison vues")
rep("pl", "        solo = pos < 0\n",
'''        solo = pos < 0
        vod = solo || intent.getBooleanExtra("vod", false) ||
            group == Db.MOVIES || group == Db.SERIES_TAB || Db.isVod(group ?: "")
''', "detection vod")

# ---------------- PlayerActivity.kt : touches (VOD intercepte tout avant le panneau)
rep("pl", "    override fun dispatchKeyEvent(e: KeyEvent): Boolean {\n        if (panel.visibility == View.VISIBLE) return panelKey(e)\n",
    "    override fun dispatchKeyEvent(e: KeyEvent): Boolean {\n        if (vod) return vodKey(e)\n        if (panel.visibility == View.VISIBLE) return panelKey(e)\n",
    "dispatch vod")

# ---------------- PlayerActivity.kt : titre sans EPG pour la VOD
rep("pl", "        if (solo) {\n            showInfo(name)\n            return\n        }\n",
    "        if (solo || vod) {\n            showInfo(name)\n            return\n        }\n", "banner vod")

# ---------------- PlayerActivity.kt : afficher la barre quand la lecture démarre
rep("pl", "                if (state == Player.STATE_READY) retries = 0\n",
    "                if (state == Player.STATE_READY) retries = 0\n                if (vod && state == Player.STATE_READY) showVod()\n",
    "ready vod")

# ---------------- PlayerActivity.kt : fonctions de commande
VODFUN = '''    // ------------------------------------------------ Commandes films / séries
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

'''
rep("pl", "    /** Intercepte les touches AVANT toutes les vues", VODFUN + "    /** Intercepte les touches AVANT toutes les vues", "fonctions vod")

# ---------------- ChannelsActivity.kt : indiquer au lecteur qu'il s'agit d'un film / épisode
rep("ch", '                .putExtra("query", query)\n                .putExtra("pos", itemsA.data.indexOfFirst { x -> x === i })\n',
    '                .putExtra("query", query)\n                .putExtra("vod", Db.isVod(i.group))\n                .putExtra("pos", itemsA.data.indexOfFirst { x -> x === i })\n',
    "ouverture vod")

# ---------------- Web.kt : même indication depuis le webif
rep("web", '            .putExtra("query", "")\n',
    '            .putExtra("query", "")\n            .putExtra("vod", Db.isVod(item.group))\n', "webif vod")

if errors:
    print("ÉCHEC, aucun fichier modifié :")
    for e in errors: print("  - " + e)
    sys.exit(1)

for k, p in files.items():
    p.write_text(src[k], encoding="utf-8")
print("OK : PlayerActivity.kt, ChannelsActivity.kt, Web.kt, activity_player.xml modifiés.")
PY

echo "Puis : git add -A && git commit -m 'lecteur VOD : pause, avance, retour' && git push"
