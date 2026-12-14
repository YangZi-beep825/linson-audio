package io.github.linson.audio;

import android.app.job.JobInfo;
import android.app.job.JobParameters;
import android.app.job.JobScheduler;
import android.app.job.JobService;
import android.app.job.JobWorkItem;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.net.Uri;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;

import com.google.android.gms.common.ConnectionResult;
import com.google.android.gms.common.GoogleApiAvailability;
import com.google.android.gms.tasks.Task;
import com.google.android.gms.tasks.Tasks;
import com.google.android.gms.wearable.Asset;
import com.google.android.gms.wearable.DataClient;
import com.google.android.gms.wearable.DataItem;
import com.google.android.gms.wearable.DataItemBuffer;
import com.google.android.gms.wearable.DataMap;
import com.google.android.gms.wearable.DataMapItem;
import com.google.android.gms.wearable.PutDataMapRequest;
import com.google.android.gms.wearable.Wearable;

import java.io.File;
import java.io.FileDescriptor;
import java.io.IOException;
import java.io.InputStream;
import java.io.InterruptedIOException;
import java.nio.channels.Channels;
import java.nio.channels.FileChannel;
import java.nio.file.FileAlreadyExistsException;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.function.Consumer;

public final class Transfer {
    private static final String AUDIO = "/linson/v1/audio/";
    private static final String ACK = "/linson/v1/ack/";
    private static final String INBOUND = BuildConfig.WATCH ? ACK : AUDIO;
    private static final String ALL = "*";
    private static final int JOB_ID = 0x4c530101;
    private static final String PENDING = "等待同步到手机";
    private static final String WAITING = "等待手机确认";
    private static final String CONFIRMED = "手机已接收";
    private static final String RETRY = "尚未确认，稍后重试";
    private static final Map<String, String> STATUS = new ConcurrentHashMap<>();
    private static final ExecutorService LOCAL = Executors.newSingleThreadExecutor();
    private static final ExecutorService SYNC = Executors.newSingleThreadExecutor();

    private Transfer() {}

    public static void enqueue(Context context, File file) {
        if (file == null || !TransferCodec.validName(file.getName())) return;
        Context app = context.getApplicationContext();
        LOCAL.execute(() -> {
            String name = file.getName();
            if (!file.equals(recording(app, name)) || !regular(file)) return;
            if (!BuildConfig.WATCH) {
                phoneRecording(app, file);
                return;
            }
            if (!TransferCodec.validSize(file.length())) {
                show(app, name, file.length() == 0 ? "空录音，未同步" : "超过 1 GiB，保存在手表");
                return;
            }
            String stamp = stamp(file);
            SharedPreferences journal = journal(app);
            synchronized (Transfer.class) {
                String prior = journal.getString(name, "");
                if (prior.startsWith("ok/" + stamp + "/")) {
                    show(app, name, CONFIRMED);
                    return;
                }
                if (!prior.equals("sent/" + stamp)
                        && !journal.edit().putString(name, "queue/" + stamp).commit()) {
                    show(app, name, "排队失败，保存在手表");
                    return;
                }
                show(app, name, prior.equals("sent/" + stamp) ? WAITING : PENDING);
            }
            schedule(app, name);
        });
    }

    public static void retry(Context context) {
        Context app = context.getApplicationContext();
        LOCAL.execute(() -> {
            if (!BuildConfig.WATCH) {
                try {
                    Backup.retry(app);
                } finally {
                    schedule(app, ALL);
                }
                return;
            }
            SharedPreferences journal = journal(app);
            boolean refresh = false;
            File library = new File(app.getFilesDir(), "recordings");
            if (Files.isDirectory(library.toPath(), LinkOption.NOFOLLOW_LINKS)) {
                try (java.nio.file.DirectoryStream<Path> entries = Files.newDirectoryStream(library.toPath(), "*.m4a")) {
                    for (Path entry : entries) {
                        String name = entry.getFileName().toString();
                        File audio = entry.toFile();
                        if (TransferCodec.validName(name) && regular(audio) && TransferCodec.validSize(audio.length())) {
                            synchronized (Transfer.class) {
                                if (!journal.contains(name)) {
                                    journal.edit().putString(name, "queue/" + stamp(audio)).apply();
                                }
                            }
                        }
                    }
                } catch (IOException unavailable) {
                    changed(app);
                }
            }
            for (String name : journal.getAll().keySet()) {
                if (!TransferCodec.validName(name)) continue;
                File file = recording(app, name);
                String stamp = stamp(file);
                synchronized (Transfer.class) {
                    String state = journal.getString(name, "");
                    String label;
                    if (state.startsWith("ok/" + stamp + "/")) label = CONFIRMED;
                    else if (state.equals("sent/" + stamp)) label = WAITING;
                    else if (state.equals("queue/" + stamp)) label = PENDING;
                    else label = "文件已变更，未同步";
                    refresh |= !label.equals(STATUS.put(name, label));
                }
            }
            if (refresh) changed(app);
            schedule(app, ALL);
        });
    }

