#!/usr/bin/env swift
// Measure idle CPU%, phys_footprint (Activity Monitor "Memory"), and wakeups/s
// of the running /Applications/Notchi.app process over a sampling window using
// proc_pid_rusage (RUSAGE_INFO_V4).
//
// Usage:
//   swift scripts/bench-idle.swift [--duration 60] [--warmup 3] [--interval 5]
//                                  [--max-cpu 1.0] [--max-mem 150] [--pid <pid>]

import Darwin
import Foundation

struct Config {
    var duration: Double = 60
    var warmup: Double = 3
    var interval: Double = 5
    var maxCPU: Double?
    var maxMemMB: Double?
    var pid: pid_t?
}

func parseArgs() -> Config {
    var cfg = Config()
    let args = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < args.count {
        let arg = args[i]
        func nextDouble(_ flag: String) -> Double {
            i += 1
            guard i < args.count, let v = Double(args[i]) else {
                fputs("error: \(flag) requires a number\n", stderr)
                exit(2)
            }
            return v
        }
        switch arg {
        case "--duration": cfg.duration = max(1, nextDouble(arg))
        case "--warmup": cfg.warmup = max(0, nextDouble(arg))
        case "--interval": cfg.interval = max(0.5, nextDouble(arg))
        case "--max-cpu": cfg.maxCPU = nextDouble(arg)
        case "--max-mem": cfg.maxMemMB = nextDouble(arg)
        case "--pid":
            i += 1
            guard i < args.count, let p = Int32(args[i]) else {
                fputs("error: --pid requires an integer\n", stderr)
                exit(2)
            }
            cfg.pid = p
        case "-h", "--help":
            print("""
            Usage: swift scripts/bench-idle.swift [options]
              --duration <sec>   Measurement window in seconds (default: 60)
              --warmup <sec>     Warmup settle time before measuring (default: 3)
              --interval <sec>   Intermediate sample cadence in seconds (default: 5)
              --max-cpu <pct>    Fail (exit 1) if average CPU% exceeds threshold
              --max-mem <mb>     Fail (exit 1) if peak phys_footprint MB exceeds threshold
              --pid <pid>        Target PID (default: /Applications/Notchi.app)
            """)
            exit(0)
        default:
            fputs("error: unknown argument \(arg)\n", stderr)
            exit(2)
        }
        i += 1
    }
    return cfg
}

func findNotchiPID() -> pid_t? {
    let targetPrefix = "/Applications/Notchi.app/Contents/MacOS/"
    let bufSize = proc_listallpids(nil, 0)
    guard bufSize > 0 else { return nil }
    var pids = [pid_t](repeating: 0, count: Int(bufSize))
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
    guard count > 0 else { return nil }

    var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    for pid in pids.prefix(Int(count)) where pid > 0 {
        let len = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        if len > 0 {
            let path = String(cString: pathBuf)
            if path.hasPrefix(targetPrefix) {
                return pid
            }
        }
    }
    return nil
}

func readRUsage(_ pid: pid_t) -> rusage_info_v4? {
    var info = rusage_info_v4()
    let rc = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rptr in
            proc_pid_rusage(pid, RUSAGE_INFO_V4, rptr)
        }
    }
    guard rc == 0 else { return nil }
    return info
}

func machTicksToSeconds(_ ticks: UInt64, timebase: mach_timebase_info_data_t) -> Double {
    let nanos = Double(ticks) * Double(timebase.numer) / Double(timebase.denom)
    return nanos / 1_000_000_000.0
}

func formatMB(_ bytes: UInt64) -> Double {
    Double(bytes) / (1024.0 * 1024.0)
}

let cfg = parseArgs()

var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)

guard let pid = cfg.pid ?? findNotchiPID() else {
    fputs("error: /Applications/Notchi.app is not running (or cannot be inspected)\n", stderr)
    exit(2)
}

var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
let procPath = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0
    ? String(cString: pathBuf) : "pid \(pid)"

print("Target: \(procPath) (pid \(pid))")
if cfg.warmup > 0 {
    print(String(format: "Warmup: %.1fs (leave Notchi closed and idle)...", cfg.warmup))
    fflush(stdout)
    Thread.sleep(forTimeInterval: cfg.warmup)
}

