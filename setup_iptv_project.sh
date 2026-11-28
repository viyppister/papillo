#!/usr/bin/env bash
# =============================================================================
#  setup_iptv_project.sh
#  Génère un projet Android complet "IPTV Lite" (M3U + Xtream Codes)
#  Optimisé pour box Android 13 avec 2 Go de RAM.
#  Usage :  placez-vous à la RACINE de votre repository (ex : papillo) puis :
#           bash setup_iptv_project.sh
#  Les fichiers sont créés dans le dossier courant (pas de sous-dossier).
#  Un dossier cible peut être passé en argument (défaut : dossier courant).
# =============================================================================
set -euo pipefail

ROOT="${1:-.}"
PKG_DIR="app/src/main/java/com/lite/iptv"
RES="app/src/main/res"

mkdir -p "$ROOT"/{.github/workflows,"$PKG_DIR","$RES"/{layout,values,drawable,mipmap-anydpi-v26},app}
cd "$ROOT"

# -----------------------------------------------------------------------------
# Gradle (racine)
# -----------------------------------------------------------------------------
cat > settings.gradle.kts <<'EOF'
pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositories {
        google()
        mavenCentral()
    }
}
rootProject.name = "papillo"
include(":app")
EOF

cat > build.gradle.kts <<'EOF'
plugins {
    id("com.android.application") version "8.5.2" apply false
    id("org.jetbrains.kotlin.android") version "1.9.24" apply false
}
EOF

cat > gradle.properties <<'EOF'
org.gradle.jvmargs=-Xmx2g -Dfile.encoding=UTF-8
org.gradle.caching=true
android.useAndroidX=true
android.nonTransitiveRClass=true
kotlin.code.style=official
EOF

cat > .gitignore <<'EOF'
*.iml
.gradle/
build/
local.properties
.idea/
captures/
.externalNativeBuild/
.cxx/
*.apk
*.jks
*.keystore
EOF

# -----------------------------------------------------------------------------
# Gradle (module app) : R8 + shrinkResources + langues limitées
# -----------------------------------------------------------------------------
cat > app/build.gradle.kts <<'EOF'
plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.lite.iptv"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.lite.iptv"
        minSdk = 26
        targetSdk = 33
        versionCode = 1
        versionName = "1.0"
        resourceConfigurations += listOf("fr", "en")
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            // APK installable directement (signé avec la clé debug)
            signingConfig = signingConfigs.getByName("debug")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }

    lint {
        checkReleaseBuilds = false
        abortOnError = false
    }

    packaging {
        resources.excludes += setOf("META-INF/*.version", "META-INF/LICENSE*", "DebugProbesKt.bin", "kotlin/**", "**.kotlin_*")
    }
}

dependencies {
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("androidx.appcompat:appcompat:1.7.0")
    implementation("androidx.recyclerview:recyclerview:1.3.2")
    implementation("androidx.media3:media3-exoplayer:1.3.1")
    implementation("androidx.media3:media3-exoplayer-hls:1.3.1")
    implementation("androidx.media3:media3-ui:1.3.1")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("io.coil-kt:coil:2.6.0")
}
EOF

cat > app/proguard-rules.pro <<'EOF'
# Pas de reflexion utilisee : R8 peut tout optimiser agressivement.
-dontwarn org.conscrypt.**
-dontwarn org.bouncycastle.**
-dontwarn org.openjsse.**
-assumenosideeffects class android.util.Log {
    public static *** d(...);
    public static *** v(...);
}
EOF

# -----------------------------------------------------------------------------
# GitHub Actions : compile l'APK automatiquement
# -----------------------------------------------------------------------------
cat > .github/workflows/build.yml <<'EOF'
name: Build APK

