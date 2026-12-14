package io.github.linson.audio;

import java.io.IOException;
import java.io.InputStream;
import java.io.InterruptedIOException;
import java.io.OutputStream;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.function.BooleanSupplier;
import java.util.regex.Pattern;

final class TransferCodec {
    static final long MAX_BYTES = 1L << 30;
    private static final Pattern NAME = Pattern.compile(
            "[1-9][0-9]{0,12}-[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\\.m4a");
    private static final Pattern HASH = Pattern.compile("[0-9a-f]{64}");
    private static final char[] HEX = "0123456789abcdef".toCharArray();

    final String name;
    final long timestamp;
    final long size;
    final String sha256;

    TransferCodec(String name, long timestamp, long size, String sha256) {
        if (!validName(name) || timestamp != timeOf(name) || !validSize(size)
                || sha256 == null || !HASH.matcher(sha256).matches()) {
            throw new IllegalArgumentException("Invalid recording metadata");
        }
        this.name = name;
        this.timestamp = timestamp;
        this.size = size;
        this.sha256 = sha256;
    }

    static boolean validName(String name) {
        return name != null && NAME.matcher(name).matches();
    }

    static boolean validSize(long size) {
        return size > 0 && size <= MAX_BYTES;
    }

    static long timeOf(String name) {
        return Long.parseLong(name.substring(0, name.indexOf('-')));
    }

    static String digest(InputStream input, OutputStream copy, long size, BooleanSupplier stopped)
            throws IOException {
        if (!validSize(size)) throw new IOException("Invalid recording length");
        MessageDigest hash;
        try {
            hash = MessageDigest.getInstance("SHA-256");
        } catch (NoSuchAlgorithmException impossible) {
            throw new AssertionError(impossible);
        }
        byte[] buffer = new byte[64 * 1024];
        long left = size;
        while (true) {
            if (stopped.getAsBoolean()) throw new InterruptedIOException("Transfer stopped");
            int count = input.read(buffer, 0, (int) Math.min(left + 1, buffer.length));
            if (count == -1 && left == 0) break;
            if (count <= 0 || count > left) throw new IOException("Recording length mismatch");
            hash.update(buffer, 0, count);
            if (copy != null) copy.write(buffer, 0, count);
            left -= count;
        }
        StringBuilder result = new StringBuilder(64);
        for (byte octet : hash.digest()) result.append(HEX[(octet & 255) >>> 4]).append(HEX[octet & 15]);
        return result.toString();
    }
}
