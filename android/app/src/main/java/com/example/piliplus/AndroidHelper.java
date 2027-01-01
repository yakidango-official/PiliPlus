package com.example.piliplus;

import static com.example.piliplus.MediaHelper.getCustomRemoteAction;
import static com.example.piliplus.MediaHelper.getRemoteAction;

import android.annotation.SuppressLint;
import android.app.Activity;
import android.app.PendingIntent;
import android.app.PictureInPictureParams;
import android.app.RemoteAction;
import android.app.SearchManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.content.pm.ShortcutInfo;
import android.content.pm.ShortcutManager;
import android.content.pm.verify.domain.DomainVerificationManager;
import android.content.pm.verify.domain.DomainVerificationUserState;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Point;
import android.graphics.Rect;
import android.graphics.Typeface;
import android.graphics.drawable.Icon;
import android.hardware.display.DisplayManager;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaFormat;
import android.media.session.PlaybackState;
import android.net.Uri;
import android.os.Build;
import android.provider.MediaStore;
import android.provider.Settings;
import android.util.Rational;
import android.view.Display;
import android.view.WindowManager;

import androidx.annotation.NonNull;
import androidx.annotation.RequiresApi;

import com.github.dart_lang.jni_flutter.JniFlutterPlugin;

import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.Map;

public final class AndroidHelper {
    public static final boolean isFoldable;

    public static final boolean isPipAvailable;

    public static volatile boolean isPipMode = false;