on:
  push:
    branches: [ main, master ]
  workflow_dispatch:

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-java@v4
        with:
          distribution: temurin
          java-version: 17
      - uses: gradle/actions/setup-gradle@v3
        with:
          gradle-version: 8.7
      - name: Build release APK
        run: gradle assembleRelease --no-daemon
      - uses: actions/upload-artifact@v4
        with:
          name: IptvLite-apk
          path: app/build/outputs/apk/release/*.apk
EOF

# -----------------------------------------------------------------------------
# Manifest
# -----------------------------------------------------------------------------
cat > app/src/main/AndroidManifest.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">

    <uses-permission android:name="android.permission.INTERNET" />

    <uses-feature android:name="android.hardware.touchscreen" android:required="false" />
    <uses-feature android:name="android.software.leanback" android:required="false" />

    <application
        android:name=".App"
        android:allowBackup="false"
        android:hardwareAccelerated="true"
        android:icon="@mipmap/ic_launcher"
        android:label="@string/app_name"
        android:theme="@style/Theme.Iptv"
        android:usesCleartextTraffic="true">

        <activity android:name=".MainActivity" android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
                <category android:name="android.intent.category.LEANBACK_LAUNCHER" />
            </intent-filter>
        </activity>

        <activity
            android:name=".ChannelsActivity"
            android:exported="false"
            android:windowSoftInputMode="stateHidden" />

        <activity
            android:name=".PlayerActivity"
            android:configChanges="orientation|screenSize|keyboardHidden|keyboard|navigation|smallestScreenSize|screenLayout"
            android:exported="false"
            android:screenOrientation="sensorLandscape" />
    </application>
</manifest>
EOF

# -----------------------------------------------------------------------------
# Ressources
# -----------------------------------------------------------------------------
cat > $RES/values/strings.xml <<'EOF'
<resources>
    <string name="app_name">IPTV Lite</string>
</resources>
EOF

cat > $RES/values/colors.xml <<'EOF'
<resources>
    <color name="bg">#0F1115</color>
    <color name="focus">#2D6CDF</color>
    <color name="ic_bg">#1B2433</color>
</resources>
EOF

cat > $RES/values/themes.xml <<'EOF'
<resources>
    <style name="Theme.Iptv" parent="Theme.AppCompat.NoActionBar">
        <item name="android:windowBackground">@color/bg</item>
        <item name="colorAccent">@color/focus</item>
    </style>
</resources>
EOF

cat > $RES/drawable/bg_row.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<selector xmlns:android="http://schemas.android.com/apk/res/android">
    <item android:state_focused="true"><shape><solid android:color="@color/focus" /></shape></item>
    <item android:state_pressed="true"><shape><solid android:color="@color/focus" /></shape></item>
    <item><shape><solid android:color="@android:color/transparent" /></shape></item>
</selector>
EOF

cat > $RES/drawable/ic_fg.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="108dp" android:height="108dp"
    android:viewportWidth="108" android:viewportHeight="108">
    <path android:fillColor="#FFFFFF" android:pathData="M43,36 L43,72 L75,54 Z" />
</vector>
EOF

cat > $RES/mipmap-anydpi-v26/ic_launcher.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@color/ic_bg" />
    <foreground android:drawable="@drawable/ic_fg" />
</adaptive-icon>
EOF

cat > $RES/layout/activity_main.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<LinearLayout xmlns:android="http://schemas.android.com/apk/res/android"
    android:layout_width="match_parent" android:layout_height="match_parent"
    android:orientation="vertical" android:padding="24dp">

    <TextView
        android:layout_width="wrap_content" android:layout_height="wrap_content"
        android:text="IPTV Lite" android:textSize="28sp" android:textStyle="bold" />

    <ListView
        android:id="@+id/list"
        android:layout_width="match_parent" android:layout_height="0dp"
        android:layout_weight="1" android:layout_marginTop="12dp" />

    <TextView
        android:id="@+id/status"
        android:layout_width="match_parent" android:layout_height="wrap_content"
        android:paddingTop="8dp" android:paddingBottom="8dp" android:textSize="16sp" />

    <Button
        android:id="@+id/btn_add"
        android:layout_width="wrap_content" android:layout_height="wrap_content"
        android:text="Ajouter une liste" />
</LinearLayout>
EOF

cat > $RES/layout/dialog_add.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<LinearLayout xmlns:android="http://schemas.android.com/apk/res/android"
    android:layout_width="match_parent" android:layout_height="wrap_content"
    android:orientation="vertical" android:padding="16dp">

    <EditText android:id="@+id/et_name" android:layout_width="match_parent" android:layout_height="wrap_content"
        android:hint="Nom" android:inputType="text" android:singleLine="true" />

    <RadioGroup android:id="@+id/rg" android:layout_width="match_parent" android:layout_height="wrap_content"
        android:orientation="horizontal">
        <RadioButton android:id="@+id/rb_m3u" android:layout_width="wrap_content" android:layout_height="wrap_content"
            android:checked="true" android:text="M3U" />
        <RadioButton android:id="@+id/rb_xt" android:layout_width="wrap_content" android:layout_height="wrap_content"
            android:text="Xtream" />
    </RadioGroup>

    <EditText android:id="@+id/et_url" android:layout_width="match_parent" android:layout_height="wrap_content"
        android:hint="URL (http://...)" android:inputType="textUri" android:singleLine="true" />

    <Button android:id="@+id/btn_file" android:layout_width="wrap_content" android:layout_height="wrap_content"
        android:text="Choisir un fichier M3U…" />

    <EditText android:id="@+id/et_user" android:layout_width="match_parent" android:layout_height="wrap_content"
        android:hint="Utilisateur" android:inputType="text" android:singleLine="true" android:visibility="gone" />

    <EditText android:id="@+id/et_pass" android:layout_width="match_parent" android:layout_height="wrap_content"
        android:hint="Mot de passe" android:inputType="text" android:singleLine="true" android:visibility="gone" />
</LinearLayout>
EOF

cat > $RES/layout/activity_channels.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<LinearLayout xmlns:android="http://schemas.android.com/apk/res/android"
    android:layout_width="match_parent" android:layout_height="match_parent"
    android:orientation="vertical" android:padding="12dp">

    <EditText
        android:id="@+id/search"
        android:layout_width="match_parent" android:layout_height="wrap_content"
        android:hint="Rechercher…" android:imeOptions="actionSearch"
        android:inputType="text" android:singleLine="true" />

    <LinearLayout
        android:layout_width="match_parent" android:layout_height="0dp"
        android:layout_weight="1" android:orientation="horizontal">

        <androidx.recyclerview.widget.RecyclerView
            android:id="@+id/groups"
            android:layout_width="0dp" android:layout_height="match_parent"
            android:layout_weight="0.3" />

        <androidx.recyclerview.widget.RecyclerView
            android:id="@+id/items"
            android:layout_width="0dp" android:layout_height="match_parent"
            android:layout_weight="0.7" />
    </LinearLayout>
</LinearLayout>
EOF

cat > $RES/layout/row_group.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<TextView xmlns:android="http://schemas.android.com/apk/res/android"
    android:layout_width="match_parent" android:layout_height="wrap_content"
    android:background="@drawable/bg_row" android:clickable="true" android:focusable="true"
    android:ellipsize="end" android:maxLines="1" android:padding="12dp" android:textSize="16sp" />
EOF

cat > $RES/layout/row_item.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<LinearLayout xmlns:android="http://schemas.android.com/apk/res/android"
    android:layout_width="match_parent" android:layout_height="wrap_content"
    android:background="@drawable/bg_row" android:clickable="true" android:focusable="true"
    android:gravity="center_vertical" android:orientation="horizontal" android:padding="8dp">

    <ImageView
        android:id="@+id/logo"
        android:layout_width="44dp" android:layout_height="44dp"
        android:importantForAccessibility="no" android:scaleType="fitCenter" />

    <TextView
        android:id="@+id/name"
        android:layout_width="0dp" android:layout_height="wrap_content"
        android:layout_marginStart="12dp" android:layout_weight="1"
        android:ellipsize="end" android:maxLines="1" android:textSize="17sp" />
</LinearLayout>
EOF

cat > $RES/layout/activity_player.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<androidx.media3.ui.PlayerView xmlns:android="http://schemas.android.com/apk/res/android"
    xmlns:app="http://schemas.android.com/apk/res-auto"
    android:id="@+id/player"
    android:layout_width="match_parent" android:layout_height="match_parent"
    android:background="#000000"
    app:resize_mode="fit" app:show_buffering="when_playing" app:use_controller="true" />
EOF

# -----------------------------------------------------------------------------
# Code Kotlin
# -----------------------------------------------------------------------------
cat > $PKG_DIR/App.kt <<'EOF'
package com.lite.iptv

import android.app.Application
import coil.ImageLoader
import coil.ImageLoaderFactory
import coil.memory.MemoryCache

/** Cache d'images volontairement petit (8 % de la RAM app) + RGB_565 = moitié moins de mémoire. */
class App : Application(), ImageLoaderFactory {
    override fun newImageLoader(): ImageLoader = ImageLoader.Builder(this)
        .memoryCache { MemoryCache.Builder(this).maxSizePercent(0.08).build() }
        .allowRgb565(true)
        .crossfade(false)
        .respectCacheHeaders(false)
        .build()
}
EOF

