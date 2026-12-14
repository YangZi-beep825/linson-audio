package io.github.linson.audio;

import android.util.JsonReader;
import android.util.JsonToken;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.StringReader;
import java.net.URI;
import java.net.URISyntaxException;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.UUID;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

import javax.net.ssl.HttpsURLConnection;

import io.github.linson.audio.TranscriptStore.Recording;

final class TranscriptionClient {
    static final int MAX_AUDIO_BYTES = 24_000_000;
    static final int MAX_KEY_LENGTH = 2048;
    static final int MAX_ADDRESS_LENGTH = 2048;
    static final int MAX_MODEL_LENGTH = 128;
    private static final int MAX_RESPONSE_BYTES = 256 * 1024;

    static final class Refused extends IOException {
        Refused(String reason) {
            super(reason);
        }
    }

    static URI endpoint(String address) {
        if (address.length() > MAX_ADDRESS_LENGTH) return null;
        try {
            URI parsed = new URI(address).parseServerAuthority();
            String path = parsed.getRawPath();
            if (!"https".equalsIgnoreCase(parsed.getScheme()) || parsed.getHost() == null
                    || parsed.getRawUserInfo() != null || parsed.getRawQuery() != null
                    || parsed.getRawFragment() != null || parsed.getRawAuthority().endsWith(":")
                    || parsed.getPort() == 0 || parsed.getPort() > 65535
                    || !path.endsWith("/audio/transcriptions")
                    || !path.matches("/[a-zA-Z0-9._~/+-]+") || path.contains("//")
                    || path.contains("/./") || path.contains("/../")) return null;
            return parsed;
        } catch (URISyntaxException invalid) {
            return null;
        }
    }

    static boolean validModel(String model) {
        return !model.isEmpty() && model.length() <= MAX_MODEL_LENGTH
                && model.matches("[\\p{L}\\p{N}._:+/@~-]+");
    }

    static boolean validKey(CharSequence key) {
        if (key.length() < 1 || key.length() > MAX_KEY_LENGTH) return false;
        for (int index = 0; index < key.length(); index++) {
            char value = key.charAt(index);
            if (value < 33 || value > 126) return false;
        }
        return true;
    }

    static String submit(Recording recording, URI address, String model, char[] key)
            throws IOException {
        try {
            if (recording.bytes > MAX_AUDIO_BYTES || !validModel(model)
                    || !address.equals(endpoint(address.toString()))
                    || !validKey(java.nio.CharBuffer.wrap(key))) throw new IOException();
            TranscriptStore.checkActive();
            try (InputStream audio = recording.openAudio()) {
                HttpsURLConnection connection = (HttpsURLConnection) address.toURL().openConnection();
                ScheduledExecutorService watchdog = Executors.newSingleThreadScheduledExecutor();
                AtomicBoolean expired = new AtomicBoolean();
                Thread owner = Thread.currentThread();
                long started = System.nanoTime();
                try {
                    watchdog.scheduleWithFixedDelay(() -> {
                        if ((owner.isInterrupted()
                                || System.nanoTime() - started >= TimeUnit.MINUTES.toNanos(3))
                                && expired.compareAndSet(false, true)) {
                            connection.disconnect();
                        }
                    }, 1, 1, TimeUnit.SECONDS);
                    String result = send(connection, audio, recording.bytes, model, key);
                    TranscriptStore.checkActive();
                    if (expired.get() || result.contains(String.valueOf(key))) throw new IOException();
                    return result;
                } finally {
                    watchdog.shutdownNow();
                    connection.disconnect();
                }
            }
        } finally {
            Arrays.fill(key, '\0');
        }
    }

    private static String send(HttpsURLConnection connection, InputStream audio,
                               long audioBytes, String model, char[] key) throws IOException {
        String boundary = "Linson" + UUID.randomUUID();
        byte[] prefix = ("--" + boundary + "\r\n"
                + "Content-Disposition: form-data; name=\"model\"\r\n\r\n" + model + "\r\n"
                + "--" + boundary + "\r\n"
                + "Content-Disposition: form-data; name=\"file\"; filename=\"recording.m4a\"\r\n"
                + "Content-Type: audio/mp4\r\n\r\n").getBytes(StandardCharsets.UTF_8);
        byte[] suffix = ("\r\n--" + boundary + "--\r\n").getBytes(StandardCharsets.US_ASCII);
        if (audioBytes < 1 || audioBytes > MAX_AUDIO_BYTES) throw new IOException();
        long length = prefix.length + audioBytes + suffix.length;
        if (length > MAX_AUDIO_BYTES + 4096L) throw new IOException();
        connection.setInstanceFollowRedirects(false);
        connection.setAllowUserInteraction(false);
        connection.setUseCaches(false);
        connection.setConnectTimeout(15_000);
        connection.setReadTimeout(90_000);
        connection.setRequestMethod("POST");
        connection.setDoOutput(true);
        connection.setFixedLengthStreamingMode(length);
        connection.setRequestProperty("Content-Type", "multipart/form-data; boundary=" + boundary);
        connection.setRequestProperty("Accept", "application/json");
        connection.setRequestProperty("Accept-Encoding", "identity");
        connection.setRequestProperty("Authorization", "Bearer " + String.valueOf(key));
        TranscriptStore.checkActive();
        try (OutputStream body = connection.getOutputStream()) {
            body.write(prefix);
            TranscriptStore.copyAudio(audio, body, audioBytes);
            body.write(suffix);
        }
        int code = connection.getResponseCode();
        if (code >= 300 && code < 400) throw new Refused("服务要求跳转，已拒绝。请填写最终地址。");
        if (code == 401 || code == 403) throw new Refused("服务拒绝访问，请检查临时密钥和模型权限。");
        if (code == 413) throw new Refused("录音超过服务限制，可先导出原音。");
        if (code == 429) throw new Refused("请求过多或额度不足，请稍后手动重试。");
        if (code < 200 || code >= 300) throw new Refused("转写失败，服务状态码为 " + code + "。");
        if (connection.getContentLengthLong() > MAX_RESPONSE_BYTES) {
            throw new Refused("服务返回的数据过大，未保存。");
        }
        try (InputStream response = connection.getInputStream()) {
            return parseText(TranscriptStore.readUtf8(response, MAX_RESPONSE_BYTES));
        } catch (IOException | IllegalStateException invalid) {
            throw new Refused("未收到有效的转写文本，或返回内容过大。");
        }
    }

    private static String parseText(String response) throws IOException {
        try (JsonReader reader = new JsonReader(new StringReader(response))) {
            reader.setLenient(false);
            reader.beginObject();
            String result = null;
            while (reader.hasNext()) {
                if ("text".equals(reader.nextName())) {
                    if (result != null || reader.peek() != JsonToken.STRING) throw new IOException();
                    result = reader.nextString().trim();
                } else {
                    reader.skipValue();
                }
            }
            reader.endObject();
            if (reader.peek() != JsonToken.END_DOCUMENT || result == null || result.isEmpty()
                    || result.getBytes(StandardCharsets.UTF_8).length > TranscriptStore.MAX_TEXT_BYTES
                    || !StandardCharsets.UTF_8.newEncoder().canEncode(result)) throw new IOException();
            return result;
        }
    }

    private TranscriptionClient() {}
}
