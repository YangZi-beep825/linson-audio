package io.github.linson.audio;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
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
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.PersistableBundle;
import android.text.InputFilter;
import android.text.InputType;
import android.text.TextUtils;
import android.text.format.Formatter;
import android.text.method.PasswordTransformationMethod;
import android.view.Gravity;
import android.view.View;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.WindowManager;
import android.view.inputmethod.EditorInfo;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.URI;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

import io.github.linson.audio.TranscriptStore.Recording;

public final class TranscriptionActivity extends Activity {
    private static final int EXPORT_AUDIO = 41;
    private static final int NIGHT = 0xff091b32;
    private static final int PANEL = 0xff153450;
    private static final int MINT = 0xff84f1df;
    private static final int MUTED = 0xffb4c8db;
    private static final int FULL = LinearLayout.LayoutParams.MATCH_PARENT;
    private static final int WRAP = LinearLayout.LayoutParams.WRAP_CONTENT;
    private static final int TEXT_PAGE = 2400;
    private static final AudioAttributes SPEECH = new AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build();

    private static final class Session {
        final Context app;
        final Handler main = new Handler(Looper.getMainLooper());
        final ExecutorService worker = Executors.newSingleThreadExecutor();
        final List<Recording> items = new ArrayList<>();
        TranscriptionActivity screen;
        String cursor;
        boolean newer;
        boolean hasNewer;
        boolean hasOlder;
        String selectedName;
        Recording selected;
        long pickingBytes;
        String text = "";
        int textPage;
        String address = "";
        String model = "";
        String progress;
        String notice = "";
        boolean unsaved;
        boolean closed;

        Session(Context context) {
            app = context.getApplicationContext();
        }

        void refresh() {
            if (screen != null) screen.render();
        }

        void work(String progressText, String failureText, Callable<Runnable> operation) {
            if (closed || progress != null) return;
            progress = progressText;
            notice = "";
            refresh();
            worker.execute(() -> {
                Runnable completion;
                try {
                    completion = operation.call();
                } catch (TranscriptionClient.Refused refused) {
                    completion = () -> notice = refused.getMessage();
                } catch (Exception unavailable) {
                    completion = () -> notice = failureText;
                }
                Runnable result = completion;
                main.post(() -> {
                    if (closed) return;
                    progress = null;
                    result.run();
                    refresh();
                });
            });
        }

        void browse(String position, boolean towardsNewer) {
            selectedName = null;
            selected = null;
            text = "";
            unsaved = false;
            work("正在读取录音…", "无法读取录音列表，请重试。", () -> {
                AudioLibrary.Page page = AudioLibrary.read(app, position, towardsNewer);
                List<Recording> recordings = new ArrayList<>();
                File directory = AudioLibrary.directory(app);
                File privateDirectory = app.getNoBackupFilesDir();
                for (AudioLibrary.Entry entry : page.entries) {
                    try {
                        recordings.add(new Recording(directory, privateDirectory, entry.file.getName()));
                    } catch (IOException unavailable) {
                        continue;
                    }
                }
                return () -> {
                    items.clear();
                    items.addAll(recordings);
                    cursor = position;
                    newer = towardsNewer;
                    hasNewer = page.hasNewer;
                    hasOlder = page.hasOlder;
                };
            });
        }

        void open(String name, Uri destination, long expectedBytes) {
            selectedName = name;
            work(destination == null ? "正在读取录音…" : "正在导出录音…",
                    "录音不可用，请重新选择。", () -> {
                Recording recording = new Recording(AudioLibrary.directory(app),
                        app.getNoBackupFilesDir(), name);
                String status = "";
                if (destination != null) {
                    try {
                        if (expectedBytes != recording.bytes
                                || !ContentResolver.SCHEME_CONTENT.equals(destination.getScheme())) {
                            throw new IOException();
                        }
                        export(recording, destination);
                        status = "已导出录音。";
                    } catch (IOException | RuntimeException failure) {
                        status = "导出未完成，请检查所选位置和剩余空间。原音已保留。";
                    }
                }
                String saved = "";
                try {
                    saved = recording.readText();
                } catch (IOException | RuntimeException failure) {
                    status += "无法读取已保存的转写。";
                }
                String previous = saved;
                String message = status;
                return () -> {
                    if (selected == null || !recording.file.equals(selected.file)) {
                        text = previous;
                        textPage = 0;
                        unsaved = false;
                    }
                    selected = recording;
                    notice = message;
                };
            });
        }

