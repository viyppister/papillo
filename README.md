# papillo (IPTV Lite)

Lecteur IPTV minimaliste pour box Android TV / Android 13 à faible RAM (2 Go).
Prend en charge les listes **M3U** (URL ou fichier local) et **Xtream Codes** (Live + Films).

## Optimisations mémoire
- Import M3U/JSON en streaming, stockage SQLite, affichage paginé (RAM constante).
- Buffer vidéo plafonné à 12 Mo, décodage matériel uniquement.
- Cache d'images réduit (8 %), logos 96 px en RGB_565.
- R8 + shrinkResources, langues FR/EN seulement, aucune librairie lourde.
- Lecteur libéré dès que l'activité n'est plus visible.

## Compiler l'APK
**Via GitHub (recommandé)** : poussez le dépôt sur GitHub, l'onglet *Actions* → *Build APK*
produit l'artefact `IptvLite-apk` (APK release signé debug, installable directement).

**En local** : JDK 17 + Android SDK + Gradle 8.7 → `gradle assembleRelease`
(optionnel : `gradle wrapper --gradle-version 8.7` pour générer le wrapper).
L'APK se trouve dans `app/build/outputs/apk/release/`.

## Installer sur la box
Copiez l'APK sur une clé USB ou utilisez `adb install app-release.apk`.

## Utilisation
1. *Ajouter une liste* → M3U (URL ou fichier) ou Xtream (serveur, utilisateur, mot de passe).
2. Sélectionnez la liste → *Ouvrir*. Télécommande : haut/bas pour naviguer, OK pour lire.
