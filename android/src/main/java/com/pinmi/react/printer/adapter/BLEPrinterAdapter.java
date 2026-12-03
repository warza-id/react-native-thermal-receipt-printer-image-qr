package com.pinmi.react.printer.adapter;

import static com.pinmi.react.printer.adapter.UtilsImage.getPixelsSlow;
import static com.pinmi.react.printer.adapter.UtilsImage.recollectSlice;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothSocket;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.util.Base64;
import android.util.Log;
import android.widget.Toast;

import com.facebook.react.bridge.Callback;
import com.facebook.react.bridge.ReactApplicationContext;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Created by xiesubin on 2017/9/21.
 * Hardened by Warza: ensures retry socket connects, checks isConnected(),
 * guards against NPE in background threads, and closes broken sockets cleanly.
 */
public class BLEPrinterAdapter implements PrinterAdapter {

    private static BLEPrinterAdapter mInstance;

    private final String LOG_TAG = "RNBLEPrinter";

    private BluetoothDevice mBluetoothDevice;
    private BluetoothSocket mBluetoothSocket;

    private ReactApplicationContext mContext;

    private final static char ESC_CHAR = 0x1B;
    private static final byte[] SELECT_BIT_IMAGE_MODE = { 0x1B, 0x2A, 33 };
    private final static byte[] SET_LINE_SPACE_24 = new byte[] { ESC_CHAR, 0x33, 24 };
    private final static byte[] SET_LINE_SPACE_32 = new byte[] { ESC_CHAR, 0x33, 32 };
    private final static byte[] LINE_FEED = new byte[] { 0x0A };
    private static final byte[] CENTER_ALIGN = { 0x1B, 0x61, 0x31 };

    private BLEPrinterAdapter() {}

    public static BLEPrinterAdapter getInstance() {
        if (mInstance == null) {
            mInstance = new BLEPrinterAdapter();
        }
        return mInstance;
    }

    @Override
    public void init(ReactApplicationContext reactContext, Callback successCallback, Callback errorCallback) {
        this.mContext = reactContext;
        BluetoothAdapter bluetoothAdapter = getBTAdapter();
        if (bluetoothAdapter == null) {
            errorCallback.invoke("No bluetooth adapter available");
            return;
        }
        if (!bluetoothAdapter.isEnabled()) {
            errorCallback.invoke("BLUETOOTH_POWERED_OFF");
            return;
        }
        successCallback.invoke();
    }

    private static BluetoothAdapter getBTAdapter() {
        return BluetoothAdapter.getDefaultAdapter();
    }

    private boolean isSocketConnected() {
        return this.mBluetoothSocket != null && this.mBluetoothSocket.isConnected();
    }

    private static void safeInvokeOnce(Callback callback, AtomicBoolean invoked, Object... args) {
        if (callback != null && invoked.compareAndSet(false, true)) {
            callback.invoke(args);
        }
    }

    @Override
    public List<PrinterDevice> getDeviceList(Callback errorCallback) {
        BluetoothAdapter bluetoothAdapter = getBTAdapter();
        List<PrinterDevice> printerDevices = new ArrayList<>();
        if (bluetoothAdapter == null) {
            errorCallback.invoke("No bluetooth adapter available");
            return printerDevices;
        }
        if (!bluetoothAdapter.isEnabled()) {
            errorCallback.invoke("BLUETOOTH_POWERED_OFF");
            return printerDevices;
        }
        try {
            Set<BluetoothDevice> pairedDevices = bluetoothAdapter.getBondedDevices();
            if (pairedDevices != null) {
                for (BluetoothDevice device : pairedDevices) {
                    printerDevices.add(new BLEPrinterDevice(device));
                }
            }
        } catch (SecurityException se) {
            Log.e(LOG_TAG, "Missing Bluetooth permission when listing devices", se);
            errorCallback.invoke("BLUETOOTH_UNAUTHORIZED");
        } catch (Exception e) {
            Log.e(LOG_TAG, "Failed to list paired Bluetooth devices", e);
            errorCallback.invoke(e.getMessage() != null ? e.getMessage() : "Failed to list Bluetooth devices");
        }
        return printerDevices;
    }

