#!/usr/bin/env bash
# 本地打包 Android 安装包（原生 WebView 壳，不需要 Rust / Gradle / Tauri CLI）
# 适用：Termux（aarch64 Android）环境，已安装 termux 包 aapt2、apksigner、openjdk-21（内含 d8 包装），
# 并下载好 Android SDK platform（提供 android.jar）。Tauri 工程源码保持不变，本脚本只读引用 index.html。
#
# 用法：scripts/build-android-webview.sh
# 产物：release/推闸吧-Android-<version>.apk（固定调试签名，可直接侧载覆盖安装，数据保留）
# 说明：签名密钥保存在 .android-signing/（已 gitignore），删掉它会导致新包无法覆盖旧包安装。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/android-sdk}}"
AJ="${ANDROID_JAR:-$(ls "$SDK"/platforms/android-*/android.jar 2>/dev/null | sort -V | tail -1)}"
[ -f "$AJ" ] || { echo "找不到 android.jar，请先安装 Android SDK platform（ANDROID_JAR 可手动指定）" >&2; exit 1; }
for c in javac d8 aapt2 apksigner keytool zip unzip; do
  command -v "$c" >/dev/null 2>&1 || { echo "缺少命令：$c" >&2; exit 1; }
done

VER="$(grep -o '"version": *"[^"]*"' "$ROOT/package.json" | head -1 | sed 's/.*"\([^"]*\)"$/\1/')"
# versionCode 由版本号推导：6.8.0 -> 680000，随版本号单调递增
# 注意：早期用日期做过 versionCode（261230 = 26年12月30日），这里必须保持比它大，否则无法覆盖安装旧包
IFS=. read -r VMAJ VMIN VPAT <<< "$VER"
VC=$((10#$VMAJ * 100000 + 10#$VMIN * 10000 + 10#$VPAT * 100))
if [ "$VC" -le 261230 ]; then VC=261231; fi
BUILD="${TMPDIR:-/tmp}/tuizha-webview-apk"
rm -rf "$BUILD"
mkdir -p "$BUILD/src/com/tuizha/simulator" "$BUILD/assets" "$BUILD/classes" "$BUILD/dex" "$BUILD/res/values"

# 图标与字符串资源直接复用 Tauri Android 工程里的
RES="$ROOT/src-tauri/gen/android/app/src/main/res"
cp -r "$RES"/mipmap-* "$BUILD/res/"
cp -r "$RES/drawable" "$RES/drawable-v24" "$BUILD/res/"
cp "$RES/values/strings.xml" "$RES/values/colors.xml" "$RES/values/ic_launcher_background.xml" "$BUILD/res/values/"
cp "$ROOT/index.html" "$BUILD/assets/index.html"

cat > "$BUILD/res/values/tz_theme.xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<resources>
  <color name="tz_bg">#080B10</color>
  <style name="TzTheme" parent="@android:style/Theme.Material.NoActionBar">
    <item name="android:windowBackground">@color/tz_bg</item>
    <item name="android:colorBackground">@color/tz_bg</item>
    <item name="android:statusBarColor">@color/tz_bg</item>
    <item name="android:navigationBarColor">@color/tz_bg</item>
  </style>
</resources>
XML

mkdir -p "$BUILD/res/values-v35"
cat > "$BUILD/res/values-v35/tz_theme.xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<resources>
  <style name="TzTheme" parent="@android:style/Theme.Material.NoActionBar">
    <item name="android:windowBackground">@color/tz_bg</item>
    <item name="android:colorBackground">@color/tz_bg</item>
    <item name="android:statusBarColor">@color/tz_bg</item>
    <item name="android:navigationBarColor">@color/tz_bg</item>
    <item name="android:windowOptOutEdgeToEdgeEnforcement">true</item>
  </style>
</resources>
XML

cat > "$BUILD/AndroidManifest.xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="com.tuizha.simulator">
    <uses-permission android:name="android.permission.VIBRATE" />
    <application
        android:allowBackup="true"
        android:enableOnBackInvokedCallback="false"
        android:hardwareAccelerated="true"
        android:icon="@mipmap/ic_launcher"
        android:roundIcon="@mipmap/ic_launcher_round"
        android:label="@string/app_name"
        android:supportsRtl="true"
        android:theme="@style/TzTheme">
        <activity
            android:name=".MainActivity"
            android:configChanges="orientation|keyboardHidden|keyboard|screenSize|locale|smallestScreenSize|screenLayout|uiMode|density|fontScale"
            android:exported="true"
            android:launchMode="singleTask"
            android:screenOrientation="sensorLandscape"
            android:windowSoftInputMode="adjustResize">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>
    </application>
</manifest>
XML

cat > "$BUILD/src/com/tuizha/simulator/MainActivity.java" <<'JAVA'
package com.tuizha.simulator;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.ContentValues;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.graphics.Color;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.provider.MediaStore;
import android.util.Base64;
import android.util.Log;
import android.view.View;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.WindowManager;
import android.webkit.ConsoleMessage;
import android.webkit.JavascriptInterface;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Toast;

import java.io.File;
import java.io.FileOutputStream;
import java.io.OutputStream;

public class MainActivity extends Activity {
  private static final String TAG = "Tuizha";
  private static final int REQ_FILE = 1001;
  private WebView webView;
  private ValueCallback<Uri[]> filePathCallback;

  @Override
  protected void onCreate(Bundle savedInstanceState) {
    super.onCreate(savedInstanceState);
    requestWindowFeature(Window.FEATURE_NO_TITLE);
    getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
    if (Build.VERSION.SDK_INT >= 28) {
      getWindow().getAttributes().layoutInDisplayCutoutMode =
          WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES;
    }
    webView = new WebView(this);
    webView.setBackgroundColor(Color.parseColor("#080B10"));
    boolean dbg = (getApplicationInfo().flags & ApplicationInfo.FLAG_DEBUGGABLE) != 0;
    if (Build.VERSION.SDK_INT >= 19 && dbg) WebView.setWebContentsDebuggingEnabled(true);
    WebSettings s = webView.getSettings();
    s.setJavaScriptEnabled(true);
    s.setDomStorageEnabled(true);
    s.setAllowFileAccess(true);
    s.setAllowContentAccess(true);
    s.setMediaPlaybackRequiresUserGesture(false);
    s.setUseWideViewPort(true);
    s.setLoadWithOverviewMode(true);
    s.setSupportZoom(false);
    s.setBuiltInZoomControls(false);
    s.setTextZoom(100);
    s.setCacheMode(WebSettings.LOAD_DEFAULT);
    webView.addJavascriptInterface(new Bridge(), "AndroidBridge");
    webView.setWebViewClient(new WebViewClient() {
      @Override
      public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
        Uri u = request.getUrl();
        if (u != null && "file".equals(u.getScheme())) return false;
        try { startActivity(new Intent(Intent.ACTION_VIEW, u)); } catch (Exception e) {}
        return true;
      }
    });
    webView.setWebChromeClient(new WebChromeClient() {
      @Override
      public boolean onConsoleMessage(ConsoleMessage cm) {
        Log.d(TAG, cm.message() + " @" + cm.lineNumber());
        return true;
      }
      @Override
      public boolean onShowFileChooser(WebView view, ValueCallback<Uri[]> callback, FileChooserParams params) {
        if (filePathCallback != null) { filePathCallback.onReceiveValue(null); }
        filePathCallback = callback;
        try {
          Intent intent = params.createIntent();
          if (intent == null) intent = new Intent(Intent.ACTION_GET_CONTENT);
          intent.addCategory(Intent.CATEGORY_OPENABLE);
          intent.setType("*/*");
          intent.removeExtra(Intent.EXTRA_MIME_TYPES);
          startActivityForResult(Intent.createChooser(intent, "选择文件"), REQ_FILE);
          return true;
        } catch (Exception e) {
          if (filePathCallback != null) { filePathCallback.onReceiveValue(null); filePathCallback = null; }
          Toast.makeText(MainActivity.this, "无法打开文件选择器", Toast.LENGTH_SHORT).show();
          return false;
        }
      }
    });
    if (Build.VERSION.SDK_INT >= 30) {
      // Android 15 (targetSdk 35) 强制 edge-to-edge 下 adjustResize 可能不缩窗口：用 IME inset 给 WebView 底部留出键盘高度
      webView.setOnApplyWindowInsetsListener(new View.OnApplyWindowInsetsListener() {
        @Override
        public WindowInsets onApplyWindowInsets(View v, WindowInsets insets) {
          int ime = insets.getInsets(WindowInsets.Type.ime()).bottom;
          v.setPadding(v.getPaddingLeft(), v.getPaddingTop(), v.getPaddingRight(), ime);
          return insets;
        }
      });
    }
    setContentView(webView);
    hideSystemBars();
    webView.loadUrl("file:///android_asset/index.html");
  }

  @Override
  protected void onActivityResult(int requestCode, int resultCode, Intent data) {
    super.onActivityResult(requestCode, resultCode, data);
    if (requestCode == REQ_FILE) {
      if (filePathCallback == null) return;
      Uri[] results = null;
      if (resultCode == RESULT_OK && data != null) {
        ClipData cd = data.getClipData();
        if (cd != null && cd.getItemCount() > 0) {
          results = new Uri[cd.getItemCount()];
          for (int i = 0; i < cd.getItemCount(); i++) results[i] = cd.getItemAt(i).getUri();
        } else if (data.getData() != null) {
          results = new Uri[] { data.getData() };
        }
      }
      filePathCallback.onReceiveValue(results);
      filePathCallback = null;
    }
  }

  private class Bridge {
    private String safeName(String name) {
      String n = (name == null || name.trim().isEmpty()) ? "tuizha-file" : name.trim();
      n = n.replaceAll("[\\\\/:*?\"<>|]+", "_");
      if (n.length() > 120) n = n.substring(n.length() - 120);
      return n;
    }
    private boolean writeBytes(String name, byte[] bytes, String mime) {
      String safe = safeName(name);
      String where = "";
      boolean ok = true;
      Uri pendingUri = null;
      try {
        if (Build.VERSION.SDK_INT >= 29) {
          ContentValues cv = new ContentValues();
          cv.put(MediaStore.Downloads.DISPLAY_NAME, safe);
          cv.put(MediaStore.Downloads.MIME_TYPE, mime == null ? "application/octet-stream" : mime);
          cv.put(MediaStore.Downloads.IS_PENDING, 1);
          Uri uri = getContentResolver().insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, cv);
          if (uri == null) throw new Exception("MediaStore insert failed");
          pendingUri = uri;
          OutputStream os = getContentResolver().openOutputStream(uri);
          os.write(bytes); os.flush(); os.close();
          cv.clear();
          cv.put(MediaStore.Downloads.IS_PENDING, 0);
          getContentResolver().update(uri, cv, null, null);
          pendingUri = null;
          where = "下载/" + safe;
        } else {
          File dir = getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS);
          if (dir == null) dir = getFilesDir();
          if (!dir.exists()) dir.mkdirs();
          File f = new File(dir, safe);
          FileOutputStream fo = new FileOutputStream(f);
          fo.write(bytes); fo.flush(); fo.close();
          where = f.getAbsolutePath();
        }
      } catch (Exception e) {
        ok = false;
        Log.e(TAG, "save failed", e);
        if (pendingUri != null) { try { getContentResolver().delete(pendingUri, null, null); } catch (Exception e2) {} }
        where = String.valueOf(e.getMessage());
      }
      final boolean okF = ok;
      final String msg = where;
      runOnUiThread(new Runnable() { public void run() { Toast.makeText(MainActivity.this, (okF ? "已导出：" : "保存失败：") + msg, Toast.LENGTH_LONG).show(); } });
      return ok;
    }
    @JavascriptInterface
    public boolean saveText(final String name, final String text, final String mime) {
      try { return writeBytes(name, (text == null ? "" : text).getBytes("UTF-8"), mime); } catch (Exception e) { Log.e(TAG, "saveText", e); return false; }
    }
    @JavascriptInterface
    public boolean saveBase64(final String name, final String b64, final String mime) {
      try { return writeBytes(name, Base64.decode(b64, Base64.DEFAULT), mime); } catch (Exception e) { Log.e(TAG, "saveBase64", e); return false; }
    }
    @JavascriptInterface
    public void copyText(final String text) {
      runOnUiThread(new Runnable() {
        public void run() {
          try {
            ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            cm.setPrimaryClip(ClipData.newPlainText("tuizha", text == null ? "" : text));
            Toast.makeText(MainActivity.this, "已复制到剪贴板", Toast.LENGTH_SHORT).show();
          } catch (Exception e) { Log.e(TAG, "copy", e); }
        }
      });
    }
  }

  private void hideSystemBars() {
    if (Build.VERSION.SDK_INT >= 30) {
      WindowInsetsController c = getWindow().getInsetsController();
      if (c != null) {
        c.hide(WindowInsets.Type.statusBars() | WindowInsets.Type.navigationBars());
        c.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
      }
    } else {
      getWindow().getDecorView().setSystemUiVisibility(
          View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
              | View.SYSTEM_UI_FLAG_FULLSCREEN
              | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
              | View.SYSTEM_UI_FLAG_LAYOUT_STABLE
              | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
              | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN);
    }
  }

  @Override
  public void onWindowFocusChanged(boolean hasFocus) {
    super.onWindowFocusChanged(hasFocus);
    if (hasFocus) hideSystemBars();
  }

  @Override
  public void onBackPressed() {
    if (webView != null && webView.canGoBack()) { webView.goBack(); return; }
    super.onBackPressed();
  }

  @Override protected void onPause() { if (webView != null) { webView.onPause(); webView.pauseTimers(); } super.onPause(); }
  @Override protected void onResume() { super.onResume(); if (webView != null) { webView.resumeTimers(); webView.onResume(); } }

  @Override
  protected void onDestroy() {
    if (webView != null) { webView.loadUrl("about:blank"); webView.removeAllViews(); webView.destroy(); webView = null; }
    super.onDestroy();
  }
}
JAVA

