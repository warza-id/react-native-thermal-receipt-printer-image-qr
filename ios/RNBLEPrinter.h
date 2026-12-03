//
//  RNBLEPrinter.h
//  RNThermalReceiptPrinter
//
//  Native CoreBluetooth BLE driver for thermal receipt & label printers on iOS/iPadOS.
//

#pragma once
#ifndef RNBLEPrinter_h
#define RNBLEPrinter_h

#if __has_include(<React/RCTBridgeModule.h>)
#import <React/RCTBridgeModule.h>
#elif __has_include("RCTBridgeModule.h")
#import "RCTBridgeModule.h"
#else
#import "React/RCTBridgeModule.h"
#endif

#import <CoreBluetooth/CoreBluetooth.h>
#import <UIKit/UIKit.h>

@interface RNBLEPrinter : NSObject <RCTBridgeModule, CBCentralManagerDelegate, CBPeripheralDelegate>
@end

#endif /* RNBLEPrinter_h */
