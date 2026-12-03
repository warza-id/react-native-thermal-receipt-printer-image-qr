//
//  RNBLEPrinter.m
//  RNThermalReceiptPrinter
//
//  Native CoreBluetooth BLE implementation for iOS / iPadOS.
//  Replaces legacy 2016 libPrinterSDK.a (which hardcoded UUID 18F0/2AF1) with full
//  CoreBluetooth scanning, universal thermal printer write characteristic discovery,
//  raw ESC/POS & TSPL MTU-chunked write queue, and GS v 0 raster image printing.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import "RNBLEPrinter.h"

static const NSTimeInterval kStateWaitTimeoutSeconds = 3.0;
static const NSTimeInterval kScanDurationSeconds = 4.0;
static const NSTimeInterval kQuickScanDurationSeconds = 5.0;
static const NSTimeInterval kConnectTimeoutSeconds = 10.0;
static const NSTimeInterval kWriteWithoutResponseIntervalSeconds = 0.012;
static const NSTimeInterval kWriteReadyWatchdogSeconds = 2.0;
static const NSUInteger kMaxSafeChunkSize = 128;

typedef void (^RNBLEStateReadyBlock)(BOOL ready, NSString * _Nullable errorCode);

@interface RNBLEWriteJob : NSObject
@property (nonatomic, strong) NSData *data;
@property (nonatomic, assign) NSUInteger offset;
@property (nonatomic, copy, nullable) RCTResponseSenderBlock errorCallback;
@property (nonatomic, assign) BOOL errorReported;
@end

@implementation RNBLEWriteJob
@end

@interface RNBLEPrinter ()

@property (nonatomic, strong, nullable) CBCentralManager *centralManager;
@property (nonatomic, strong) NSMutableArray<RNBLEStateReadyBlock> *pendingStateBlocks;
@property (nonatomic, assign) NSUInteger stateWaitToken;

// Scan state
@property (nonatomic, strong) NSMutableDictionary<NSString *, CBPeripheral *> *discoveredPeripherals;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *scanEntries;
@property (nonatomic, assign) BOOL isScanning;
@property (nonatomic, assign) NSUInteger scanToken;
@property (nonatomic, copy, nullable) RCTResponseSenderBlock scanSuccessCallback;
@property (nonatomic, copy, nullable) RCTResponseSenderBlock scanErrorCallback;

// Quick-scan fallback when reconnecting a saved UUID not yet in memory
@property (nonatomic, copy, nullable) NSString *quickScanTargetUUID;
@property (nonatomic, assign) NSUInteger quickScanToken;

// Connection state
@property (nonatomic, strong, nullable) CBPeripheral *connectingPeripheral;
@property (nonatomic, strong, nullable) CBPeripheral *connectedPeripheral;
@property (nonatomic, strong, nullable) CBPeripheral *disconnectingPeripheral;
@property (nonatomic, strong, nullable) CBPeripheral *pendingReconnectAfterDisconnect;
@property (nonatomic, strong, nullable) CBCharacteristic *writeCharacteristic;
@property (nonatomic, assign) CBCharacteristicWriteType writeType;
@property (nonatomic, assign) NSUInteger connectToken;
@property (nonatomic, copy, nullable) RCTResponseSenderBlock connectSuccessCallback;
@property (nonatomic, copy, nullable) RCTResponseSenderBlock connectErrorCallback;
@property (nonatomic, assign) NSInteger pendingServiceDiscoveryCount;
@property (nonatomic, strong, nullable) CBCharacteristic *bestKnownWriteChar;
@property (nonatomic, strong, nullable) CBCharacteristic *fallbackWriteChar;

// Serial chunked BLE write queue
@property (nonatomic, strong) NSMutableArray<RNBLEWriteJob *> *writeQueue;
@property (nonatomic, assign) BOOL isWriting;
@property (nonatomic, assign) BOOL waitingForReadyToSend;
@property (nonatomic, assign) NSUInteger writeWatchdogToken;

@end

@implementation RNBLEPrinter

RCT_EXPORT_MODULE()

+ (BOOL)requiresMainQueueSetup {
    return YES;
}

- (dispatch_queue_t)methodQueue {
    return dispatch_get_main_queue();
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _pendingStateBlocks = [NSMutableArray new];
        _discoveredPeripherals = [NSMutableDictionary new];
        _scanEntries = [NSMutableDictionary new];
        _writeQueue = [NSMutableArray new];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleNetPrinterConnectedNotification:)
                                                     name:@"NetPrinterConnected"
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)handleNetPrinterConnectedNotification:(NSNotification *)notification {
    [self disconnectActivePeripheral];
}

#pragma mark - Known Printer UUIDs

+ (NSArray<CBUUID *> *)knownPrinterServiceUUIDs {
    static NSArray<CBUUID *> *uuids = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        uuids = @[
            [CBUUID UUIDWithString:@"18F0"],
            [CBUUID UUIDWithString:@"E7810A71-73AE-499D-8C15-FAA9AEF0C3F2"],
            [CBUUID UUIDWithString:@"49535343-FE7D-4AE5-8FA9-9FAFD205E455"],
            [CBUUID UUIDWithString:@"FFE0"],
            [CBUUID UUIDWithString:@"FF00"],
            [CBUUID UUIDWithString:@"FFF0"],
            [CBUUID UUIDWithString:@"AE30"],
            [CBUUID UUIDWithString:@"AE00"],
        ];
    });
    return uuids;
}