    public static String status(Context context, File file) {
        if (!BuildConfig.WATCH) return Backup.status(context, file);
        return STATUS.getOrDefault(file.getName(), "保存在手表");
    }

    private static void phoneRecording(Context app, File file) {
        try {
            Backup.enqueue(app, file);
        } finally {
            changed(app);
        }
    }

    private static void changed(Context app) {
        app.sendBroadcast(new Intent(app.getPackageName() + ".LIBRARY_CHANGED")
                .setPackage(app.getPackageName()));
    }

    private static void show(Context app, String name, String value) {
        if (!value.equals(STATUS.put(name, value))) changed(app);
    }

    private static SharedPreferences journal(Context app) {
        return app.getSharedPreferences("linson_transfer_v1", Context.MODE_PRIVATE);
    }

    private static File recording(Context app, String name) {
        if (!TransferCodec.validName(name)) throw new IllegalArgumentException("Invalid name");
        return new File(new File(app.getFilesDir(), "recordings"), name);
    }

    private static boolean regular(File file) {
        return Files.isDirectory(file.getParentFile().toPath(), LinkOption.NOFOLLOW_LINKS)
                && Files.isRegularFile(file.toPath(), LinkOption.NOFOLLOW_LINKS);
    }

    private static String stamp(File file) {
        return file.length() + "/" + file.lastModified();
    }

    static boolean isIncoming(Uri uri) {
        String path = uri.getEncodedPath();
        String host = uri.getHost();
        return "wear".equals(uri.getScheme()) && host != null && !host.isEmpty()
                && !host.equals("*") && host.equals(uri.getEncodedAuthority())
                && uri.getEncodedQuery() == null && uri.getEncodedFragment() == null
                && path != null && path.startsWith(INBOUND)
                && TransferCodec.validName(path.substring(INBOUND.length()));
    }

    static void incoming(Context context) {
        schedule(context.getApplicationContext(), "");
    }

    private static void schedule(Context app, String request) {
        JobInfo job = new JobInfo.Builder(JOB_ID, new ComponentName(app, SyncJob.class))
                .setOverrideDeadline(0)
                .setBackoffCriteria(30_000L, JobInfo.BACKOFF_POLICY_EXPONENTIAL)
                .build();
        try {
            JobScheduler scheduler = app.getSystemService(JobScheduler.class);
            JobWorkItem item = new JobWorkItem(new Intent().putExtra("request", request));
            if (scheduler != null && scheduler.enqueue(job, item) == JobScheduler.RESULT_SUCCESS) return;
        } catch (RuntimeException unavailable) {
        }
        if (BuildConfig.WATCH && TransferCodec.validName(request)) show(app, request, RETRY);
    }

    public static final class SyncJob extends JobService {
        private Pass running;

        @Override public boolean onStartJob(JobParameters params) {
            Pass pass = new Pass(getApplicationContext());
            running = pass;
            SYNC.execute(() -> drain(params, pass));
            return true;
        }

        @Override public boolean onStopJob(JobParameters params) {
            if (running != null) running.stopped = true;
            return true;
        }

        private void drain(JobParameters params, Pass pass) {
            while (!pass.stopped) {
                List<JobWorkItem> batch = new ArrayList<>();
                Set<String> requests = new HashSet<>();
                try {
                    while (batch.size() < 64) {
                        JobWorkItem item = params.dequeueWork();
                        if (item == null) break;
                        batch.add(item);
                        requests.add(item.getIntent().getStringExtra("request"));
                    }
                    if (batch.isEmpty()) return;
                    boolean retry = pass.sync(requests);
                    if (pass.stopped) return;
                    if (retry && batch.get(0).getDeliveryCount() < 3) {
                        jobFinished(params, true);
                        return;
                    }
                    for (JobWorkItem item : batch) params.completeWork(item);
                } catch (IllegalStateException expired) {
                    if (!pass.stopped) jobFinished(params, true);
                    return;
                }
            }
        }
    }

    private static final class Pass {
        final Context app;
        SharedPreferences journal;
        volatile boolean stopped;
        DataClient client;
        String localNode;

        Pass(Context app) {
            this.app = app;
        }

