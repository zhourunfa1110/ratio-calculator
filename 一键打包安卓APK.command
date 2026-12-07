#!/bin/zsh
set -e
cd "$(dirname "$0")"

echo "=================================================="
echo "🔨 计算 v3.1 - 安卓原生 APK 一键打包工具"
echo "=================================================="

# 自动检测内置 JDK 17（如果系统 PATH 里没有）
if [ -z "$JAVA_HOME" ] && [ -d "$HOME/Library/Android/jdk17" ]; then
  FOUND_JDK=$(ls -1d "$HOME"/Library/Android/jdk17/jdk-*/Contents/Home 2>/dev/null | head -n 1)
  if [ -n "$FOUND_JDK" ]; then
    export JAVA_HOME="$FOUND_JDK"
    export PATH="$JAVA_HOME/bin:$PATH"
  fi
fi

# 1. 自动查找本机 Android SDK
SDK_DIR=""
for cand in "$ANDROID_HOME" "$ANDROID_SDK_ROOT" "$HOME/Library/Android/sdk" "/opt/homebrew/share/android-commandlinetools" "/usr/local/share/android-commandlinetools"; do
  if [ -n "$cand" ] && [ -d "$cand/build-tools" ] && [ -d "$cand/platforms" ]; then
    SDK_DIR="$cand"
    break
  fi
done

if [ -z "$SDK_DIR" ]; then
  echo "❌ 未在本机找到 Android SDK（需要 build-tools 和 platforms）。"
  exit 1
fi