+ (NSSet<NSString *> *)knownPrinterServiceUUIDStrings {
    static NSSet<NSString *> *set = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableSet<NSString *> *tmp = [NSMutableSet new];
        for (CBUUID *uuid in [self knownPrinterServiceUUIDs]) {
            [tmp addObject:uuid.UUIDString.uppercaseString];
        }
        set = [tmp copy];
    });
    return set;
}

+ (NSSet<NSString *> *)knownPrinterWriteCharacteristicUUIDStrings {
    static NSSet<NSString *> *set = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        set = [NSSet setWithArray:@[
            @"2AF1",
            @"BEF8D6C9-9C21-4C9E-B632-BD58C1009F9F",
            @"49535343-8841-43F4-A8D4-ECBE34729BB3",
            @"FFE1",
            @"FF02",
            @"FFF2",
            @"AE01",
        ]];
    });
    return set;
}

+ (NSSet<NSString *> *)ignoredStandardServiceUUIDStrings {
    static NSSet<NSString *> *set = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        set = [NSSet setWithArray:@[
            @"1800", // Generic Access
            @"1801", // Generic Attribute
            @"180A", // Device Information
            @"180F", // Battery Service
            @"1812", // Human Interface Device
        ]];
    });
    return set;
}

#pragma mark - Bluetooth Central State Helpers

- (void)ensureCentralManager {
    if (!self.centralManager) {
        self.centralManager = [[CBCentralManager alloc]
            initWithDelegate:self
                       queue:dispatch_get_main_queue()
                     options:@{ CBCentralManagerOptionShowPowerAlertKey: @YES }];
    }
}

- (nullable NSString *)errorCodeForCentralState:(CBManagerState)state {
    switch (state) {
        case CBManagerStatePoweredOn:
            return nil;
        case CBManagerStatePoweredOff:
            return @"BLUETOOTH_POWERED_OFF";
        case CBManagerStateUnauthorized:
            return @"BLUETOOTH_UNAUTHORIZED";
        case CBManagerStateUnsupported:
            return @"BLUETOOTH_UNSUPPORTED";
        case CBManagerStateUnknown:
        case CBManagerStateResetting:
        default:
            return @"BLUETOOTH_NOT_READY";
    }
}

- (void)ensureBluetoothReadyWithCompletion:(RNBLEStateReadyBlock)completion {
    [self ensureCentralManager];

    CBManagerState state = self.centralManager.state;
    if (state == CBManagerStatePoweredOn) {
        completion(YES, nil);
        return;
    }
    if (state != CBManagerStateUnknown && state != CBManagerStateResetting) {
        completion(NO, [self errorCodeForCentralState:state]);
        return;
    }

    [self.pendingStateBlocks addObject:[completion copy]];
    NSUInteger token = ++self.stateWaitToken;

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kStateWaitTimeoutSeconds * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.stateWaitToken != token) {
            return;
        }
        [strongSelf flushPendingStateBlocksWithState:strongSelf.centralManager.state];
    });
}

- (void)flushPendingStateBlocksWithState:(CBManagerState)state {
    if (self.pendingStateBlocks.count == 0) {
        return;
    }
    NSArray<RNBLEStateReadyBlock> *blocks = [self.pendingStateBlocks copy];
    [self.pendingStateBlocks removeAllObjects];

    BOOL ready = (state == CBManagerStatePoweredOn);
    NSString *err = ready ? nil : [self errorCodeForCentralState:state];
    for (RNBLEStateReadyBlock block in blocks) {
        block(ready, err);
    }
}

#pragma mark - Exported Methods

RCT_EXPORT_METHOD(init:(RCTResponseSenderBlock)successCallback
                  fail:(RCTResponseSenderBlock)errorCallback) {
    __block BOOL invoked = NO;
    [self ensureBluetoothReadyWithCompletion:^(BOOL ready, NSString * _Nullable errorCode) {
        if (invoked) return;
        invoked = YES;
        if (ready) {
            if (successCallback) successCallback(@[@"Init successful"]);
        } else {
            if (errorCallback) errorCallback(@[errorCode ?: @"BLUETOOTH_NOT_READY"]);
        }
    }];
}

RCT_EXPORT_METHOD(getDeviceList:(RCTResponseSenderBlock)successCallback
                  fail:(RCTResponseSenderBlock)errorCallback) {
    __weak typeof(self) weakSelf = self;
    [self ensureBluetoothReadyWithCompletion:^(BOOL ready, NSString * _Nullable errorCode) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;

        if (!ready) {
            if (errorCallback) errorCallback(@[errorCode ?: @"BLUETOOTH_NOT_READY"]);
            return;
        }

        // Complete any previous in-flight scan cleanly so no JS callback hangs.
        if (strongSelf.isScanning) {
            [strongSelf finishActiveScan];
        }

        strongSelf.isScanning = YES;
        strongSelf.scanSuccessCallback = successCallback;
        strongSelf.scanErrorCallback = errorCallback;
        [strongSelf.scanEntries removeAllObjects];

        // 1. Include currently connected peripheral (if any).
        if (strongSelf.connectedPeripheral && strongSelf.connectedPeripheral.state == CBPeripheralStateConnected) {
            [strongSelf recordDiscoveredPeripheral:strongSelf.connectedPeripheral
                                      fallbackName:strongSelf.connectedPeripheral.name
                                              rssi:@(-30)
                                    isKnownPrinter:YES];
        }

        // 2. Include peripherals already connected at OS level exposing known printer services.
        NSArray<CBPeripheral *> *systemConnected =
            [strongSelf.centralManager retrieveConnectedPeripheralsWithServices:[RNBLEPrinter knownPrinterServiceUUIDs]];
        for (CBPeripheral *p in systemConnected) {
            [strongSelf recordDiscoveredPeripheral:p
                                      fallbackName:p.name
                                              rssi:@(-40)
                                    isKnownPrinter:YES];
        }

        // 3. Active BLE scan with services:nil so printers advertising any/no service UUID are found.
        [strongSelf.centralManager scanForPeripheralsWithServices:nil
                                                          options:@{ CBCentralManagerScanOptionAllowDuplicatesKey: @NO }];

        NSUInteger token = ++strongSelf.scanToken;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kScanDurationSeconds * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || !s.isScanning || s.scanToken != token) {
                return;
            }
            [s finishActiveScan];
        });
    }];
}

