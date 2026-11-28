#!/usr/bin/env bash
set -euo pipefail
F=app/src/main/java/com/lite/iptv/PlayerActivity.kt
[ -f "$F" ] || { echo "Lancez ce script a la racine du repository"; exit 1; }

cat > /tmp/newblock.txt <<'BLOCK'
    private fun digitOf(k: Int): Int = when (k) {
        in KeyEvent.KEYCODE_0..KeyEvent.KEYCODE_9 -> k - KeyEvent.KEYCODE_0
        in KeyEvent.KEYCODE_NUMPAD_0..KeyEvent.KEYCODE_NUMPAD_9 -> k - KeyEvent.KEYCODE_NUMPAD_0
        else -> -1
    }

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

BLOCK

python3 - <<'PY'
f = "app/src/main/java/com/lite/iptv/PlayerActivity.kt"
s = open(f, encoding="utf-8").read()
if "dispatchKeyEvent" in s:
    print("PlayerActivity.kt deja a jour")
else:
    a = s.index("    override fun onKeyDown")
    b = s.index("    private fun goToTyped()")
    s = s[:a] + open("/tmp/newblock.txt", encoding="utf-8").read() + s[b:]
    old = "            if (total == 0) return@execute\n"
    new = "            if (total == 0) {\n                ui.post { showInfo(\"Zapping indisponible (liste vide)\") }\n                return@execute\n            }\n"
    s = s.replace(old, new, 1)
    open(f, "w", encoding="utf-8").write(s)
    print("PlayerActivity.kt corrige")

x = "app/src/main/res/layout/activity_player.xml"
t = open(x, encoding="utf-8").read()
if 'android:focusable="false"' not in t:
    t = t.replace('        app:resize_mode="fit"', '        android:focusable="false"\n        app:resize_mode="fit"', 1)
    open(x, "w", encoding="utf-8").write(t)
PY

sed -i 's/versionCode = [0-9]*/versionCode = 2/; s/versionName = "[0-9.]*"/versionName = "1.1"/' app/build.gradle.kts

echo "--- Verification ---"
echo -n "dispatchKeyEvent : "; grep -c "dispatchKeyEvent" "$F"
grep "versionName" app/build.gradle.kts
echo "OK. Maintenant : git add -A && git commit -m 'Fix touches' && git push"
