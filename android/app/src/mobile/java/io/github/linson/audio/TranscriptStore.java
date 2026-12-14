package io.github.linson.audio;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.InterruptedIOException;
import java.io.OutputStream;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.StandardCopyOption;
import java.util.regex.Pattern;

final class TranscriptStore {
    static final int MAX_TEXT_BYTES = 128 * 1024;
    private static final Pattern NAME = Pattern.compile(
            "[0-9]{13}-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\.m4a");

    static final class Recording {
        final File file;
        final long bytes;
        final File transcript;
        final boolean hasText;

        Recording(File directory, File privateDirectory, String name) throws IOException {
            if (!NAME.matcher(name).matches()) throw new IOException();
            file = new File(directory, name);
            bytes = file.length();
            if (bytes <= 0 || !Files.isRegularFile(file.toPath(), LinkOption.NOFOLLOW_LINKS)) {
                throw new IOException();
            }
            transcript = new File(new File(privateDirectory, "transcripts"), name + ".txt");
            hasText = Files.isRegularFile(transcript.toPath(), LinkOption.NOFOLLOW_LINKS);
        }

        String readText() throws IOException {
            if (!hasText) return "";
            try (InputStream input = new FileInputStream(transcript)) {
                return readUtf8(input, MAX_TEXT_BYTES);
            }
        }

        void saveText(String text) throws IOException {
            byte[] encoded = text.getBytes(StandardCharsets.UTF_8);
            if (encoded.length > MAX_TEXT_BYTES || text.trim().isEmpty()) throw new IOException();
            File directory = transcript.getParentFile();
            if (directory == null || (!directory.isDirectory() && !directory.mkdirs()
                    && !directory.isDirectory())) throw new IOException();
            File temporary = File.createTempFile("result-", ".part", directory);
            try {
                try (FileOutputStream output = new FileOutputStream(temporary)) {
                    output.write(encoded);
                    output.getFD().sync();
                }
                Files.move(temporary.toPath(), transcript.toPath(),
                        StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
            } finally {
                Files.deleteIfExists(temporary.toPath());
            }
        }

        FileInputStream openAudio() throws IOException {
            if (!Files.isRegularFile(file.toPath(), LinkOption.NOFOLLOW_LINKS)
                    || file.length() != bytes) throw new IOException();
            return new FileInputStream(file);
        }
    }

    static void copyAudio(InputStream input, OutputStream output, long bytes) throws IOException {
        byte[] buffer = new byte[32 * 1024];
        long remaining = bytes;
        while (remaining > 0) {
            checkActive();
            int count = input.read(buffer, 0, (int) Math.min(buffer.length, remaining));
            if (count <= 0) throw new IOException();
            output.write(buffer, 0, count);
            remaining -= count;
        }
        if (input.read() != -1) throw new IOException();
    }

    static void checkActive() throws InterruptedIOException {
        if (Thread.currentThread().isInterrupted()) throw new InterruptedIOException();
    }

    static String readUtf8(InputStream input, int limit) throws IOException {
        byte[] buffer = new byte[limit + 1];
        int length = 0;
        while (length <= limit) {
            checkActive();
            int count = input.read(buffer, length, buffer.length - length);
            if (count < 0) {
                return StandardCharsets.UTF_8.newDecoder()
                        .decode(ByteBuffer.wrap(buffer, 0, length)).toString();
            }
            if (count == 0) throw new IOException();
            length += count;
        }
        throw new IOException();
    }

    private TranscriptStore() {}
}