RCT_EXPORT_METHOD(connectPrinter:(NSString *)inner_mac_address
                  success:(RCTResponseSenderBlock)successCallback
                  fail:(RCTResponseSenderBlock)errorCallback) {
    if (!inner_mac_address || inner_mac_address.length == 0) {
        if (errorCallback) errorCallback(@[@"INVALID_PRINTER_ADDRESS"]);
        return;
    }

    __weak typeof(self) weakSelf = self;
    [self ensureBluetoothReadyWithCompletion:^(BOOL ready, NSString * _Nullable errorCode) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;

        if (!ready) {
            if (errorCallback) errorCallback(@[errorCode ?: @"BLUETOOTH_NOT_READY"]);
            return;
        }

        // Cancel any previous pending connection attempt cleanly.
        if (strongSelf.connectSuccessCallback || strongSelf.connectErrorCallback) {
            [strongSelf failPendingConnectionWithError:@"CONNECTION_CANCELLED"];
        }

        // Already connected to the exact target peripheral with a valid write characteristic.
        if (strongSelf.connectedPeripheral &&
            strongSelf.connectedPeripheral.state == CBPeripheralStateConnected &&
            strongSelf.writeCharacteristic &&
            [strongSelf.connectedPeripheral.identifier.UUIDString caseInsensitiveCompare:inner_mac_address] == NSOrderedSame) {
            NSString *name = strongSelf.connectedPeripheral.name.length > 0
                ? strongSelf.connectedPeripheral.name
                : @"BLE Printer";
            if (successCallback) {
                successCallback(@[@{
                    @"device_name": name,
                    @"inner_mac_address": strongSelf.connectedPeripheral.identifier.UUIDString
                }]);
            }
            return;
        }

        // Disconnect any different active peripheral first.
        [strongSelf disconnectActivePeripheral];

        strongSelf.connectSuccessCallback = successCallback;
        strongSelf.connectErrorCallback = errorCallback;

        // Resolve peripheral from in-memory scan cache or CoreBluetooth identifier retrieval.
        CBPeripheral *target = strongSelf.discoveredPeripherals[inner_mac_address.uppercaseString]
            ?: strongSelf.discoveredPeripherals[inner_mac_address];

        if (!target) {
            NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:inner_mac_address];
            if (uuid) {
                NSArray<CBPeripheral *> *retrieved =
                    [strongSelf.centralManager retrievePeripheralsWithIdentifiers:@[uuid]];
                target = retrieved.firstObject;
                if (target) {
                    strongSelf.discoveredPeripherals[target.identifier.UUIDString.uppercaseString] = target;
                }
            }
        }

        if (target) {
            [strongSelf beginConnectToPeripheral:target];
            return;
        }

        // Fallback: run a short targeted scan to locate the saved UUID.
        strongSelf.quickScanTargetUUID = inner_mac_address.uppercaseString;
        NSUInteger qToken = ++strongSelf.quickScanToken;
        [strongSelf.centralManager scanForPeripheralsWithServices:nil
                                                          options:@{ CBCentralManagerScanOptionAllowDuplicatesKey: @NO }];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kQuickScanDurationSeconds * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || s.quickScanToken != qToken || !s.quickScanTargetUUID) {
                return;
            }
            s.quickScanTargetUUID = nil;
            if (!s.isScanning) {
                [s.centralManager stopScan];
            }
            [s failPendingConnectionWithError:@"PRINTER_NOT_FOUND"];
        });
    }];
}

RCT_EXPORT_METHOD(printRawData:(NSString *)text
                  printerOptions:(NSDictionary *)options
                  fail:(RCTResponseSenderBlock)errorCallback) {
    if (![self isPrinterReadyForWrite]) {
        if (errorCallback) errorCallback(@[@"PRINTER_NOT_CONNECTED"]);
        return;
    }

    if (!text || text.length == 0) {
        return;
    }

    NSData *decoded = [[NSData alloc] initWithBase64EncodedString:text
                                                          options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (!decoded || decoded.length == 0) {
        // Fallback if a legacy caller passes raw UTF-8 text instead of Base64.
        decoded = [text dataUsingEncoding:NSUTF8StringEncoding];
    }
    if (!decoded || decoded.length == 0) {
        if (errorCallback) errorCallback(@[@"INVALID_PRINT_DATA"]);
        return;
    }

    NSMutableData *payload = [NSMutableData dataWithData:decoded];

    BOOL beep = [[options valueForKey:@"beep"] boolValue];
    BOOL cut = [[options valueForKey:@"cut"] boolValue];
    if (beep) {
        const uint8_t beepCmd[] = { 0x1B, 0x42, 0x02, 0x02 };
        [payload appendBytes:beepCmd length:sizeof(beepCmd)];
    }
    if (cut) {
        const uint8_t cutCmd[] = { 0x1D, 0x56, 0x42, 0x00 };
        [payload appendBytes:cutCmd length:sizeof(cutCmd)];
    }

    [self enqueueWriteData:payload errorCallback:errorCallback];
}

RCT_EXPORT_METHOD(printImageData:(NSString *)imgUrl
                  printerOptions:(NSDictionary *)options
                  fail:(RCTResponseSenderBlock)errorCallback) {
    if (![self isPrinterReadyForWrite]) {
        if (errorCallback) errorCallback(@[@"PRINTER_NOT_CONNECTED"]);
        return;
    }
    NSURL *url = [NSURL URLWithString:imgUrl ?: @""];
    if (!url) {
        if (errorCallback) errorCallback(@[@"INVALID_IMAGE_URL"]);
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSData *imageData = [NSData dataWithContentsOfURL:url];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (!imageData || imageData.length == 0) {
                if (errorCallback) errorCallback(@[@"IMAGE_LOAD_FAILED"]);
                return;
            }
            UIImage *image = [UIImage imageWithData:imageData];
            [strongSelf printUIImage:image printerOptions:options fail:errorCallback];
        });
    });
}

