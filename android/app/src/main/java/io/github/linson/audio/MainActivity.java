package io.github.linson.audio;

import android.Manifest;
import android.app.Activity;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.res.ColorStateList;
import android.graphics.Color;
import android.graphics.Insets;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.media.AudioAttributes;
import android.media.AudioFocusRequest;
import android.media.AudioManager;
import android.media.MediaPlayer;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.InputDevice;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewConfiguration;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.io.File;
import java.io.IOException;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

import io.github.linson.audio.RecorderService.Phase;
import io.github.linson.audio.RecorderService.State;

public final class MainActivity extends Activity {
    private static final boolean WATCH = BuildConfig.WATCH;
    private static final int NIGHT = 0xff091b32;
    private static final int PANEL = 0xff153450;
    private static final int MINT = 0xff84f1df;
    private static final int RED = 0xffcb2948;
    private static final int PERMISSIONS = 11;
    private static final int FULL = LinearLayout.LayoutParams.MATCH_PARENT;
    private static final int WRAP = LinearLayout.LayoutParams.WRAP_CONTENT;
    private static final AudioAttributes SPEECH = new AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build();

    private final Handler ui = new Handler(Looper.getMainLooper());
    private final ThreadPoolExecutor reader = new ThreadPoolExecutor(
            1, 1, 0L, TimeUnit.MILLISECONDS, new ArrayBlockingQueue<>(1),
            new ThreadPoolExecutor.DiscardOldestPolicy());
    private final SimpleDateFormat dates = new SimpleDateFormat(
            WATCH ? "yyyy-MM-dd\nHH:mm:ss" : "yyyy-MM-dd  HH:mm:ss", Locale.SIMPLIFIED_CHINESE);
    private ScrollView scroll;
    private LinearLayout rows;
    private TextView heading, clock, note, empty;
    private Button start, pause, stop, older, newer;
    private boolean resumed;
    private int revision;
    private String cursor;
    private boolean towardsNewer;
    private boolean jumpToList;
    private AudioLibrary.Page page;
    private File selected;
    private MediaPlayer player;
    private AudioFocusRequest focus;
    private boolean playing;