    @Override
    public void selectDevice(PrinterDeviceId printerDeviceId, Callback successCallback, Callback errorCallback) {
        BluetoothAdapter bluetoothAdapter = getBTAdapter();
        if (bluetoothAdapter == null) {
            errorCallback.invoke("No bluetooth adapter available");
            return;
        }
        if (!bluetoothAdapter.isEnabled()) {
            errorCallback.invoke("BLUETOOTH_POWERED_OFF");
            return;
        }
        BLEPrinterDeviceId blePrinterDeviceId = (BLEPrinterDeviceId) printerDeviceId;
        if (this.mBluetoothDevice != null) {
            if (this.mBluetoothDevice.getAddress().equals(blePrinterDeviceId.getInnerMacAddress()) && isSocketConnected()) {
                Log.v(LOG_TAG, "do not need to reconnect");
                successCallback.invoke(new BLEPrinterDevice(this.mBluetoothDevice).toRNWritableMap());
                return;
            } else {
                closeConnectionIfExists();
            }
        }

        Set<BluetoothDevice> pairedDevices;
        try {
            pairedDevices = bluetoothAdapter.getBondedDevices();
        } catch (SecurityException se) {
            Log.e(LOG_TAG, "Missing Bluetooth permission when connecting device", se);
            errorCallback.invoke("BLUETOOTH_UNAUTHORIZED");
            return;
        } catch (Exception e) {
            Log.e(LOG_TAG, "Failed to read bonded devices", e);
            errorCallback.invoke(e.getMessage() != null ? e.getMessage() : "Failed to access Bluetooth devices");
            return;
        }

        if (pairedDevices != null) {
            for (BluetoothDevice device : pairedDevices) {
                if (device.getAddress().equals(blePrinterDeviceId.getInnerMacAddress())) {
                    try {
                        connectBluetoothDevice(device, false);
                        successCallback.invoke(new BLEPrinterDevice(this.mBluetoothDevice).toRNWritableMap());
                        return;
                    } catch (IOException e) {
                        closeConnectionIfExists();
                        try {
                            connectBluetoothDevice(device, true);
                            successCallback.invoke(new BLEPrinterDevice(this.mBluetoothDevice).toRNWritableMap());
                            return;
                        } catch (IOException er) {
                            closeConnectionIfExists();
                            Log.e(LOG_TAG, "Failed to connect Bluetooth printer after retry", er);
                            errorCallback.invoke(er.getMessage() != null ? er.getMessage() : "PRINTER_NOT_CONNECTED");
                            return;
                        }
                    }
                }
            }
        }

        String errorText = "Can not find the specified printing device, please perform Bluetooth pairing in the system settings first.";
        if (this.mContext != null) {
            Toast.makeText(this.mContext, errorText, Toast.LENGTH_LONG).show();
        }
        errorCallback.invoke(errorText);
    }

    private void connectBluetoothDevice(BluetoothDevice device, Boolean retry) throws IOException {
        UUID uuid = UUID.fromString("00001101-0000-1000-8000-00805f9b34fb");
        BluetoothSocket socket = null;

        try {
            if (retry) {
                socket = (BluetoothSocket) device.getClass()
                        .getMethod("createRfcommSocket", new Class[] { int.class })
                        .invoke(device, 1);
            } else {
                socket = device.createInsecureRfcommSocketToServiceRecord(uuid);
            }

            if (socket == null) {
                throw new IOException("Failed to create Bluetooth RFCOMM socket");
            }

            socket.connect();
            this.mBluetoothSocket = socket;
            this.mBluetoothDevice = device;
        } catch (IOException ioe) {
            if (socket != null) {
                try {
                    socket.close();
                } catch (IOException ignored) {}
            }
            this.mBluetoothSocket = null;
            this.mBluetoothDevice = null;
            throw ioe;
        } catch (Exception e) {
            if (socket != null) {
                try {
                    socket.close();
                } catch (IOException ignored) {}
            }
            this.mBluetoothSocket = null;
            this.mBluetoothDevice = null;
            throw new IOException("Failed to connect Bluetooth socket: " + e.getMessage(), e);
        }
    }

    @Override
    public synchronized void closeConnectionIfExists() {
        try {
            if (this.mBluetoothSocket != null) {
                this.mBluetoothSocket.close();
                this.mBluetoothSocket = null;
            }
        } catch (Exception e) {
            Log.w(LOG_TAG, "Error closing Bluetooth socket", e);
            this.mBluetoothSocket = null;
        }

        if (this.mBluetoothDevice != null) {
            this.mBluetoothDevice = null;
        }
    }

