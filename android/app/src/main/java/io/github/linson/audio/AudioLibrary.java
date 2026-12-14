package io.github.linson.audio;

import android.content.Context;
import android.media.MediaExtractor;
import android.media.MediaFormat;

import java.io.File;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.channels.FileChannel;
import java.nio.file.DirectoryStream;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.nio.file.StandardOpenOption;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.List;
import java.util.PriorityQueue;
import java.util.UUID;
import java.util.regex.Pattern;

final class AudioLibrary {
    private static final Pattern RECORDING = Pattern.compile(
            "[0-9]{13}-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\.m4a");
    private static final int PAGE_SIZE = 12;
    static final long RESERVE = 16L * 1024 * 1024;

    private AudioLibrary() {}

    static File directory(Context context) throws IOException {
        File dir = new File(context.getFilesDir(), "recordings");
        if (!dir.isDirectory() && !dir.mkdirs() && !dir.isDirectory()) {
            throw new IOException("Recording directory unavailable");
        }
        return dir;
    }

    static synchronized File seal(File part, long startedAt) throws IOException {
        try (FileChannel channel = FileChannel.open(part.toPath(), StandardOpenOption.WRITE)) {
            channel.force(true);
        }
        verifyTrack(part);
        Path target = part.toPath().resolveSibling(startedAt + "-" + UUID.randomUUID() + ".m4a");
        if (!Files.notExists(target, LinkOption.NOFOLLOW_LINKS)) {
            throw new IOException("Destination already in use");
        }
        return Files.move(part.toPath(), target, StandardCopyOption.ATOMIC_MOVE).toFile();
    }

    private static void verifyTrack(File part) throws IOException {
        MediaExtractor extractor = new MediaExtractor();
        try {
            extractor.setDataSource(part.getAbsolutePath());
            if (extractor.getTrackCount() != 1) throw new IOException("Missing audio track");
            MediaFormat format = extractor.getTrackFormat(0);
            if (!MediaFormat.MIMETYPE_AUDIO_AAC.equals(format.getString(MediaFormat.KEY_MIME))
                    || format.getInteger(MediaFormat.KEY_CHANNEL_COUNT) != 1
                    || !format.containsKey(MediaFormat.KEY_DURATION)
                    || format.getLong(MediaFormat.KEY_DURATION) <= 0) {
                throw new IOException("Invalid AAC track");
            }
            extractor.selectTrack(0);
            ByteBuffer frame = ByteBuffer.allocate(8192);
            if (extractor.readSampleData(frame, 0) <= 0) throw new IOException("Missing first frame");
            long duration = format.getLong(MediaFormat.KEY_DURATION);
            long tail = Math.max(0, duration - 100_000);
            if (tail > 0) extractor.seekTo(tail, MediaExtractor.SEEK_TO_PREVIOUS_SYNC);
            long last;
            int count = 0;
            do {
                frame.clear();
                last = extractor.getSampleTime();
                if (last < 0 || ++count > 16 || extractor.readSampleData(frame, 0) <= 0) {
                    throw new IOException("Invalid final frames");
                }
            } while (extractor.advance());
            if (last + 100_000 < duration) throw new IOException("Truncated audio");
        } finally {
            extractor.release();
        }
    }

    static final class Entry {
        final File file;
        final String status;

        Entry(Context context, File file) {
            this.file = file;
            String text;
            try {
                text = Transfer.status(context, file);
            } catch (RuntimeException unavailable) {
                text = "同步状态未知";
            }
            status = text == null ? "" : text;
        }
    }

    static final class Page {
        final List<Entry> entries = new ArrayList<>(PAGE_SIZE);
        boolean hasNewer;
        boolean hasOlder;
    }

    static Page read(Context context, String cursor, boolean newer) throws IOException {
        File dir = directory(context);
        Comparator<String> order = newer ? Comparator.reverseOrder() : Comparator.naturalOrder();
        PriorityQueue<String> selected = new PriorityQueue<>(PAGE_SIZE + 1, order);
        Page page = new Page();
        try (DirectoryStream<Path> paths = Files.newDirectoryStream(dir.toPath(), "*.m4a")) {
            for (Path path : paths) {
                if (Thread.currentThread().isInterrupted()) throw new IOException("Cancelled");
                String name = path.getFileName().toString();
                if (!RECORDING.matcher(name).matches()
                        || !Files.isRegularFile(path, LinkOption.NOFOLLOW_LINKS)) continue;
                if (cursor != null && (newer ? name.compareTo(cursor) <= 0 : name.compareTo(cursor) >= 0)) {
                    if (newer) page.hasOlder = true;
                    else page.hasNewer = true;
                    continue;
                }
                selected.add(name);
                if (selected.size() > PAGE_SIZE) {
                    selected.remove();
                    if (newer) page.hasNewer = true;
                    else page.hasOlder = true;
                }
            }
        }
        List<String> names = new ArrayList<>(selected);
        Collections.sort(names, Comparator.reverseOrder());
        for (String name : names) page.entries.add(new Entry(context, new File(dir, name)));
        return page;
    }
}