RCT_EXPORT_METHOD(printImageBase64:(NSString *)base64Qr
                  printerOptions:(NSDictionary *)options
                  fail:(RCTResponseSenderBlock)errorCallback) {
    if (![self isPrinterReadyForWrite]) {
        if (errorCallback) errorCallback(@[@"PRINTER_NOT_CONNECTED"]);
        return;
    }
    if (!base64Qr || base64Qr.length == 0) {
        if (errorCallback) errorCallback(@[@"INVALID_IMAGE_DATA"]);
        return;
    }

    NSString *cleanBase64 = base64Qr;
    NSRange commaRange = [cleanBase64 rangeOfString:@","];
    if (commaRange.location != NSNotFound && [cleanBase64 hasPrefix:@"data:"]) {
        cleanBase64 = [cleanBase64 substringFromIndex:commaRange.location + 1];
    }

    NSData *imageData = [[NSData alloc] initWithBase64EncodedString:cleanBase64
                                                            options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (!imageData || imageData.length == 0) {
        if (errorCallback) errorCallback(@[@"INVALID_IMAGE_DATA"]);
        return;
    }

    UIImage *image = [UIImage imageWithData:imageData];
    [self printUIImage:image printerOptions:options fail:errorCallback];
}

RCT_EXPORT_METHOD(closeConn) {
    [self disconnectActivePeripheral];
}

#pragma mark - Scan Helpers

- (void)recordDiscoveredPeripheral:(CBPeripheral *)peripheral
                      fallbackName:(nullable NSString *)fallbackName
                              rssi:(nullable NSNumber *)rssi
                    isKnownPrinter:(BOOL)isKnownPrinter {
    if (!peripheral) return;

    NSString *uuid = peripheral.identifier.UUIDString;
    if (uuid.length == 0) return;

    NSString *rawName = peripheral.name.length > 0 ? peripheral.name : fallbackName;
    NSString *trimmedName = [rawName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmedName.length == 0) {
        return;
    }

    NSString *key = uuid.uppercaseString;
    self.discoveredPeripherals[key] = peripheral;

    NSDictionary *existing = self.scanEntries[key];
    BOOL prevKnown = [existing[@"isKnownPrinter"] boolValue];
    NSInteger rssiVal = (rssi && rssi.integerValue != 127) ? rssi.integerValue : -100;
    if (existing && existing[@"rssi"]) {
        NSInteger prevRssi = [existing[@"rssi"] integerValue];
        if (prevRssi > rssiVal) {
            rssiVal = prevRssi;
        }
    }

    self.scanEntries[key] = @{
        @"device_name": trimmedName,
        @"inner_mac_address": uuid,
        @"rssi": @(rssiVal),
        @"isKnownPrinter": @(isKnownPrinter || prevKnown),
    };
}

- (void)finishActiveScan {
    self.isScanning = NO;
    if (!self.quickScanTargetUUID && self.centralManager.state == CBManagerStatePoweredOn) {
        [self.centralManager stopScan];
    }

    NSArray<NSDictionary *> *sorted = [self.scanEntries.allValues sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL aKnown = [a[@"isKnownPrinter"] boolValue];
        BOOL bKnown = [b[@"isKnownPrinter"] boolValue];
        if (aKnown != bKnown) {
            return aKnown ? NSOrderedAscending : NSOrderedDescending;
        }
        NSInteger aRssi = [a[@"rssi"] integerValue];
        NSInteger bRssi = [b[@"rssi"] integerValue];
        if (aRssi != bRssi) {
            return (aRssi > bRssi) ? NSOrderedAscending : NSOrderedDescending;
        }
        return [a[@"device_name"] localizedCaseInsensitiveCompare:b[@"device_name"]];
    }];

    NSMutableArray<NSDictionary *> *result = [NSMutableArray arrayWithCapacity:sorted.count];
    for (NSDictionary *entry in sorted) {
        [result addObject:@{
            @"device_name": entry[@"device_name"],
            @"inner_mac_address": entry[@"inner_mac_address"],
        }];
    }

    RCTResponseSenderBlock success = self.scanSuccessCallback;
    self.scanSuccessCallback = nil;
    self.scanErrorCallback = nil;

    if (success) {
        success(@[result]);
    }
}

#pragma mark - Connection Helpers