        boolean sync(Set<String> requests) {
            boolean failed = false;
            try {
                journal = Transfer.journal(app);
                if (GoogleApiAvailability.getInstance().isGooglePlayServicesAvailable(app)
                        != ConnectionResult.SUCCESS) {
                    unconfirmed(requests, "Google Play 服务不可用，原音在手表");
                    return false;
                }
                client = Wearable.getDataClient(app);
                if (!BuildConfig.WATCH || requests.contains(ALL) || requests.contains("")) {
                    localNode = await(Wearable.getNodeClient(app).getLocalNode()).getId();
                    failed = receive();
                }
            } catch (IOException | RuntimeException unavailable) {
                failed = true;
            }
            if (!BuildConfig.WATCH || stopped) return failed;
            for (String name : pending(requests)) {
                if (stopped) break;
                try {
                    if (client == null) throw new IOException("Data Layer unavailable");
                    send(name);
                } catch (IOException | RuntimeException error) {
                    show(app, name, RETRY);
                    failed = true;
                }
            }
            return failed;
        }

        private List<String> pending(Set<String> requests) {
            List<String> result = new ArrayList<>();
            Set<String> names = requests.contains(ALL) ? journal.getAll().keySet() : requests;
            for (String name : names) {
                if (!TransferCodec.validName(name)) continue;
                String state = journal.getString(name, "");
                if (state.startsWith("queue/") || state.startsWith("sent/")) result.add(name);
            }
            return result;
        }

        private void unconfirmed(Set<String> requests, String status) {
            if (BuildConfig.WATCH) {
                for (String name : pending(requests)) show(app, name, status);
            }
        }

        private void send(String name) throws IOException {
            File file = recording(app, name);
            String stamp = stamp(file);
            String state = journal.getString(name, "");
            if (!regular(file) || !(state.equals("queue/" + stamp) || state.equals("sent/" + stamp))) {
                show(app, name, "文件已变更，未同步");
                return;
            }
            long size = file.length();
            TransferCodec meta = new TransferCodec(name, TransferCodec.timeOf(name), size,
                    hash(file, size));
            if (stopped || !stamp.equals(stamp(file))) throw new IOException("Recording changed");
            PutDataMapRequest out = envelope(AUDIO, meta);
            out.getDataMap().putString("attempt", UUID.randomUUID().toString());
            out.getDataMap().putAsset("audio", Asset.createFromUri(Uri.fromFile(file)));
            await(client.putDataItem(out.asPutDataRequest().setUrgent()));
            synchronized (Transfer.class) {
                journal.edit().putString(name, "sent/" + stamp).apply();
                show(app, name, WAITING);
            }
        }

        private static PutDataMapRequest envelope(String prefix, TransferCodec meta) {
            PutDataMapRequest request = PutDataMapRequest.create(prefix + meta.name);
            DataMap map = request.getDataMap();
            map.putString("name", meta.name);
            map.putLong("time", meta.timestamp);
            map.putLong("size", meta.size);
            map.putString("sha256", meta.sha256);
            return request;
        }

        private boolean receive() throws IOException {
            Uri prefix = Uri.parse("wear://*" + INBOUND);
            List<DataItem> snapshot = new ArrayList<>();
            DataItemBuffer items = await(client.getDataItems(prefix, DataClient.FILTER_PREFIX),
                    DataItemBuffer::release);
            try {
                for (DataItem item : items) {
                    if (isIncoming(item.getUri()) && !localNode.equals(item.getUri().getHost())) {
                        snapshot.add(item.freeze());
                    }
                }
            } finally {
                items.release();
            }
            boolean failed = false;
            for (DataItem item : snapshot) {
                if (stopped) break;
                Uri uri = item.getUri();
                try {
                    DataMap map = DataMapItem.fromDataItem(item).getDataMap();
                    TransferCodec meta = new TransferCodec(map.getString("name"), map.getLong("time"),
                            map.getLong("size"), map.getString("sha256"));
                    if (!(INBOUND + meta.name).equals(uri.getEncodedPath())) continue;
                    if (BuildConfig.WATCH) {
                        if (localNode.equals(map.getString("to"))) acknowledge(uri, meta);
                    } else {
                        Asset asset = map.getAsset("audio");
                        if (asset != null && asset.getDigest() != null) {
                            deliver(uri.getHost(), meta, asset, map.getString("attempt"));
                        }
                    }
                } catch (IllegalArgumentException | ClassCastException invalid) {
                } catch (IOException | RuntimeException unavailable) {
                    failed = true;
                }
            }
            return failed;
        }

        private String hash(File file, long size) throws IOException {
            try (InputStream input = Files.newInputStream(file.toPath(), LinkOption.NOFOLLOW_LINKS)) {
                return TransferCodec.digest(input, null, size, () -> stopped);
            }
        }

