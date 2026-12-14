package io.github.linson.audio;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.graphics.Color;
import android.os.Bundle;
import android.text.InputType;
import android.text.InputFilter;
import android.view.View;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

public final class BackupActivity extends Activity {
    private LinearLayout layout;
    private EditText address;
    private EditText secret;
    private TextView summary;
    private Button stop;
    private Button save;
    private boolean busy;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        ScrollView page = new ScrollView(this);
        layout = new LinearLayout(this);
        layout.setOrientation(LinearLayout.VERTICAL);
        int margin = Math.round(22 * getResources().getDisplayMetrics().density);
        layout.setPadding(margin, margin, margin, margin);
        page.addView(layout);
        page.setOnApplyWindowInsetsListener((view, bars) -> {
            view.setPadding(bars.getSystemWindowInsetLeft(), bars.getSystemWindowInsetTop(),
                    bars.getSystemWindowInsetRight(), bars.getSystemWindowInsetBottom());
            return bars;
        });
        setContentView(page);
        button("返回录音", view -> finish());
        label("录音文件", 24);
        button("转写或导出录音", view -> startActivity(new Intent(this, TranscriptionActivity.class)));
        label("NAS 自动备份", 24);
        summary = label("", 15);
        address = field("HTTPS 上传地址", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI, 2048);
        secret = field("仅可上传的密钥", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD, 4096);
        label("只备份启用后开始的新录音，会使用移动数据。原音保留在手机，收到匹配回执才显示已核验。", 15);
        save = button("配置并启用", view -> confirm());
        stop = button("关闭备份并忘记配置", view -> {
            Backup.disable(this);
            render();
        });
        render();
    }

    private void render() {
        boolean enabled = Backup.enabled(this);
        summary.setText(enabled ? "已开启 · 关闭后不再提交新任务" : "未开启 · 录音保存在本机");
        address.setText(Backup.address(this));
        address.setEnabled(!enabled);
        secret.setText("");
        secret.setVisibility(enabled ? View.GONE : View.VISIBLE);
        stop.setVisibility(enabled ? View.VISIBLE : View.GONE);
        save.setVisibility(enabled ? View.GONE : View.VISIBLE);
    }

    private void confirm() {
        if (busy) return;
        String destination = address.getText().toString().trim();
        String token = secret.getText().toString();
        if (destination.isEmpty() || token.isEmpty()) {
            Toast.makeText(this, "请填写 HTTPS 地址和上传密钥", Toast.LENGTH_LONG).show();
            return;
        }
        new AlertDialog.Builder(this).setTitle("允许自动上传新录音？")
                .setMessage("音频将发送至你指定的服务，请先确认地址。\n\n" + destination)
                .setNegativeButton("取消", null)
                .setPositiveButton("确认开启", (dialog, which) -> {
                    busy = true;
                    save.setEnabled(false);
                    secret.setText("");
                    Backup.configure(this, destination, token,
                            () -> completed(true), () -> completed(false));
                }).show();
    }

    private void completed(boolean ok) {
        runOnUiThread(() -> {
            if (isFinishing() || isDestroyed()) return;
            busy = false;
            save.setEnabled(true);
            if (ok) render();
            else Toast.makeText(this, "未保存，请检查 HTTPS 地址、密钥格式和系统密钥库", Toast.LENGTH_LONG).show();
        });
    }

    private TextView label(String text, int size) {
        TextView view = new TextView(this);
        view.setText(text);
        view.setTextColor(size > 16 ? Color.WHITE : 0xffbbcbdd);
        view.setTextSize(size);
        view.setPadding(0, size * 2, 0, size);
        layout.addView(view);
        return view;
    }

    private EditText field(String hint, int type, int limit) {
        EditText view = new EditText(this);
        view.setHint(hint);
        view.setSingleLine(true);
        view.setInputType(type);
        view.setSaveEnabled(false);
        view.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        view.setFilters(new InputFilter[] {new InputFilter.LengthFilter(limit)});
        layout.addView(view);
        return view;
    }

    private Button button(String title, View.OnClickListener listener) {
        Button action = new Button(this);
        action.setText(title);
        action.setTextColor(0xff82efde);
        action.setOnClickListener(listener);
        layout.addView(action);
        return action;
    }
}