- (void)beginConnectToPeripheral:(CBPeripheral *)peripheral {
    self.quickScanTargetUUID = nil;
    if (self.centralManager.state == CBManagerStatePoweredOn) {
        [self.centralManager stopScan];
    }
    if (self.isScanning) {
        [self finishActiveScan];
    }

    self.connectingPeripheral = peripheral;
    self.pendingServiceDiscoveryCount = 0;
    self.bestKnownWriteChar = nil;
    self.fallbackWriteChar = nil;

    NSUInteger token = ++self.connectToken;

    // If this exact peripheral is still finishing an async cancelPeripheralConnection,
    // wait for didDisconnectPeripheral before calling connectPeripheral so CoreBluetooth
    // does not deliver the stale disconnect event against our new connection attempt.
    if (peripheral.state == CBPeripheralStateDisconnecting ||
        (peripheral == self.disconnectingPeripheral && peripheral.state != CBPeripheralStateDisconnected)) {
        self.pendingReconnectAfterDisconnect = peripheral;
    } else {
        if (peripheral == self.disconnectingPeripheral) {
            self.disconnectingPeripheral = nil;
        }
        self.pendingReconnectAfterDisconnect = nil;
        [self.centralManager connectPeripheral:peripheral options:nil];
    }

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kConnectTimeoutSeconds * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s.connectToken != token || !s.connectingPeripheral) {
            return;
        }
        CBPeripheral *timedOut = s.connectingPeripheral;
        s.connectingPeripheral = nil;
        s.pendingReconnectAfterDisconnect = nil;
        s.disconnectingPeripheral = timedOut;
        [s.centralManager cancelPeripheralConnection:timedOut];
        [s failPendingConnectionWithError:@"KONEKSI_PRINTER_TIMEOUT"];
    });
}

- (void)completePendingConnectionWithPeripheral:(CBPeripheral *)peripheral
                                 characteristic:(CBCharacteristic *)characteristic {
    self.connectedPeripheral = peripheral;
    self.writeCharacteristic = characteristic;
    if ((characteristic.properties & CBCharacteristicPropertyWriteWithoutResponse) != 0) {
        self.writeType = CBCharacteristicWriteWithoutResponse;
    } else {
        self.writeType = CBCharacteristicWriteWithResponse;
    }
    self.connectingPeripheral = nil;
    self.bestKnownWriteChar = nil;
    self.fallbackWriteChar = nil;

    [[NSNotificationCenter defaultCenter] postNotificationName:@"BLEPrinterConnected" object:nil];

    RCTResponseSenderBlock success = self.connectSuccessCallback;
    self.connectSuccessCallback = nil;
    self.connectErrorCallback = nil;

    if (success) {
        NSString *name = peripheral.name.length > 0 ? peripheral.name : @"BLE Printer";
        success(@[@{
            @"device_name": name,
            @"inner_mac_address": peripheral.identifier.UUIDString,
        }]);
    }
}

- (void)failPendingConnectionWithError:(NSString *)errorMessage {
    self.connectingPeripheral = nil;
    self.pendingReconnectAfterDisconnect = nil;
    self.quickScanTargetUUID = nil;
    self.pendingServiceDiscoveryCount = 0;
    self.bestKnownWriteChar = nil;
    self.fallbackWriteChar = nil;

    RCTResponseSenderBlock fail = self.connectErrorCallback;
    self.connectSuccessCallback = nil;
    self.connectErrorCallback = nil;

    if (fail) {
        fail(@[errorMessage ?: @"CONNECTION_FAILED"]);
    }
}

- (void)disconnectActivePeripheral {
    [self failAllQueuedWritesWithError:@"PRINTER_NOT_CONNECTED"];

    if (self.connectingPeripheral && self.centralManager) {
        CBPeripheral *prev = self.connectingPeripheral;
        if (prev.state != CBPeripheralStateDisconnected) {
            self.disconnectingPeripheral = prev;
            [self.centralManager cancelPeripheralConnection:prev];
        }
        [self failPendingConnectionWithError:@"CONNECTION_CANCELLED"];
    }
    if (self.connectedPeripheral && self.centralManager) {
        CBPeripheral *prev = self.connectedPeripheral;
        if (prev.state != CBPeripheralStateDisconnected) {
            self.disconnectingPeripheral = prev;
            [self.centralManager cancelPeripheralConnection:prev];
        }
    }
    self.connectedPeripheral = nil;
    self.writeCharacteristic = nil;
    self.isWriting = NO;
    self.waitingForReadyToSend = NO;
}

- (BOOL)isPrinterReadyForWrite {
    return (self.connectedPeripheral != nil &&
            self.connectedPeripheral.state == CBPeripheralStateConnected &&
            self.writeCharacteristic != nil);
}

#pragma mark - Serial Chunked BLE Write Queue

- (void)enqueueWriteData:(NSData *)data errorCallback:(nullable RCTResponseSenderBlock)errorCallback {
    if (![self isPrinterReadyForWrite]) {
        if (errorCallback) errorCallback(@[@"PRINTER_NOT_CONNECTED"]);
        return;
    }

    RNBLEWriteJob *job = [RNBLEWriteJob new];
    job.data = data;
    job.offset = 0;
    job.errorCallback = errorCallback;
    job.errorReported = NO;

    [self.writeQueue addObject:job];

    if (!self.isWriting) {
        self.isWriting = YES;
        [self processNextChunk];
    }
}

- (void)failAllQueuedWritesWithError:(NSString *)errorMessage {
    NSArray<RNBLEWriteJob *> *jobs = [self.writeQueue copy];
    [self.writeQueue removeAllObjects];
    self.isWriting = NO;
    self.waitingForReadyToSend = NO;

    for (RNBLEWriteJob *job in jobs) {
        if (!job.errorReported && job.errorCallback) {
            job.errorReported = YES;
            job.errorCallback(@[errorMessage ?: @"WRITE_FAILED"]);
        }
    }
}

