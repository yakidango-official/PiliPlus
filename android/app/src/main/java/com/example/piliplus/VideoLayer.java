package com.example.piliplus;

import android.app.Activity;
import android.graphics.Bitmap;
import android.graphics.PixelFormat;
import android.graphics.Rect;
import android.opengl.EGL14;
import android.opengl.EGLConfig;
import android.opengl.EGLContext;
import android.opengl.EGLDisplay;
import android.opengl.EGLSurface;
import android.opengl.GLES20;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.view.Choreographer;
import android.view.Gravity;
import android.view.PixelCopy;
import android.view.Surface;
import android.view.SurfaceControl;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.ViewGroup;
import android.widget.FrameLayout;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.annotation.RequiresApi;

import com.github.dart_lang.jni_flutter.JniFlutterPlugin;

import java.nio.ByteBuffer;
import java.util.function.BiConsumer;

import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.android.FlutterSurfaceView;
import io.flutter.embedding.android.FlutterView;

// 界面下面单独的一层画面，由解码器直接输出，系统把它和界面叠在一起显示。
// 画进界面里的都是普通的画面，只有单独一层时，系统才知道它是 HDR，让屏幕按 HDR 显示。
//
// 位置由一个 SurfaceView 来定，画布是自己建的，挂在它下面。它自带的画布在应用不在前台时就没了，
// 解码器要关掉，回来后再从前面的关键帧解码到现在，画面要停一两秒。自己建的一直能用。
//
// 界面平时不透明。有这一层时才换成透明的，从它留空的地方露出下面的画面。
// 都在主线程上调用，同时只显示一层。
@RequiresApi(Build.VERSION_CODES.Q)
public final class VideoLayer {
    private static final Handler handler = new Handler(Looper.getMainLooper());

    // 画面在界面上的位置
    private static final Rect bounds = new Rect();

    // 正在显示的
    private static VideoLayer current;

    private static FlutterSurfaceView flutterView;
    private static SurfaceView view;

    // 画布，destroy 之前一直能用
    @NonNull
    public final Surface surface;

    private final SurfaceControl control;
    private final int width, height;

    private VideoLayer(int width, int height) {
        // 由系统缩放，不知道大小时也能用
        this.width = Math.max(1, width);
        this.height = Math.max(1, height);
        control = new SurfaceControl.Builder()
                .setName("VideoLayer")
                .setBufferSize(this.width, this.height)
                .build();
        surface = new Surface(control);
    }

    // 新建一层大小为 width x height 的画面来显示。界面不是由 SurfaceView 显示时不行，返回 null
    @Nullable
    public static VideoLayer show(long engineId, int width, int height) {
        VideoLayer layer = current = new VideoLayer(width, height);
        Activity activity = JniFlutterPlugin.getActivity(engineId);
        // 还没有界面时，等 attach
        if (activity == null || attach(activity)) return layer;
        hide();
        layer.destroy();
        return null;
    }

    // 界面新建后，接着显示
    static boolean attach(@NonNull Activity activity) {
        VideoLayer layer = current;
        if (layer == null) return true;
        detach();
        flutterView = findFlutterView(activity);
        if (flutterView == null) return false;

        // 两个都改了以后，系统会重新建界面的画布，这时才按新的叠放顺序
        flutterView.setZOrderMediaOverlay(true);
        flutterView.getHolder().setFormat(PixelFormat.TRANSLUCENT);

        SurfaceView parent = new SurfaceView(activity);
        // 大小不随显示的大小变，由系统缩放
        parent.getHolder().setFixedSize(layer.width, layer.height);
        parent.getHolder().addCallback(new SurfaceHolder.Callback() {
            @Override
            public void surfaceCreated(@NonNull SurfaceHolder holder) {
                layer.reparent(parent.getSurfaceControl());
            }

            @Override
            public void surfaceChanged(@NonNull SurfaceHolder holder, int format, int width, int height) {
            }

            @Override
            public void surfaceDestroyed(@NonNull SurfaceHolder holder) {
                layer.reparent(null);
            }
        });
        FrameLayout root = activity.findViewById(android.R.id.content);
        root.addView(parent, 0, layoutParams());
        view = parent;
        return true;
    }

    // 不再显示
    public static void hide() {
        current = null;
        if (view == null) return;
        detach();
        flutterView.setZOrderMediaOverlay(false);
        flutterView.getHolder().setFormat(PixelFormat.OPAQUE);
        flutterView = null;
    }

    private static void detach() {
        if (view == null) return;
        // 会先调用 surfaceDestroyed
        ((ViewGroup) view.getParent()).removeView(view);
        view = null;
    }

    private static FlutterSurfaceView findFlutterView(Activity activity) {
        FlutterView parent = activity.findViewById(FlutterActivity.FLUTTER_VIEW_ID);
        for (int i = 0; i < parent.getChildCount(); i++) {
            if (parent.getChildAt(i) instanceof FlutterSurfaceView child) return child;
        }
        return null;
    }

    // 挂到 parent 下面，随它显示。为 null 时不显示
    private void reparent(@Nullable SurfaceControl parent) {
        try (SurfaceControl.Transaction transaction = new SurfaceControl.Transaction()) {
            transaction.reparent(control, parent).setLayer(control, 1).setVisibility(control, true).apply();
        }
    }

