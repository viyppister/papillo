#!/usr/bin/env bash
# patch_lock.sh : verrouillage PIN de chaînes individuelles
set -euo pipefail
cd "$(dirname "$0")"
J=app/src/main/java/com/lite/iptv
if grep -q 'toggleLock' "$J/ChannelsActivity.kt" 2>/dev/null; then
  echo "Patch déjà appliqué."; exit 0
fi
for f in Net.kt Db.kt ChannelsActivity.kt MainActivity.kt Web.kt; do
  [ -f "$J/$f" ] || { echo "Fichier introuvable : $f (applique les patchs précédents)"; exit 1; }
done
if git rev-parse --git-dir >/dev/null 2>&1 && ! git diff --quiet; then
  echo "Des modifications non commitées existent. Fais un commit d'abord."; exit 1
fi

python3 - <<'PY'
import pathlib, sys
J = pathlib.Path("app/src/main/java/com/lite/iptv")
files = {k: J / f for k, f in [("db", "Db.kt"), ("ch", "ChannelsActivity.kt"),
                               ("main", "MainActivity.kt"), ("web", "Web.kt")]}
src = {k: v.read_text(encoding="utf-8") for k, v in files.items()}
errors = []

def rep(key, old, new, label):
    n = src[key].count(old)
    if n != 1:
        errors.append(f"{label} : {n} occurrence(s)")
        return
    src[key] = src[key].replace(old, new)

# ---------------- Db.kt : table des verrous (version 5)
rep("db", 'SQLiteOpenHelper(c, "iptv.db", null, 4)', 'SQLiteOpenHelper(c, "iptv.db", null, 5)', "version db")
rep("db", "        createHide(d)\n    }\n",
    "        createHide(d)\n        createLock(d)\n    }\n", "onCreate lock")
rep("db", "    override fun onUpgrade(d: SQLiteDatabase, o: Int, n: Int) {",
'''    private fun createLock(d: SQLiteDatabase) {
        d.execSQL("CREATE TABLE IF NOT EXISTS locks(sid INTEGER,url TEXT)")
        d.execSQL("CREATE UNIQUE INDEX IF NOT EXISTS idx_locks ON locks(sid,url)")
    }

    override fun onUpgrade(d: SQLiteDatabase, o: Int, n: Int) {''', "createLock")
rep("db", "        if (o < 4) createHide(d)\n",
    "        if (o < 4) createHide(d)\n        if (o < 5) createLock(d)\n", "onUpgrade lock")
rep("db", '        d.delete("hgrp", "sid=?", arrayOf(id.toString()))\n',
    '        d.delete("hgrp", "sid=?", arrayOf(id.toString()))\n        d.delete("locks", "sid=?", arrayOf(id.toString()))\n',
    "deleteSource locks")
rep("db", "    @Synchronized\n    fun sources(): List<Source> {",
'''    @Synchronized
    fun lockedUrls(sid: Long): HashSet<String> {
        val r = HashSet<String>()
        readableDatabase.rawQuery("SELECT url FROM locks WHERE sid=?", arrayOf(sid.toString())).use {
            while (it.moveToNext()) r.add(it.getString(0))
        }
        return r
    }

    @Synchronized
    fun setLocked(sid: Long, url: String, on: Boolean) {
        val d = writableDatabase
        if (on) d.execSQL("INSERT OR IGNORE INTO locks(sid,url) VALUES(?,?)", arrayOf<Any>(sid, url))
        else d.delete("locks", "sid=? AND url=?", arrayOf(sid.toString(), url))
    }

    @Synchronized
    fun sources(): List<Source> {''', "methodes locks")

# ---------------- ChannelsActivity.kt
rep("ch", "    @Volatile private var favs = HashSet<String>()\n",
    "    @Volatile private var favs = HashSet<String>()\n    @Volatile private var locked = HashSet<String>()\n",
    "champ locked")
rep("ch", '            v.findViewById<TextView>(R.id.name).text = (if (i.url in favs) "★ " else "") + i.name',
    '            v.findViewById<TextView>(R.id.name).text = (if (i.url in locked) "🔒 " else "") + (if (i.url in favs) "★ " else "") + i.name',
    "affichage cadenas")
rep("ch", "            favs = db.favUrls(sid)\n            ui.post { itemsA.notifyDataSetChanged() }",
    "            favs = db.favUrls(sid)\n            locked = db.lockedUrls(sid)\n            ui.post { itemsA.notifyDataSetChanged() }",
    "onResume locked")
rep("ch", "            favs = db.favUrls(sid)\n            ui.post {\n                groupsA.set(rows)",
    "            favs = db.favUrls(sid)\n            locked = db.lockedUrls(sid)\n            ui.post {\n                groupsA.set(rows)",
    "loadGroups locked")
rep("ch", "            acts.add { toggleFav(i) }\n",
    '            acts.add { toggleFav(i) }\n'
    '            labels.add(if (i.url in locked) "Déverrouiller (retirer le PIN)" else "🔒 Verrouiller par PIN")\n'
    '            acts.add { toggleLock(i) }\n', "menu lock")
rep("ch", "    private fun open(i: Item) {\n",
'''    private fun open(i: Item) {
        if (i.url in locked) { askPin { open0(i) }; return }
        open0(i)
    }

    private fun open0(i: Item) {
''', "open pin")
rep("ch", "    // ------------------------------------------------------------ Ouverture\n",
'''    // -------------------------------------------------------- Verrouillage PIN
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
''', "bloc PIN chaines")

# ---------------- MainActivity.kt : pas de reprise auto d'une chaîne verrouillée
rep("main", "        if (sources.none { it.id == sid }) return\n",
    "        if (sources.none { it.id == sid }) return\n        if (db.lockedUrls(sid).contains(url)) return\n",
    "resume lock")

# ---------------- Web.kt : pas de lancement via webif d'une chaîne verrouillée
rep("web", "        val item = r.second\n",
    '        val item = r.second\n'
    '        if (db.lockedUrls(sid).contains(item.url)) { err(out, 403, "Chaîne verrouillée par PIN : ouvrez-la sur la TV"); return }\n',
    "web lock")

if errors:
    print("ÉCHEC, aucun fichier modifié :")
    for e in errors: print("  - " + e)
    sys.exit(1)

for k, p in files.items():
    p.write_text(src[k], encoding="utf-8")
print("OK : Db.kt, ChannelsActivity.kt, MainActivity.kt, Web.kt modifiés.")
PY

echo "Puis : git add -A && git commit -m 'verrouillage PIN des chaines' && git push"
