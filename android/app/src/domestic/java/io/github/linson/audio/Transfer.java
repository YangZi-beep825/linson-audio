package io.github.linson.audio;

import android.content.Context;
import java.io.File;

final class Transfer {
    static void enqueue(Context context, File file) {
        Backup.enqueue(context, file);
    }

    static void retry(Context context) {
        Backup.retry(context);
    }

    static String status(Context context, File file) {
        return Backup.status(context, file);
    }
}
