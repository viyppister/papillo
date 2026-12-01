#!/usr/bin/env bash
# patch_suppr_cat.sh : suppression définitive d'une catégorie + version à côté de « papillo »
set -euo pipefail
cd "$(dirname "$0")"
J=app/src/main/java/com/lite/iptv
if grep -q 'deleteGroup' "$J/Db.kt" 2>/dev/null; then
  echo "Patch déjà appliqué."; exit 0
fi
for f in "$J/Db.kt" "$J/ChannelsActivity.kt" "$J/MainActivity.kt" app/src/main/res/layout/activity_main.xml app/build.gradle.kts; do
  [ -f "$f" ] || { echo "Fichier introuvable : $f"; exit 1; }
done
if git rev-parse --git-dir >/dev/null 2>&1 && ! git diff --quiet; then
  echo "Des modifications non commitées existent. Fais un commit d'abord."; exit 1
fi

python3 - <<'PY'
import pathlib, re, sys
J = pathlib.Path("app/src/main/java/com/lite/iptv")
files = {
    "db": J / "Db.kt",
    "ch": J / "ChannelsActivity.kt",
    "main": J / "MainActivity.kt",
    "xml": pathlib.Path("app/src/main/res/layout/activity_main.xml"),
    "gradle": pathlib.Path("app/build.gradle.kts"),
}
src = {k: v.read_text(encoding="utf-8") for k, v in files.items()}
errors = []

def rep(key, old, new, label):
    n = src[key].count(old)
    if n != 1:
        errors.append(f"{label} : {n} occurrence(s)")
        return
    src[key] = src[key].replace(old, new)

# ---------------- Db.kt : suppression d'un groupe
rep("db", "    /** Déplace une chaîne d'un cran dans son groupe",
'''    @Synchronized
    fun countGroup(sid: Long, grp: String): Int =
        readableDatabase.rawQuery(
            "SELECT COUNT(*) FROM items WHERE sid=? AND grp=?", arrayOf(sid.toString(), grp)
        ).use { if (it.moveToFirst()) it.getInt(0) else 0 }

    /**
     * Supprime définitivement toutes les chaînes d'un groupe, avec leurs favoris,
     * masquages et verrous. Un nouvel import de la liste les fera réapparaître.
     */
    @Synchronized
    fun deleteGroup(sid: Long, grp: String) {
        val d = writableDatabase
        val sel = "sid=? AND url IN (SELECT url FROM items WHERE sid=? AND grp=?)"
        val args = arrayOf(sid.toString(), sid.toString(), grp)
        d.beginTransaction()
        try {
            d.delete("hid", sel, args)
            d.delete("favs", sel, args)
            try { d.delete("locks", sel, args) } catch (_: Exception) {}
            d.delete("items", "sid=? AND grp=?", arrayOf(sid.toString(), grp))
            d.delete("hgrp", "sid=? AND grp=?", arrayOf(sid.toString(), grp))
            d.setTransactionSuccessful()
        } finally {
            d.endTransaction()
        }
    }

    /** Déplace une chaîne d'un cran dans son groupe''', "deleteGroup")

# ---------------- ChannelsActivity.kt : menu de catégorie
rep("ch", "        }, { g -> if (!g.special) toggleGroup(g) }) { g ->",
    "        }, { g -> if (!g.special) groupMenu(g) }) { g ->", "appui long groupe")

