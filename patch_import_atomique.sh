#!/usr/bin/env bash
# patch_import_atomique.sh : import en zone temporaire, bascule en une seule transaction
set -euo pipefail
cd "$(dirname "$0")"
J=app/src/main/java/com/lite/iptv
if grep -q 'commitItems' "$J/Db.kt" 2>/dev/null; then
  echo "Patch déjà appliqué."; exit 0
fi
for f in Db.kt Importer.kt; do
  [ -f "$J/$f" ] || { echo "Fichier introuvable : $f"; exit 1; }
done
if git rev-parse --git-dir >/dev/null 2>&1 && ! git diff --quiet; then
  echo "Des modifications non commitées existent. Fais un commit d'abord."; exit 1
fi

python3 - <<'PY'
import pathlib, sys
J = pathlib.Path("app/src/main/java/com/lite/iptv")
files = {"db": J / "Db.kt", "imp": J / "Importer.kt"}
src = {k: v.read_text(encoding="utf-8") for k, v in files.items()}
errors = []

def rep(key, old, new, label):
    n = src[key].count(old)
    if n != 1:
        errors.append(f"{label} : {n} occurrence(s)")
        return
    src[key] = src[key].replace(old, new)

# ---------------- Db.kt
# 1. Commit atomique : remplace les anciennes lignes par la zone temporaire
rep("db", "    @Synchronized\n    fun insert(sid: Long, batch: List<Item>) {",
'''    /**
     * Bascule en une seule transaction : les anciennes chaînes de [sid] sont remplacées
     * par celles de la zone temporaire [stage]. Si la transaction échoue, rien ne change.
     */
    @Synchronized
    fun commitItems(sid: Long, stage: Long) {
        val d = writableDatabase
        d.beginTransaction()
        try {
            d.delete("items", "sid=?", arrayOf(sid.toString()))
            d.execSQL("UPDATE items SET sid=? WHERE sid=?", arrayOf<Any>(sid, stage))
            d.setTransactionSuccessful()
        } finally {
            d.endTransaction()
        }
    }

    @Synchronized
    fun insert(sid: Long, batch: List<Item>) {''', "commitItems")

# 2. Suppression d'une liste : nettoie aussi une zone temporaire restée après un arrêt brutal
rep("db", '        d.delete("items", "sid=?", arrayOf(id.toString()))\n',
    '        d.delete("items", "sid=?", arrayOf(id.toString()))\n'
    '        d.delete("items", "sid=?", arrayOf((-id).toString()))\n', "deleteSource stage")

# ---------------- Importer.kt
# 3. load() : import dans la zone temporaire, puis bascule seulement si tout a réussi
rep("imp", '''    fun load(ctx: Context, db: Db, s: Source, progress: (Int) -> Unit): Int {
        db.clearItems(s.id)
        return if (s.type == 0) m3u(ctx, db, s, progress) else xtream(ctx, db, s, progress)
    }''',
'''    /**
     * Import atomique : les entrées sont écrites sous un identifiant temporaire négatif
     * (invisible de l'interface). L'ancienne liste n'est remplacée qu'à la fin.
     * En cas d'erreur (réseau, proxy, JSON invalide), la zone temporaire est vidée
     * et l'ancienne liste reste affichée.
     */
    fun load(ctx: Context, db: Db, s: Source, progress: (Int) -> Unit): Int {
        val stage = s.copy(id = -s.id)
        db.clearItems(stage.id)
        val n = try {
            if (s.type == 0) m3u(ctx, db, stage, progress) else xtream(ctx, db, stage, progress)
        } catch (e: Throwable) {
            db.clearItems(stage.id)
            throw e
        }
        db.commitItems(s.id, stage.id)
        return n
    }''', "load atomique")

if errors:
    print("ÉCHEC, aucun fichier modifié :")
    for e in errors: print("  - " + e)
    sys.exit(1)

for k, p in files.items():
    p.write_text(src[k], encoding="utf-8")
print("OK : Db.kt et Importer.kt modifiés.")
PY

echo "Puis : git add -A && git commit -m 'import atomique' && git push"