cat > $PKG_DIR/Db.kt <<'EOF'
package com.lite.iptv

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper

data class Source(val id: Long, val name: String, val type: Int, val url: String, val user: String, val pass: String)
data class Item(val name: String, val logo: String, val url: String, val group: String)

/**
 * Les chaînes sont stockées dans SQLite (disque) et lues par pages :
 * la RAM reste constante même avec 100 000 entrées.
 */
class Db(c: Context) : SQLiteOpenHelper(c, "iptv.db", null, 1) {

    override fun onCreate(d: SQLiteDatabase) {
        d.execSQL("CREATE TABLE sources(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT,type INTEGER,url TEXT,user TEXT,pass TEXT)")
        d.execSQL("CREATE TABLE items(id INTEGER PRIMARY KEY AUTOINCREMENT,sid INTEGER,grp TEXT,name TEXT,logo TEXT,url TEXT)")
        d.execSQL("CREATE INDEX idx_items ON items(sid,grp)")
    }

    override fun onUpgrade(d: SQLiteDatabase, o: Int, n: Int) {}

    @Synchronized
    fun sources(): List<Source> {
        val r = ArrayList<Source>()
        readableDatabase.rawQuery("SELECT id,name,type,url,user,pass FROM sources ORDER BY id", null).use {
            while (it.moveToNext()) r += Source(it.getLong(0), it.getString(1), it.getInt(2), it.getString(3), it.getString(4), it.getString(5))
        }
        return r
    }