rep("ch", "    private fun toggleGroup(g: GRow) {",
'''    /** Appui long sur une catégorie : masquer / réafficher, ou supprimer définitivement. */
    private fun groupMenu(g: GRow) {
        val labels = arrayOf(
            if (g.hidden) "Réafficher la catégorie" else "Masquer la catégorie",
            "Supprimer définitivement"
        )
        AlertDialog.Builder(this)
            .setTitle(g.name)
            .setItems(labels) { _, w -> if (w == 0) toggleGroup(g) else confirmDelete(g) }
            .show()
    }

    private fun confirmDelete(g: GRow) {
        io.execute {
            val n = db.countGroup(sid, g.name)
            ui.post {
                AlertDialog.Builder(this)
                    .setTitle("Supprimer « ${g.name} » ?")
                    .setMessage("$n chaîne(s) seront retirées de cette liste.\\n\\nUn rafraîchissement de la liste les fera réapparaître.")
                    .setNegativeButton("Annuler", null)
                    .setPositiveButton("Supprimer") { _, _ -> doDelete(g.name) }
                    .show()
            }
        }
    }

    private fun doDelete(name: String) {
        io.execute {
            db.deleteGroup(sid, name)
            ui.post {
                Toast.makeText(this, "« $name » supprimée", Toast.LENGTH_SHORT).show()
                if (group == name) group = null
                loadGroups()
                reload()
            }
        }
    }

    private fun toggleGroup(g: GRow) {''', "fonctions categorie")

# ---------------- ChannelsActivity.kt : suppression aussi depuis une chaîne (onglets Films / Séries)
rep("ch", '                    labels.add("Masquer le groupe « ${i.group} »")\n                    acts.add { hideGroupOf(i.group) }\n',
    '                    labels.add("Masquer le groupe « ${i.group} »")\n                    acts.add { hideGroupOf(i.group) }\n'
    '                    labels.add("Supprimer la catégorie « ${i.group} »")\n'
    '                    acts.add { confirmDelete(GRow(i.group)) }\n', "menu chaine")

# ---------------- activity_main.xml : version à côté de « papillo »
rep("xml", '''            android:text="papillo"
            android:textColor="@color/accent" android:textSize="34sp" android:textStyle="bold" />
''', '''            android:text="papillo"
            android:textColor="@color/accent" android:textSize="34sp" android:textStyle="bold" />

        <TextView
            android:id="@+id/ver"
            android:layout_width="wrap_content" android:layout_height="wrap_content"
            android:layout_marginStart="12dp"
            android:layout_marginBottom="4dp"
            android:layout_gravity="bottom"
            android:textColor="@color/muted" android:textSize="15sp" />
''', "label version")

# ---------------- MainActivity.kt : renseigner la version
LABEL = ('        val vname = try { packageManager.getPackageInfo(packageName, 0).versionName } catch (_: Exception) { null } ?: "?"\n'
         '        findViewById<TextView>(R.id.ver).text = "v$vname"\n')
toast_block = ('        try {\n'
               '            Toast.makeText(this, "Papillo v" + packageManager.getPackageInfo(packageName, 0).versionName, Toast.LENGTH_SHORT).show()\n'
               '        } catch (_: Exception) {}\n')
if toast_block in src["main"]:
    src["main"] = src["main"].replace(toast_block, LABEL)
else:
    rep("main", "        list = findViewById(R.id.list)\n",
        "        list = findViewById(R.id.list)\n" + LABEL, "version label main")

# ---------------- build.gradle.kts : 1.9 / 10
g = src["gradle"]
g, n1 = re.subn(r"versionCode\s*=\s*\d+", "versionCode = 10", g)
g, n2 = re.subn(r'versionName\s*=\s*"[^"]*"', 'versionName = "1.9"', g)
if n1 != 1 or n2 != 1:
    errors.append(f"build.gradle.kts : versionCode={n1}, versionName={n2}")
else:
    src["gradle"] = g

if errors:
    print("ÉCHEC, aucun fichier modifié :")
    for e in errors: print("  - " + e)
    sys.exit(1)

for k, p in files.items():
    p.write_text(src[k], encoding="utf-8")
print("OK : Db.kt, ChannelsActivity.kt, MainActivity.kt, activity_main.xml, build.gradle.kts (1.9 / 10).")
PY

echo "Puis : git add -A && git commit -m 'suppression categorie + version affichee' && git push"
