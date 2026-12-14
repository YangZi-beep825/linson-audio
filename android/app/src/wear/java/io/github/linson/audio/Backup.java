package io.github.linson.audio;

import android.content.Context;
import java.io.File;

final class Backup {
    static void enqueue(Context context, File file) {
        throw new UnsupportedOperationException("No NAS uploads from the watch");
    }

    static void retry(Context context) {
        throw new UnsupportedOperationException("No NAS uploads from the watch");
    }

    static String status(Context context, File file) {
        return "仅保存在手表";
    }
}