    @Synchronized
    fun addSource(name: String, type: Int, url: String, user: String, pass: String): Long =
        writableDatabase.insert("sources", null, ContentValues().apply {
            put("name", name); put("type", type); put("url", url); put("user", user); put("pass", pass)
        })

    @Synchronized
    fun deleteSource(id: Long) {
        val d = writableDatabase
        d.delete("items", "sid=?", arrayOf(id.toString()))
        d.delete("sources", "id=?", arrayOf(id.toString()))
    }

    @Synchronized
    fun clearItems(sid: Long) {
        writableDatabase.delete("items", "sid=?", arrayOf(sid.toString()))
    }

    @Synchronized
    fun insert(sid: Long, batch: List<Item>) {
        val d = writableDatabase
        d.beginTransaction()
        try {
            val st = d.compileStatement("INSERT INTO items(sid,grp,name,logo,url) VALUES(?,?,?,?,?)")
            for (i in batch) {
                st.clearBindings()
                st.bindLong(1, sid)
                st.bindString(2, i.group)
                st.bindString(3, i.name)
                st.bindString(4, i.logo)
                st.bindString(5, i.url)
                st.executeInsert()
            }
            d.setTransactionSuccessful()
        } finally {
            d.endTransaction()
        }
    }

    @Synchronized
    fun groups(sid: Long): List<String> {
        val r = ArrayList<String>()
        readableDatabase.rawQuery("SELECT DISTINCT grp FROM items WHERE sid=? ORDER BY grp", arrayOf(sid.toString())).use {
            while (it.moveToNext()) r += it.getString(0)
        }
        return r
    }