        private void export(Recording recording, Uri destination) throws IOException {
            try (InputStream input = recording.openAudio();
                 OutputStream output = app.getContentResolver().openOutputStream(destination, "wt")) {
                if (output == null) throw new IOException();
                TranscriptStore.copyAudio(input, output, recording.bytes);
                output.flush();
            }
        }

        void transcribe(Recording recording, URI endpoint, String requestedModel, char[] key) {
            work("正在上传并转写这条录音…", "转写未完成，请检查网络和服务设置。原音已保留。", () -> {
                String result = TranscriptionClient.submit(recording, endpoint, requestedModel, key);
                try {
                    recording.saveText(result);
                } catch (IOException | RuntimeException failure) {
                    return () -> showResult(result, false);
                }
                return () -> showResult(result, true);
            });
        }

        private void showResult(String result, boolean saved) {
            text = result;
            textPage = 0;
            unsaved = !saved;
        }
    }

    private final SimpleDateFormat dates = new SimpleDateFormat(
            "yyyy年M月d日  HH:mm:ss", Locale.SIMPLIFIED_CHINESE);
    private Session session;
    private ScrollView scroll;
    private LinearLayout body;
    private EditText address;
    private EditText model;
    private EditText secret;
    private AlertDialog confirmation;
    private Button listen;
    private MediaPlayer player;
    private AudioFocusRequest focus;

    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        requestWindowFeature(Window.FEATURE_NO_TITLE);
        buildWindow();
        session = (Session) getLastNonConfigurationInstance();
        if (session != null) {
            session.screen = this;
            render();
            return;
        }
        session = new Session(this);
        session.screen = this;
        if (saved != null) {
            session.cursor = saved.getString("cursor");
            session.newer = saved.getBoolean("newer");
            session.selectedName = saved.getString("recording");
            session.pickingBytes = saved.getLong("picking");
        }
        if (session.selectedName == null) session.browse(session.cursor, session.newer);
        else if (session.pickingBytes > 0) render();
        else session.open(session.selectedName, null, 0);
    }

    @Override protected void onSaveInstanceState(Bundle state) {
        super.onSaveInstanceState(state);
        state.putString("cursor", session.cursor);
        state.putBoolean("newer", session.newer);
        state.putString("recording", session.selectedName);
        state.putLong("picking", session.pickingBytes);
    }

    @Override public Object onRetainNonConfigurationInstance() {
        session.screen = null;
        return session;
    }

    @Override protected void onPause() {
        stopPlayback();
        if (confirmation != null) confirmation.dismiss();
        rememberForm();
        super.onPause();
    }

    @Override protected void onDestroy() {
        if (session.screen == this) session.screen = null;
        if (!isChangingConfigurations()) {
            session.closed = true;
            session.worker.shutdownNow();
        }
        super.onDestroy();
    }

    private void rememberForm() {
        if (address != null) session.address = address.getText().toString();
        if (model != null) session.model = model.getText().toString();
        if (secret != null) secret.setText("");
    }

    private void buildWindow() {
        Window window = getWindow();
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        if (Build.VERSION.SDK_INT >= 30) window.setDecorFitsSystemWindows(false);
        if (Build.VERSION.SDK_INT < 35) {
            window.setStatusBarColor(NIGHT);
            window.setNavigationBarColor(NIGHT);
        }
        scroll = new ScrollView(this);
        scroll.setBackgroundColor(NIGHT);
        scroll.setFillViewport(true);
        scroll.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS);
        if (Build.VERSION.SDK_INT >= 30) {
            scroll.setImportantForContentCapture(View.IMPORTANT_FOR_CONTENT_CAPTURE_NO_EXCLUDE_DESCENDANTS);
        }
        body = new LinearLayout(this);
        body.setOrientation(LinearLayout.VERTICAL);
        body.setFocusableInTouchMode(true);
        scroll.addView(body, new ScrollView.LayoutParams(FULL, WRAP));
        setContentView(scroll);
        if (Build.VERSION.SDK_INT >= 30) {
            WindowInsetsController controller = window.getInsetsController();
            if (controller != null) controller.setSystemBarsAppearance(0,
                    WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS
                            | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS);
            scroll.setOnApplyWindowInsetsListener((view, insets) -> {
                Insets bars = insets.getInsets(WindowInsets.Type.systemBars()
                        | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
                inset(bars.left, bars.top, bars.right, bars.bottom);
                return insets;
            });
        }
        scroll.addOnLayoutChangeListener((view, left, top, right, bottom,
                                          oldLeft, oldTop, oldRight, oldBottom) -> {
            if (right - left == oldRight - oldLeft && bottom - top == oldBottom - oldTop) return;
            if (Build.VERSION.SDK_INT >= 30) view.requestApplyInsets();
            else inset(0, 0, 0, 0);
        });
    }

    private void inset(int left, int top, int right, int bottom) {
        int side = Math.max(dp(18), (scroll.getWidth() - left - right - dp(560)) / 2);
        scroll.setPadding(left + side, top + dp(12), right + side, bottom + dp(24));
    }

    private void render() {
        stopPlayback();
        rememberForm();
        address = null;
        model = null;
        secret = null;
        body.removeAllViews();
        LinearLayout title = row(0);
        TextView heading = label("转写与导出", 23, Color.WHITE);
        heading.setTypeface(Typeface.DEFAULT_BOLD);
        title.addView(heading, new LinearLayout.LayoutParams(0, WRAP, 1));
        title.addView(button("返回", false, view -> finish()), new LinearLayout.LayoutParams(WRAP, WRAP));
        if (session.progress != null || session.pickingBytes > 0) {
            add(new ProgressBar(this), 32);
            TextView status = label(session.progress != null ? session.progress : "请选择保存位置…", 16, MINT);
            status.setGravity(Gravity.CENTER);
            status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
            add(status, 12);
        } else {
            if (!session.notice.isEmpty()) {
                TextView notice = label(session.notice, 16, MINT);
                notice.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
                add(notice, 16);
            }
            if (session.selected == null) renderLibrary();
            else renderRecording(session.selected);
        }
        body.requestFocus();
        scroll.scrollTo(0, 0);
    }

    private void renderLibrary() {
        add(label("选择录音", 18, MINT), 22);
        if (session.items.isEmpty()) {
            if (session.notice.isEmpty()) add(label("暂无录音", 16, MUTED), 12);
            add(button("刷新列表", false, view -> session.browse(null, false)), 12);
            return;
        }
        if (session.hasNewer) {
            add(button("较新录音", false, view ->
                    session.browse(session.items.get(0).file.getName(), true)), 10);
        }
        for (Recording recording : session.items) {
            Button item = button(describe(recording) + (recording.hasText ? "  ·  已转写" : ""),
                    false, view -> session.open(recording.file.getName(), null, 0));
            item.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
            item.setTextColor(Color.WHITE);
            add(item, 10);
        }
        if (session.hasOlder) {
            add(button("较早录音", false, view -> session.browse(
                    session.items.get(session.items.size() - 1).file.getName(), false)), 10);
        }
    }

    private String describe(Recording recording) {
        String name = recording.file.getName();
        Date capture = new Date(Long.parseLong(name.substring(0, 13)));
        return dates.format(capture) + "\n" + Formatter.formatShortFileSize(this, recording.bytes)
                + "  ·  " + name.substring(14, 22);
    }

    private void renderRecording(Recording recording) {
        LinearLayout summary = row(18);
        summary.addView(label(describe(recording), 16, Color.WHITE),
                new LinearLayout.LayoutParams(0, WRAP, 1));
        summary.addView(button("换一条", false,
                view -> session.browse(session.cursor, session.newer)));
        listen = button("试听", false, view -> play(recording));
        pair(listen, button("导出录音", false, view -> pickDestination(recording)));
        if (!session.text.isEmpty()) renderTranscript();
        if (recording.bytes > TranscriptionClient.MAX_AUDIO_BYTES) {
            add(label("这条录音超过 24 MB，无法上传转写。可试听或导出原音。", 16, MUTED), 24);
            return;
        }
        add(label("自定义转写", 19, MINT), 26);
        add(label("填写兼容 OpenAI 的完整接口地址。确认后仅上传这条录音，临时密钥用后清空。", 15, MUTED), 8);
        address = field("https://…/audio/transcriptions", session.address,
                InputType.TYPE_TEXT_VARIATION_URI, TranscriptionClient.MAX_ADDRESS_LENGTH);
        model = field("模型名称", session.model,
                InputType.TYPE_TEXT_VARIATION_NORMAL, TranscriptionClient.MAX_MODEL_LENGTH);
        secret = field("临时密钥", "", InputType.TYPE_TEXT_VARIATION_PASSWORD,
                TranscriptionClient.MAX_KEY_LENGTH);
        add(button(session.text.isEmpty() ? "转写这条录音" : "重新转写", true,
                view -> confirm(recording)), 16);
    }

    private void renderTranscript() {
        add(label(session.unsaved ? "未能保存，请先复制或分享全文" : "已保存的转写",
                18, session.unsaved ? 0xffffb3be : MINT), 24);
        TextView excerpt = label("", 17, Color.WHITE);
        excerpt.setLineSpacing(dp(4), 1);
        excerpt.setTextIsSelectable(true);
        add(excerpt, 10);
        String text = session.text;
        int pages = (text.length() + TEXT_PAGE - 1) / TEXT_PAGE;
        Button previous = button("上一页", false, null);
        Button next = button("下一页", false, null);
        Runnable update = () -> {
            int start = session.textPage * TEXT_PAGE;
            int end = Math.min(start + TEXT_PAGE, text.length());
            if (start > 0 && Character.isLowSurrogate(text.charAt(start))) start--;
            if (end < text.length() && Character.isLowSurrogate(text.charAt(end))) end--;
            excerpt.setText(text.substring(start, end));
            previous.setEnabled(session.textPage > 0);
            next.setEnabled(session.textPage + 1 < pages);
            previous.setAlpha(previous.isEnabled() ? 1f : 0.45f);
            next.setAlpha(next.isEnabled() ? 1f : 0.45f);
        };
        update.run();
        if (pages > 1) {
            previous.setOnClickListener(view -> {
                session.textPage--;
                update.run();
                scroll.scrollTo(0, excerpt.getTop());
            });
            next.setOnClickListener(view -> {
                session.textPage++;
                update.run();
                scroll.scrollTo(0, excerpt.getTop());
            });
            pair(previous, next);
        }
        pair(button("复制全文", false, view -> copyText(text)),
                button("分享全文", false, view -> shareText(text)));
    }

    private void copyText(String text) {
        try {
            ClipData clip = ClipData.newPlainText("录音转写", text);
            PersistableBundle extras = new PersistableBundle();
            extras.putBoolean("android.content.extra.IS_SENSITIVE", true);
            clip.getDescription().setExtras(extras);
            getSystemService(ClipboardManager.class).setPrimaryClip(clip);
            if (Build.VERSION.SDK_INT < 33) toast("已复制全文");
        } catch (RuntimeException unavailable) {
            toast("复制失败，请重试");
        }
    }

    private void shareText(String text) {
        Intent share = new Intent(Intent.ACTION_SEND).setType("text/plain")
                .putExtra(Intent.EXTRA_TEXT, text);
        try {
            startActivity(Intent.createChooser(share, "分享转写文本"));
        } catch (RuntimeException unavailable) {
            toast("无法打开分享菜单，请复制全文");
        }
    }

    private void pickDestination(Recording recording) {
        if (session.pickingBytes > 0 || session.progress != null) return;
        stopPlayback();
        Intent picker = new Intent(Intent.ACTION_CREATE_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE)
                .setType("audio/mp4")
                .putExtra(Intent.EXTRA_TITLE, recording.file.getName())
                .putExtra(Intent.EXTRA_LOCAL_ONLY, true);
        session.pickingBytes = recording.bytes;
        try {
            startActivityForResult(picker, EXPORT_AUDIO);
        } catch (RuntimeException unavailable) {
            session.pickingBytes = 0;
            toast("无法打开系统文件选择器");
        }
    }

    @Override protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode != EXPORT_AUDIO || session.pickingBytes <= 0 || session.selectedName == null) return;
        long expectedBytes = session.pickingBytes;
        session.pickingBytes = 0;
        Uri destination = resultCode == RESULT_OK && data != null ? data.getData() : null;
        if (destination == null && session.selected != null) {
            render();
        } else {
            session.open(session.selectedName, destination, expectedBytes);
        }
    }

    private void confirm(Recording recording) {
        if (confirmation != null || session.progress != null || session.pickingBytes > 0) return;
        URI endpoint = TranscriptionClient.endpoint(address.getText().toString().trim());
        String requestedModel = model.getText().toString().trim();
        if (endpoint == null) {
            address.setError("请填写以 /audio/transcriptions 结尾的完整 HTTPS 地址，不带账号、参数或片段");
            address.requestFocus();
            return;
        }
        if (!TranscriptionClient.validModel(requestedModel)) {
            model.setError("请填写有效的模型名称，最多 128 个字符");
            model.requestFocus();
            return;
        }
        if (!TranscriptionClient.validKey(secret.getText())) {
            secret.setError("请填写临时密钥，不能含空格或换行");
            secret.requestFocus();
            return;
        }
        stopPlayback();
        confirmation = new AlertDialog.Builder(this)
                .setTitle("确认上传这条录音？")
                .setMessage(describe(recording) + "\n\n服务地址\n" + endpoint
                        + "\n\n模型\n" + requestedModel
                        + "\n\n仅向此服务发送这条录音，并使用临时密钥验证。服务可能收费。"
                        + "转写成功后在本机保存并替换该条已有文本，原音保留。")
                .setNegativeButton("取消", null)
                .setPositiveButton("确认上传", (dialog, which) -> {
                    if (session.selected != recording || session.progress != null
                            || session.closed || secret == null
                            || !TranscriptionClient.validKey(secret.getText())) return;
                    char[] key = new char[secret.length()];
                    TextUtils.getChars(secret.getText(), 0, key.length, key, 0);
                    secret.setText("");
                    session.transcribe(recording, endpoint, requestedModel, key);
                }).create();
        confirmation.setOnDismissListener(dialog -> confirmation = null);
        Window dialogWindow = confirmation.getWindow();
        if (dialogWindow != null) dialogWindow.addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        confirmation.show();
        confirmation.getButton(AlertDialog.BUTTON_POSITIVE).setFilterTouchesWhenObscured(true);
    }

    private void play(Recording recording) {
        if (player != null) {
            stopPlayback();
            return;
        }
        if (RecorderService.state().phase != RecorderService.Phase.IDLE) {
            toast("请先结束录音再试听");
            return;
        }
        try {
            MediaPlayer playback = new MediaPlayer();
            player = playback;
            listen.setText("停止试听");
            playback.setAudioAttributes(SPEECH);
            playback.setDataSource(recording.file.getAbsolutePath());
            playback.setOnErrorListener((source, what, extra) -> {
                if (source == player) playbackFailed();
                return true;
            });
            playback.setOnCompletionListener(source -> {
                if (source == player) stopPlayback();
            });
            playback.setOnPreparedListener(source -> {
                if (player != source) return;
                if (RecorderService.state().phase != RecorderService.Phase.IDLE) {
                    stopPlayback();
                    return;
                }
                try {
                    focus = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                            .setAudioAttributes(SPEECH)
                            .setOnAudioFocusChangeListener(change -> {
                                if (source == player && change < 0) stopPlayback();
                            }, session.main).build();
                    if (getSystemService(AudioManager.class).requestAudioFocus(focus)
                            == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) source.start();
                    else playbackFailed();
                } catch (RuntimeException unavailable) {
                    playbackFailed();
                }
            });
            playback.prepareAsync();
        } catch (IOException | RuntimeException unavailable) {
            playbackFailed();
        }
    }

    private void playbackFailed() {
        stopPlayback();
        toast("无法试听这条录音");
    }

    private void stopPlayback() {
        if (player == null) return;
        MediaPlayer previous = player;
        player = null;
        previous.release();
        if (focus != null) {
            getSystemService(AudioManager.class).abandonAudioFocusRequest(focus);
            focus = null;
        }
        listen.setText("试听");
    }

    private EditText field(String hint, String value, int variation, int limit) {
        EditText field = new EditText(this);
        field.setSingleLine(true);
        field.setInputType(InputType.TYPE_CLASS_TEXT | variation | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        if (variation == InputType.TYPE_TEXT_VARIATION_PASSWORD) {
            field.setTransformationMethod(PasswordTransformationMethod.getInstance());
        }
        field.setImeOptions(EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING | EditorInfo.IME_FLAG_NO_EXTRACT_UI
                | (variation == InputType.TYPE_TEXT_VARIATION_PASSWORD
                ? EditorInfo.IME_ACTION_DONE : EditorInfo.IME_ACTION_NEXT));
        field.setSaveEnabled(false);
        field.setSaveFromParentEnabled(false);
        field.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        field.setFilters(new InputFilter[]{new InputFilter.LengthFilter(limit + 1)});
        field.setHint(hint);
        field.setText(value);
        field.setHintTextColor(MUTED);
        field.setTextColor(Color.WHITE);
        field.setTextSize(16);
        field.setBackground(shape(PANEL));
        field.setMinHeight(dp(52));
        field.setPadding(dp(14), dp(12), dp(14), dp(12));
        add(field, 10);
        return field;
    }

    private TextView label(String content, int size, int color) {
        TextView label = new TextView(this);
        label.setText(content);
        label.setTextColor(color);
        label.setTextSize(size);
        return label;
    }

    private GradientDrawable shape(int fill) {
        GradientDrawable background = new GradientDrawable();
        background.setColor(fill);
        background.setCornerRadius(dp(14));
        return background;
    }

    private Button button(String title, boolean primary, View.OnClickListener action) {
        Button button = new Button(this);
        button.setAllCaps(false);
        button.setText(title);
        button.setTextSize(16);
        button.setTextColor(primary ? NIGHT : MINT);
        button.setMinHeight(dp(48));
        button.setMinWidth(dp(64));
        button.setStateListAnimator(null);
        button.setBackgroundTintList(null);
        button.setBackground(new RippleDrawable(ColorStateList.valueOf(0x40ffffff),
                shape(primary ? MINT : PANEL), null));
        button.setPadding(dp(12), dp(10), dp(12), dp(10));
        button.setOnClickListener(action);
        return button;
    }

    private void pair(Button first, Button second) {
        LinearLayout actions = row(12);
        actions.addView(first, new LinearLayout.LayoutParams(0, WRAP, 1));
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(0, WRAP, 1);
        params.setMarginStart(dp(10));
        actions.addView(second, params);
    }

    private LinearLayout row(int margin) {
        LinearLayout row = new LinearLayout(this);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setOrientation(LinearLayout.HORIZONTAL);
        add(row, margin);
        return row;
    }

    private void add(View view, int margin) {
        LinearLayout.LayoutParams layout = new LinearLayout.LayoutParams(FULL, WRAP);
        layout.topMargin = dp(margin);
        body.addView(view, layout);
    }

    private int dp(int units) {
        return Math.round(units * getResources().getDisplayMetrics().density);
    }

    private void toast(String message) {
        Toast.makeText(this, message, Toast.LENGTH_SHORT).show();
    }
}