        private void acknowledge(Uri receipt, TransferCodec meta) throws IOException {
            File file = recording(app, meta.name);
            String state = journal.getString(meta.name, "");
            String stamp = stamp(file);
            String confirmed = "ok/" + stamp + "/" + meta.sha256;
            if (!regular(file) || file.length() != meta.size) return;
            if (!confirmed.equals(state)) {
                if (!(state.equals("queue/" + stamp) || state.equals("sent/" + stamp))) return;
                if (!meta.sha256.equals(hash(file, meta.size)) || !stamp.equals(stamp(file))) return;
                synchronized (Transfer.class) {
                    if (!journal.edit().putString(meta.name, confirmed).commit()) {
                        throw new IOException("Cannot persist receipt");
                    }
                }
            }
            show(app, meta.name, CONFIRMED);
            Uri sent = new Uri.Builder().scheme("wear").authority(localNode)
                    .path(AUDIO + meta.name).build();
            await(client.deleteDataItems(sent, DataClient.FILTER_LITERAL));
            await(client.deleteDataItems(receipt, DataClient.FILTER_LITERAL));
        }

        private void deliver(String sender, TransferCodec meta, Asset asset, String attempt)
                throws IOException {
            File target = recording(app, meta.name);
            Path directory = target.getParentFile().toPath();
            Files.createDirectories(directory);
            if (!Files.isDirectory(directory, LinkOption.NOFOLLOW_LINKS)) return;
            boolean created = false;
            if (!Files.exists(target.toPath(), LinkOption.NOFOLLOW_LINKS)) {
                Path part = new File(app.getFilesDir(), ".linson-wear-v1.part").toPath();
                Files.deleteIfExists(part);
                try {
                    stage(part, meta, asset);
                    if (stopped) throw new InterruptedIOException();
                    try {
                        Files.createLink(target.toPath(), part);
                        created = true;
                    } catch (FileAlreadyExistsException raced) {
                    }
                } finally {
                    Files.deleteIfExists(part);
                }
            }
            if (!created && (!regular(target) || target.length() != meta.size
                    || !meta.sha256.equals(hash(target, meta.size)))) return;
            syncDirectory(directory);
            if (created || !meta.sha256.equals(journal.getString(meta.name, ""))) {
                phoneRecording(app, target);
                if (!journal.edit().putString(meta.name, meta.sha256).commit()) {
                    throw new IOException("Cannot record delivery");
                }
            }
            PutDataMapRequest out = envelope(ACK, meta);
            out.getDataMap().putString("to", sender);
            if (attempt != null && attempt.length() <= 36) {
                out.getDataMap().putString("attempt", attempt);
            }
            await(client.putDataItem(out.asPutDataRequest().setUrgent()));
        }

        private void stage(Path part, TransferCodec meta, Asset asset) throws IOException {
            DataClient.GetFdForAssetResponse response = await(client.getFdForAsset(asset),
                    DataClient.GetFdForAssetResponse::release);
            try (InputStream input = response.getInputStream();
                 FileChannel output = FileChannel.open(part, StandardOpenOption.CREATE_NEW,
                         StandardOpenOption.WRITE)) {
                if (input == null) throw new IOException("Asset unavailable");
                String digest = TransferCodec.digest(input, Channels.newOutputStream(output),
                        meta.size, () -> stopped);
                if (!meta.sha256.equals(digest)) throw new IOException("Digest mismatch");
                part.toFile().setLastModified(meta.timestamp);
                output.force(true);
            } finally {
                response.release();
            }
        }

        private static void syncDirectory(Path directory) throws IOException {
            if (!Files.isDirectory(directory, LinkOption.NOFOLLOW_LINKS)) throw new IOException();
            try {
                FileDescriptor fd = Os.open(directory.toString(),
                        OsConstants.O_RDONLY | OsConstants.O_NOFOLLOW, 0);
                try {
                    Os.fsync(fd);
                } finally {
                    Os.close(fd);
                }
            } catch (ErrnoException error) {
                throw new IOException(error);
            }
        }
    }

    private static <Result> Result await(Task<Result> task) throws IOException {
        return await(task, ignored -> {});
    }

    private static <Result> Result await(Task<Result> task, Consumer<Result> releaseLate) throws IOException {
        try {
            return Tasks.await(task, 30, TimeUnit.SECONDS);
        } catch (InterruptedException | TimeoutException error) {
            task.addOnSuccessListener(Runnable::run, releaseLate::accept);
            if (error instanceof InterruptedException) Thread.currentThread().interrupt();
            throw new IOException(error);
        } catch (ExecutionException error) {
            throw new IOException(error.getCause());
        }
    }
}