    @Synchronized
    fun items(sid: Long, group: String?, q: String, limit: Int, offset: Int): List<Item> {
        val sb = StringBuilder("SELECT name,logo,url,grp FROM items WHERE sid=?")
        val args = arrayListOf(sid.toString())
        if (group != null) { sb.append(" AND grp=?"); args += group }
        if (q.isNotEmpty()) { sb.append(" AND name LIKE ?"); args += "%$q%" }
        sb.append(" ORDER BY id LIMIT $limit OFFSET $offset")
        val r = ArrayList<Item>(limit)
        readableDatabase.rawQuery(sb.toString(), args.toTypedArray()).use {
            while (it.moveToNext()) r += Item(it.getString(0), it.getString(1), it.getString(2), it.getString(3))
        }
        return r
    }
}
EOF

cat > $PKG_DIR/Importer.kt <<'EOF'
package com.lite.iptv

import android.content.Context
import android.net.Uri
import android.util.JsonReader
import android.util.JsonToken
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream
import java.io.InputStreamReader
import java.net.URLEncoder
import java.util.concurrent.TimeUnit

/**
 * Import en STREAMING : le fichier M3U / la réponse JSON n'est jamais chargé entièrement
 * en mémoire. Les entrées sont insérées en base par lots de 500.
 */
object Importer {
    private const val BATCH = 500
    private const val UA = "VLC/3.0.20 LibVLC/3.0.20"

    private val http = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(90, TimeUnit.SECONDS)
        .build()

    private fun open(ctx: Context, url: String): InputStream = when {
        url.startsWith("content://") -> ctx.contentResolver.openInputStream(Uri.parse(url)) ?: throw IOException("Fichier illisible")
        url.startsWith("/") -> FileInputStream(url)
        else -> {
            val resp = http.newCall(Request.Builder().url(url).header("User-Agent", UA).build()).execute()
            if (!resp.isSuccessful) { resp.close(); throw IOException("HTTP ${resp.code}") }
            resp.body!!.byteStream()
        }
    }

    fun load(ctx: Context, db: Db, s: Source, progress: (Int) -> Unit): Int {
        db.clearItems(s.id)
        return if (s.type == 0) m3u(ctx, db, s, progress) else xtream(ctx, db, s, progress)
    }

    // ----------------------------------------------------------------- M3U
    private fun attr(l: String, key: String): String {
        val i = l.indexOf(key)
        if (i < 0) return ""
        val st = i + key.length
        val e = l.indexOf('"', st)
        return if (e < 0) "" else l.substring(st, e)
    }

    private fun m3u(ctx: Context, db: Db, s: Source, progress: (Int) -> Unit): Int {
        val none = "Sans groupe"
        var n = 0
        val buf = ArrayList<Item>(BATCH)
        var name = ""; var logo = ""; var grp = none
        open(ctx, s.url).bufferedReader(Charsets.UTF_8, 32768).use { r ->
            var l = r.readLine()
            while (l != null) {
                l = l.trim()
                if (l.startsWith("#EXTINF")) {
                    logo = attr(l, "tvg-logo=\"")
                    val g = attr(l, "group-title=\"")
                    grp = if (g.isEmpty()) none else g
                    name = l.substring(l.lastIndexOf(',') + 1).trim()
                } else if (l.startsWith("#EXTGRP:")) {
                    grp = l.substring(8).trim().ifEmpty { none }
                } else if (l.isNotEmpty() && l[0] != '#') {
                    buf.add(Item(name.ifEmpty { l }, logo, l, grp))
                    n++
                    name = ""; logo = ""; grp = none
                    if (buf.size >= BATCH) { db.insert(s.id, buf); buf.clear(); progress(n) }
                }
                l = r.readLine()
            }
        }
        if (buf.isNotEmpty()) db.insert(s.id, buf)
        return n
    }

    // -------------------------------------------------------------- Xtream
    private fun enc(v: String) = URLEncoder.encode(v, "UTF-8")

    private fun xtream(ctx: Context, db: Db, s: Source, progress: (Int) -> Unit): Int {
        val base = s.url.trim().trimEnd('/')
        val api = "$base/player_api.php?username=${enc(s.user)}&password=${enc(s.pass)}&action="
        var n = xtreamPart(ctx, db, s, base, api, "get_live_categories", "get_live_streams", "live", "", 0, progress)
        try {
            n = xtreamPart(ctx, db, s, base, api, "get_vod_categories", "get_vod_streams", "movie", "Film | ", n, progress)
        } catch (_: Exception) { /* VOD non disponible : on ignore */ }
        return n
    }

