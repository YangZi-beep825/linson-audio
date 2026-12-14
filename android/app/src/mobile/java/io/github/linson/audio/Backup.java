package io.github.linson.audio;

import android.app.job.JobInfo;
import android.app.job.JobParameters;
import android.app.job.JobScheduler;
import android.app.job.JobService;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;

import org.json.JSONObject;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.URI;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.nio.file.DirectoryStream;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.security.KeyStore;
import java.util.UUID;
import java.util.concurrent.Executors;
import java.util.concurrent.ExecutorService;
import java.util.function.BooleanSupplier;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import javax.net.ssl.HttpsURLConnection;

public final class Backup {
    private static final int JOB = 0x4c530201;
    private static final String ALIAS = "linson-nas-v1";
    private static final ExecutorService QUEUE = Executors.newSingleThreadExecutor();
    private static final ExecutorService UPLOAD = Executors.newSingleThreadExecutor();
    private static final Object LOCK = new Object();
    private static final int MAX_RESPONSE = 16384;

    private static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences("backups", Context.MODE_PRIVATE);
    }

    static String address(Context context) {
        return prefs(context).getString("address", "");
    }

    static boolean enabled(Context context) {
        return !prefs(context).getString("generation", "").isEmpty();
    }

    private static URL endpoint(String address) throws Exception {
        URI uri = new URI(address);
        if (!"https".equalsIgnoreCase(uri.getScheme()) || uri.getHost() == null
                || uri.getHost().endsWith(".") || uri.getRawUserInfo() != null
                || uri.getRawQuery() != null || uri.getRawFragment() != null
                || uri.getPort() == 0 || uri.getPort() > 65535 || address.contains("\\")) {
            throw new IllegalArgumentException();
        }
        return uri.toURL();
    }

    private static SecretKey secret(boolean create) throws Exception {
        KeyStore store = KeyStore.getInstance("AndroidKeyStore");
        store.load(null);
        if (store.containsAlias(ALIAS)) return (SecretKey) store.getKey(ALIAS, null);
        if (!create) throw new IOException();
        KeyGenerator generator = KeyGenerator.getInstance("AES", "AndroidKeyStore");
        generator.init(new KeyGenParameterSpec.Builder(ALIAS,
                KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256).build());
        return generator.generateKey();
    }

    static void configure(Context context, String address, String token, Runnable success, Runnable failure) {
        Context app = context.getApplicationContext();
        QUEUE.execute(() -> {
            try {
                endpoint(address);
                if (!token.matches("[!-~]{1,4096}")) throw new IllegalArgumentException();
                Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
                cipher.init(Cipher.ENCRYPT_MODE, secret(true));
                cipher.updateAAD(bytes(address));
                String sealed = Base64.encodeToString(cipher.doFinal(bytes(token)), Base64.NO_WRAP);
                synchronized (LOCK) {
                    if (!prefs(app).edit().clear().putString("address", address)
                            .putString("generation", UUID.randomUUID().toString())
                            .putLong("since", System.currentTimeMillis())
                            .putString("iv", Base64.encodeToString(cipher.getIV(), Base64.NO_WRAP))
                            .putString("sealed", sealed).commit()) {
                        prefs(app).edit().clear().apply();
                        throw new IOException();
                    }
                }
                success.run();
            } catch (Exception invalid) {
                failure.run();
            }
        });
    }

    static void disable(Context context) {
        synchronized (LOCK) {
            prefs(context).edit().clear().apply();
        }
        context.getSystemService(JobScheduler.class).cancel(JOB);
    }

    private static String token(SharedPreferences saved, String address) throws Exception {
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        byte[] nonce = Base64.decode(saved.getString("iv", ""), Base64.NO_WRAP);
        cipher.init(Cipher.DECRYPT_MODE, secret(false), new GCMParameterSpec(128, nonce));
        cipher.updateAAD(bytes(address));
        return new String(cipher.doFinal(Base64.decode(saved.getString("sealed", ""), Base64.NO_WRAP)),
                StandardCharsets.UTF_8);
    }

    private static void schedule(Context app) {
        JobScheduler scheduler = app.getSystemService(JobScheduler.class);
        if (scheduler.getPendingJob(JOB) != null) return;
        try {
            scheduler.schedule(new JobInfo.Builder(JOB, new ComponentName(app, UploadJob.class))
                    .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                    .setBackoffCriteria(60_000L, JobInfo.BACKOFF_POLICY_EXPONENTIAL).build());
        } catch (RuntimeException ignored) {
            changed(app);
        }
    }

    private static void changed(Context context) {
        context.sendBroadcast(new Intent(context.getPackageName() + ".LIBRARY_CHANGED")
                .setPackage(context.getPackageName()));
    }

    static void enqueue(Context context, File file) {
        Context app = context.getApplicationContext();
        QUEUE.execute(() -> {
            String name = file.getName();
            if (!TransferCodec.validName(name) || !file.isFile()
                    || !file.equals(new File(new File(app.getFilesDir(), "recordings"), name))) return;
            synchronized (LOCK) {
                SharedPreferences saved = prefs(app);
                if (!enabled(app) || TransferCodec.timeOf(name) < saved.getLong("since", Long.MAX_VALUE)
                        || saved.contains(name)) return;
                saved.edit().putString(name, "queued").apply();
            }
            changed(app);
            schedule(app);
        });
    }

    static void retry(Context context) {
        Context app = context.getApplicationContext();
        QUEUE.execute(() -> {
            if (!enabled(app)) return;
            SharedPreferences saved = prefs(app);
            String generation = saved.getString("generation", "");
            long since = saved.getLong("since", Long.MAX_VALUE);
            Path library = new File(app.getFilesDir(), "recordings").toPath();
            if (Files.isDirectory(library, LinkOption.NOFOLLOW_LINKS)) {
                try (DirectoryStream<Path> recordings = Files.newDirectoryStream(library, "*.m4a")) {
                    for (Path entry : recordings) {
                        String name = entry.getFileName().toString();
                        if (!TransferCodec.validName(name) || TransferCodec.timeOf(name) < since
                                || !Files.isRegularFile(entry, LinkOption.NOFOLLOW_LINKS)) continue;
                        synchronized (LOCK) {
                            if (!generation.equals(saved.getString("generation", ""))) return;
                            if (!saved.contains(name)) saved.edit().putString(name, "queued").apply();
                        }
                    }
                } catch (IOException unavailable) {
                    changed(app);
                }
            }
            if (enabled(app) && saved.getAll().containsValue("queued")) schedule(app);
        });
    }

    static String status(Context context, File file) {
        String state = prefs(context).getString(file.getName(), "");
        if ("done".equals(state)) return "NAS 已核验";
        if ("queued".equals(state)) return "NAS 待核验";
        return "保存在手机";
    }

    private static byte[] bytes(String text) {
        return text.getBytes(StandardCharsets.UTF_8);
    }

    private static String field(String boundary, String key, String value) {
        return "--" + boundary + "\r\nContent-Disposition: form-data; name=\"" + key
                + "\"\r\n\r\n" + value + "\r\n";
    }

    private static boolean send(URL destination, String token, File file, BooleanSupplier stopped) throws Exception {
        String name = file.getName();
        String recording = name.substring(name.indexOf('-') + 1, name.length() - 4);
        long size = file.length();
        String digest;
        try (InputStream stream = new FileInputStream(file)) {
            digest = TransferCodec.digest(stream, null, size, stopped);
        }
        String boundary = "Linson-" + UUID.randomUUID();
        byte[] start = bytes(field(boundary, "recording_id", recording)
                + field(boundary, "segment_id", "000") + field(boundary, "sha256", digest)
                + "--" + boundary + "\r\nContent-Disposition: form-data; name=\"file\"; filename=\"000.m4a\""
                + "\r\nContent-Type: audio/mp4\r\n\r\n");
        byte[] end = bytes("\r\n--" + boundary + "--\r\n");
        for (int attempt = 0; attempt < 2 && !stopped.getAsBoolean(); attempt++) {
            HttpsURLConnection request = (HttpsURLConnection) destination.openConnection();
            try {
                request.setConnectTimeout(10000);
                request.setReadTimeout(25000);
                request.setInstanceFollowRedirects(false);
                request.setUseCaches(false);
                request.setRequestMethod("POST");
                request.setDoOutput(true);
                request.setRequestProperty("Authorization", "Bearer " + token);
                request.setRequestProperty("Content-Type", "multipart/form-data; boundary=" + boundary);
                request.setRequestProperty("Accept", "application/json");
                request.setFixedLengthStreamingMode(start.length + size + end.length);
                try (InputStream input = new FileInputStream(file); OutputStream output = request.getOutputStream()) {
                    output.write(start);
                    if (!digest.equals(TransferCodec.digest(input, output, size, stopped))) return false;
                    output.write(end);
                }
                int code = request.getResponseCode();
                if (code != 200 && code != 201) return false;
                ByteArrayOutputStream body = new ByteArrayOutputStream();
                try (InputStream input = request.getInputStream()) {
                    byte[] buffer = new byte[2048];
                    int count;
                    while ((count = input.read(buffer)) != -1) {
                        if (body.size() + count > MAX_RESPONSE || stopped.getAsBoolean()) return false;
                        body.write(buffer, 0, count);
                    }
                }
                JSONObject response = new JSONObject(body.toString("UTF-8"));
                if (!recording.equals(response.opt("recording_id"))
                        || !"000".equals(response.opt("segment_id")) || !digest.equals(response.opt("sha256"))) {
                    return false;
                }
                if (code == 200) return true;
            } finally {
                request.disconnect();
            }
        }
        return false;
    }

    public static final class UploadJob extends JobService {
        private volatile JobParameters active;
        @Override public boolean onStartJob(JobParameters params) {
            active = params;
            UPLOAD.execute(() -> {
                SharedPreferences saved = prefs(this);
                String generation = saved.getString("generation", "");
                BooleanSupplier stopped = () -> active != params || generation.isEmpty()
                        || !generation.equals(saved.getString("generation", ""));
                try {
                    if (stopped.getAsBoolean()) return;
                    String address = address(this);
                    URL destination = endpoint(address);
                    String secret = token(saved, address);
                    int handled = 0;
                    for (String name : saved.getAll().keySet()) {
                        if (stopped.getAsBoolean() || handled >= 8) break;
                        if (!TransferCodec.validName(name) || !"queued".equals(saved.getString(name, ""))) continue;
                        File file = new File(new File(getFilesDir(), "recordings"), name);
                        if (!Files.isRegularFile(file.toPath(), LinkOption.NOFOLLOW_LINKS)) continue;
                        try {
                            if (!send(destination, secret, file, stopped)) break;
                        } catch (IOException unavailable) {
                            break;
                        }
                        synchronized (LOCK) {
                            if (stopped.getAsBoolean()) break;
                            saved.edit().putString(name, "done").apply();
                        }
                        handled++;
                        changed(this);
                    }
                } catch (Exception deferred) {
                    changed(this);
                } finally {
                    synchronized (LOCK) {
                        if (active == params) {
                            active = null;
                            jobFinished(params, enabled(this) && saved.getAll().containsValue("queued"));
                        }
                    }
                }
            });
            return true;
        }

        @Override public boolean onStopJob(JobParameters params) {
            if (active == params) active = null;
            return enabled(this);
        }
    }
}