    // 不显示了，也不再用画布以后调用
    public void destroy() {
        surface.release();
        control.release();
    }

    // 画面移到界面上的这个位置，单位是像素，可以超出屏幕
    public static void setBounds(int left, int top, int right, int bottom) {
        bounds.set(left, top, right, bottom);
        if (view != null) view.setLayoutParams(layoutParams());
    }

    private static FrameLayout.LayoutParams layoutParams() {
        // 大小为 0 时系统不显示
        FrameLayout.LayoutParams params = new FrameLayout.LayoutParams(
                Math.max(1, bounds.width()), Math.max(1, bounds.height()), Gravity.TOP | Gravity.LEFT
        );
        params.leftMargin = bounds.left;
        params.topMargin = bounds.top;
        return params;
    }

    // 有了画面后调用 callback
    public void whenDrawn(@NonNull Runnable callback) {
        whenOpaque((bitmap, listener) -> PixelCopy.request(surface, bitmap, listener, handler), callback);
    }

    // 界面盖住了画面所在的地方后调用 callback
    public void whenCovered(@NonNull Runnable callback) {
        whenOpaque((bitmap, listener) -> {
            Rect area = new Rect(bounds);
            // 边上的像素可能只盖住一部分
            area.inset(2, 2);
            if (flutterView != null && area.intersect(0, 0, flutterView.getWidth(), flutterView.getHeight())) {
                PixelCopy.request(flutterView, area, bitmap, listener, handler);
            } else {
                listener.onPixelCopyFinished(PixelCopy.ERROR_SOURCE_INVALID);
            }
        }, callback);
    }

    // request 取来的都不透明时调用 callback，不然下一帧再看。取不了时也调用。不再显示时就不看了
    private void whenOpaque(BiConsumer<Bitmap, PixelCopy.OnPixelCopyFinishedListener> request, Runnable callback) {
        if (this != current) return;
        Bitmap bitmap = Bitmap.createBitmap(8, 8, Bitmap.Config.ARGB_8888);
        PixelCopy.OnPixelCopyFinishedListener listener = result -> {
            if (result == PixelCopy.ERROR_SOURCE_NO_DATA || result == PixelCopy.SUCCESS && !isOpaque(bitmap)) {
                Choreographer.getInstance().postFrameCallback(time -> whenOpaque(request, callback));
            } else if (this == current) {
                callback.run();
            }
        };
        try {
            request.accept(bitmap, listener);
        } catch (IllegalArgumentException ignored) {
            // 应用不在前台，界面的画布已经没了
            listener.onPixelCopyFinished(PixelCopy.ERROR_SOURCE_INVALID);
        }
    }

    private static boolean isOpaque(Bitmap bitmap) {
        int[] pixels = new int[bitmap.getWidth() * bitmap.getHeight()];
        bitmap.getPixels(pixels, 0, bitmap.getWidth(), 0, 0, bitmap.getWidth(), bitmap.getHeight());
        for (int pixel : pixels) {
            if (pixel >>> 24 != 255) return false;
        }
        return true;
    }

    // 把画面转成普通的，缩放到 width x height，按 RGBA 存进 buffer。
    // 存好后调用 callback，没能存时 buffer 的位置是 0
    public void capture(int width, int height, @NonNull ByteBuffer buffer, @NonNull Runnable callback) {
        Bitmap bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888);
        PixelCopy.request(surface, bitmap, result -> {
            if (result == PixelCopy.SUCCESS) bitmap.copyPixelsToBuffer(buffer);
            bitmap.recycle();
            callback.run();
        }, handler);
    }

    // 把 surface 清空成透明的。用 EGL 画，画完就断开，之后还能给播放器用
    public static void clear(@NonNull Surface surface) {
        EGLDisplay display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY);
        EGL14.eglInitialize(display, null, 0, null, 0);
        int[] attributes = {
                EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
                EGL14.EGL_RED_SIZE, 8, EGL14.EGL_GREEN_SIZE, 8, EGL14.EGL_BLUE_SIZE, 8, EGL14.EGL_ALPHA_SIZE, 8,
                EGL14.EGL_NONE
        };
        EGLConfig[] configs = new EGLConfig[1];
        EGL14.eglChooseConfig(display, attributes, 0, configs, 0, 1, new int[1], 0);
        EGLContext context = EGL14.eglCreateContext(
                display, configs[0], EGL14.EGL_NO_CONTEXT,
                new int[]{EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE}, 0
        );
        EGLSurface window = EGL14.eglCreateWindowSurface(
                display, configs[0], surface, new int[]{EGL14.EGL_NONE}, 0
        );
        EGL14.eglMakeCurrent(display, window, window, context);
        // 默认的颜色就是透明
        GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT);
        EGL14.eglSwapBuffers(display, window);
        EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT);
        EGL14.eglDestroySurface(display, window);
        EGL14.eglDestroyContext(display, context);
        EGL14.eglReleaseThread();
        EGL14.eglTerminate(display);
    }
}