    @Override
    public void printRawData(String rawBase64Data, Callback errorCallback) {
        final AtomicBoolean errorInvoked = new AtomicBoolean(false);
        if (!isSocketConnected()) {
            closeConnectionIfExists();
            safeInvokeOnce(errorCallback, errorInvoked, "PRINTER_NOT_CONNECTED");
            return;
        }
        final String rawData = rawBase64Data;
        final BluetoothSocket socket = this.mBluetoothSocket;
        Log.v(LOG_TAG, "start to print raw data");
        new Thread(new Runnable() {
            @Override
            public void run() {
                try {
                    if (socket == null || !socket.isConnected()) {
                        closeConnectionIfExists();
                        safeInvokeOnce(errorCallback, errorInvoked, "PRINTER_NOT_CONNECTED");
                        return;
                    }
                    byte[] bytes = Base64.decode(rawData, Base64.DEFAULT);
                    OutputStream printerOutputStream = socket.getOutputStream();
                    if (printerOutputStream == null) {
                        closeConnectionIfExists();
                        safeInvokeOnce(errorCallback, errorInvoked, "PRINTER_NOT_CONNECTED");
                        return;
                    }
                    printerOutputStream.write(bytes, 0, bytes.length);
                    printerOutputStream.flush();
                } catch (Exception e) {
                    Log.e(LOG_TAG, "failed to print raw data", e);
                    closeConnectionIfExists();
                    safeInvokeOnce(
                            errorCallback,
                            errorInvoked,
                            e.getMessage() != null ? e.getMessage() : "PRINTER_NOT_CONNECTED"
                    );
                }
            }
        }).start();
    }

    public static Bitmap getBitmapFromURL(String src) {
        try {
            URL url = new URL(src);
            HttpURLConnection connection = (HttpURLConnection) url.openConnection();
            connection.setDoInput(true);
            connection.connect();
            InputStream input = connection.getInputStream();
            Bitmap myBitmap = BitmapFactory.decodeStream(input);
            if (myBitmap == null) {
                return null;
            }
            ByteArrayOutputStream baos = new ByteArrayOutputStream();
            myBitmap.compress(Bitmap.CompressFormat.PNG, 100, baos);
            return myBitmap;
        } catch (Exception e) {
            return null;
        }
    }

    @Override
    public void printImageData(String imageUrl, int imageWidth, int imageHeight, Callback errorCallback) {
        final Bitmap bitmapImage = getBitmapFromURL(imageUrl);
        if (bitmapImage == null) {
            errorCallback.invoke("image not found");
            return;
        }
        printBitmapToSocket(bitmapImage, imageWidth, imageHeight, errorCallback);
    }

    @Override
    public void printImageBase64(final Bitmap bitmapImage, int imageWidth, int imageHeight, Callback errorCallback) {
        if (bitmapImage == null) {
            errorCallback.invoke("image not found");
            return;
        }
        printBitmapToSocket(bitmapImage, imageWidth, imageHeight, errorCallback);
    }

    private void printBitmapToSocket(final Bitmap bitmapImage, int imageWidth, int imageHeight, Callback errorCallback) {
        final AtomicBoolean errorInvoked = new AtomicBoolean(false);
        if (!isSocketConnected()) {
            closeConnectionIfExists();
            safeInvokeOnce(errorCallback, errorInvoked, "PRINTER_NOT_CONNECTED");
            return;
        }

        final BluetoothSocket socket = this.mBluetoothSocket;

        try {
            int[][] pixels = getPixelsSlow(bitmapImage, imageWidth, imageHeight);

            OutputStream printerOutputStream = socket.getOutputStream();
            if (printerOutputStream == null) {
                closeConnectionIfExists();
                safeInvokeOnce(errorCallback, errorInvoked, "PRINTER_NOT_CONNECTED");
                return;
            }

            printerOutputStream.write(SET_LINE_SPACE_24);
            printerOutputStream.write(CENTER_ALIGN);

            for (int y = 0; y < pixels.length; y += 24) {
                printerOutputStream.write(SELECT_BIT_IMAGE_MODE);
                printerOutputStream.write(new byte[] {
                        (byte) (0x00ff & pixels[y].length),
                        (byte) ((0xff00 & pixels[y].length) >> 8)
                });
                for (int x = 0; x < pixels[y].length; x++) {
                    printerOutputStream.write(recollectSlice(y, x, pixels));
                }
                printerOutputStream.write(LINE_FEED);
            }
            printerOutputStream.write(SET_LINE_SPACE_32);
            printerOutputStream.write(LINE_FEED);

            printerOutputStream.flush();
        } catch (Exception e) {
            Log.e(LOG_TAG, "failed to print image data", e);
            closeConnectionIfExists();
            safeInvokeOnce(
                    errorCallback,
                    errorInvoked,
                    e.getMessage() != null ? e.getMessage() : "PRINTER_NOT_CONNECTED"
            );
        }
    }
}
