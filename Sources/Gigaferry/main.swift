import AppKit

// Test switches were renamed CLOUDFERRY_* → GIGAFERRY_*. A test runner that still sets only the old names
// would otherwise start this build on the real queue, settings and drives: refuse instead.
do {
    let env = ProcessInfo.processInfo.environment
    if (env["GIGAFERRY_DATA_DIR"] ?? "").isEmpty, env.keys.contains(where: { $0.hasPrefix("CLOUDFERRY_") }) {
        FileHandle.standardError.write(Data("Refusing to start: CLOUDFERRY_* test settings found; this build reads GIGAFERRY_* (set GIGAFERRY_DATA_DIR).\n".utf8))
        exit(2)
    }
}

// Self-test worker for the big-file kill -9 test (BigSelfTest.swift): no window, no queue, test data folder only
BigWorker.runIfRequested()

// Self-test: monospaced fonts are kept and never nil (MonoFontsSelfTest.swift); touches no data
if ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST_FONTS"] != nil {
    MainActor.assumeIsolated { MonoFontsSelfTest.run() }
}

// 构建期图标生成：由已编译的二进制渲染 iconset（绕开 swift 解释器的 Xcode 许可限制）
if let iconDir = ProcessInfo.processInfo.environment["GIGAFERRY_MAKEICON"] {
    writeIconset(to: iconDir)
    exit(0)
}

// 调试：把菜单栏模板图标的 4 种状态渲染成 PNG（36px），用于检查
if let dir = ProcessInfo.processInfo.environment["GIGAFERRY_MAKEGLYPHS"] {
    MainActor.assumeIsolated {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for (name, st) in [("idle", MenuBarState.idle), ("active", .active), ("paused", .paused), ("failed", .failed)] {
            guard let img = menuBarGlyph(st),
                  let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 36, pixelsHigh: 36, bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                             bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            img.draw(in: NSRect(x: 0, y: 0, width: 36, height: 36))
            NSGraphicsContext.restoreGraphicsState()
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
        }
    }
    exit(0)
}

// 可选：用环境变量覆盖启动语言（不写入偏好设置）
if let l = ProcessInfo.processInfo.environment["GIGAFERRY_LANG"], let lang = Language(code: l) {
    Loc.current = lang
    Loc.overridden = true
}
// Languages from a translation file: read it in the background while the window is being built
if !Loc.current.isBuiltIn { Translator.shared.preload(Loc.current) }
CardPickerLab.runIfRequested()   // card content picker self-test / snapshots (GIGAFERRY_SELFTEST_PICKER etc.); no-op otherwise

// 只允许一个 Gigaferry 在跑：两个实例会读写同一个队列文件，同一个任务会被传两遍，界面也会互相拖慢
// （2026-11 实际发生过：重启后 /Applications 里的和开发目录里的各开了一个）。
// 用文件锁而不是查进程列表：两个同时启动也只有一个能拿到锁；进程退出/崩溃时系统自动释放。
// 测试用 GIGAFERRY_DATA_DIR 时锁文件在测试目录里，不会和正在用的 App 冲突。
if !SingleInstance.acquire() {
    // A newer copy (e.g. 1.6 opened from its disk image while 1.5 is still running — possibly still under its earlier name, same bundle id) starts far enough
    // to ask whether to quit the old copy and continue (AppDelegate → AppMover.resolveTakeover); until then it
    // touches no queue, settings or rclone. Same or older version: just bring the running copy forward.
    if let older = AppMover.olderRunningCopy() {
        AppMover.pendingTakeover = older
    } else {
        SingleInstance.wakeRunningCopy()
        exit(0)
    }
}

// Gigaferry remembers its own window frame and page; it doesn't use macOS window restoration. Without this, any
// abnormal exit (a crash, a force quit) makes the next launch stop at "reopen windows?" before anything loads —
// with transfers waiting behind an alert. Registration domain only: nothing is written to the user's preferences.
UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true, "NSQuitAlwaysKeepsWindows": false])

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
}