    private fun xtreamPart(
        ctx: Context, db: Db, s: Source, base: String, api: String,
        catAct: String, strAct: String, kind: String, prefix: String,
        start: Int, progress: (Int) -> Unit
    ): Int {
        val cats = HashMap<String, String>()
        readArray(open(ctx, api + catAct), setOf("category_id", "category_name")) {
            cats[it["category_id"] ?: ""] = it["category_name"] ?: ""
        }
        var n = start
        val buf = ArrayList<Item>(BATCH)
        readArray(
            open(ctx, api + strAct),
            setOf("name", "stream_icon", "stream_id", "category_id", "container_extension")
        ) { m ->
            val id = m["stream_id"] ?: return@readArray
            val ext = if (kind == "live") "ts" else (m["container_extension"] ?: "mp4")
            val url = "$base/$kind/${s.user}/${s.pass}/$id.$ext"
            val g = prefix + (cats[m["category_id"] ?: ""] ?: "Autres")
            buf.add(Item(m["name"] ?: id, m["stream_icon"] ?: "", url, g))
            n++
            if (buf.size >= BATCH) { db.insert(s.id, buf); buf.clear(); progress(n) }
        }
        if (buf.isNotEmpty()) db.insert(s.id, buf)
        return n
    }

    /** Lit un tableau JSON d'objets en streaming, en ne gardant que les clés utiles. */
    private fun readArray(ins: InputStream, keys: Set<String>, cb: (Map<String, String>) -> Unit) {
        JsonReader(InputStreamReader(ins, Charsets.UTF_8).buffered(32768)).use { r ->
            if (r.peek() != JsonToken.BEGIN_ARRAY) return
            r.beginArray()
            val m = HashMap<String, String>(8)
            while (r.hasNext()) {
                m.clear()
                r.beginObject()
                while (r.hasNext()) {
                    val k = r.nextName()
                    val t = r.peek()
                    if (k in keys && (t == JsonToken.STRING || t == JsonToken.NUMBER)) m[k] = r.nextString() else r.skipValue()
                }
                r.endObject()
                cb(m)
            }
            r.endArray()
        }
    }
}
EOF

cat > $PKG_DIR/Adapter.kt <<'EOF'
package com.lite.iptv

import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import androidx.recyclerview.widget.RecyclerView

/** Adaptateur générique minimaliste (une seule classe pour groupes et chaînes). */
class Adapter<T>(
    private val layout: Int,
    private val bind: (View, T) -> Unit,
    private val click: (T) -> Unit
) : RecyclerView.Adapter<Adapter.VH>() {

    val data = ArrayList<T>()

    class VH(v: View) : RecyclerView.ViewHolder(v)

    override fun onCreateViewHolder(p: ViewGroup, t: Int) = VH(LayoutInflater.from(p.context).inflate(layout, p, false))
    override fun getItemCount() = data.size
    override fun onBindViewHolder(h: VH, i: Int) {
        val d = data[i]
        bind(h.itemView, d)
        h.itemView.setOnClickListener { click(d) }
    }

    fun set(l: List<T>) { data.clear(); data.addAll(l); notifyDataSetChanged() }
    fun add(l: List<T>) { val s = data.size; data.addAll(l); notifyItemRangeInserted(s, l.size) }
}
EOF

cat > $PKG_DIR/MainActivity.kt <<'EOF'
package com.lite.iptv

import android.content.Intent
import android.os.Bundle
import android.view.View
import android.widget.ArrayAdapter
import android.widget.Button
import android.widget.EditText
import android.widget.ListView
import android.widget.RadioButton
import android.widget.TextView
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import java.util.concurrent.Executors

class MainActivity : AppCompatActivity() {

    private lateinit var db: Db
    private lateinit var list: ListView
    private lateinit var status: TextView
    private val io = Executors.newSingleThreadExecutor()
    private var sources = listOf<Source>()
    private var pickTarget: EditText? = null