cd "$BUILD"
javac -source 11 -target 11 -classpath "$AJ" -d classes src/com/tuizha/simulator/MainActivity.java 2>&1 | grep -v '^Note:' || true
d8 --lib "$AJ" --min-api 24 --output dex classes/com/tuizha/simulator/*.class
aapt2 compile --dir res -o compiled.zip
aapt2 link -o base.apk -I "$AJ" --manifest AndroidManifest.xml -A assets compiled.zip \
  --min-sdk-version 24 --target-sdk-version 35 --version-code "$VC" --version-name "$VER"
(cd dex && zip -q ../base.apk classes.dex)

# 固定调试签名（保存在仓库 .android-signing/，保证新包能覆盖安装并保留 WebView 数据）
KS_DIR="$ROOT/.android-signing"
KS="$KS_DIR/tuizha.jks"
mkdir -p "$KS_DIR"
if [ ! -f "$KS" ]; then
  keytool -genkeypair -keystore "$KS" -alias tuizha -keyalg RSA -keysize 2048 -validity 10000 \
    -storepass android -keypass android -dname "CN=Tuizha, OU=Dev, O=Tuizha, L=CN, ST=CN, C=CN" >/dev/null 2>&1
  chmod 600 "$KS"
fi
apksigner sign --ks "$KS" --ks-pass pass:android --key-pass pass:android --out tuizha-android.apk base.apk
apksigner verify --print-certs tuizha-android.apk >/dev/null

mkdir -p "$ROOT/release"
cp tuizha-android.apk "$ROOT/release/推闸吧-Android-$VER.apk"
echo "已生成：$ROOT/release/推闸吧-Android-$VER.apk ($(wc -c < "$ROOT/release/推闸吧-Android-$VER.apk") 字节, versionCode=$VC)"
