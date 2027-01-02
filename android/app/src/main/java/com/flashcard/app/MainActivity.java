package com.flashcard.app;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.PowerManager;
import android.provider.MediaStore;
import android.provider.Settings;
import android.view.Display;
import android.view.WindowManager;
import androidx.core.content.FileProvider;
import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodChannel;
import java.io.File;
import java.security.MessageDigest;

public class MainActivity extends FlutterActivity {
    private static final String TAMPER_CHANNEL = "com.flashcard.app/tamper";
    private static final String KEEPALIVE_CHANNEL = "com.flashcard.app/keepalive";
    private static final String NOTIFICATION_CHANNEL = "com.flashcard.app/notification";
    private static final String SYNC_CHANNEL = "com.flashcard.app/sync";
    private static final String CAMERA_CHANNEL = "com.flashcard.app/camera";
    private static final String BROWSER_CHANNEL = "com.flashcard.app/browser";
    private static final int REQ_NOTIFICATION_PERMISSION = 2001;
    private static final int REQ_CAPTURE_PHOTO = 2002;
    private static final int REQ_CAMERA_PERMISSION = 2003;

    private static final String KEY_PENDING_CAPTURE_PATH = "pending_capture_path";
    private MethodChannel.Result pendingCameraResult;
    private File pendingCaptureFile;
    private MethodChannel.Result pendingNotificationPermissionResult;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        if (savedInstanceState != null) {
            String savedPath = savedInstanceState.getString(KEY_PENDING_CAPTURE_PATH);
            if (savedPath != null && !savedPath.isEmpty()) {
                pendingCaptureFile = new File(savedPath);
            }
        }
        pruneStaleCaptureFiles();
        enableHighRefreshRate();
    }

    private int lastScreenW = -1;
    private int lastScreenH = -1;
    private int lastDensityDpi = -1;

    /// 锁定当前分辨率支持的最高刷新率（如 90Hz/120Hz/144Hz），
    /// 避免 Android 系统在刷题与手势动画期间降频至 60Hz。
    private void enableHighRefreshRate() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return;
        try {
            Display display = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
                    ? getDisplay()
                    : getWindowManager().getDefaultDisplay();
            if (display == null) return;
            Display.Mode current = display.getMode();
            Display.Mode[] modes = display.getSupportedModes();
            if (current == null || modes == null) return;
            Display.Mode best = current;
            for (Display.Mode mode : modes) {
                if (mode != null
                        && mode.getPhysicalWidth() == current.getPhysicalWidth()
                        && mode.getPhysicalHeight() == current.getPhysicalHeight()
                        && mode.getRefreshRate() > best.getRefreshRate()) {
                    best = mode;
                }
            }
            WindowManager.LayoutParams lp = getWindow().getAttributes();
            boolean changed = false;
            if (lp.preferredDisplayModeId != best.getModeId()) {
                lp.preferredDisplayModeId = best.getModeId();
                changed = true;
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
                    && Math.abs(lp.preferredRefreshRate - best.getRefreshRate()) > 0.1f) {
                lp.preferredRefreshRate = best.getRefreshRate();
                changed = true;
            }
            if (changed) {
                getWindow().setAttributes(lp);
            }
            android.content.res.Configuration cfg = getResources().getConfiguration();
            lastScreenW = cfg.screenWidthDp;
            lastScreenH = cfg.screenHeightDp;
            lastDensityDpi = cfg.densityDpi;
        } catch (Exception ignored) {
        }
    }

    @Override
    public void onConfigurationChanged(android.content.res.Configuration newConfig) {
        super.onConfigurationChanged(newConfig);
        if (newConfig.screenWidthDp != lastScreenW
                || newConfig.screenHeightDp != lastScreenH
                || newConfig.densityDpi != lastDensityDpi) {
            enableHighRefreshRate();
        }
    }

    @Override
    protected void onSaveInstanceState(Bundle outState) {
        super.onSaveInstanceState(outState);
        if (pendingCaptureFile != null) {
            outState.putString(KEY_PENDING_CAPTURE_PATH, pendingCaptureFile.getAbsolutePath());
        }
    }

    private void pruneStaleCaptureFiles() {
        try {
            File dir = new File(getCacheDir(), "captures");
            if (!dir.exists() || !dir.isDirectory()) return;
            File[] files = dir.listFiles();
            if (files == null) return;
            long cutoff = System.currentTimeMillis() - 3600_000L;
            String activePath = pendingCaptureFile != null ? pendingCaptureFile.getAbsolutePath() : null;
            for (File f : files) {
                if (activePath != null && f.getAbsolutePath().equals(activePath)) continue;
                if (f.isFile() && f.getName().startsWith("cap_") && f.lastModified() < cutoff) {
                    //noinspection ResultOfMethodCallIgnored
                    f.delete();
                }
            }
        } catch (Exception ignored) {
        }
    }

    // 局域网同步（v11）：Wi-Fi 默认丢弃广播/多播 UDP 包，
    // 持有 MulticastLock 才能收到对端发现信标（需 CHANGE_WIFI_MULTICAST_STATE）
    private android.net.wifi.WifiManager.MulticastLock multicastLock;

    @Override
    public void configureFlutterEngine(FlutterEngine flutterEngine) {
        super.configureFlutterEngine(flutterEngine);

        // 防篡改签名校验
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), TAMPER_CHANNEL)
            .setMethodCallHandler((call, result) -> {
                if (call.method.equals("getSignatureHash")) {
                    try {
                        android.content.pm.Signature sig;
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                            android.content.pm.PackageInfo info = getPackageManager().getPackageInfo(
                                    getPackageName(),
                                    android.content.pm.PackageManager.GET_SIGNING_CERTIFICATES);
                            if (info.signingInfo == null
                                    || info.signingInfo.hasMultipleSigners()
                                    || info.signingInfo.getApkContentsSigners() == null
                                    || info.signingInfo.getApkContentsSigners().length == 0) {
                                result.error("SIG_ERROR", "Missing or multiple signing certificates", null);
                                return;
                            }
                            // API 28+ 推荐：APK contents signer（v2/v3 签名真实证书）
                            sig = info.signingInfo.getApkContentsSigners()[0];
                        } else {
                            @SuppressWarnings("deprecation")
                            android.content.pm.PackageInfo info = getPackageManager().getPackageInfo(
                                    getPackageName(),
                                    android.content.pm.PackageManager.GET_SIGNATURES);
                            if (info.signatures == null || info.signatures.length != 1) {
                                result.error("SIG_ERROR", "Missing or multiple legacy signatures", null);
                                return;
                            }
                            sig = info.signatures[0];
                        }
                        MessageDigest md = MessageDigest.getInstance("SHA-256");
                        byte[] hash = md.digest(sig.toByteArray());
                        String base64 = android.util.Base64.encodeToString(hash,
                                android.util.Base64.NO_WRAP);
                        result.success(base64.substring(0, 16));
                    } catch (Exception e) {
                        result.error("SIG_ERROR", e.getMessage(), null);
                    }
                } else {
                    result.notImplemented();
                }
            });

        // v1.0.2 设计审查修复（简化保活）：移除无障碍保活通道，
        // 仅保留电池优化豁免（前台提醒服务不被系统激进清理）
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), KEEPALIVE_CHANNEL)
            .setMethodCallHandler((call, result) -> {
                if (call.method.equals("isIgnoringBatteryOptimizations")) {
                    PowerManager pm = (PowerManager) getSystemService(POWER_SERVICE);
                    result.success(pm != null && pm.isIgnoringBatteryOptimizations(getPackageName()));
                } else if (call.method.equals("requestIgnoreBatteryOptimizations")) {
                    try {
                        Intent intent = new Intent(
                                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                                Uri.parse("package:" + getPackageName()));
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                        startActivity(intent);
                        result.success(true);
                    } catch (Exception e) {
                        result.error("INTENT_ERROR", e.getMessage(), null);
                    }
                } else {
                    result.notImplemented();
                }
            });

        // v1.0.2 修复: Android 13+ 通知运行时权限（提醒/测试通知前请求）
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), NOTIFICATION_CHANNEL)
            .setMethodCallHandler((call, result) -> {
                if (call.method.equals("requestNotificationPermission")) {
                    if (Build.VERSION.SDK_INT >= 33) {
                        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)
                                == PackageManager.PERMISSION_GRANTED) {
                            result.success(true);
                        } else if (pendingNotificationPermissionResult != null) {
                            result.error("BUSY", "通知权限请求正在进行中", null);
                        } else {
                            pendingNotificationPermissionResult = result;
                            requestPermissions(
                                    new String[]{Manifest.permission.POST_NOTIFICATIONS},
                                    REQ_NOTIFICATION_PERMISSION);
                        }
                    } else {
                        result.success(true);
                    }
                } else if (call.method.equals("hasNotificationPermission")) {
                    if (Build.VERSION.SDK_INT >= 33) {
                        result.success(checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)
                                == PackageManager.PERMISSION_GRANTED);
                    } else {
                        result.success(true);
                    }
                } else {
                    result.notImplemented();
                }
            });

        // 局域网同步（v11）：组播/广播锁，保证 Wi-Fi 下能收到对端信标。
        // 引擎启动时获取、退出时释放；失败时如实报错由 Dart 侧降级处理。
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), SYNC_CHANNEL)
            .setMethodCallHandler((call, result) -> {
                if (call.method.equals("acquireMulticastLock")) {
                    try {
                        android.net.wifi.WifiManager wm = (android.net.wifi.WifiManager)
                                getApplicationContext().getSystemService(WIFI_SERVICE);
                        if (wm == null) {
                            result.error("MULTICAST_ERROR", "WifiManager unavailable", null);
                            return;
                        }
                        if (multicastLock == null) {
                            multicastLock = wm.createMulticastLock("flashcard_sync");
                            multicastLock.setReferenceCounted(false);
                        }
                        if (!multicastLock.isHeld()) {
                            multicastLock.acquire();
                        }
                        result.success(true);
                    } catch (Exception e) {
                        result.error("MULTICAST_ERROR", e.getMessage(), null);
                    }
                } else if (call.method.equals("releaseMulticastLock")) {
                    try {
                        if (multicastLock != null && multicastLock.isHeld()) {
                            multicastLock.release();
                        }
                        result.success(true);
                    } catch (Exception e) {
                        result.error("MULTICAST_ERROR", e.getMessage(), null);
                    }
                } else {
                    result.notImplemented();
                }
            });

        // 多模态作答：调用系统相机拍摄纸质草稿（FileProvider 临时文件，拍完由 Dart 压缩并删除）
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), CAMERA_CHANNEL)
            .setMethodCallHandler((call, result) -> {
                if (call.method.equals("capturePhoto")) {
                    if (pendingCameraResult != null) {
                        result.error("BUSY", "相机请求正在进行中", null);
                        return;
                    }
                    pendingCameraResult = result;
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M
                            && checkSelfPermission(Manifest.permission.CAMERA)
                                    != PackageManager.PERMISSION_GRANTED) {
                        requestPermissions(
                                new String[]{Manifest.permission.CAMERA},
                                REQ_CAMERA_PERMISSION);
                        return;
                    }
                    launchCameraCapture();
                } else {
                    result.notImplemented();
                }
            });

        // 安全外部 HTTPS 浏览器跳转（仅允许 https:// 协议，供版本更新下载使用）
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), BROWSER_CHANNEL)
            .setMethodCallHandler((call, result) -> {
                if (call.method.equals("openExternalUrl")) {
                    try {
                        String url = call.argument("url");
                        if (!isTrustedUpdateUrl(url)) {
                            result.success(false);
                            return;
                        }
                        Uri uri = Uri.parse(url);
                        Intent intent = new Intent(Intent.ACTION_VIEW, uri);
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                        startActivity(intent);
                        result.success(true);
                    } catch (Exception e) {
                        result.success(false);
                    }
                } else {
                    result.notImplemented();
                }
            });
    }

    private static boolean isTrustedUpdateUrl(String url) {
        if (url == null || url.isEmpty() || url.length() > 512) return false;
        if (!url.startsWith("https://") || url.indexOf('\\') >= 0) return false;
        for (int i = 0; i < url.length(); i++) {
            char c = url.charAt(i);
            if (c < 0x21 || c > 0x7E) return false;
        }
        Uri uri = Uri.parse(url);
        if (!"https".equalsIgnoreCase(uri.getScheme())) return false;
        if (uri.getUserInfo() != null && !uri.getUserInfo().isEmpty()) return false;
        int port = uri.getPort();
        if (port != -1 && port != 443) return false;
        String host = uri.getHost();
        if (host == null) return false;
        host = host.toLowerCase(java.util.Locale.ROOT);
        String path = uri.getPath() == null ? "" : uri.getPath();
        if ("maojuan.pages.dev".equals(host)) return true;
        if ("laow07573-web.github.io".equals(host)) {
            return path.startsWith("/daimao-quiz-master/");
        }
        if ("github.com".equals(host)) {
            return path.startsWith("/laow07573-web/daimao-quiz-master/releases/");
        }
        return false;
    }

    private void launchCameraCapture() {
        try {
            File dir = new File(getCacheDir(), "captures");
            if (!dir.exists() && !dir.mkdirs()) {
                finishCameraResult(null);
                return;
            }
            pendingCaptureFile = new File(dir, "cap_" + System.currentTimeMillis() + ".jpg");
            Uri uri = FileProvider.getUriForFile(
                    this,
                    getPackageName() + ".captureprovider",
                    pendingCaptureFile);
            Intent intent = new Intent(MediaStore.ACTION_IMAGE_CAPTURE);
            intent.putExtra(MediaStore.EXTRA_OUTPUT, uri);
            intent.addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                    | Intent.FLAG_GRANT_READ_URI_PERMISSION);
            if (intent.resolveActivity(getPackageManager()) == null) {
                cleanupCaptureFile();
                finishCameraResult(null);
                return;
            }
            startActivityForResult(intent, REQ_CAPTURE_PHOTO);
        } catch (Exception e) {
            cleanupCaptureFile();
            finishCameraResultError("CAMERA_ERROR", e.getMessage());
        }
    }

    private void cleanupCaptureFile() {
        if (pendingCaptureFile != null) {
            try {
                if (pendingCaptureFile.exists()) {
                    //noinspection ResultOfMethodCallIgnored
                    pendingCaptureFile.delete();
                }
            } catch (Exception ignored) {
            }
            pendingCaptureFile = null;
        }
    }

    private void finishCameraResult(String path) {
        MethodChannel.Result r = pendingCameraResult;
        pendingCameraResult = null;
        if (r != null) {
            r.success(path);
        }
    }

    private void finishCameraResultError(String code, String message) {
        MethodChannel.Result r = pendingCameraResult;
        pendingCameraResult = null;
        if (r != null) {
            r.error(code, message, null);
        }
    }

    private void finishNotificationPermissionResult(boolean granted) {
        MethodChannel.Result r = pendingNotificationPermissionResult;
        pendingNotificationPermissionResult = null;
        if (r != null) {
            r.success(granted);
        }
    }

    @Override
    public void onRequestPermissionsResult(
            int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == REQ_CAMERA_PERMISSION) {
            if (grantResults.length > 0
                    && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                launchCameraCapture();
            } else {
                finishCameraResult(null);
            }
        } else if (requestCode == REQ_NOTIFICATION_PERMISSION) {
            boolean granted = grantResults.length > 0
                    && grantResults[0] == PackageManager.PERMISSION_GRANTED;
            finishNotificationPermissionResult(granted);
        }
    }

    @Override
    @SuppressWarnings("deprecation")
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == REQ_CAPTURE_PHOTO) {
            if (resultCode == Activity.RESULT_OK
                    && pendingCaptureFile != null
                    && pendingCaptureFile.exists()
                    && pendingCaptureFile.length() > 0) {
                if (pendingCameraResult != null) {
                    String path = pendingCaptureFile.getAbsolutePath();
                    pendingCaptureFile = null;
                    finishCameraResult(path);
                } else {
                    // 进程被系统回收重建后 FlutterEngine 回调通道已丢失，立即清理临时照片防泄漏
                    cleanupCaptureFile();
                }
            } else {
                cleanupCaptureFile();
                finishCameraResult(null);
            }
        }
    }

    @Override
    protected void onDestroy() {
        // 系统在后台回收 Activity 或配置变更时不要删除正在写入的拍照临时文件；
        // 遗留文件会在下次启动 onCreate() 的 pruneStaleCaptureFiles() 中清理。
        if (isFinishing() && !isChangingConfigurations()) {
            cleanupCaptureFile();
        }
        finishCameraResult(null);
        finishNotificationPermissionResult(false);
        try {
            if (multicastLock != null && multicastLock.isHeld()) {
                multicastLock.release();
            }
        } catch (Exception ignored) {
        }
        multicastLock = null;
        super.onDestroy();
    }
}
