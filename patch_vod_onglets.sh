#!/usr/bin/env bash
# patch_vod_onglets.sh : onglets Films et Séries séparés dans la liste TV
set -euo pipefail
cd "$(dirname "$0")"
J=app/src/main/java/com/lite/iptv
if grep -q 'MOVIES' "$J/Db.kt" 2>/dev/null; then
  echo "Patch déjà appliqué."; exit 0
fi
for f in Db.kt ChannelsActivity.kt; do
  [ -f "$J/$f" ] || { echo "Fichier introuvable : $f"; exit 1; }
done
grep -q 'createLock' "$J/Db.kt" || { echo "Applique d'abord les patchs précédents"; exit 1; }
if git rev-parse --git-dir >/dev/null 2>&1 && ! git diff --quiet; then
  echo "Des modifications non commitées existent. Fais un commit d'abord."; exit 1
fi

python3 - <<'PY'
import pathlib, sys
J = pathlib.Path("app/src/main/java/com/lite/iptv")
files = {"db": J / "Db.kt", "ch": J / "ChannelsActivity.kt"}
src = {k: v.read_text(encoding="utf-8") for k, v in files.items()}
errors = []

def rep(key, old, new, label):
    n = src[key].count(old)
    if n != 1:
        errors.append(f"{label} : {n} occurrence(s)")
        return
    src[key] = src[key].replace(old, new)

# ---------------- Db.kt
# 1. Constantes des onglets et détection des films / séries
rep("db", '        const val HIDDEN = "✕ Masquées"\n    }\n',
'''        const val HIDDEN = "✕ Masquées"

        /** Onglets Films et Séries (groupes créés par l'import Xtream : « Film | » et « Série | »). */
        const val MOVIES = "🎬 Films"
        const val SERIES_TAB = "📺 Séries"

        fun isVod(g: String): Boolean = g.startsWith("Film | ") || g.startsWith("Série | ")
    }
''', "constantes")

# 2. Requête : onglet Films / Séries, et « Tout » limité aux chaînes en direct
rep("db", '''                if (group != null) {
                    sb.append(" AND grp=?")
                    args += group
                } else {
                    sb.append(" AND grp NOT IN (SELECT grp FROM hgrp WHERE sid=?)")
                    args += sid.toString()
                }''',
'''                if (group == MOVIES) {
                    sb.append(" AND grp LIKE ?")
                    args += "Film | %"
                } else if (group == SERIES_TAB) {
                    sb.append(" AND grp LIKE ?")
                    args += "Série | %"
                } else if (group != null) {
                    sb.append(" AND grp=?")
                    args += group
                } else {
                    sb.append(" AND grp NOT IN (SELECT grp FROM hgrp WHERE sid=?)")
                    args += sid.toString()
                    sb.append(" AND grp NOT LIKE 'Film | %' AND grp NOT LIKE 'Série | %'")
                }''', "requete from")

# ---------------- ChannelsActivity.kt
# 3. Onglets Films / Séries dans la colonne de gauche, groupes VOD retirés de la liste normale
rep("ch", "            rows.add(GRow(Db.HIDDEN, special = true))\n",
'''            rows.add(GRow(Db.HIDDEN, special = true))
            rows.add(GRow(Db.MOVIES, special = true))
            rows.add(GRow(Db.SERIES_TAB, special = true))
''', "onglets")
rep("ch", "            for (g in names) if (g !in hid) rows.add(GRow(g))\n            for (g in names) if (g in hid) rows.add(GRow(g, hidden = true))\n",
'''            for (g in names) if (g !in hid && !Db.isVod(g)) rows.add(GRow(g))
            for (g in names) if (g in hid && !Db.isVod(g)) rows.add(GRow(g, hidden = true))
''', "groupes sans VOD")

if errors:
    print("ÉCHEC, aucun fichier modifié :")
    for e in errors: print("  - " + e)
    sys.exit(1)

for k, p in files.items():
    p.write_text(src[k], encoding="utf-8")
print("OK : Db.kt et ChannelsActivity.kt modifiés.")
PY

echo "Puis : git add -A && git commit -m 'onglets films et series' && git push"
