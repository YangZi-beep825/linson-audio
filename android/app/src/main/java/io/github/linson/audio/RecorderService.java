package io.github.linson.audio;

import android.Manifest;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.graphics.drawable.Icon;
import android.media.AudioRecordingConfiguration;
import android.media.MediaRecorder;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;
import android.os.SystemClock;

import java.io.File;
import java.io.IOException;

public final class RecorderService extends Service {
    private static final String CHANNEL = "microphone";
    private static final int NOTIFICATION = 101;
    private static final String START = "start";
    static final String PAUSE = "pause";
    static final String RESUME = "resume";
    static final String STOP = "stop";
    static final String CHANGED = ".RECORDER_CHANGED";

    enum Phase { IDLE, STARTING, RECORDING, PAUSED, SAVING }

    static final class State {
        final long id;
        final Phase phase;
        final String message;
        private final long elapsed;
        private final long since;

        State(long id, Phase phase, long elapsed, long since, String message) {
            this.id = id;
            this.phase = phase;
            this.elapsed = elapsed;
            this.since = since;
            this.message = message;
        }

        long elapsedMillis() {
            return elapsed + (phase == Phase.RECORDING ? SystemClock.elapsedRealtime() - since : 0);
        }

        static State idle(String message) {
            return new State(0, Phase.IDLE, 0, 0, message);
        }
    }

    private static State current = State.idle(null);
    private final Handler main = new Handler(Looper.getMainLooper());
    private HandlerThread thread;
    private Handler worker;
    private Capture active;
    private volatile boolean destroyed;

    static State state() {
        return current;
    }

    static boolean hasPermissions(Context context) {
        return context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
                && (Build.VERSION.SDK_INT < 33 || context.checkSelfPermission(
                Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED);
    }

    private static boolean notificationsEnabled(Context context) {
        NotificationManager manager = context.getSystemService(NotificationManager.class);
        NotificationChannel channel = manager.getNotificationChannel(CHANNEL);
        return manager.areNotificationsEnabled()
                && (channel == null || channel.getImportance() != NotificationManager.IMPORTANCE_NONE);
    }

    private static void publish(Context context, State state) {
        current = state;
        context.sendBroadcast(new Intent(context.getPackageName() + CHANGED)
                .setPackage(context.getPackageName()));
    }

    private static Intent command(Context context, String action, long id) {
        return new Intent(context, RecorderService.class).setAction(action).putExtra("session", id);
    }

    static void start(Context context) {
        if (current.phase != Phase.IDLE || !hasPermissions(context)) return;
        try {
            if (!notificationsEnabled(context)) {
                publish(context, State.idle("请在应用设置中允许录音通知"));
                return;
            }
            long id = SystemClock.elapsedRealtimeNanos();
            publish(context, new State(id, Phase.STARTING, 0, 0, null));
            if (context.startForegroundService(command(context, START, id)) == null) {
                publish(context, State.idle("录音服务不可用"));
            }
        } catch (RuntimeException denied) {
            publish(context, State.idle("请在前台重新开始录音"));
        }
    }

    static void control(Context context, String action, long id) {
        if (id == current.id && id != 0 && !START.equals(action)) {
            context.startService(command(context, action, id));
        }
    }

    @Override public void onCreate() {
        super.onCreate();
        thread = new HandlerThread("LinsonRecorder");
        thread.start();
        worker = new Handler(thread.getLooper());
    }

    @Override public IBinder onBind(Intent intent) {
        return null;
    }

    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        long id = intent == null ? 0 : intent.getLongExtra("session", 0);
        if (id == 0 || id != current.id) {
            if (active == null && current.phase == Phase.IDLE) stopSelfResult(startId);
            return START_NOT_STICKY;
        }
        String action = intent.getAction();
        Capture capture = active;
        if (START.equals(action) && current.phase == Phase.STARTING && capture == null) {
            beginForeground(id);
        } else if (capture != null && capture.id == id) {
            if (STOP.equals(action)) worker.post(() -> capture.finish(true, null));
            if (PAUSE.equals(action)) worker.post(() -> capture.setPaused(true));
            if (RESUME.equals(action)) worker.post(() -> capture.setPaused(false));
        }
        return START_NOT_STICKY;
    }