    private val picker = registerForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) {
            try { contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) } catch (_: Exception) {}
            pickTarget?.setText(uri.toString())
        }
    }

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        setContentView(R.layout.activity_main)
        db = Db(this)
        list = findViewById(R.id.list)
        status = findViewById(R.id.status)
        findViewById<Button>(R.id.btn_add).setOnClickListener { showAdd() }
        list.setOnItemClickListener { _, _, pos, _ -> showActions(sources[pos]) }
        refresh()
    }

    override fun onDestroy() { super.onDestroy(); io.shutdown() }

    private fun refresh() {
        sources = db.sources()
        list.adapter = ArrayAdapter(this, android.R.layout.simple_list_item_1, sources.map { it.name })
        if (sources.isEmpty()) status.text = "Aucune liste. Appuyez sur « Ajouter une liste »."
    }

    private fun showAdd() {
        val v = layoutInflater.inflate(R.layout.dialog_add, null)
        val name = v.findViewById<EditText>(R.id.et_name)
        val url = v.findViewById<EditText>(R.id.et_url)
        val user = v.findViewById<EditText>(R.id.et_user)
        val pass = v.findViewById<EditText>(R.id.et_pass)
        val file = v.findViewById<Button>(R.id.btn_file)
        val xt = v.findViewById<RadioButton>(R.id.rb_xt)
        v.findViewById<RadioButton>(R.id.rb_m3u).setOnCheckedChangeListener { _, on ->
            val m3u = on
            file.visibility = if (m3u) View.VISIBLE else View.GONE
            user.visibility = if (m3u) View.GONE else View.VISIBLE
            pass.visibility = if (m3u) View.GONE else View.VISIBLE
            url.hint = if (m3u) "URL M3U (http://...)" else "Serveur (http://host:port)"
        }
        file.setOnClickListener {
            pickTarget = url
            try { picker.launch(arrayOf("*/*")) } catch (_: Exception) {
                Toast.makeText(this, "Aucun gestionnaire de fichiers : utilisez une URL", Toast.LENGTH_LONG).show()
            }
        }
        AlertDialog.Builder(this)
            .setTitle("Nouvelle liste")
            .setView(v)
            .setNegativeButton("Annuler", null)
            .setPositiveButton("Ajouter") { _, _ ->
                val u = url.text.toString().trim()
                if (u.isEmpty()) return@setPositiveButton
                val n = name.text.toString().trim().ifEmpty { "Liste ${sources.size + 1}" }
                val type = if (xt.isChecked) 1 else 0
                val id = db.addSource(n, type, u, user.text.toString().trim(), pass.text.toString().trim())
                refresh()
                import(sources.first { it.id == id })
            }.show()
    }

    private fun showActions(s: Source) {
        AlertDialog.Builder(this)
            .setTitle(s.name)
            .setItems(arrayOf("Ouvrir", "Actualiser", "Supprimer")) { _, w ->
                when (w) {
                    0 -> startActivity(Intent(this, ChannelsActivity::class.java).putExtra("sid", s.id))
                    1 -> import(s)
                    2 -> { db.deleteSource(s.id); refresh(); status.text = "Liste supprimée" }
                }
            }.show()
    }

    private fun import(s: Source) {
        status.text = "Chargement de « ${s.name} »…"
        io.execute {
            try {
                val n = Importer.load(this, db, s) { c -> runOnUiThread { status.text = "Chargement… $c" } }
                runOnUiThread { status.text = "« ${s.name} » : $n entrées" }
            } catch (e: Exception) {
                runOnUiThread { status.text = "Erreur : ${e.message}" }
            }
        }
    }
}
EOF

cat > $PKG_DIR/ChannelsActivity.kt <<'EOF'
package com.lite.iptv

import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.widget.EditText
import android.widget.ImageView
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import androidx.core.widget.doAfterTextChanged
import androidx.recyclerview.widget.LinearLayoutManager
import androidx.recyclerview.widget.RecyclerView
import coil.dispose
import coil.load
import java.util.concurrent.Executors

/** Liste paginée (200 par 200) : groupes à gauche, chaînes à droite, recherche en haut. */
class ChannelsActivity : AppCompatActivity() {