BT_DIR=$(ls -1d "$SDK_DIR"/build-tools/* 2>/dev/null | sort -V | tail -n 1)
PLAT_DIR=$(ls -1d "$SDK_DIR"/platforms/android-* 2>/dev/null | sort -V | tail -n 1)
ANDROID_JAR="$PLAT_DIR/android.jar"
AAPT2="$BT_DIR/aapt2"
D8="$BT_DIR/d8"
ZIPALIGN="$BT_DIR/zipalign"
APKSIGNER="$BT_DIR/apksigner"

echo "✅ Android SDK: $SDK_DIR"
echo "✅ Build Tools: $(basename "$BT_DIR") | Platform: $(basename "$PLAT_DIR")"

# 2. 自动读取已保存的云端配置 .cloud_env（首次运行后自动记住，以后免填）
if [ -f "./.cloud_env" ]; then
  source "./.cloud_env"
fi
if [ -z "$SB_URL" ]; then
  echo ""
  read "SB_URL?请输入 Supabase Project URL（直接回车跳过）："
fi
if [ -z "$PUB_KEY" ]; then
  read "PUB_KEY?请输入 Supabase 公开 Publishable Key（直接回车跳过）："
fi
if [ -n "$SB_URL" ] && [ -n "$PUB_KEY" ]; then
  printf 'SB_URL="%s"
PUB_KEY="%s"
' "$SB_URL" "$PUB_KEY" > "./.cloud_env"
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

mkdir -p "$WORK_DIR/src/com/local/ratiocalc" "$WORK_DIR/res/mipmap-xxhdpi" "$WORK_DIR/res/mipmap-xxxhdpi" "$WORK_DIR/assets" "$WORK_DIR/classes" "$WORK_DIR/compiled_res"

cp "./index.html" "$WORK_DIR/assets/index.html"
python3 -c "
import sys
p, u, k = sys.argv[1], sys.argv[2].strip().rstrip('/'), sys.argv[3].strip()
txt = open(p, 'r', encoding='utf-8').read()
if u:
    txt = txt.replace('__SUPABASE_URL__', u)
if k:
    txt = txt.replace('__SUPABASE_PUBLIC_KEY__', k)
open(p, 'w', encoding='utf-8').write(txt)
" "$WORK_DIR/assets/index.html" "$SB_URL" "$PUB_KEY"
if [ -n "$SB_URL" ] || [ -n "$PUB_KEY" ]; then
  echo "✅ 已将云端地址与公开 Key 写入本次安装包。源码里的占位符保持不变。"
fi

[ -f "./icon-192.png" ] && cp "./icon-192.png" "$WORK_DIR/res/mipmap-xxhdpi/ic_launcher.png"
[ -f "./icon-512.png" ] && cp "./icon-512.png" "$WORK_DIR/res/mipmap-xxxhdpi/ic_launcher.png"

# 3. AndroidManifest.xml（应用名：计算，含联网/震动/相册写入兼容权限）
cat << 'EOF' > "$WORK_DIR/AndroidManifest.xml"
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="com.local.ratiocalc"
    android:versionCode="4"
    android:versionName="3.1">
    <uses-sdk android:minSdkVersion="24" android:targetSdkVersion="34" />
    <uses-permission android:name="android.permission.INTERNET" />
    <uses-permission android:name="android.permission.VIBRATE" />
    <uses-permission android:name="android.permission.WRITE_EXTERNAL_STORAGE" android:maxSdkVersion="28" />
    <application
        android:label="计算"
        android:icon="@mipmap/ic_launcher"
        android:allowBackup="true"
        android:usesCleartextTraffic="true"
        android:hardwareAccelerated="true"
        android:theme="@android:style/Theme.DeviceDefault.Light.NoActionBar">
        <activity
            android:name=".MainActivity"
            android:exported="true"
            android:configChanges="orientation|screenSize|keyboardHidden"
            android:windowSoftInputMode="adjustResize">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>
    </application>
</manifest>
EOF

# 4. MainActivity.java（支持多图选择上传 + 保存图片到手机相册 + 剪贴板/分享）
cat << 'EOF' > "$WORK_DIR/src/com/local/ratiocalc/MainActivity.java"
package com.local.ratiocalc;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.ContentResolver;
import android.content.ContentValues;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.provider.MediaStore;
import android.util.Base64;
import android.webkit.JavascriptInterface;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;

import java.io.File;
import java.io.FileOutputStream;
import java.io.OutputStream;

public class MainActivity extends Activity {
    private static final int FILE_CHOOSER_REQ = 1001;
    private WebView webView;
    private ValueCallback<Uri[]> filePathCallback;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        webView = new WebView(this);
        setContentView(webView);

        WebSettings s = webView.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setDatabaseEnabled(true);
        s.setAllowFileAccess(true);
        s.setAllowContentAccess(true);
        s.setAllowFileAccessFromFileURLs(true);
        s.setAllowUniversalAccessFromFileURLs(true);
        s.setMixedContentMode(WebSettings.MIXED_CONTENT_ALWAYS_ALLOW);
        s.setUserAgentString(s.getUserAgentString() + " RatioCalcNativeApp/3.1");

        webView.addJavascriptInterface(new AndroidBridge(), "AndroidBridge");
        webView.setWebViewClient(new WebViewClient());
        webView.setWebChromeClient(new WebChromeClient() {
            @Override
            public boolean onShowFileChooser(WebView view, ValueCallback<Uri[]> callback, FileChooserParams params) {
                if (filePathCallback != null) {
                    filePathCallback.onReceiveValue(null);
                }
                filePathCallback = callback;
                Intent intent = new Intent(Intent.ACTION_GET_CONTENT);
                intent.addCategory(Intent.CATEGORY_OPENABLE);
                intent.setType("image/*");
                intent.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);
                try {
                    startActivityForResult(Intent.createChooser(intent, "选择图片（可多选）"), FILE_CHOOSER_REQ);
                } catch (Exception e) {
                    filePathCallback = null;
                    return false;
                }
                return true;
            }
        });

        webView.loadUrl("file:///android_asset/index.html");
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == FILE_CHOOSER_REQ && filePathCallback != null) {
            Uri[] results = null;
            if (resultCode == Activity.RESULT_OK && data != null) {
                if (data.getClipData() != null) {
                    ClipData clip = data.getClipData();
                    int count = clip.getItemCount();
                    results = new Uri[count];
                    for (int i = 0; i < count; i++) {
                        results[i] = clip.getItemAt(i).getUri();
                    }
                } else if (data.getData() != null) {
                    results = new Uri[] { data.getData() };
                }
            }
            filePathCallback.onReceiveValue(results);
            filePathCallback = null;
        }
    }

    @Override
    public void onBackPressed() {
        if (webView != null && webView.canGoBack()) {
            webView.goBack();
        } else {
            super.onBackPressed();
        }
    }

    private class AndroidBridge {
        @JavascriptInterface
        public void copyText(String text) {
            ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            if (cm != null) {
                cm.setPrimaryClip(ClipData.newPlainText("RatioCalc", text));
            }
        }

        @JavascriptInterface
        public String readClipboard() {
            ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            if (cm != null && cm.hasPrimaryClip() && cm.getPrimaryClip().getItemCount() > 0) {
                CharSequence cs = cm.getPrimaryClip().getItemAt(0).coerceToText(MainActivity.this);
                return cs != null ? cs.toString() : "";
            }
            return "";
        }

        @JavascriptInterface
        public void shareText(String title, String text) {
            Intent intent = new Intent(Intent.ACTION_SEND);
            intent.setType("text/plain");
            intent.putExtra(Intent.EXTRA_SUBJECT, title);
            intent.putExtra(Intent.EXTRA_TEXT, text);
            startActivity(Intent.createChooser(intent, title));
        }

        @JavascriptInterface
        public void saveCsv(String filename, String content) {
            shareText(filename, content);
        }

        @JavascriptInterface
        public boolean saveImage(String dataUrl, String filename) {
            try {
                if (dataUrl == null || dataUrl.isEmpty()) return false;
                String base64Part = dataUrl;
                String mime = "image/jpeg";
                int commaIdx = dataUrl.indexOf(',');
                if (commaIdx > 0) {
                    String header = dataUrl.substring(0, commaIdx);
                    if (header.contains("image/png")) mime = "image/png";
                    else if (header.contains("image/webp")) mime = "image/webp";
                    base64Part = dataUrl.substring(commaIdx + 1);
                }
                byte[] bytes = Base64.decode(base64Part, Base64.DEFAULT);
                String safeName = (filename != null && !filename.trim().isEmpty())
                        ? filename.trim()
                        : ("IMG_" + System.currentTimeMillis() + ".jpg");

                if (Build.VERSION.SDK_INT >= 29) {
                    ContentValues values = new ContentValues();
                    values.put(MediaStore.Images.Media.DISPLAY_NAME, safeName);
                    values.put(MediaStore.Images.Media.MIME_TYPE, mime);
                    values.put(MediaStore.Images.Media.RELATIVE_PATH, Environment.DIRECTORY_PICTURES + "/计算");
                    values.put(MediaStore.Images.Media.IS_PENDING, 1);
                    ContentResolver resolver = getContentResolver();
                    Uri uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values);
                    if (uri == null) return false;
                    try (OutputStream os = resolver.openOutputStream(uri)) {
                        if (os == null) return false;
                        os.write(bytes);
                        os.flush();
                    }
                    values.clear();
                    values.put(MediaStore.Images.Media.IS_PENDING, 0);
                    resolver.update(uri, values, null, null);
                    return true;
                } else {
                    File dir = new File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES), "计算");
                    if (!dir.exists()) dir.mkdirs();
                    File outFile = new File(dir, safeName);
                    try (FileOutputStream fos = new FileOutputStream(outFile)) {
                        fos.write(bytes);
                        fos.flush();
                    }
                    Intent scanIntent = new Intent(Intent.ACTION_MEDIA_SCANNER_SCAN_FILE, Uri.fromFile(outFile));
                    sendBroadcast(scanIntent);
                    return true;
                }
            } catch (Exception e) {
                return false;
            }
        }
    }
}
EOF

# 5. 编译资源、Java、DEX、打包并签名
"$AAPT2" compile --dir "$WORK_DIR/res" -o "$WORK_DIR/compiled_res/res.zip"
"$AAPT2" link \
  -I "$ANDROID_JAR" \
  --manifest "$WORK_DIR/AndroidManifest.xml" \
  -A "$WORK_DIR/assets" \
  -R "$WORK_DIR/compiled_res/res.zip" \
  --java "$WORK_DIR/src" \
  -o "$WORK_DIR/unaligned.apk"

javac --release 8 -cp "$ANDROID_JAR" -d "$WORK_DIR/classes" "$WORK_DIR/src/com/local/ratiocalc/MainActivity.java"
"$D8" --lib "$ANDROID_JAR" --output "$WORK_DIR" "$WORK_DIR"/classes/com/local/ratiocalc/*.class

(cd "$WORK_DIR" && zip -q -u "$WORK_DIR/unaligned.apk" classes.dex)
"$ZIPALIGN" -f 4 "$WORK_DIR/unaligned.apk" "$WORK_DIR/aligned.apk"

KEYSTORE="./ratio-calc-v3.keystore"
if [ -z "${KEYSTORE_PASS:-}" ] && [ -f "./.keystore_pass" ]; then
  KEYSTORE_PASS="$(head -n 1 ./.keystore_pass)"
fi
if [ -z "${KEYSTORE_PASS:-}" ]; then
  read -s "KEYSTORE_PASS?请输入签名密码（输入时不显示）："
  echo
fi
if [ -z "$KEYSTORE_PASS" ]; then
  echo "❌ 未提供签名密码"
  exit 1
fi
if [ ! -f "$KEYSTORE" ]; then
  keytool -genkeypair -v -keystore "$KEYSTORE" -alias ratiocalc \
    -keyalg RSA -keysize 2048 -validity 10000 \
    -storepass "$KEYSTORE_PASS" -keypass "$KEYSTORE_PASS" \
    -dname "CN=RatioCalc, OU=Team, O=Local, L=CN, ST=CN, C=CN" >/dev/null 2>&1
fi

"$APKSIGNER" sign --ks "$KEYSTORE" --ks-key-alias ratiocalc \
  --ks-pass "pass:$KEYSTORE_PASS" --key-pass "pass:$KEYSTORE_PASS" \
  --out "./ratio-calculator.apk" "$WORK_DIR/aligned.apk"

cp "./ratio-calculator.apk" "./计算.apk"
cp "./ratio-calculator.apk" "./耗材比例计算器.apk"

echo ""
echo "🎉 打包完成！已生成新版 v3.1 安装包："
echo "   - $(pwd)/计算.apk"
echo "   - $(pwd)/ratio-calculator.apk"
echo "同一签名可直接覆盖安装，手机刷新局域网地址重新下载即可！"
read "?按回车键关闭窗口..."