- (void)processNextChunk {
    if (self.writeQueue.count == 0) {
        self.isWriting = NO;
        self.waitingForReadyToSend = NO;
        return;
    }

    if (![self isPrinterReadyForWrite]) {
        [self failAllQueuedWritesWithError:@"PRINTER_NOT_CONNECTED"];
        return;
    }

    RNBLEWriteJob *job = self.writeQueue.firstObject;
    if (job.offset >= job.data.length) {
        [self.writeQueue removeObjectAtIndex:0];
        [self processNextChunk];
        return;
    }

    if (self.writeType == CBCharacteristicWriteWithoutResponse) {
        if (@available(iOS 11.0, *)) {
            if (!self.connectedPeripheral.canSendWriteWithoutResponse) {
                self.waitingForReadyToSend = YES;
                NSUInteger wdToken = ++self.writeWatchdogToken;
                __weak typeof(self) weakSelf = self;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kWriteReadyWatchdogSeconds * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) s = weakSelf;
                    if (!s || !s.waitingForReadyToSend || s.writeWatchdogToken != wdToken) {
                        return;
                    }
                    s.waitingForReadyToSend = NO;
                    [s processNextChunk];
                });
                return;
            }
        }
    }

    NSUInteger mtu = [self.connectedPeripheral maximumWriteValueLengthForType:self.writeType];
    if (mtu < 20) {
        mtu = 20;
    }
    NSUInteger chunkSize = MIN(mtu, kMaxSafeChunkSize);
    NSUInteger remaining = job.data.length - job.offset;
    NSUInteger len = MIN(remaining, chunkSize);

    NSData *chunk = [job.data subdataWithRange:NSMakeRange(job.offset, len)];
    job.offset += len;

    [self.connectedPeripheral writeValue:chunk
                       forCharacteristic:self.writeCharacteristic
                                    type:self.writeType];

    if (self.writeType == CBCharacteristicWriteWithoutResponse) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kWriteWithoutResponseIntervalSeconds * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || !s.isWriting || s.waitingForReadyToSend) {
                return;
            }
            [s processNextChunk];
        });
    }
}

#pragma mark - ESC/POS Raster Image Printing (GS v 0)

- (void)printUIImage:(nullable UIImage *)image
      printerOptions:(nullable NSDictionary *)options
                fail:(nullable RCTResponseSenderBlock)errorCallback {
    if (!image) {
        if (errorCallback) errorCallback(@[@"INVALID_IMAGE_DATA"]);
        return;
    }
    if (![self isPrinterReadyForWrite]) {
        if (errorCallback) errorCallback(@[@"PRINTER_NOT_CONNECTED"]);
        return;
    }

    NSInteger printerWidth = 576;
    id widthTypeObj = [options valueForKey:@"printerWidthType"];
    if (widthTypeObj != nil) {
        NSString *widthStr = [NSString stringWithFormat:@"%@", widthTypeObj];
        if ([widthStr isEqualToString:@"58"]) {
            printerWidth = 384;
        } else if ([widthStr isEqualToString:@"80"]) {
            printerWidth = 576;
        }
    }

    CGFloat origW = image.size.width * image.scale;
    CGFloat origH = image.size.height * image.scale;
    if (origW <= 0 || origH <= 0) {
        if (errorCallback) errorCallback(@[@"INVALID_IMAGE_DATA"]);
        return;
    }

    NSNumber *optW = [options valueForKey:@"imageWidth"];
    NSNumber *optH = [options valueForKey:@"imageHeight"];

    CGFloat targetW = (optW != nil && optW.floatValue > 0) ? optW.floatValue : MIN(origW, (CGFloat)printerWidth);
    CGFloat targetH = (optH != nil && optH.floatValue > 0) ? optH.floatValue : round(targetW * origH / origW);

    if (targetW > printerWidth) {
        CGFloat scale = (CGFloat)printerWidth / targetW;
        targetW = (CGFloat)printerWidth;
        targetH = round(targetH * scale);
    }

    NSInteger width = MAX(8, (NSInteger)round(targetW));
    NSInteger height = MAX(1, (NSInteger)round(targetH));

    NSData *rasterCmd = [self escposRasterDataFromImage:image targetWidth:width targetHeight:height];
    if (!rasterCmd) {
        if (errorCallback) errorCallback(@[@"IMAGE_RENDER_FAILED"]);
        return;
    }

    [self enqueueWriteData:rasterCmd errorCallback:errorCallback];
}