    private lateinit var db: Db
    private val io = Executors.newSingleThreadExecutor()
    private val ui = Handler(Looper.getMainLooper())
    private var sid = 0L
    private var group: String? = null
    private var query = ""
    private var gen = 0
    private var loading = false
    private var end = false
    private val page = 200
    private val all = "★ Tout"
    private lateinit var itemsA: Adapter<Item>
    private lateinit var groupsA: Adapter<String>
    private val searchRun = Runnable { reload() }

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        setContentView(R.layout.activity_channels)
        db = Db(this)
        sid = intent.getLongExtra("sid", 0)

        groupsA = Adapter(R.layout.row_group, { v, g -> (v as TextView).text = g }) { g ->
            group = if (g == all) null else g
            reload()
        }
        itemsA = Adapter(R.layout.row_item, { v, i ->
            v.findViewById<TextView>(R.id.name).text = i.name
            val img = v.findViewById<ImageView>(R.id.logo)
            if (i.logo.isNotEmpty()) img.load(i.logo) { size(96) } else { img.dispose(); img.setImageDrawable(null) }
        }) { i ->
            startActivity(Intent(this, PlayerActivity::class.java).putExtra("url", i.url).putExtra("name", i.name))
        }

        findViewById<RecyclerView>(R.id.groups).apply {
            layoutManager = LinearLayoutManager(this@ChannelsActivity)
            adapter = groupsA
            setHasFixedSize(true)
            itemAnimator = null
        }
        findViewById<RecyclerView>(R.id.items).apply {
            layoutManager = LinearLayoutManager(this@ChannelsActivity)
            adapter = itemsA
            setHasFixedSize(true)
            itemAnimator = null
            addOnScrollListener(object : RecyclerView.OnScrollListener() {
                override fun onScrolled(rv: RecyclerView, dx: Int, dy: Int) {
                    if (!rv.canScrollVertically(1)) more()
                }
            })
        }
        findViewById<EditText>(R.id.search).doAfterTextChanged {
            query = it.toString().trim()
            ui.removeCallbacks(searchRun)
            ui.postDelayed(searchRun, 350)
        }

        io.execute {
            val g = listOf(all) + db.groups(sid)
            ui.post { groupsA.set(g) }
        }
        reload()
    }

    override fun onDestroy() {
        super.onDestroy()
        ui.removeCallbacksAndMessages(null)
        io.shutdown()
    }

    private fun reload() {
        gen++
        end = false
        loading = false
        itemsA.set(emptyList())
        more()
    }

    private fun more() {
        if (loading || end) return
        loading = true
        val g = gen; val off = itemsA.data.size; val gr = group; val q = query
        io.execute {
            val r = db.items(sid, gr, q, page, off)
            ui.post {
                if (g == gen) {
                    itemsA.add(r)
                    if (r.size < page) end = true
                    loading = false
                }
            }
        }
    }
}
EOF

cat > $PKG_DIR/PlayerActivity.kt <<'EOF'
package com.lite.iptv

import android.os.Bundle
import android.view.WindowManager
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

/**
 * Lecteur Media3 réglé pour 2 Go de RAM :
 *  - buffer plafonné à 12 Mo (au lieu de ~50 Mo par défaut)
 *  - décodage matériel MediaCodec (aucun décodeur logiciel embarqué)
 *  - libération complète du lecteur dès que l'écran n'est plus visible
 */
@androidx.annotation.OptIn(UnstableApi::class)
class PlayerActivity : AppCompatActivity() {

    private var player: ExoPlayer? = null
    private lateinit var view: PlayerView
    private var url = ""
    private var retries = 0

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        setContentView(R.layout.activity_player)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        view = findViewById(R.id.player)
        url = intent.getStringExtra("url") ?: ""
    }

    override fun onStart() { super.onStart(); start() }
    override fun onStop() { super.onStop(); release() }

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

# -----------------------------------------------------------------------------
# README
# -----------------------------------------------------------------------------
cat > README.md <<'EOF'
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
EOF

echo ""
echo "✅ Projet généré à la racine de : $(pwd)"
echo ""
echo "Étapes suivantes :"
echo "  git add ."
echo "  git commit -m 'Ajout application IPTV'"
echo "  git push"
echo "  → puis GitHub > Actions > Build APK > télécharger l'artefact."
