//
//  VirtualTrackpadIdentity.swift
//  Mos
//  为 phased 输出提供 sender 身份的虚拟 Magic Trackpad 2
//

import Foundation
import IOKit
import os
#if canImport(CoreHID)
import CoreHID
#endif

/// Provides a shared Magic Trackpad 2 sender for phased CGEvents.
/// Users of the device retain and release it on the main thread. The sender is safe to read on any thread.
final class VirtualTrackpadIdentity {

    static let shared = VirtualTrackpadIdentity()

    private var lock = os_unfair_lock_s()
    private var _sender: Int64?
    /// 每次创建或销毁递增, 用于丢弃过期的异步创建结果
    private var generation = 0
    /// HIDVirtualDevice 实例; 释放引用即从注册表移除设备
    private var device: AnyObject?
    private var retainCount = 0

    /// 虚拟设备 AppleMultitouchDevice 的注册表 ID, 由内核分配; 设备未就绪时为 nil
    var sender: Int64? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return _sender
    }

    func retain() {
        retainCount += 1
        if retainCount == 1 { create() }
    }

    func release() {
        guard retainCount > 0 else { return }
        retainCount -= 1
        if retainCount == 0 { destroy() }
    }

    private func setSender(_ value: Int64?, ifGeneration expected: Int) {
        os_unfair_lock_lock(&lock)
        if generation == expected { _sender = value }
        os_unfair_lock_unlock(&lock)
    }

    private func create() {
        guard #available(macOS 15.0, *) else { return }
        #if canImport(CoreHID)
        os_unfair_lock_lock(&lock)
        generation += 1
        let current = generation
        os_unfair_lock_unlock(&lock)

        guard let created = HIDVirtualDevice(properties: VirtualTrackpadDescriptor.properties) else {
            NSLog("VirtualTrackpadIdentity: HIDVirtualDevice creation failed (missing com.apple.developer.hid.virtual.device?)")
            borrowExistingTrackpadSender(ifGeneration: current)
            return
        }
        os_unfair_lock_lock(&lock)
        device = created
        os_unfair_lock_unlock(&lock)

        Task { [weak self] in
            await created.activate(delegate: VirtualTrackpadDescriptor.Delegate())
            // AppleMultitouchDevice 在驱动完成特性报文握手后才出现
            for _ in 0..<50 {
                if let id = Self.multitouchDeviceID() {
                    self?.setSender(id, ifGeneration: current)
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            self?.borrowExistingTrackpadSender(ifGeneration: current)
            NSLog("VirtualTrackpadIdentity: AppleMultitouchDevice did not appear")
        }
        #endif
    }

    /// 不受限 entitlement 的本地后备: 借用本机已有 AppleMultitouchDevice 的 sender.
    /// 只有触控板类设备的 sender 可用; 无触控板时仍然降级. 正常带 entitlement 的构建
    /// 会先创建虚拟设备, 不会走到这里.
    private func borrowExistingTrackpadSender(ifGeneration expected: Int) {
        guard let borrowed = Self.borrowedMultitouchDeviceID() else { return }
        NSLog("VirtualTrackpadIdentity: falling back to an existing trackpad sender")
        setSender(borrowed, ifGeneration: expected)
    }

    private func destroy() {
        os_unfair_lock_lock(&lock)
        generation += 1
        _sender = nil
        device = nil
        os_unfair_lock_unlock(&lock)
    }

    /// 查找序列号与 Mos 虚拟设备一致的 AppleMultitouchDevice
    static func multitouchDeviceID() -> Int64? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMasterPortDefault, IOServiceMatching("AppleMultitouchDevice"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        var result: Int64?
        var service = IOIteratorNext(iterator)
        while service != 0 {
            let serial = IORegistryEntryCreateCFProperty(service, "SerialNumber" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            var entry: UInt64 = 0
            if result == nil, serial == VirtualTrackpadDescriptor.serialNumber,
               IORegistryEntryGetRegistryEntryID(service, &entry) == KERN_SUCCESS {
                result = Int64(bitPattern: entry)
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return result
    }

    /// 查找本机已有的物理/内置 AppleMultitouchDevice 注册表 ID (排除 Mos 自己的虚拟设备).
    /// 优先内置触控板, 因为它不会像外接触控板那样被断开.
    static func borrowedMultitouchDeviceID() -> Int64? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMasterPortDefault, IOServiceMatching("AppleMultitouchDevice"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        var internalID: Int64?
        var fallbackID: Int64?
        var service = IOIteratorNext(iterator)
        while service != 0 {
            let serial = IORegistryEntryCreateCFProperty(service, "SerialNumber" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            let product = IORegistryEntryCreateCFProperty(service, "Product" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            var entry: UInt64 = 0
            if serial != VirtualTrackpadDescriptor.serialNumber,
               IORegistryEntryGetRegistryEntryID(service, &entry) == KERN_SUCCESS {
                let id = Int64(bitPattern: entry)
                if let product, product.localizedCaseInsensitiveContains("internal") {
                    internalID = id
                } else if fallbackID == nil {
                    fallbackID = id
                }
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return internalID ?? fallbackID
    }
}