- (nullable NSData *)escposRasterDataFromImage:(UIImage *)image
                                   targetWidth:(NSInteger)width
                                  targetHeight:(NSInteger)height {
    // Normalize orientation & composite transparent areas onto white background at 1x scale.
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(width, height), YES, 1.0);
    CGContextRef uiCtx = UIGraphicsGetCurrentContext();
    if (!uiCtx) {
        UIGraphicsEndImageContext();
        return nil;
    }
    [[UIColor whiteColor] setFill];
    CGContextFillRect(uiCtx, CGRectMake(0, 0, width, height));
    CGContextSetInterpolationQuality(uiCtx, kCGInterpolationHigh);
    [image drawInRect:CGRectMake(0, 0, width, height)];
    UIImage *normalized = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();

    CGImageRef cgImage = normalized.CGImage;
    if (!cgImage) {
        return nil;
    }

    size_t pixelBytesCount = (size_t)width * (size_t)height * 4;
    uint8_t *pixels = (uint8_t *)calloc(pixelBytesCount, 1);
    if (!pixels) {
        return nil;
    }

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef bitmapCtx = CGBitmapContextCreate(
        pixels,
        (size_t)width,
        (size_t)height,
        8,
        (size_t)width * 4,
        colorSpace,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
    );
    CGColorSpaceRelease(colorSpace);

    if (!bitmapCtx) {
        free(pixels);
        return nil;
    }

    CGContextSetRGBFillColor(bitmapCtx, 1.0, 1.0, 1.0, 1.0);
    CGContextFillRect(bitmapCtx, CGRectMake(0, 0, width, height));
    CGContextDrawImage(bitmapCtx, CGRectMake(0, 0, width, height), cgImage);
    CGContextRelease(bitmapCtx);

    NSInteger bytesPerRow = (width + 7) / 8;
    NSMutableData *out = [NSMutableData dataWithCapacity:(NSUInteger)(bytesPerRow * height + 16)];

    // Center align: ESC a 1
    const uint8_t alignCenter[] = { 0x1B, 0x61, 0x01 };
    [out appendBytes:alignCenter length:sizeof(alignCenter)];

    // GS v 0 m xL xH yL yH (normal raster bit image)
    const uint8_t header[] = {
        0x1D, 0x76, 0x30, 0x00,
        (uint8_t)(bytesPerRow & 0xFF),
        (uint8_t)((bytesPerRow >> 8) & 0xFF),
        (uint8_t)(height & 0xFF),
        (uint8_t)((height >> 8) & 0xFF),
    };
    [out appendBytes:header length:sizeof(header)];

    uint8_t *rowBuf = (uint8_t *)calloc((size_t)bytesPerRow, 1);
    if (!rowBuf) {
        free(pixels);
        return nil;
    }

    for (NSInteger y = 0; y < height; y++) {
        memset(rowBuf, 0, (size_t)bytesPerRow);
        for (NSInteger x = 0; x < width; x++) {
            size_t idx = ((size_t)y * (size_t)width + (size_t)x) * 4;
            uint8_t r = pixels[idx];
            uint8_t g = pixels[idx + 1];
            uint8_t b = pixels[idx + 2];
            uint8_t a = pixels[idx + 3];

            // Blend alpha against white just in case.
            double alpha = (double)a / 255.0;
            double rr = r * alpha + 255.0 * (1.0 - alpha);
            double gg = g * alpha + 255.0 * (1.0 - alpha);
            double bb = b * alpha + 255.0 * (1.0 - alpha);
            double luminance = 0.299 * rr + 0.587 * gg + 0.114 * bb;

            if (luminance < 128.0) {
                rowBuf[x >> 3] |= (uint8_t)(0x80 >> (x & 7));
            }
        }
        [out appendBytes:rowBuf length:(NSUInteger)bytesPerRow];
    }

    free(rowBuf);
    free(pixels);

    // Line feed + reset to left align (ESC a 0)
    const uint8_t footer[] = { 0x0A, 0x1B, 0x61, 0x00 };
    [out appendBytes:footer length:sizeof(footer)];

    return out;
}

#pragma mark - CBCentralManagerDelegate

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    if (central.state != CBManagerStateUnknown && central.state != CBManagerStateResetting) {
        [self flushPendingStateBlocksWithState:central.state];
    }
    if (central.state != CBManagerStatePoweredOn) {
        if (self.isScanning) {
            self.isScanning = NO;
            RCTResponseSenderBlock fail = self.scanErrorCallback;
            self.scanSuccessCallback = nil;
            self.scanErrorCallback = nil;
            if (fail) {
                fail(@[[self errorCodeForCentralState:central.state] ?: @"BLUETOOTH_POWERED_OFF"]);
            }
        }
        if (self.connectingPeripheral || self.quickScanTargetUUID) {
            [self failPendingConnectionWithError:[self errorCodeForCentralState:central.state] ?: @"BLUETOOTH_POWERED_OFF"];
        }
        self.connectedPeripheral = nil;
        self.writeCharacteristic = nil;
        [self failAllQueuedWritesWithError:@"PRINTER_NOT_CONNECTED"];
    }
}

- (void)centralManager:(CBCentralManager *)central
 didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary<NSString *, id> *)advertisementData
                  RSSI:(NSNumber *)RSSI {
    NSString *uuidUpper = peripheral.identifier.UUIDString.uppercaseString;
    if (uuidUpper.length > 0) {
        self.discoveredPeripherals[uuidUpper] = peripheral;
    }

    // If a reconnect quick-scan is waiting for this UUID, connect immediately.
    if (self.quickScanTargetUUID && [uuidUpper isEqualToString:self.quickScanTargetUUID]) {
        [self beginConnectToPeripheral:peripheral];
        return;
    }

    if (!self.isScanning) {
        return;
    }

    BOOL isKnownPrinter = NO;
    NSArray<CBUUID *> *advServices = advertisementData[CBAdvertisementDataServiceUUIDsKey];
    NSSet<NSString *> *knownSet = [RNBLEPrinter knownPrinterServiceUUIDStrings];
    for (CBUUID *svcUUID in advServices) {
        if ([knownSet containsObject:svcUUID.UUIDString.uppercaseString]) {
            isKnownPrinter = YES;
            break;
        }
    }

    NSString *localName = advertisementData[CBAdvertisementDataLocalNameKey];
    [self recordDiscoveredPeripheral:peripheral
                        fallbackName:localName
                                rssi:RSSI
                      isKnownPrinter:isKnownPrinter];
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    if (peripheral != self.connectingPeripheral) {
        return;
    }
    peripheral.delegate = self;
    [peripheral discoverServices:nil];
}

