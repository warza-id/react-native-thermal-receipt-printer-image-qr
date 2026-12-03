package com.pinmi.react.printer;

import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.util.Base64;
import android.util.Log;

import com.facebook.react.bridge.Arguments;
import com.facebook.react.bridge.Callback;
import com.facebook.react.bridge.ReactApplicationContext;
import com.facebook.react.bridge.ReactContextBaseJavaModule;
import com.facebook.react.bridge.ReactMethod;
import com.facebook.react.bridge.WritableArray;
import com.pinmi.react.printer.adapter.BLEPrinterAdapter;
import com.pinmi.react.printer.adapter.BLEPrinterDeviceId;
import com.pinmi.react.printer.adapter.PrinterAdapter;
import com.pinmi.react.printer.adapter.PrinterDevice;

import java.util.List;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Created by xiesubin on 2017/9/22.
 */
public class RNBLEPrinterModule extends ReactContextBaseJavaModule implements RNPrinterModule {

    protected ReactApplicationContext reactContext;

    protected PrinterAdapter adapter;

    public RNBLEPrinterModule(ReactApplicationContext reactContext) {
        super(reactContext);
        this.reactContext = reactContext;
    }

    private PrinterAdapter ensureAdapter() {
        if (this.adapter == null) {
            this.adapter = BLEPrinterAdapter.getInstance();
        }
        return this.adapter;
    }

    @ReactMethod
    @Override
    public void init(Callback successCallback, Callback errorCallback) {
        ensureAdapter().init(reactContext, successCallback, errorCallback);
    }

    @ReactMethod
    @Override
    public void closeConn() {
        ensureAdapter().closeConnectionIfExists();
    }

    @ReactMethod
    @Override
    public void getDeviceList(Callback successCallback, Callback errorCallback) {
        final AtomicBoolean errorInvoked = new AtomicBoolean(false);
        Callback guardedError = new Callback() {
            @Override
            public void invoke(Object... args) {
                if (errorCallback != null && errorInvoked.compareAndSet(false, true)) {
                    errorCallback.invoke(args);
                }
            }
        };

        List<PrinterDevice> printerDevices = ensureAdapter().getDeviceList(guardedError);
        if (errorInvoked.get()) {
            return;
        }
        WritableArray pairedDeviceList = Arguments.createArray();
        for (PrinterDevice printerDevice : printerDevices) {
            pairedDeviceList.pushMap(printerDevice.toRNWritableMap());
        }
        successCallback.invoke(pairedDeviceList);
    }

    @ReactMethod
    @Override
    public void printRawData(String base64Data, Callback errorCallback) {
        ensureAdapter().printRawData(base64Data, errorCallback);
    }

    @ReactMethod
    @Override
    public void printImageData(String imageUrl, int imageWidth, int imageHeight, Callback errorCallback) {
        Log.v("imageUrl", imageUrl);
        ensureAdapter().printImageData(imageUrl, imageWidth, imageHeight, errorCallback);
    }

    @ReactMethod
    @Override
    public void printImageBase64(String base64, int imageWidth, int imageHeight, Callback errorCallback) {
        try {
            byte[] decodedString = Base64.decode(base64, Base64.DEFAULT);
            Bitmap decodedByte = BitmapFactory.decodeByteArray(decodedString, 0, decodedString.length);
            ensureAdapter().printImageBase64(decodedByte, imageWidth, imageHeight, errorCallback);
        } catch (Exception e) {
            if (errorCallback != null) {
                errorCallback.invoke(e.getMessage() != null ? e.getMessage() : "INVALID_IMAGE_DATA");
            }
        }
    }

    @ReactMethod
    public void connectPrinter(String innerAddress, Callback successCallback, Callback errorCallback) {
        ensureAdapter().selectDevice(BLEPrinterDeviceId.valueOf(innerAddress), successCallback, errorCallback);
    }

    @Override
    public String getName() {
        return "RNBLEPrinter";
    }
}
