import Foundation
@testable import MacFSCore

struct SkipTest: Error, CustomStringConvertible {
    let description: String
    init(_ reason: String) { self.description = reason }
}

/// Locates e2fsprogs helper tools (Homebrew or MacPorts installs).
enum E2Tools {
    static let searchPaths = [
        "/opt/homebrew/opt/e2fsprogs/sbin",
        "/usr/local/opt/e2fsprogs/sbin",
    ]

    static func path(_ name: String) -> String? {
        for dir in searchPaths {
            let p = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        // Fall back to PATH lookup.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        proc.arguments = [name]
        let pipe = Pipe()
        proc.standardOutput = pipe
        try? proc.run()
        proc.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !out.isEmpty, FileManager.default.isExecutableFile(atPath: out) { return out }
        return nil
    }

    @discardableResult
    static func run(_ tool: String, _ args: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        guard let exe = path(tool) else {
            throw SkipTest("\(tool) not available")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (proc.terminationStatus, out, err)
    }

    static func available(_ tool: String) -> Bool {
        return path(tool) != nil
    }
}

enum TestFS {
    /// Creates a fresh temp directory for test artifacts.
    static func makeTempDir(_ name: String = "macfs-test") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Creates an ext image with the given mke2fs flavor, optionally populated
    /// from a root directory tree.
    @discardableResult
    static func makeExtImage(dir: URL, name: String, type: String, sizeMB: Int,
                             blockSize: Int? = nil, label: String? = nil,
                             rootDir: URL? = nil, extraArgs: [String] = []) throws -> URL {
        let img = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: img.path, contents: nil)
        let fh = try FileHandle(forWritingTo: img)
        try fh.truncate(atOffset: UInt64(sizeMB) * 1024 * 1024)
        try fh.close()
        var args = ["-t", type, "-q", "-F"]
        if let bs = blockSize { args += ["-b", String(bs)] }
        if let l = label { args += ["-L", l] }
        if let r = rootDir { args += ["-d", r.path] }
        args += extraArgs
        args.append(img.path)
        let res = try E2Tools.run("mke2fs", args)
        if res.status != 0 {
            throw NSError(domain: "mke2fs", code: Int(res.status), userInfo: [NSLocalizedDescriptionKey: res.stderr])
        }
        return img
    }

    static func e2fsckClean(_ img: URL) throws -> Bool {
        let res = try E2Tools.run("e2fsck", ["-fn", img.path])
        return res.status == 0
    }
}