guard let startUsage = readRUsage(pid) else {
    fputs("error: failed to read rusage for pid \(pid) (errno \(errno))\n", stderr)
    exit(2)
}
let startWall = ProcessInfo.processInfo.systemUptime

var prevUsage = startUsage
var prevWall = startWall
var peakMemBytes = startUsage.ri_phys_footprint
var peakSliceCPU = 0.0
var endUsage = startUsage
var endWall = startWall

print(String(format: "Sampling for %.0fs (interval %.1fs)...", cfg.duration, cfg.interval))
fflush(stdout)

while true {
    let elapsed = ProcessInfo.processInfo.systemUptime - startWall
    let remaining = cfg.duration - elapsed
    if remaining <= 0.05 { break }
    Thread.sleep(forTimeInterval: min(cfg.interval, remaining))

    guard let cur = readRUsage(pid) else {
        fputs("error: target process \(pid) exited during measurement\n", stderr)
        exit(2)
    }
    let now = ProcessInfo.processInfo.systemUptime
    let dt = max(0.001, now - prevWall)

    let dUser = cur.ri_user_time &- prevUsage.ri_user_time
    let dSys = cur.ri_system_time &- prevUsage.ri_system_time
    let sliceCPU = machTicksToSeconds(dUser &+ dSys, timebase: timebase) / dt * 100.0
    let dIdleWk = Double(cur.ri_pkg_idle_wkups &- prevUsage.ri_pkg_idle_wkups) / dt
    let dIntrWk = Double(cur.ri_interrupt_wkups &- prevUsage.ri_interrupt_wkups) / dt
    let memMB = formatMB(cur.ri_phys_footprint)

    if cur.ri_phys_footprint > peakMemBytes { peakMemBytes = cur.ri_phys_footprint }
    if sliceCPU > peakSliceCPU { peakSliceCPU = sliceCPU }

    print(String(
        format: "  [%5.1fs] cpu=%5.2f%%  mem=%6.1f MB  idle_wk=%5.1f/s  intr_wk=%5.1f/s",
        now - startWall, sliceCPU, memMB, dIdleWk, dIntrWk
    ))
    fflush(stdout)

    prevUsage = cur
    prevWall = now
    endUsage = cur
    endWall = now
}

let totalWall = max(0.001, endWall - startWall)
let totalUserSec = machTicksToSeconds(endUsage.ri_user_time &- startUsage.ri_user_time, timebase: timebase)
let totalSysSec = machTicksToSeconds(endUsage.ri_system_time &- startUsage.ri_system_time, timebase: timebase)
let avgCPU = (totalUserSec + totalSysSec) / totalWall * 100.0
let startMemMB = formatMB(startUsage.ri_phys_footprint)
let endMemMB = formatMB(endUsage.ri_phys_footprint)
let peakMemMB = formatMB(peakMemBytes)
let avgIdleWk = Double(endUsage.ri_pkg_idle_wkups &- startUsage.ri_pkg_idle_wkups) / totalWall
let avgIntrWk = Double(endUsage.ri_interrupt_wkups &- startUsage.ri_interrupt_wkups) / totalWall

print("")
print("=== Idle Benchmark Summary (\(String(format: "%.1fs", totalWall))) ===")
print(String(format: "  CPU avg:        %.2f%% (user %.2f%% + sys %.2f%%, peak slice %.2f%%)",
             avgCPU, totalUserSec / totalWall * 100.0, totalSysSec / totalWall * 100.0, peakSliceCPU))
print(String(format: "  phys_footprint: %.1f MB -> %.1f MB (peak %.1f MB)",
             startMemMB, endMemMB, peakMemMB))
print(String(format: "  Wakeups:        %.1f idle/s, %.1f interrupt/s",
             avgIdleWk, avgIntrWk))

var failed = false
if let maxCPU = cfg.maxCPU, avgCPU > maxCPU {
    fputs(String(format: "FAIL: avg CPU %.2f%% > budget %.2f%%\n", avgCPU, maxCPU), stderr)
    failed = true
}
if let maxMem = cfg.maxMemMB, peakMemMB > maxMem {
    fputs(String(format: "FAIL: peak phys_footprint %.1f MB > budget %.1f MB\n", peakMemMB, maxMem), stderr)
    failed = true
}
exit(failed ? 1 : 0)