- (void)centralManager:(CBCentralManager *)central
didFailToConnectPeripheral:(CBPeripheral *)peripheral
                 error:(nullable NSError *)error {
    if (peripheral != self.connectingPeripheral) {
        return;
    }
    [self failPendingConnectionWithError:error.localizedDescription ?: @"CONNECTION_FAILED"];
}

- (void)centralManager:(CBCentralManager *)central
didDisconnectPeripheral:(CBPeripheral *)peripheral
                 error:(nullable NSError *)error {
    BOOL wasIntentionalDisconnect = (peripheral == self.disconnectingPeripheral);
    if (wasIntentionalDisconnect) {
        self.disconnectingPeripheral = nil;
    }

    // Resume a deferred reconnect that was waiting for the previous disconnect to finish.
    if (peripheral == self.pendingReconnectAfterDisconnect && peripheral == self.connectingPeripheral) {
        self.pendingReconnectAfterDisconnect = nil;
        [self.centralManager connectPeripheral:peripheral options:nil];
        return;
    }

    if (peripheral == self.connectingPeripheral && !wasIntentionalDisconnect) {
        [self failPendingConnectionWithError:error.localizedDescription ?: @"PRINTER_DISCONNECTED"];
    }
    if (peripheral == self.connectedPeripheral) {
        self.connectedPeripheral = nil;
        self.writeCharacteristic = nil;
        [self failAllQueuedWritesWithError:@"PRINTER_NOT_CONNECTED"];
    }
}

#pragma mark - CBPeripheralDelegate

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(nullable NSError *)error {
    if (peripheral != self.connectingPeripheral) {
        return;
    }
    if (error || peripheral.services.count == 0) {
        [self.centralManager cancelPeripheralConnection:peripheral];
        [self failPendingConnectionWithError:error.localizedDescription ?: @"WRITE_CHARACTERISTIC_NOT_FOUND"];
        return;
    }

    NSSet<NSString *> *ignored = [RNBLEPrinter ignoredStandardServiceUUIDStrings];
    NSMutableArray<CBService *> *candidates = [NSMutableArray new];
    for (CBService *service in peripheral.services) {
        if (![ignored containsObject:service.UUID.UUIDString.uppercaseString]) {
            [candidates addObject:service];
        }
    }

    if (candidates.count == 0) {
        [self.centralManager cancelPeripheralConnection:peripheral];
        [self failPendingConnectionWithError:@"WRITE_CHARACTERISTIC_NOT_FOUND"];
        return;
    }

    self.pendingServiceDiscoveryCount = (NSInteger)candidates.count;
    for (CBService *service in candidates) {
        [peripheral discoverCharacteristics:nil forService:service];
    }
}

- (void)peripheral:(CBPeripheral *)peripheral
didDiscoverCharacteristicsForService:(CBService *)service
             error:(nullable NSError *)error {
    if (peripheral != self.connectingPeripheral) {
        return;
    }

    if (!error && service.characteristics.count > 0) {
        NSSet<NSString *> *knownWriteSet = [RNBLEPrinter knownPrinterWriteCharacteristicUUIDStrings];
        for (CBCharacteristic *ch in service.characteristics) {
            BOOL canWriteNoResp = (ch.properties & CBCharacteristicPropertyWriteWithoutResponse) != 0;
            BOOL canWriteResp = (ch.properties & CBCharacteristicPropertyWrite) != 0;
            if (!canWriteNoResp && !canWriteResp) {
                continue;
            }

            if ([knownWriteSet containsObject:ch.UUID.UUIDString.uppercaseString]) {
                if (!self.bestKnownWriteChar ||
                    (canWriteNoResp && (self.bestKnownWriteChar.properties & CBCharacteristicPropertyWriteWithoutResponse) == 0)) {
                    self.bestKnownWriteChar = ch;
                }
            } else {
                if (!self.fallbackWriteChar ||
                    (canWriteNoResp && (self.fallbackWriteChar.properties & CBCharacteristicPropertyWriteWithoutResponse) == 0)) {
                    self.fallbackWriteChar = ch;
                }
            }
        }
    }

    self.pendingServiceDiscoveryCount -= 1;
    if (self.pendingServiceDiscoveryCount <= 0) {
        CBCharacteristic *chosen = self.bestKnownWriteChar ?: self.fallbackWriteChar;
        if (chosen) {
            [self completePendingConnectionWithPeripheral:peripheral characteristic:chosen];
        } else {
            [self.centralManager cancelPeripheralConnection:peripheral];
            [self failPendingConnectionWithError:@"WRITE_CHARACTERISTIC_NOT_FOUND"];
        }
    }
}

- (void)peripheral:(CBPeripheral *)peripheral
didWriteValueForCharacteristic:(CBCharacteristic *)characteristic
             error:(nullable NSError *)error {
    if (peripheral != self.connectedPeripheral) {
        return;
    }
    if (error) {
        RNBLEWriteJob *job = self.writeQueue.firstObject;
        if (job && !job.errorReported && job.errorCallback) {
            job.errorReported = YES;
            job.errorCallback(@[error.localizedDescription ?: @"WRITE_FAILED"]);
        }
        if (self.writeQueue.count > 0) {
            [self.writeQueue removeObjectAtIndex:0];
        }
    }
    [self processNextChunk];
}

- (void)peripheralIsReadyToSendWriteWithoutResponse:(CBPeripheral *)peripheral {
    if (peripheral != self.connectedPeripheral) {
        return;
    }
    if (self.waitingForReadyToSend) {
        self.waitingForReadyToSend = NO;
        self.writeWatchdogToken += 1;
        [self processNextChunk];
    }
}

@end
