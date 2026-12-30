import Foundation
import Darwin

/// Random access block storage backing a filesystem. Both regular files (disk
/// image files used in tests) and raw devices (`/dev/diskXsY`, `/dev/rdiskXsY`)
/// are supported.
public protocol BlockDevice: AnyObject {
    /// Total size in bytes.
    var byteSize: UInt64 { get }
    /// Device sector size used for I/O alignment.
    var sectorSize: Int { get }
    /// Whether the device was opened for writing.
    var isWritable: Bool { get }

    /// Reads `length` bytes starting at `offset`. Throws on short reads / errors.
    func read(offset: UInt64, length: Int) throws -> Data
    /// Writes `data` at `offset`. Throws if the device is read-only.
    func write(offset: UInt64, data: Data) throws
    func sync() throws
    func close()
}

/// In-memory block device, handy for tests and synthetic images.
public final class MemoryBlockDevice: BlockDevice {
    private var storage: Data
    public let sectorSize: Int = 1
    public let isWritable: Bool = true

    public init(data: Data) {
        self.storage = data
    }

    public init(size: Int) {
        self.storage = Data(count: size)
    }

    public var byteSize: UInt64 { UInt64(storage.count) }

    public func read(offset: UInt64, length: Int) throws -> Data {
        guard length >= 0, offset <= UInt64(storage.count), offset + UInt64(length) <= UInt64(storage.count) else {
            throw FSError.io("read out of bounds (offset \(offset), length \(length), size \(storage.count))")
        }
        let start = storage.index(storage.startIndex, offsetBy: Int(offset))
        let end = storage.index(start, offsetBy: length)
        return Data(storage[start..<end])
    }

    public func write(offset: UInt64, data: Data) throws {
        guard offset <= UInt64(storage.count), offset + UInt64(data.count) <= UInt64(storage.count) else {
            throw FSError.io("write out of bounds (offset \(offset), length \(data.count), size \(storage.count))")
        }
        let start = storage.index(storage.startIndex, offsetBy: Int(offset))
        let end = storage.index(start, offsetBy: data.count)
        storage.replaceSubrange(start..<end, with: data)
    }

    public func sync() throws {}
    public func close() {}

    public var data: Data { storage }
}

/// File / device backed block device using pread/pwrite. Reads and writes are
/// automatically aligned to the device sector size.
public final class FileBlockDevice: BlockDevice {
    private let fd: Int32
    private var closed = false
    public let byteSize: UInt64
    public let sectorSize: Int
    public let isWritable: Bool
    private let lock = NSLock()

    public init(path: String, writable: Bool) throws {
        var flags = O_RDONLY
        if writable { flags = O_RDWR }
        let fd = open(path, flags)
        if fd < 0 {
            let err = errno
            throw FSError(err, "Cannot open \(path): \(String(cString: strerror(err)))")
        }
        self.fd = fd
        self.isWritable = writable

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw FSError(err, "fstat failed on \(path)")
        }

        if (st.st_mode & S_IFMT) == S_IFREG {
            self.byteSize = UInt64(st.st_size)
            self.sectorSize = 1
        } else {
            var sector: UInt32 = 0
            if ioctl(fd, 0x4004_6418 /* DKIOCGETBLOCKSIZE */, &sector) == 0, sector > 0 {
                self.sectorSize = Int(sector)
            } else {
                self.sectorSize = 512
            }
            var count: UInt64 = 0
            if ioctl(fd, 0x4008_6419 /* DKIOCGETBLOCKCOUNT */, &count) == 0 {
                self.byteSize = count * UInt64(self.sectorSize)
            } else {
                let end = lseek(fd, 0, SEEK_END)
                _ = lseek(fd, 0, SEEK_SET)
                self.byteSize = end > 0 ? UInt64(end) : 0
            }
        }
    }

    deinit {
        if !closed { Darwin.close(fd) }
    }

    public func read(offset: UInt64, length: Int) throws -> Data {
        guard length >= 0 else { throw FSError.invalid }
        if length == 0 { return Data() }
        guard offset <= byteSize, offset + UInt64(length) <= byteSize else {
            throw FSError.io("read past end of device (offset \(offset), length \(length), size \(byteSize))")
        }
        let align = sectorSize
        let alignedOffset = align > 1 ? (offset / UInt64(align)) * UInt64(align) : offset
        let delta = Int(offset - alignedOffset)
        let alignedLength = align > 1 ? ((delta + length + align - 1) / align) * align : length

        var buffer = [UInt8](repeating: 0, count: alignedLength)
        var done = 0
        while done < alignedLength {
            let n = pread(fd, &buffer[done], alignedLength - done, off_t(alignedOffset) + off_t(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw FSError(errno, "pread failed: \(String(cString: strerror(errno)))")
            }
            if n == 0 { break }
            done += n
        }
        if done < delta + length {
            throw FSError.io("short read (wanted \(delta + length), got \(done))")
        }
        return Data(buffer[delta..<(delta + length)])
    }

    public func write(offset: UInt64, data: Data) throws {
        guard isWritable else { throw FSError.readOnly }
        if data.isEmpty { return }
        guard offset + UInt64(data.count) <= byteSize else {
            throw FSError.io("write past end of device")
        }
        lock.lock()
        defer { lock.unlock() }
        let align = sectorSize
        if align <= 1 || offset % UInt64(align) == 0 && data.count % align == 0 {
            try pwriteAll(offset: offset, data: data)
        } else {
            let alignedOffset = (offset / UInt64(align)) * UInt64(align)
            let delta = Int(offset - alignedOffset)
            let alignedLength = ((delta + data.count + align - 1) / align) * align
            var buffer = try read(offset: alignedOffset, length: alignedLength)
            let start = buffer.index(buffer.startIndex, offsetBy: delta)
            buffer.replaceSubrange(start..<buffer.index(start, offsetBy: data.count), with: data)
            try pwriteAll(offset: alignedOffset, data: buffer)
        }
    }

    private func pwriteAll(offset: UInt64, data: Data) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var done = 0
            while done < raw.count {
                let n = pwrite(fd, base + done, raw.count - done, off_t(offset) + off_t(done))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FSError(errno, "pwrite failed: \(String(cString: strerror(errno)))")
                }
                done += n
            }
        }
    }

    public func sync() throws {
        if isWritable && fsync(fd) != 0 {
            throw FSError(errno, "fsync failed")
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if !closed {
            closed = true
            Darwin.close(fd)
        }
    }
}
