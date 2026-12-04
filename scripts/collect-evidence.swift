import Foundation
// 用法：swift scripts/collect-evidence.swift [measure]   触发 Classic Companion 采集证据并写入报告文件。
// 只对开发版（debug 构建）有效：发布版不听这个通知，从诊断窗口采集。
let obj: String? = CommandLine.arguments.dropFirst().first
DistributedNotificationCenter.default().postNotificationName(.init("local.classiccompanion.collectEvidence"), object: obj, userInfo: nil, deliverImmediately: true)
