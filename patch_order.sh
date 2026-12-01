#!/usr/bin/env bash
# patch_order.sh : appui simple = ouvrir une liste, appui long = menu ; déplacement des chaînes depuis le webif
set -euo pipefail
cd "$(dirname "$0")"
J=app/src/main/java/com/lite/iptv
if grep -q 'moveItem' "$J/Db.kt" 2>/dev/null; then
  echo "Patch déjà appliqué."; exit 0
fi
for f in Db.kt MainActivity.kt Web.kt; do
  [ -f "$J/$f" ] || { echo "Fichier introuvable : $f"; exit 1; }
done
grep -q 'createLock' "$J/Db.kt" || { echo "Applique d'abord patch_lock.sh"; exit 1; }
[ -f app/src/main/assets/web.html ] || { echo "web.html introuvable"; exit 1; }
if git rev-parse --git-dir >/dev/null 2>&1 && ! git diff --quiet; then
  echo "Des modifications non commitées existent. Fais un commit d'abord."; exit 1
fi

python3 - <<'PY'
import pathlib, sys
J = pathlib.Path("app/src/main/java/com/lite/iptv")
files = {
    "db": J / "Db.kt",
    "main": J / "MainActivity.kt",
    "web": J / "Web.kt",
    "html": pathlib.Path("app/src/main/assets/web.html"),
}
src = {k: v.read_text(encoding="utf-8") for k, v in files.items()}
errors = []

def rep(key, old, new, label):
    n = src[key].count(old)
    if n != 1:
        errors.append(f"{label} : {n} occurrence(s)")
        return
    src[key] = src[key].replace(old, new)

# ---------------- Db.kt
rep("db", 'SQLiteOpenHelper(c, "iptv.db", null, 5)', 'SQLiteOpenHelper(c, "iptv.db", null, 6)', "version db")
rep("db", "tvg TEXT DEFAULT '')\")", "tvg TEXT DEFAULT '',ord INTEGER)\")", "schema items")
rep("db", "        if (o < 5) createLock(d)\n",
    "        if (o < 5) createLock(d)\n"
    "        if (o < 6) { try { d.execSQL(\"ALTER TABLE items ADD COLUMN ord INTEGER\") } catch (_: Exception) {} }\n",
    "upgrade ord")
rep("db", '+ " ORDER BY id LIMIT $limit OFFSET $offset"',
    '+ (if (group == FAV) " ORDER BY id" else " ORDER BY COALESCE(ord,id),id") + " LIMIT $limit OFFSET $offset"',
    "ordre TV")
rep("db", 'w + " ORDER BY items.id LIMIT $limit OFFSET $offset"',
    'w + " ORDER BY COALESCE(items.ord,items.id),items.id LIMIT $limit OFFSET $offset"',
    "ordre webif")

MOVE = r'''    /** Déplace une chaîne d'un cran dans son groupe (échange d'ordre avec la voisine). */
    @Synchronized
    fun moveItem(sid: Long, id: Long, up: Boolean): Boolean {
        val d = writableDatabase
        val cur = d.rawQuery(
            "SELECT grp, COALESCE(ord,id) FROM items WHERE id=? AND sid=?",
            arrayOf(id.toString(), sid.toString())
        ).use {
            if (!it.moveToFirst()) return false
            Pair(it.getString(0) ?: "", it.getLong(1))
        }
        val op = if (up) "<" else ">"
        val dir = if (up) "DESC" else "ASC"
        // Valeur numérique écrite dans le SQL : pas de comparaison nombre/texte
        val nb = d.rawQuery(
            "SELECT id, COALESCE(ord,id) FROM items WHERE sid=? AND grp=? AND COALESCE(ord,id) $op ${cur.second} ORDER BY COALESCE(ord,id) $dir LIMIT 1",
            arrayOf(sid.toString(), cur.first)
        ).use {
            if (!it.moveToFirst()) return false
            Pair(it.getLong(0), it.getLong(1))
        }
        d.beginTransaction()
        try {
            d.execSQL("UPDATE items SET ord=? WHERE id=?", arrayOf<Any>(nb.second, id))
            d.execSQL("UPDATE items SET ord=? WHERE id=?", arrayOf<Any>(cur.second, nb.first))
            d.setTransactionSuccessful()
        } finally {
            d.endTransaction()
        }
        return true
    }

    // ------------------------------------------------------------------ Interface web
'''
rep("db", "    // ------------------------------------------------------------------ Interface web\n", MOVE, "moveItem")

# ---------------- MainActivity.kt : appui simple ouvre, appui long = menu
rep("main", "        list.setOnItemClickListener { _, _, pos, _ -> showActions(sources[pos]) }\n",
'''        // Appui simple : ouvre la liste. Appui long (OK maintenu) : menu Ouvrir / Actualiser / Supprimer
        list.setOnItemClickListener { _, _, pos, _ ->
            startActivity(Intent(this, ChannelsActivity::class.java).putExtra("sid", sources[pos].id))
        }
        list.setOnItemLongClickListener { _, _, pos, _ -> showActions(sources[pos]); true }
''', "clic liste")

# ---------------- Web.kt : route /api/move
rep("web", '            "/api/play" -> play(body, out)\n',
'''            "/api/play" -> play(body, out)
            "/api/move" -> {
                val moved = db.moveItem(body.optLong("sid"), body.optLong("id"), body.optBoolean("up"))
                if (moved) ok(out) else err(out, 409, "Impossible de déplacer : déjà en bout de groupe")
            }
''', "route move")

# ---------------- web.html : boutons ▲ ▼ et fonction mv()
rep("html",
    "el('button',{cls:'sec',textContent:'▶',title:'Lire sur la TV',on:{click:()=>act('/api/play',{id:r.id})}}),' ',fv,' ',hd));",
    "el('button',{cls:'sec',textContent:'▲',title:'Monter dans le groupe',on:{click:()=>mv(r.id,true)}}),' ',"
    "el('button',{cls:'sec',textContent:'▼',title:'Descendre dans le groupe',on:{click:()=>mv(r.id,false)}}),' ',"
    "el('button',{cls:'sec',textContent:'▶',title:'Lire sur la TV',on:{click:()=>act('/api/play',{id:r.id})}}),' ',fv,' ',hd));",
    "boutons move")
MVJS = """async function mv(id,up){
  if(!S.g||S.q){alert('Choisissez un groupe (sans recherche) pour déplacer');return}
  if(await act('/api/move',{sid:S.sid,id:id,up:up}))loadItems(true)
}
</script></body></html>"""
rep("html", "</script></body></html>", MVJS, "js mv")

if errors:
    print("ÉCHEC, aucun fichier modifié :")
    for e in errors: print("  - " + e)
    sys.exit(1)

for k, p in files.items():
    p.write_text(src[k], encoding="utf-8")
print("OK : Db.kt, MainActivity.kt, Web.kt, web.html modifiés.")
PY

echo "Puis : git add -A && git commit -m 'ordre des chaines + clic liste' && git push"
