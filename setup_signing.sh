#!/usr/bin/env bash
# =============================================================================
#  setup_signing.sh  -  à lancer à la RACINE du repository (papillo)
#  Crée une clé de signature FIXE : les prochaines versions de l'APK s'installent
#  PAR-DESSUS l'ancienne (sans désinstaller, vos listes et favoris sont conservés).
#  ⚠ Gardez le fichier keystore/release.jks : sans lui, impossible de mettre à jour.
# =============================================================================
set -euo pipefail

[ -f app/build.gradle.kts ] || { echo "❌ Lancez ce script à la racine du repository (dossier contenant app/)."; exit 1; }
command -v keytool >/dev/null 2>&1 || { echo "❌ keytool introuvable (JDK requis). Dans un Codespace : sudo apt-get install -y default-jdk-headless"; exit 1; }

mkdir -p keystore
if [ ! -f keystore/release.jks ]; then
  keytool -genkeypair -keystore keystore/release.jks -alias iptvlite \
    -keyalg RSA -keysize 2048 -validity 10000 \
    -storepass iptvlite -keypass iptvlite \
    -dname "CN=IPTV Lite, O=Perso, C=FR" >/dev/null 2>&1
  echo "✔ Clé créée : keystore/release.jks"
else
  echo "• Clé déjà présente : keystore/release.jks"
fi

# .gitignore : autoriser le keystore dans le dépôt (nécessaire pour GitHub Actions)
if [ -f .gitignore ]; then
  sed -i '/^\*\.jks$/d; /^\*\.keystore$/d' .gitignore
fi

python3 - <<'PY'
p = "app/build.gradle.kts"
s = open(p, encoding="utf-8").read()
if 'signingConfigs {' in s:
    print("• build.gradle.kts déjà configuré")
else:
    block = '''    signingConfigs {
        create("release") {
            storeFile = rootProject.file("keystore/release.jks")
            storePassword = "iptvlite"
            keyAlias = "iptvlite"
            keyPassword = "iptvlite"
        }
    }

    buildTypes {'''
    if "    buildTypes {" not in s or 'signingConfig = signingConfigs.getByName("debug")' not in s:
        raise SystemExit("❌ build.gradle.kts : structure inattendue")
    s = s.replace("    buildTypes {", block, 1)
    s = s.replace('signingConfig = signingConfigs.getByName("debug")', 'signingConfig = signingConfigs.getByName("release")', 1)
    open(p, "w", encoding="utf-8").write(s)
    print("✔ build.gradle.kts mis à jour (signature release fixe)")
PY

echo ""
echo "✅ Signature fixe prête."
echo "⚠ Cette clé est différente de l'ancienne : désinstallez UNE dernière fois l'ancienne version sur la box."
echo "   Ensuite, toutes les mises à jour s'installeront par-dessus."
