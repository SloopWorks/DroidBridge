package com.sloopworks.droidally.imageclipboardfixture;

import android.app.Activity;
import android.content.ClipData;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.net.Uri;
import android.os.Bundle;
import android.text.Editable;
import android.text.TextWatcher;
import android.util.Log;
import android.view.ContentInfo;
import android.widget.EditText;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Locale;

/** Uses the default Android paste dispatcher and reads content as an unrelated receiving app. */
public final class MainActivity extends Activity {
    private static final String TAG = "DroidAllyImageClipQA";
    private int imageCount;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        int padding = Math.round(20 * getResources().getDisplayMetrics().density);
        root.setPadding(padding, padding, padding, padding);

        TextView title = new TextView(this);
        title.setText("Image Clipboard Fixture");
        title.setTextSize(22);
        root.addView(title);

        EditText editor = new EditText(this);
        editor.setSingleLine(true);
        editor.setHint("Paste into this editor");
        root.addView(editor);
        editor.addOnLayoutChangeListener((view, left, top, right, bottom, oldLeft, oldTop, oldRight, oldBottom) -> {
            int[] location = new int[2];
            editor.getLocationOnScreen(location);
            Log.i(TAG, "editor_display=" + getDisplay().getDisplayId()
                + " center=" + (location[0] + editor.getWidth() / 2) + "," + (location[1] + editor.getHeight() / 2));
        });

        ImageView attachment = new ImageView(this);
        attachment.setAdjustViewBounds(true);
        root.addView(attachment);

        TextView status = new TextView(this);
        status.setText("Awaiting an image attachment");
        root.addView(status);

        editor.setOnReceiveContentListener(new String[] {"image/*"}, (view, payload) -> {
            ClipData clip = payload.getClip();
            if (payload.getSource() != ContentInfo.SOURCE_CLIPBOARD || clip.getItemCount() != 1) {
                Log.w(TAG, "rejected: invalid clipboard source or item count");
                return payload;
            }
            Uri image = clip.getItemAt(0).getUri();
            if (image == null || !"content".equals(image.getScheme())) return payload;
            try (InputStream stream = getContentResolver().openInputStream(image)) {
                Bitmap bitmap = BitmapFactory.decodeStream(stream);
                if (bitmap == null) throw new IllegalArgumentException("Unreadable image");
                attachment.setImageBitmap(bitmap);
                imageCount += 1;
                status.setText("Image attached (" + bitmap.getWidth() + " × " + bitmap.getHeight() + ")");
                Log.i(TAG, "image_display=" + getDisplay().getDisplayId() + " count=" + imageCount
                    + " size=" + bitmap.getWidth() + "x" + bitmap.getHeight()
                    + " argb_sha256=" + digestBitmap(bitmap));
                return null;
            } catch (Exception error) {
                Log.e(TAG, "rejected: " + error.getClass().getSimpleName());
                return payload;
            }
        });
        editor.addTextChangedListener(new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) {}
            @Override public void afterTextChanged(Editable value) {
                if (!"Clipboard text 0 ✦".contentEquals(value) && !"Clipboard text 1 ✦".contentEquals(value)) return;
                byte[] utf8 = value.toString().getBytes(StandardCharsets.UTF_8);
                MessageDigest digest = newDigest();
                Log.i(TAG, "text_display=" + getDisplay().getDisplayId() + " bytes=" + utf8.length
                    + " utf8_sha256=" + hex(digest.digest(utf8)));
            }
        });
        setContentView(root);
        editor.requestFocus();
    }

    private static String digestBitmap(Bitmap image) {
        MessageDigest digest = newDigest();
        int[] row = new int[image.getWidth()];
        for (int y = 0; y < image.getHeight(); y++) {
            image.getPixels(row, 0, row.length, 0, y, row.length, 1);
            for (int pixel : row) {
                digest.update((byte) (pixel >>> 24));
                digest.update((byte) (pixel >>> 16));
                digest.update((byte) (pixel >>> 8));
                digest.update((byte) pixel);
            }
        }
        return hex(digest.digest());
    }

    private static MessageDigest newDigest() {
        try { return MessageDigest.getInstance("SHA-256"); }
        catch (NoSuchAlgorithmException error) { throw new IllegalStateException(error); }
    }

    private static String hex(byte[] bytes) {
        StringBuilder result = new StringBuilder();
        for (byte value : bytes) result.append(String.format(Locale.ROOT, "%02x", value & 0xFF));
        return result.toString();
    }
}