    private void beginForeground(long id) {
        try {
            NotificationManager manager = getSystemService(NotificationManager.class);
            manager.createNotificationChannel(new NotificationChannel(
                    CHANNEL, "录音", NotificationManager.IMPORTANCE_LOW));
            Notification notification = notification(current);
            if (Build.VERSION.SDK_INT >= 30) {
                startForeground(NOTIFICATION, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE);
            } else {
                startForeground(NOTIFICATION, notification);
            }
            if (!hasPermissions(this) || !notificationsEnabled(this)) {
                complete(id, "请允许麦克风和录音通知");
                return;
            }
            active = new Capture(id);
            worker.post(active::begin);
        } catch (RuntimeException denied) {
            complete(id, "无法启动录音，请检查权限");
        }
    }

    private Notification notification(State state) {
        Intent open = new Intent(this, MainActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP | Intent.FLAG_ACTIVITY_REORDER_TO_FRONT);
        Notification.Builder builder = new Notification.Builder(this, CHANNEL)
                .setSmallIcon(android.R.drawable.ic_btn_speak_now)
                .setContentIntent(PendingIntent.getActivity(this, 0, open, PendingIntent.FLAG_IMMUTABLE))
                .setOngoing(true).setOnlyAlertOnce(true).setCategory(Notification.CATEGORY_SERVICE)
                .setShowWhen(false);
        if (Build.VERSION.SDK_INT >= 31) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE);
        }
        if (state.phase == Phase.RECORDING) {
            builder.setContentTitle("正在录音").setShowWhen(true).setUsesChronometer(true)
                    .setWhen(System.currentTimeMillis() - state.elapsedMillis());
        } else if (state.phase == Phase.PAUSED) {
            builder.setContentTitle("录音已暂停");
        } else {
            builder.setContentTitle(state.phase == Phase.STARTING ? "准备录音" : "正在保存录音");
        }
        if (state.phase != Phase.SAVING) {
            Intent stop = command(this, STOP, state.id).setData(Uri.parse("linson:stop/" + state.id));
            builder.addAction(new Notification.Action.Builder(
                    Icon.createWithResource(this, android.R.drawable.ic_menu_save), "停止并保存",
                    PendingIntent.getService(this, 0, stop, PendingIntent.FLAG_IMMUTABLE)).build());
        }
        return builder.build();
    }

    private void update(State next) {
        main.post(() -> {
            if (destroyed || active == null || active.id != next.id) return;
            publish(this, next);
            try {
                getSystemService(NotificationManager.class).notify(NOTIFICATION, notification(next));
            } catch (RuntimeException unavailable) {
                Capture capture = active;
                worker.post(() -> capture.finish(true, "通知不可用，录音已停止"));
            }
        });
    }

    private void complete(long id, String message) {
        if (current.id != id) return;
        active = null;
        if (!destroyed) {
            stopForeground(STOP_FOREGROUND_REMOVE);
            stopSelf();
        }
        publish(this, State.idle(message));
    }

    @Override public void onDestroy() {
        destroyed = true;
        Capture capture = active;
        if (capture != null) worker.post(() -> capture.finish(true, "系统已停止录音"));
        thread.quitSafely();
        super.onDestroy();
    }

    private final class Capture {
        final long id;
        private MediaRecorder recorder;
        private PowerManager.WakeLock wake;
        private long renewed;
        private File part;
        private long startedAt;
        private long since;
        private long elapsed;
        private boolean started;
        private boolean paused;
        private boolean closing;
        private boolean inputConfirmed;
        private final Runnable monitor = this::check;

        Capture(long id) {
            this.id = id;
        }

        private void keepAwake() {
            long now = SystemClock.elapsedRealtime();
            if (!wake.isHeld() || now - renewed >= 60_000) {
                wake.acquire(120_000L);
                renewed = now;
            }
        }

        private void releaseWake() {
            if (wake != null && wake.isHeld()) {
                try {
                    wake.release();
                } catch (RuntimeException expired) {
                }
            }
        }

        void begin() {
            if (destroyed) {
                finish(false, "录音未启动");
                return;
            }
            try {
                File dir = AudioLibrary.directory(RecorderService.this);
                long free = dir.getUsableSpace();
                if (free < 2 * AudioLibrary.RESERVE) {
                    finish(false, "可用空间不足");
                    return;
                }
                wake = getSystemService(PowerManager.class).newWakeLock(
                        PowerManager.PARTIAL_WAKE_LOCK, getPackageName() + ":recording");
                wake.setReferenceCounted(false);
                keepAwake();
                startedAt = System.currentTimeMillis();
                part = File.createTempFile("." + startedAt + "-", ".part", dir);
                recorder = Build.VERSION.SDK_INT >= 31
                        ? new MediaRecorder(RecorderService.this) : new MediaRecorder();
                recorder.setOnErrorListener((source, what, extra) -> finish(false, "录音异常，未同步"));
                recorder.setOnInfoListener((source, what, extra) -> {
                    if (what == MediaRecorder.MEDIA_RECORDER_INFO_MAX_FILESIZE_APPROACHING
                            || what == MediaRecorder.MEDIA_RECORDER_INFO_MAX_FILESIZE_REACHED) {
                        finish(true, "已达到文件大小限制，录音已停止");
                    }
                });
                recorder.setAudioSource(MediaRecorder.AudioSource.MIC);
                recorder.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4);
                recorder.setAudioEncoder(MediaRecorder.AudioEncoder.AAC);
                recorder.setAudioChannels(1);
                recorder.setAudioSamplingRate(44_100);
                recorder.setAudioEncodingBitRate(64_000);
                recorder.setMaxFileSize(free - AudioLibrary.RESERVE);
                recorder.setOutputFile(part);
                recorder.prepare();
                recorder.start();
                started = true;
                since = SystemClock.elapsedRealtime();
                update(new State(id, Phase.RECORDING, 0, since, null));
                worker.post(monitor);
            } catch (IOException | RuntimeException failure) {
                finish(false, "无法录音，请检查麦克风和可用空间");
            }
        }

        void setPaused(boolean value) {
            if (closing || !started || paused == value) return;
            try {
                if (value) {
                    recorder.pause();
                    elapsed += SystemClock.elapsedRealtime() - since;
                    worker.removeCallbacks(monitor);
                    releaseWake();
                } else {
                    if (!hasPermissions(RecorderService.this) || !notificationsEnabled(RecorderService.this)) {
                        finish(true, "录音权限或通知已关闭，录音已停止");
                        return;
                    }
                    keepAwake();
                    if (part.getParentFile().getUsableSpace() < AudioLibrary.RESERVE) {
                        finish(true, "可用空间不足，录音已停止");
                        return;
                    }
                    recorder.resume();
                    since = SystemClock.elapsedRealtime();
                    worker.post(monitor);
                }
                paused = value;
                update(new State(id, paused ? Phase.PAUSED : Phase.RECORDING, elapsed, since, null));
            } catch (RuntimeException failure) {
                finish(true, "无法切换录音状态，录音已停止");
            }
        }

        private void check() {
            if (closing || paused) return;
            try {
                keepAwake();
                if (!notificationsEnabled(RecorderService.this)) {
                    finish(true, "录音通知已关闭，录音已停止");
                    return;
                }
                if (part.getParentFile().getUsableSpace() < AudioLibrary.RESERVE) {
                    finish(true, "可用空间不足，录音已停止");
                    return;
                }
                if (Build.VERSION.SDK_INT >= 29) {
                    AudioRecordingConfiguration config = recorder.getActiveRecordingConfiguration();
                    if (config != null && config.isClientSilenced()) {
                        finish(inputConfirmed, inputConfirmed
                                ? "麦克风已被静音，录音已停止" : "麦克风已被静音，未同步");
                        return;
                    }
                    if (config != null) inputConfirmed = true;
                }
                worker.postDelayed(monitor, 5_000);
            } catch (RuntimeException failure) {
                finish(true, "录音中断");
            }
        }

        void finish(boolean save, String reason) {
            if (closing) return;
            closing = true;
            worker.removeCallbacks(monitor);
            if (started) {
                if (!paused) elapsed += SystemClock.elapsedRealtime() - since;
                update(new State(id, Phase.SAVING, elapsed, 0, null));
            }
            String result = reason;
            try {
                if (recorder != null) {
                    try {
                        if (started) recorder.stop();
                    } finally {
                        recorder.release();
                    }
                }
                if (save && started) {
                    File sealed = AudioLibrary.seal(part, startedAt);
                    try {
                        Transfer.enqueue(getApplicationContext(), sealed);
                    } catch (RuntimeException unavailable) {
                        result = "已存本机，请重试同步";
                    }
                }
            } catch (IOException | RuntimeException failure) {
                result = "未能完成录音，未同步";
            } finally {
                releaseWake();
                String message = result;
                main.post(() -> complete(id, message));
            }
        }
    }
}