    static {
        PackageManager pm = getContext().getPackageManager();
        isFoldable = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && pm.hasSystemFeature(PackageManager.FEATURE_SENSOR_HINGE_ANGLE);
        isPipAvailable = pm.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE);
    }

    private AndroidHelper() {
    }

    private static Context getContext() {
        return JniFlutterPlugin.getApplicationContext();
    }

    public static int sdkInt() {
        return Build.VERSION.SDK_INT;
    }

    public static void back() {
        Intent intent = new Intent(Intent.ACTION_MAIN);
        intent.addCategory(Intent.CATEGORY_HOME);
        intent.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        getContext().startActivity(intent);
    }

    public static void biliSendCommAntifraud(
            int action, long oid, int type, long rpId, long root, long parent, long ctime, @NonNull String commentText,
            String pictures, @NonNull String sourceId, long uid, @NonNull String cookie
    ) {
        Intent intent = new Intent();
        intent.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        intent.setComponent(new ComponentName(
                "icu.freedomIntrovert.biliSendCommAntifraud",
                "icu.freedomIntrovert.biliSendCommAntifraud.ByXposedLaunchedActivity"
        ));
        intent.putExtra("action", action);
        intent.putExtra("oid", oid);
        intent.putExtra("type", type);
        intent.putExtra("rpid", rpId);
        intent.putExtra("root", root);
        intent.putExtra("parent", parent);
        intent.putExtra("ctime", ctime);
        intent.putExtra("comment_text", commentText);
        if (pictures != null) {
            intent.putExtra("pictures", pictures);
        }
        intent.putExtra("source_id", sourceId);
        intent.putExtra("uid", uid);
        ArrayList<String> cookiesList = new ArrayList<>(1);
        cookiesList.add(cookie);
        intent.putStringArrayListExtra("cookies", cookiesList);
        getContext().startActivity(intent);
    }

    public static void openLinkVerifySettings() {
        Context context = getContext();
        Uri uri = Uri.parse("package:" + context.getPackageName());
        try {
            Intent intent;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                intent = new Intent(Settings.ACTION_APP_OPEN_BY_DEFAULT_SETTINGS, uri);
            } else {
                intent = new Intent(Intent.ACTION_MAIN, uri);
                intent.setClassName(
                        "com.android.settings",
                        "com.android.settings.applications.InstalledAppOpenByDefaultActivity"
                );
            }
            intent.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            context.startActivity(intent);
        } catch (Exception ignored) {
            Intent intent = new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, uri);
            intent.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            context.startActivity(intent);
        }
    }

    public static boolean openMusic(@NonNull String title, String artist, String album) {
        Intent intent = new Intent(MediaStore.INTENT_ACTION_MEDIA_SEARCH);
        intent.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        intent.putExtra(SearchManager.QUERY, title);
        intent.putExtra(MediaStore.EXTRA_MEDIA_TITLE, title);
        if (artist != null) {
            intent.putExtra(MediaStore.EXTRA_MEDIA_ARTIST, artist);
        }
        if (album != null) {
            intent.putExtra(MediaStore.EXTRA_MEDIA_ALBUM, album);
        }
        intent.addCategory(Intent.CATEGORY_DEFAULT);

        Context context = getContext();
        PackageManager pm = context.getPackageManager();

        try {
            if (pm.resolveActivity(intent, PackageManager.MATCH_DEFAULT_ONLY) != null) {
                context.startActivity(intent);
                return true;
            }
        } catch (Exception ignored) {
        }

        try {
            intent.setAction(MediaStore.INTENT_ACTION_MEDIA_PLAY_FROM_SEARCH);
            if (pm.resolveActivity(intent, PackageManager.MATCH_DEFAULT_ONLY) != null) {
                context.startActivity(intent);
                return true;
            }
        } catch (Exception ignored) {
        }

        return false;
    }

    public static void enterPip(long engineId, int width, int height, boolean autoEnter, boolean isLive, boolean isPlaying) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Activity activity = JniFlutterPlugin.getActivity(engineId);
            assert activity != null;
            PictureInPictureParams.Builder builder = new PictureInPictureParams.Builder()
                    .setAspectRatio(new Rational(width, height));
            setPipActions(activity, builder, isLive, isPlaying);
            if (autoEnter) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    builder.setAutoEnterEnabled(true);
                    activity.setPictureInPictureParams(builder.build());
                }
            } else {
                PictureInPictureParams params = builder.build();
                activity.enterPictureInPictureMode(params);
                activity.setPictureInPictureParams(params);
            }
        }
    }

    @RequiresApi(api = Build.VERSION_CODES.O)
    public static void updatePipActions(long engineId, boolean isLive, boolean isPlaying) {
        Activity activity = JniFlutterPlugin.getActivity(engineId);
        assert activity != null;
        PictureInPictureParams.Builder builder = new PictureInPictureParams.Builder();
        setPipActions(activity, builder, isLive, isPlaying);
        activity.setPictureInPictureParams(builder.build());
    }

    @RequiresApi(api = Build.VERSION_CODES.O)
    private static void setPipActions(Context context, PictureInPictureParams.Builder builder, boolean isLive, boolean isPlaying) {
        ArrayList<RemoteAction> actionList = new ArrayList<>(3);
        if (isLive) {
            actionList.add(getCustomRemoteAction(context, R.drawable.ic_player_refresh, 0, "ACTION_REFRESH"));
        } else {
            actionList.add(getRemoteAction(context, R.drawable.ic_player_rewind_10s, "ACTION_REWIND", (int) PlaybackState.ACTION_REWIND));
        }
        if (isPlaying) {
            actionList.add(getRemoteAction(context, R.drawable.ic_player_pause, "ACTION_PAUSE", (int) PlaybackState.ACTION_PAUSE));
        } else {
            actionList.add(getRemoteAction(context, R.drawable.ic_player_play, "ACTION_PLAY", (int) PlaybackState.ACTION_PLAY));
        }
        if (isLive) {
            actionList.add(getCustomRemoteAction(context, R.drawable.ic_state_danmaku, 1, "ACTION_DM"));
        } else {
            actionList.add(getRemoteAction(context, R.drawable.ic_player_fast_forward_10s, "ACTION_FAST_FORWARD", (int) PlaybackState.ACTION_FAST_FORWARD));
        }
        builder.setActions(actionList);
    }

    public static void disableAutoEnterPip(long engineId) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            Activity activity = JniFlutterPlugin.getActivity(engineId);
            if (activity != null) {
                activity.setPictureInPictureParams(new PictureInPictureParams.Builder().setAutoEnterEnabled(false).build());
            }
        }
    }

    /** 屏幕的宽高，单位是像素 */
    public static int[] maxScreenSize() {
        Context context = getContext();
        WindowManager wm = context.getSystemService(WindowManager.class);
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                Rect maxBounds = wm.getMaximumWindowMetrics().getBounds();
                return new int[]{maxBounds.width(), maxBounds.height()};
            } else {
                Point realSize = new Point();
                wm.getDefaultDisplay().getRealSize(realSize);
                return new int[]{realSize.x, realSize.y};
            }
        } catch (Exception ignored) {
            return null;
        }
    }

    public static void createShortcut(@NonNull String id, @NonNull String uri, @NonNull String label, @NonNull String icon) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Context context = getContext();
            ShortcutManager shortcutManager = context.getSystemService(ShortcutManager.class);
            if (shortcutManager != null && shortcutManager.isRequestPinShortcutSupported()) {
                Bitmap bitmap = BitmapFactory.decodeFile(icon);
                ShortcutInfo shortcut = new ShortcutInfo.Builder(context, id)
                        .setShortLabel(label)
                        .setIcon(Icon.createWithAdaptiveBitmap(bitmap))
                        .setIntent(new Intent(Intent.ACTION_VIEW, Uri.parse(uri)))
                        .build();
                // TODO: WorkerThread
                Intent pinIntent = shortcutManager.createShortcutResultIntent(shortcut);
                PendingIntent pendingIntent = PendingIntent.getBroadcast(
                        context, 0, pinIntent, PendingIntent.FLAG_IMMUTABLE
                );
                shortcutManager.requestPinShortcut(shortcut, pendingIntent.getIntentSender());
            }
        }
    }

    public static String[] fontFamilies() {
        Map<String, Typeface> systemFontMap = null;
        try {
            @SuppressLint("BlockedPrivateApi") Method method = Typeface.class.getDeclaredMethod("getSystemFontMap");
            method.setAccessible(true);
            systemFontMap = (Map<String, Typeface>) method.invoke(null);
        } catch (Exception ignored) {
            try {
                @SuppressLint("DiscouragedPrivateApi") Field field = Typeface.class.getDeclaredField("sSystemFontMap");
                field.setAccessible(true);
                systemFontMap = (Map<String, Typeface>) field.get(null);
            } catch (Exception ignored0) {
            }
        }
        if (null != systemFontMap && !systemFontMap.isEmpty()) {
            return systemFontMap.keySet().toArray(new String[0]);
        }
        return null;
    }

    public static void updateDocProvider(boolean enabled) {
        Context context = getContext();
        final ComponentName componentName = new ComponentName(context, BiliDocumentsProvider.class);
        final int state = enabled ? PackageManager.COMPONENT_ENABLED_STATE_ENABLED
                : PackageManager.COMPONENT_ENABLED_STATE_DISABLED;
        context.getPackageManager().setComponentEnabledSetting(componentName, state, PackageManager.DONT_KILL_APP);
    }

    @RequiresApi(api = Build.VERSION_CODES.S)
    public static boolean isDomainVerified(@NonNull String domain) {
        try {
            Context context = getContext();
            DomainVerificationManager manager =
                    context.getSystemService(DomainVerificationManager.class);
            DomainVerificationUserState userState =
                    manager.getDomainVerificationUserState(context.getPackageName());
            if (userState == null) return false;
            Map<String, Integer> hostToStateMap = userState.getHostToStateMap();
            Integer stateValue = hostToStateMap.get(domain);
            if (stateValue == null) return false;
            return stateValue == DomainVerificationUserState.DOMAIN_STATE_VERIFIED ||
                    stateValue == DomainVerificationUserState.DOMAIN_STATE_SELECTED;
        } catch (Exception ignored) {
        }
        return false;
    }

    public static String openUrl(@NonNull String url) {
        Context context = getContext();
        String pkg = context.getPackageName();
        PackageManager pm = context.getPackageManager();

        try {
            Intent intent = new Intent(Intent.ACTION_VIEW, Uri.parse(url));
            intent.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK);

            ArrayList<Intent> external = new ArrayList<>();
            for (ResolveInfo info : pm.queryIntentActivities(intent, 0)) {
                String packageName = info.activityInfo.packageName;
                if (!packageName.equals(pkg)) {
                    external.add(new Intent(intent).setComponent(new ComponentName(packageName, info.activityInfo.name)));
                }
            }
            if (external.isEmpty()) {
                return "package not found";
            } else if (external.size() == 1) {
                intent = external.get(0);
            } else {
                intent = Intent.createChooser(external.remove(0), null);
                intent.putExtra(Intent.EXTRA_INITIAL_INTENTS, external.toArray(new Intent[0]));
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            }
            context.startActivity(intent);
            return null;
        } catch (Exception e) {
            return e.toString();
        }
    }

    public static String manufacturer() {
        return Build.MANUFACTURER;
    }

    public static boolean isChromeOS() {
        PackageManager pm = getContext().getPackageManager();
        if (Build.VERSION.SDK_INT >= 27 && pm.hasSystemFeature(PackageManager.FEATURE_PC)) {
            return true;
        }
        return pm.hasSystemFeature("org.chromium.arc") || pm.hasSystemFeature("org.chromium.arc.device_management")
                || (Build.DEVICE != null && Build.DEVICE.matches(".+_cheets|cheets_.+"));
    }

    // 设备能播放的格式，用 playurl 的 fnval 表示：要有硬件解码器，4K 和 8K 看它支持的尺寸，
    // HDR 和杜比视界还要屏幕支持。杜比视界要能解 Profile 5，其余的也能当普通的 HDR 解
    public static int fnval() {
        boolean isHdr10 = false;
        boolean isDolbyVision = false;
        Display display = getContext().getSystemService(DisplayManager.class).getDisplay(Display.DEFAULT_DISPLAY);
        Display.HdrCapabilities hdr = display.getHdrCapabilities();
        if (hdr != null) {
            for (int type : hdr.getSupportedHdrTypes()) {
                isHdr10 |= type == Display.HdrCapabilities.HDR_TYPE_HDR10;
                isDolbyVision |= type == Display.HdrCapabilities.HDR_TYPE_DOLBY_VISION;
            }
        }

        int fnval = 16 | 256; // DASH、杜比全景声
        for (MediaCodecInfo codec : new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos()) {
            if (codec.isEncoder() || isSoftware(codec)) continue;
            for (String type : codec.getSupportedTypes()) {
                if (type.equalsIgnoreCase(MediaFormat.MIMETYPE_VIDEO_HEVC)) {
                    fnval |= 4;
                    MediaCodecInfo.CodecCapabilities capabilities = codec.getCapabilitiesForType(type);
                    MediaCodecInfo.VideoCapabilities video = capabilities.getVideoCapabilities();
                    if (video.isSizeSupported(3840, 2160)) fnval |= 128;
                    if (video.isSizeSupported(7680, 4320)) fnval |= 1024;
                    for (MediaCodecInfo.CodecProfileLevel level : capabilities.profileLevels) {
                        if (isHdr10 && level.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10) {
                            fnval |= 64;
                        }
                    }
                } else if (type.equalsIgnoreCase(MediaFormat.MIMETYPE_VIDEO_AV1)) {
                    fnval |= 2048;
                } else if (isDolbyVision && type.equalsIgnoreCase(MediaFormat.MIMETYPE_VIDEO_DOLBY_VISION)) {
                    for (MediaCodecInfo.CodecProfileLevel level : codec.getCapabilitiesForType(type).profileLevels) {
                        if (level.profile == MediaCodecInfo.CodecProfileLevel.DolbyVisionProfileDvheStn) {
                            fnval |= 512;
                        }
                    }
                }
            }
        }
        return fnval;
    }

    // 解码 HEVC 的中途能不能改变画面的大小，最大到 width x height。没有硬件解码器时是软件解码，可以
    public static boolean canResizeHevc(int width, int height) {
        for (MediaCodecInfo codec : new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos()) {
            if (codec.isEncoder() || isSoftware(codec)) continue;
            for (String type : codec.getSupportedTypes()) {
                if (type.equalsIgnoreCase(MediaFormat.MIMETYPE_VIDEO_HEVC)) {
                    MediaCodecInfo.CodecCapabilities capabilities = codec.getCapabilitiesForType(type);
                    return capabilities.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_AdaptivePlayback)
                            && capabilities.getVideoCapabilities().isSizeSupported(width, height);
                }
            }
        }
        return true;
    }

    // Android 10 以下只能看名字。c2.android 是系统自带的，其余的同 FFmpeg 的 mediacodec_wrapper.c，
    // 播放时用的解码器由它选
    private static boolean isSoftware(MediaCodecInfo codec) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) return codec.isSoftwareOnly();
        String name = codec.getName();
        return name.startsWith("c2.android.") || name.contains("OMX.google") || name.contains("OMX.ffmpeg")
                || (name.contains("OMX.SEC") && name.contains(".sw."))
                || name.equals("OMX.qcom.video.decoder.hevcswvdec");
    }

    public static final class ToDart {
        public static volatile Runnable onUserLeaveHint;
        public static Runnable onConfigurationChanged;

        private ToDart() {
        }
    }
}