    private final BroadcastReceiver changes = new BroadcastReceiver() {
        @Override public void onReceive(Context context, Intent intent) {
            if (AudioManager.ACTION_AUDIO_BECOMING_NOISY.equals(intent.getAction())) {
                endPlayback();
            } else if ((getPackageName() + RecorderService.CHANGED).equals(intent.getAction())) {
                renderRecorder();
                if (RecorderService.state().phase == Phase.IDLE) readPage(null, false);
            } else {
                readPage(cursor, towardsNewer);
            }
        }
    };

    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        requestWindowFeature(Window.FEATURE_NO_TITLE);
        if (saved != null) {
            cursor = saved.getString("cursor");
            towardsNewer = saved.getBoolean("newer");
        }
        buildScreen();
        renderRecorder();
    }

    @Override protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        out.putString("cursor", cursor);
        out.putBoolean("newer", towardsNewer);
    }

    @Override protected void onResume() {
        super.onResume();
        resumed = true;
        IntentFilter filter = new IntentFilter(getPackageName() + RecorderService.CHANGED);
        filter.addAction(getPackageName() + ".LIBRARY_CHANGED");
        filter.addAction(AudioManager.ACTION_AUDIO_BECOMING_NOISY);
        if (Build.VERSION.SDK_INT >= 33) registerReceiver(changes, filter, Context.RECEIVER_NOT_EXPORTED);
        else registerReceiver(changes, filter);
        renderRecorder();
        retry();
    }

    @Override protected void onPause() {
        resumed = false;
        unregisterReceiver(changes);
        revision++;
        ui.removeCallbacksAndMessages(null);
        endPlayback();
        super.onPause();
    }

    @Override protected void onDestroy() {
        reader.shutdownNow();
        super.onDestroy();
    }

    private void retry() {
        try {
            Transfer.retry(getApplicationContext());
        } catch (RuntimeException unavailable) {
            toast("暂时无法同步");
        }
        readPage(cursor, towardsNewer);
    }

    private void requestStart() {
        if (!resumed || !hasWindowFocus() || RecorderService.state().phase != Phase.IDLE) return;
        if (!RecorderService.hasPermissions(this)) {
            String[] permissions = Build.VERSION.SDK_INT >= 33
                    ? new String[]{Manifest.permission.RECORD_AUDIO, Manifest.permission.POST_NOTIFICATIONS}
                    : new String[]{Manifest.permission.RECORD_AUDIO};
            requestPermissions(permissions, PERMISSIONS);
            return;
        }
        endPlayback();
        RecorderService.start(this);
        renderRecorder();
    }

    @Override public void onRequestPermissionsResult(int request, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(request, permissions, results);
        if (request != PERMISSIONS) return;
        if (!RecorderService.hasPermissions(this)) toast("请允许麦克风和录音通知");
        renderRecorder();
    }

    private void control(String action, State state) {
        if (!resumed || (RecorderService.state() != state && !RecorderService.STOP.equals(action))) return;
        try {
            RecorderService.control(this, action, state.id);
        } catch (RuntimeException unavailable) {
            toast("请重试");
            renderRecorder();
        }
    }

    private void renderRecorder() {
        State state = RecorderService.state();
        boolean idle = state.phase == Phase.IDLE;
        boolean paused = state.phase == Phase.PAUSED;
        boolean live = state.phase == Phase.RECORDING || paused;
        if (!idle) endPlayback();
        heading.setText(switch (state.phase) {
            case IDLE -> "凌臣录音";
            case STARTING -> "准备录音";
            case RECORDING -> "正在录音";
            case PAUSED -> "已暂停";
            case SAVING -> "正在保存";
        });
        clock.setVisibility(WATCH && !live && state.phase != Phase.SAVING ? View.GONE : View.VISIBLE);
        note.setText(state.message);
        note.setVisibility(state.message == null ? View.GONE : View.VISIBLE);
        boolean allowed = RecorderService.hasPermissions(this);
        start.setText(allowed ? "开始" : "授权");
        start.setContentDescription(allowed ? "开始录音" : "授予录音权限");
        start.setVisibility(idle ? View.VISIBLE : View.GONE);
        pause.setText(paused ? "继续" : "暂停");
        pause.setVisibility(live ? View.VISIBLE : state.phase == Phase.STARTING ? View.INVISIBLE : View.GONE);
        pause.setOnClickListener(sourceView -> control(paused ? RecorderService.RESUME : RecorderService.PAUSE, state));
        stop.setVisibility(live || state.phase == Phase.STARTING ? View.VISIBLE : View.GONE);
        stop.setOnClickListener(sourceView -> control(RecorderService.STOP, state));
        for (int index = 0; index < rows.getChildCount(); index++) rows.getChildAt(index).setEnabled(idle);
        rows.setAlpha(idle ? 1f : 0.6f);
        tick();
    }

    private final Runnable timer = this::tick;

    private void tick() {
        ui.removeCallbacks(timer);
        State state = RecorderService.state();
        clock.setText(duration(state.elapsedMillis()));
        if (playing && player != null) {
            try {
                updateSelected("■ " + duration(player.getCurrentPosition()) + " / " + duration(player.getDuration()));
            } catch (IllegalStateException stopped) {
                endPlayback();
            }
        }
        if (resumed && (state.phase == Phase.RECORDING || playing)) ui.postDelayed(timer, 1000);
    }

    private static String duration(long ms) {
        long seconds = Math.max(ms, 0L) / 1000;
        if (seconds < 3600) return String.format(Locale.ROOT, "%02d:%02d", seconds / 60, seconds % 60);
        return String.format(Locale.ROOT, "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60);
    }

    private void readPage(String from, boolean newerFirst) {
        if (!resumed) return;
        ui.removeCallbacks(refresh);
        cursor = from;
        towardsNewer = newerFirst;
        int version = ++revision;
        Context context = getApplicationContext();
        reader.execute(() -> {
            try {
                AudioLibrary.Page loaded = AudioLibrary.read(context, from, newerFirst);
                ui.post(() -> {
                    if (!resumed || version != revision) return;
                    if (loaded.entries.isEmpty() && from != null) readPage(null, false);
                    else display(loaded);
                });
            } catch (IOException | RuntimeException failure) {
                ui.post(() -> {
                    if (resumed && version == revision) {
                        empty.setText("无法读取录音");
                        empty.setVisibility(View.VISIBLE);
                    }
                });
            }
        });
    }

    private void display(AudioLibrary.Page loaded) {
        if (selected != null && loaded.entries.stream().noneMatch(entry -> entry.file.equals(selected))) {
            endPlayback();
        }
        page = loaded;
        rows.removeAllViews();
        boolean idle = RecorderService.state().phase == Phase.IDLE;
        for (AudioLibrary.Entry entry : page.entries) {
            Button row = button("", PANEL, Color.WHITE, false);
            row.setTextSize(WATCH ? 13 : 16);
            row.setEnabled(idle);
            row.setOnClickListener(sourceView -> play(entry.file));
            row.setTag(entry);
            label(row, entry, entry.file.equals(selected) ? "■ 停止播放" : null);
            add(rows, row, FULL, WRAP, 6);
        }
        empty.setText("暂无已保存录音");
        empty.setVisibility(page.entries.isEmpty() ? View.VISIBLE : View.GONE);
        newer.setVisibility(page.hasNewer ? View.VISIBLE : View.GONE);
        older.setVisibility(page.hasOlder ? View.VISIBLE : View.GONE);
        if (playing) tick();
        if (jumpToList) {
            jumpToList = false;
            scroll.post(() -> scroll.smoothScrollTo(0, rows.getTop()));
        }
        if (!page.entries.isEmpty()) ui.postDelayed(refresh, 10_000);
    }

    private final Runnable refresh = this::refreshStatuses;

    private void refreshStatuses() {
        if (!resumed || page == null || RecorderService.state().phase != Phase.IDLE) return;
        AudioLibrary.Page snapshot = page;
        Context context = getApplicationContext();
        int version = revision;
        reader.execute(() -> {
            AudioLibrary.Entry[] fresh = new AudioLibrary.Entry[snapshot.entries.size()];
            for (int index = 0; index < fresh.length; index++) {
                if (Thread.currentThread().isInterrupted()) return;
                fresh[index] = new AudioLibrary.Entry(context, snapshot.entries.get(index).file);
            }
            ui.post(() -> {
                if (!resumed || version != revision) return;
                for (int index = 0; index < fresh.length; index++) {
                    Button row = (Button) rows.getChildAt(index);
                    AudioLibrary.Entry old = (AudioLibrary.Entry) row.getTag();
                    if (!old.status.equals(fresh[index].status)) {
                        row.setTag(fresh[index]);
                        label(row, fresh[index], fresh[index].file.equals(selected) ? "■ 停止播放" : null);
                    }
                }
                if (playing) tick();
                ui.postDelayed(refresh, 10_000);
            });
        });
    }

    private void turnPage(boolean forward) {
        if (page == null || page.entries.isEmpty()) return;
        endPlayback();
        jumpToList = true;
        int index = forward ? 0 : page.entries.size() - 1;
        readPage(page.entries.get(index).file.getName(), forward);
    }

    private void label(Button row, AudioLibrary.Entry entry, String progress) {
        long time = Long.parseLong(entry.file.getName().substring(0, 13));
        String date = dates.format(new Date(time));
        String status = entry.status.isEmpty() ? "" : "\n" + entry.status;
        row.setText((progress == null ? "▶ " + date : progress) + status);
        row.setTextColor(progress == null ? Color.WHITE : MINT);
        row.setContentDescription((progress == null ? "播放 " : "停止播放 ") + date + status);
    }

    private void updateSelected(String progress) {
        for (int index = 0; index < rows.getChildCount(); index++) {
            Button row = (Button) rows.getChildAt(index);
            AudioLibrary.Entry entry = (AudioLibrary.Entry) row.getTag();
            if (entry.file.equals(selected)) label(row, entry, progress);
        }
    }

    private void play(File file) {
        if (!resumed || RecorderService.state().phase != Phase.IDLE) return;
        boolean same = file.equals(selected);
        endPlayback();
        if (same) return;
        try {
            MediaPlayer next = new MediaPlayer();
            player = next;
            selected = file;
            updateSelected("■ 正在载入");
            next.setAudioAttributes(SPEECH);
            next.setDataSource(file.getAbsolutePath());
            next.setOnErrorListener((source, what, extra) -> {
                if (player == source) playbackError();
                return true;
            });
            next.setOnCompletionListener(source -> {
                if (player == source) endPlayback();
            });
            next.setOnPreparedListener(source -> {
                if (!resumed || source != player) return;
                if (RecorderService.state().phase != Phase.IDLE) {
                    endPlayback();
                    return;
                }
                try {
                    focus = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                            .setAudioAttributes(SPEECH).setOnAudioFocusChangeListener(change -> {
                                if (source == player && change < 0) endPlayback();
                            }, ui).build();
                    if (getSystemService(AudioManager.class).requestAudioFocus(focus)
                            != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                        playbackError();
                        return;
                    }
                    source.start();
                    playing = true;
                    tick();
                } catch (RuntimeException failure) {
                    playbackError();
                }
            });
            next.prepareAsync();
        } catch (IOException | RuntimeException failure) {
            playbackError();
        }
    }

    private void playbackError() {
        endPlayback();
        toast("无法播放这条录音");
    }

    private void endPlayback() {
        if (player == null) return;
        playing = false;
        MediaPlayer previous = player;
        player = null;
        previous.release();
        if (focus != null) {
            getSystemService(AudioManager.class).abandonAudioFocusRequest(focus);
            focus = null;
        }
        updateSelected(null);
        selected = null;
    }

    private void buildScreen() {
        Window window = getWindow();
        if (Build.VERSION.SDK_INT >= 30) window.setDecorFitsSystemWindows(false);
        if (Build.VERSION.SDK_INT < 35) {
            window.setStatusBarColor(NIGHT);
            window.setNavigationBarColor(NIGHT);
        }
        scroll = new ScrollView(this);
        scroll.setBackgroundColor(NIGHT);
        scroll.setClipToPadding(!WATCH);
        scroll.setVerticalScrollBarEnabled(!WATCH);
        scroll.setFillViewport(true);
        LinearLayout body = group(false);
        scroll.addView(body, new ScrollView.LayoutParams(FULL, WRAP));
        setContentView(scroll);
        if (Build.VERSION.SDK_INT >= 30) {
            WindowInsetsController controller = window.getInsetsController();
            if (controller != null) controller.setSystemBarsAppearance(0,
                    WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS
                            | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS);
            scroll.setOnApplyWindowInsetsListener((view, insets) -> {
                Insets bars = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                inset(bars.left, bars.top, bars.right, bars.bottom);
                return insets;
            });
        } else {
            window.getDecorView().setSystemUiVisibility(0);
        }
        scroll.addOnLayoutChangeListener((sourceView, left, top, right, bottom, oldLeft, oldTop, oldRight, oldBottom) -> {
            if (right - left == oldRight - oldLeft && bottom - top == oldBottom - oldTop) return;
            if (Build.VERSION.SDK_INT >= 30) sourceView.requestApplyInsets();
            else inset(0, 0, 0, 0);
        });

        heading = label(WATCH ? 16 : 23, Color.WHITE);
        heading.setTypeface(Typeface.DEFAULT_BOLD);
        heading.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        add(body, heading, FULL, WRAP, WATCH ? 0 : 12);
        clock = label(WATCH ? 21 : 44, MINT);
        clock.setTypeface(Typeface.MONOSPACE);
        add(body, clock, FULL, WRAP, WATCH ? 0 : 18);
        LinearLayout controls = group(true);
        add(body, controls, FULL, WRAP, WATCH ? 5 : 20);
        int diameter = dp(WATCH ? 56 : 88);
        start = button("开始", RED, Color.WHITE, true);
        start.setOnClickListener(sourceView -> requestStart());
        add(controls, start, diameter, diameter, 0);
        pause = button("暂停", MINT, NIGHT, true);
        add(controls, pause, diameter, diameter, 0);
        stop = button("停止", RED, Color.WHITE, true);
        stop.setContentDescription("停止并保存录音");
        add(controls, stop, diameter, diameter, 0);
        ((LinearLayout.LayoutParams) stop.getLayoutParams()).setMarginStart(dp(WATCH ? 6 : 16));

        note = label(WATCH ? 13 : 15, 0xffffb3be);
        note.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        add(body, note, FULL, WRAP, 8);
        LinearLayout actions = group(true);
        add(body, actions, FULL, WRAP, WATCH ? 12 : 28);
        Button retry = button("重试同步", PANEL, MINT, false);
        retry.setOnClickListener(sourceView -> retry());
        actions.addView(retry, new LinearLayout.LayoutParams(0, WRAP, 1));
        if (!WATCH) {
            Button backup = button("转写与备份", PANEL, MINT, false);
            backup.setOnClickListener(sourceView -> {
                try {
                    startActivity(new Intent().setClassName(this, "io.github.linson.audio.BackupActivity"));
                } catch (RuntimeException unavailable) {
                    toast("无法打开备份设置");
                }
            });
            LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(0, WRAP, 1);
            params.setMarginStart(dp(10));
            actions.addView(backup, params);
        }
        empty = label(WATCH ? 13 : 16, 0xffb4c8db);
        empty.setVisibility(View.GONE);
        add(body, empty, FULL, WRAP, 12);
        newer = button("较新录音", PANEL, MINT, false);
        newer.setVisibility(View.GONE);
        newer.setOnClickListener(sourceView -> turnPage(true));
        add(body, newer, FULL, WRAP, 8);
        rows = group(false);
        add(body, rows, FULL, WRAP, WATCH ? 2 : 10);
        older = button("较早录音", PANEL, MINT, false);
        older.setVisibility(View.GONE);
        older.setOnClickListener(sourceView -> turnPage(false));
        add(body, older, FULL, WRAP, 8);
    }

    private void inset(int left, int top, int right, int bottom) {
        boolean round = getResources().getConfiguration().isScreenRound();
        int safe = round ? (int) Math.ceil(0.15 * Math.min(scroll.getWidth(), scroll.getHeight())) : 0;
        int side = Math.max((scroll.getWidth() - dp(520)) / 2, dp(WATCH ? 8 : 20));
        int edge = dp(WATCH ? 6 : 16);
        int startInset = Math.max(safe, left + side);
        int endInset = Math.max(safe, right + side);
        scroll.setPadding(startInset, Math.max(safe, top + edge), endInset, Math.max(safe, bottom + edge));
        int available = scroll.getWidth() - startInset - endInset - dp(WATCH ? 6 : 16);
        int diameter = Math.max(dp(48), Math.min(available / 2, dp(WATCH ? 56 : 88)));
        if (available > 0 && start != null && diameter != start.getLayoutParams().width) {
            for (Button control : new Button[]{start, pause, stop}) {
                LinearLayout.LayoutParams params = (LinearLayout.LayoutParams) control.getLayoutParams();
                params.width = params.height = diameter;
                control.setLayoutParams(params);
            }
        }
    }

    private LinearLayout group(boolean horizontal) {
        LinearLayout layout = new LinearLayout(this);
        layout.setOrientation(horizontal ? LinearLayout.HORIZONTAL : LinearLayout.VERTICAL);
        layout.setGravity(Gravity.TOP | Gravity.CENTER_HORIZONTAL);
        return layout;
    }

    private TextView label(int size, int color) {
        TextView view = new TextView(this);
        view.setTextColor(color);
        view.setTextSize(size);
        view.setGravity(Gravity.CENTER);
        return view;
    }

    private Button button(String text, int fill, int ink, boolean circle) {
        Button button = new Button(this);
        button.setAllCaps(false);
        button.setSingleLine(circle);
        button.setText(text);
        button.setTextColor(ink);
        button.setTextSize(WATCH ? 14 : circle ? 19 : 16);
        button.setGravity(Gravity.CENTER);
        button.setMinWidth(0);
        button.setMinHeight(dp(48));
        button.setStateListAnimator(null);
        GradientDrawable shape = new GradientDrawable();
        shape.setColor(fill);
        if (circle) shape.setShape(GradientDrawable.OVAL);
        else shape.setCornerRadius(dp(WATCH ? 18 : 14));
        button.setBackgroundTintList(null);
        button.setBackground(new RippleDrawable(ColorStateList.valueOf(0x40ffffff), shape, null));
        int padding = circle ? 0 : dp(8);
        button.setPadding(padding, padding, padding, padding);
        return button;
    }

    private void add(LinearLayout group, View child, int width, int height, int margin) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(width, height);
        params.topMargin = dp(margin);
        group.addView(child, params);
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    @Override public boolean onGenericMotionEvent(MotionEvent event) {
        if (WATCH && event.isFromSource(InputDevice.SOURCE_ROTARY_ENCODER)
                && event.getAction() == MotionEvent.ACTION_SCROLL) {
            float scale = ViewConfiguration.get(this).getScaledVerticalScrollFactor();
            scroll.smoothScrollBy(0, Math.round(-event.getAxisValue(MotionEvent.AXIS_SCROLL) * scale));
            return true;
        }
        return super.onGenericMotionEvent(event);
    }

    private void toast(String message) {
        Toast.makeText(this, message, Toast.LENGTH_SHORT).show();
    }
}
