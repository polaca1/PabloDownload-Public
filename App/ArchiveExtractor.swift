#if os(macOS)
import Foundation
import Darwin

/// Mac-only, read-only system libarchive parser. Never invokes a shell or its disk writer.
enum ArchiveExtractor {
    struct Limits {
        var entries = 10_000, depth = 32
        var file: Int64 = 4 * 1024 * 1024 * 1024
        var total: Int64 = 8 * 1024 * 1024 * 1024
        var reserve: Int64 = 1024 * 1024 * 1024
        var ratio: Int64 = 200
        var ratioFloor: Int64 = 16 * 1024 * 1024
    }
    struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }
    private enum Format { case zip, tar, gzipTar }
    private static func format(_ u: URL) -> Format? {
        let n = u.lastPathComponent.lowercased()
        if n.hasSuffix(".zip") { return .zip }
        if n.hasSuffix(".tar") { return .tar }
        if n.hasSuffix(".tar.gz") || n.hasSuffix(".tgz") { return .gzipTar }
        return nil
    }
    static func supports(_ url: URL) -> Bool { format(url) != nil && (try? Reader()) != nil }

    private typealias P = OpaquePointer
    private typealias F0 = @convention(c) () -> P?
    private typealias F1 = @convention(c) (P?) -> Int32
    private typealias Open = @convention(c) (P?, Int32, Int) -> Int32
    private typealias Next = @convention(c) (P?, UnsafeMutablePointer<P?>?) -> Int32
    private typealias Path = @convention(c) (P?) -> UnsafePointer<CChar>?
    private typealias FileType = @convention(c) (P?) -> UInt32
    private typealias Size = @convention(c) (P?) -> Int64
    private typealias Read = @convention(c) (P?, UnsafeMutableRawPointer?, Int) -> Int
    private final class Reader {
        let lib: UnsafeMutableRawPointer
        let make: F0, free: F1, zip: F1, tar: F1, gzip: F1, none: F1, open: Open, next: Next
        let path: Path, symlink: Path, hardlink: Path, type: FileType, size: Size, sizeSet: F1, encrypted: F1, sparse: F1, read: Read
        init() throws {
            guard let l = dlopen("/usr/lib/libarchive.2.dylib", RTLD_LOCAL | RTLD_NOW) else { throw Failure(detail: "Lector de archivos del sistema no disponible.") }
            func sym<T>(_ name: String, _ type: T.Type) throws -> T {
                guard let p = dlsym(l, name) else { throw Failure(detail: "Lector del sistema incompatible.") }
                return unsafeBitCast(p, to: T.self)
            }
            do {
                make = try sym("archive_read_new", F0.self); free = try sym("archive_read_free", F1.self)
                zip = try sym("archive_read_support_format_zip", F1.self); tar = try sym("archive_read_support_format_tar", F1.self)
                gzip = try sym("archive_read_support_filter_gzip", F1.self); none = try sym("archive_read_support_filter_none", F1.self)
                open = try sym("archive_read_open_fd", Open.self); next = try sym("archive_read_next_header", Next.self)
                path = try sym("archive_entry_pathname_utf8", Path.self)
                symlink = try sym("archive_entry_symlink", Path.self); hardlink = try sym("archive_entry_hardlink", Path.self)
                type = try sym("archive_entry_filetype", FileType.self); size = try sym("archive_entry_size", Size.self)
                sizeSet = try sym("archive_entry_size_is_set", F1.self); encrypted = try sym("archive_entry_is_encrypted", F1.self)
                sparse = try sym("archive_entry_sparse_count", F1.self); read = try sym("archive_read_data", Read.self)
                lib = l
            } catch { dlclose(l); throw error }
        }
        deinit { dlclose(lib) }
    }
    private struct Identity: Equatable {
        let dev: dev_t; let ino: ino_t
        init(_ s: stat) { dev = s.st_dev; ino = s.st_ino }
    }
    private struct Node {
        let original: String, path: [String], directory: Bool, identity: Identity
        var explicit: Bool
    }
    private static func status(_ fd: Int32) throws -> stat {
        var s = stat()
        guard fstat(fd, &s) == 0 else { throw Failure(detail: "No se pudo verificar el archivo.") }
        return s
    }
    private static func directoryFD(_ url: URL) throws -> Int32 {
        guard url.isFileURL, url.path.hasPrefix("/") else { throw Failure(detail: "Destino no local.") }
        let components = url.path.split(separator: "/").map(String.init)
        var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Failure(detail: "No se pudo abrir el destino.") }
        for component in components {
            guard component != ".", component != ".." else { Darwin.close(fd); throw Failure(detail: "Destino ambiguo.") }
            let child = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(fd)
            guard child >= 0 else { throw Failure(detail: "El destino contiene un enlace o no está disponible.") }
            fd = child
        }
        return fd
    }
    private static func parts(_ name: String, directory: Bool, limits: Limits) throws -> [String] {
        var value = name
        if directory && value.hasSuffix("/") { value.removeLast() }
        let raw = value.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let normalized = value.precomposedStringWithCanonicalMapping
        guard !value.isEmpty, value.utf8.count <= 4096, normalized.utf8.count <= 4096,
              raw.count <= limits.depth, !value.contains("\\"), !value.contains(":"),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              raw.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 && $0.precomposedStringWithCanonicalMapping.utf8.count <= 255 })
        else { throw Failure(detail: "El archivo contiene una ruta no segura.") }
        return raw
    }
    private static func key(_ parts: ArraySlice<String>) -> String {
        parts.map { $0.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX")).precomposedStringWithCanonicalMapping }.joined(separator: "/")
    }
    private static func available(_ fd: Int32, reserve: Int64) throws {
        var s = statfs()
        guard fstatfs(fd, &s) == 0 else { throw Failure(detail: "No se pudo comprobar el espacio libre.") }
        let blocks = UInt64(s.f_bavail), block = UInt64(s.f_bsize)
        let (bytes, overflow) = blocks.multipliedReportingOverflow(by: block)
        guard overflow || bytes >= UInt64(reserve) else { throw Failure(detail: "Espacio libre insuficiente para extraer con seguridad.") }
    }
    private static func relativeFD(_ root: Int32, _ path: ArraySlice<String>, nodes: [String: Node]) throws -> Int32 {
        var fd = dup(root)
        guard fd >= 0 else { throw Failure(detail: "No se pudo abrir la carpeta temporal.") }
        var prefix: [String] = []
        for component in path {
            prefix.append(component)
            let child = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(fd)
            guard child >= 0 else { throw Failure(detail: "La carpeta temporal cambió.") }
            guard let expected = nodes[key(prefix[...])], let now = try? status(child), expected.identity == Identity(now) else {
                Darwin.close(child); throw Failure(detail: "La carpeta temporal cambió.")
            }
            fd = child
        }
        return fd
    }
    private static func directoryNames(_ fd: Int32) throws -> Set<String> {
        let copy = dup(fd)
        guard copy >= 0 else { throw Failure(detail: "No se pudo verificar el directorio.") }
        guard let dir = fdopendir(copy) else { Darwin.close(copy); throw Failure(detail: "No se pudo verificar el directorio.") }
        defer { closedir(dir) }
        var result = Set<String>()
        while true {
            errno = 0
            guard let item = readdir(dir) else {
                guard errno == 0 else { throw Failure(detail: "No se pudo verificar el directorio.") }
                break
            }
            var name = item.pointee.d_name
            let capacity = MemoryLayout.size(ofValue: name)
            let text = withUnsafePointer(to: &name) { p in
                p.withMemoryRebound(to: CChar.self, capacity: capacity) {
                    String(validatingUTF8: $0)
                }
            }
            guard let text else { throw Failure(detail: "Nombre temporal no válido.") }
            if text != "." && text != ".." { result.insert(text) }
        }
        return result
    }
    private static func writeAll(_ fd: Int32, _ data: [UInt8], _ count: Int) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < count {
                let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Failure(detail: "No se pudo escribir; comprueba el espacio disponible.") }
                offset += n
            }
        }
    }

    // ZIP's parser normalizes backslashes. Reject unsafe original central/local names
    // before allowing parser output; ZIP64, multidisk and alternate Unicode paths fail closed.
    private static func checkZipNames(_ fd: Int32, size: Int64, limits: Limits) throws {
        func bad() -> Failure { Failure(detail: "ZIP no compatible o nombre original no seguro.") }
        func readAt(_ offset: Int64, _ count: Int) throws -> [UInt8] {
            guard offset >= 0, count >= 0, Int64(count) <= size - offset else { throw bad() }
            var buf = [UInt8](repeating: 0, count: count)
            if count == 0 { return buf }
            let n = buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
            guard n == count else { throw bad() }
            return buf
        }
        func u16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | (Int(b[i+1]) << 8) }
        func u32(_ b: [UInt8], _ i: Int) -> Int64 {
            Int64(b[i]) | (Int64(b[i+1]) << 8) | (Int64(b[i+2]) << 16) | (Int64(b[i+3]) << 24)
        }
        func checkExtra(_ b: [UInt8]) throws {
            var i = 0
            while i < b.count {
                guard i+4 <= b.count else { throw bad() }
                let tag = u16(b,i), len = u16(b,i+2)
                guard i+4+len <= b.count, tag != 0x7075, tag != 0x0001, tag != 0x9901 else { throw bad() }
                i += 4+len
            }
        }
        let count = Int(min(65_557, size)), offset = size - Int64(count)
        guard count >= 22 else { throw bad() }
        let tail = try readAt(offset, count)
        var cursor: Int?
        for i in stride(from: count-22, through: 0, by: -1) {
            if u32(tail,i) == 0x06054b50, i+22+u16(tail,i+20) == count { cursor = i; break }
        }
        guard let e = cursor, u16(tail,e+4) == 0, u16(tail,e+6) == 0,
              u16(tail,e+8) == u16(tail,e+10) else { throw bad() }
        let entries = u16(tail,e+10), length = u32(tail,e+12), start = u32(tail,e+16)
        guard entries > 0, entries < 65535, entries <= limits.entries,
              length < 0xffffffff, start < 0xffffffff, start+length == offset+Int64(e) else { throw bad() }
        var p = start
        for _ in 0..<entries {
            try Task.checkCancellation()
            let h = try readAt(p, 46)
            guard u32(h,0) == 0x02014b50, u16(h,34) == 0, u16(h,8) & 1 == 0 else { throw bad() }
            let nameLength = u16(h,28), extra = u16(h,30), comment = u16(h,32), local = u32(h,42)
            guard nameLength > 0, nameLength <= 4096, local < start,
                  p+46+Int64(nameLength+extra+comment) <= start+length else { throw bad() }
            let n = try readAt(p+46,nameLength)
            guard let name = String(bytes:n, encoding:.utf8), !n.contains(0) else { throw bad() }
            _ = try parts(name, directory:name.hasSuffix("/"), limits:limits)
            try checkExtra(readAt(p+46+Int64(nameLength),extra))
            let l = try readAt(local,30)
            let localN = u16(l,26), localE = u16(l,28)
            guard u32(l,0) == 0x04034b50, u16(l,6) == u16(h,8), localN == nameLength,
                  local+30+Int64(localN+localE) <= start,
                  try readAt(local+30,localN) == n else { throw bad() }
            try checkExtra(readAt(local+30+Int64(localN),localE))
            p += 46+Int64(nameLength+extra+comment)
        }
        guard p == start+length, lseek(fd,0,SEEK_SET) == 0 else { throw bad() }
    }

    static func extract(_ source: URL, to destination: URL) throws -> URL {
        try extract(source, to: destination, limits: Limits())
    }
    static func extract(_ source: URL, to destination: URL, limits: Limits) throws -> URL {
        guard let format = format(source), source.isFileURL, limits.entries > 0, limits.file > 0, limits.total > 0, limits.reserve >= 0, limits.ratio > 0 else { throw Failure(detail: "Formato no compatible.") }
        let inputParent = try directoryFD(source.deletingLastPathComponent())
        defer { Darwin.close(inputParent) }
        let input = openat(inputParent, source.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard input >= 0 else { throw Failure(detail: "No se pudo abrir el archivo local.") }
        defer { Darwin.close(input) }
        let sourceStat = try status(input)
        guard sourceStat.st_mode & S_IFMT == S_IFREG, sourceStat.st_size > 0 else { throw Failure(detail: "El origen debe ser un archivo regular no vacío.") }
        if format == .zip { try checkZipNames(input, size: Int64(sourceStat.st_size), limits: limits) }
        let dest = try directoryFD(destination)
        defer { Darwin.close(dest) }
        try available(dest, reserve: limits.reserve)
        let destIdentity = Identity(try status(dest))
        let stageName = ".PabloDownload-" + UUID().uuidString
        guard mkdirat(dest, stageName, 0o700) == 0 else { throw Failure(detail: "No se pudo crear el directorio temporal.") }
        let root = openat(dest, stageName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw Failure(detail: "No se pudo verificar el directorio temporal.") }
        defer { Darwin.close(root) }
        let rootIdentity = Identity(try status(root))
        var nodes: [String: Node] = [:]
        var created: [String] = []
        var promoted = false
        defer {
            if !promoted {
                for k in created.reversed() {
                    guard let node = nodes[k], let parent = try? relativeFD(root, node.path.dropLast(), nodes: nodes) else { continue }
                    var s = stat()
                    if fstatat(parent, node.path.last!, &s, AT_SYMLINK_NOFOLLOW) == 0 && Identity(s) == node.identity {
                        _ = unlinkat(parent, node.path.last!, node.directory ? AT_REMOVEDIR : 0)
                    }
                    Darwin.close(parent)
                }
                var s = stat()
                if fstatat(dest, stageName, &s, AT_SYMLINK_NOFOLLOW) == 0 && rootIdentity == Identity(s) { _ = unlinkat(dest, stageName, AT_REMOVEDIR) }
            }
        }

        let r = try Reader()
        guard let archive = r.make() else { throw Failure(detail: "No se pudo iniciar el lector.") }
        defer { _ = r.free(archive) }
        guard r.none(archive) == 0,
              (format == .zip ? r.zip(archive) : r.tar(archive)) == 0,
              format != .gzipTar || r.gzip(archive) == 0,
              r.open(archive, input, 64 * 1024) == 0 else { throw Failure(detail: "Formato no compatible o archivo dañado.") }
        let (ratio, overflow) = Int64(sourceStat.st_size).multipliedReportingOverflow(by: limits.ratio)
        let outputCap = min(limits.total, max(limits.ratioFloor, overflow ? Int64.max : ratio))
        var count = 0, total: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try Task.checkCancellation()
            var entry: P?
            let next = r.next(archive, &entry)
            if next == 1 { break }
            guard next == 0, let entry else { throw Failure(detail: "Archivo corrupto, truncado o formato no compatible.") }
            count += 1
            guard count <= limits.entries, r.encrypted(entry) == 0, r.symlink(entry) == nil,
                  r.hardlink(entry) == nil, r.sparse(entry) == 0,
                  let c = r.path(entry), let name = String(validatingUTF8: c) else {
                throw Failure(detail: "Entrada no segura, cifrada, dispersa o límite excedido.")
            }
            let mode = r.type(entry)
            guard mode == UInt32(S_IFDIR) || mode == UInt32(S_IFREG) else { throw Failure(detail: "Tipo de entrada no permitido.") }
            let dir = mode == UInt32(S_IFDIR)
            let raw = try parts(name, directory: dir, limits: limits)
            let path = raw.map { $0.precomposedStringWithCanonicalMapping }
            if r.sizeSet(entry) != 0 {
                let declared = r.size(entry)
                guard declared >= 0, declared <= limits.file,
                      dir ? declared == 0 : declared <= outputCap - total else { throw Failure(detail: "Tamaño declarado no permitido.") }
            }

            // Build implicit directories, rejecting duplicates and equivalent spellings.
            let parents = dir ? path.count : path.count - 1
            if parents > 0 {
                for i in 1...parents {
                    let p = Array(path.prefix(i)), original = raw.prefix(i).joined(separator: "/"), k = key(p[...])
                    let explicit = dir && i == path.count
                    if var old = nodes[k] {
                        guard old.directory, old.original == original, !explicit || !old.explicit else { throw Failure(detail: "Colisión de rutas en el archivo.") }
                        if explicit { old.explicit = true; nodes[k] = old }
                        continue
                    }
                    guard nodes.count < limits.entries else { throw Failure(detail: "Demasiados archivos y carpetas.") }
                    let parent = try relativeFD(root, p.dropLast(), nodes: nodes)
                    defer { Darwin.close(parent) }
                    guard mkdirat(parent, p.last!, 0o700) == 0 else { throw Failure(detail: "No se pudo crear una carpeta segura.") }
                    let new = openat(parent, p.last!, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard new >= 0 else { throw Failure(detail: "No se pudo verificar una carpeta.") }
                    let identity = try status(new); Darwin.close(new)
                    nodes[k] = Node(original: original, path: p, directory: true, identity: Identity(identity), explicit: explicit)
                    created.append(k)
                }
            }
            if dir {
                let n = buffer.withUnsafeMutableBytes { r.read(archive, $0.baseAddress, $0.count) }
                guard n == 0 else { throw Failure(detail: "Carpeta con contenido no permitido.") }
                continue
            }
            let k = key(path[...])
            guard nodes[k] == nil, nodes.count < limits.entries else { throw Failure(detail: "Colisión o demasiadas entradas.") }
            let parent = try relativeFD(root, path.dropLast(), nodes: nodes)
            defer { Darwin.close(parent) }
            let out = openat(parent, path.last!, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard out >= 0 else { throw Failure(detail: "No se pudo crear un archivo seguro.") }
            defer { Darwin.close(out) }
            let outStatus = try status(out)
            guard outStatus.st_mode & S_IFMT == S_IFREG else { throw Failure(detail: "Tipo de archivo inesperado.") }
            nodes[k] = Node(original: raw.joined(separator: "/"), path: path, directory: false, identity: Identity(outStatus), explicit: true)
            created.append(k)
            var file: Int64 = 0
            while true {
                try Task.checkCancellation()
                let n = buffer.withUnsafeMutableBytes { r.read(archive, $0.baseAddress, $0.count) }
                guard n >= 0, n <= buffer.count else { throw Failure(detail: "Error de lectura o archivo corrupto.") }
                if n == 0 { break }
                let bytes = Int64(n)
                guard bytes <= limits.file - file, bytes <= outputCap - total else { throw Failure(detail: "Límite de extracción excedido.") }
                try available(dest, reserve: limits.reserve + bytes)
                try writeAll(out, buffer, n)
                file += bytes; total += bytes
            }
            guard r.sizeSet(entry) == 0 || r.size(entry) == file else { throw Failure(detail: "Tamaño real diferente al esperado.") }
        }
        guard count > 0 else { throw Failure(detail: "Archivo vacío o incompatible.") }
        try Task.checkCancellation()
        // Check the original source and destination still name the same objects.
        let after = try status(input)
        guard Identity(after) == Identity(sourceStat), after.st_size == sourceStat.st_size,
              after.st_mtimespec.tv_sec == sourceStat.st_mtimespec.tv_sec, after.st_mtimespec.tv_nsec == sourceStat.st_mtimespec.tv_nsec else {
            throw Failure(detail: "El archivo de origen cambió.")
        }
        let checkDest = try directoryFD(destination); defer { Darwin.close(checkDest) }
        var stageNow = stat()
        guard Identity(try status(checkDest)) == destIdentity,
              fstatat(dest, stageName, &stageNow, AT_SYMLINK_NOFOLLOW) == 0, Identity(stageNow) == rootIdentity else { throw Failure(detail: "El destino cambió.") }
        // Verify every staged object just before atomic promotion, without following links.
        for node in nodes.values {
            let parent = try relativeFD(root, node.path.dropLast(), nodes: nodes)
            defer { Darwin.close(parent) }
            var s = stat()
            guard fstatat(parent, node.path.last!, &s, AT_SYMLINK_NOFOLLOW) == 0,
                  Identity(s) == node.identity, s.st_mode & S_IFMT == (node.directory ? S_IFDIR : S_IFREG) else { throw Failure(detail: "El contenido temporal cambió.") }
        }
        var expectedNames: [String: Set<String>] = [:]
        for node in nodes.values { expectedNames[node.path.dropLast().joined(separator: "/"), default: []].insert(node.path.last!) }
        guard try directoryNames(root) == expectedNames["", default: []] else { throw Failure(detail: "Contenido temporal inesperado.") }
        for node in nodes.values where node.directory {
            let directory = try relativeFD(root, node.path[...], nodes: nodes)
            defer { Darwin.close(directory) }
            guard try directoryNames(directory) == expectedNames[node.path.joined(separator: "/"), default: []] else { throw Failure(detail: "Contenido temporal inesperado.") }
        }
        let stem = String(source.deletingPathExtension().lastPathComponent.prefix(80))
        let base = stem.isEmpty || stem.utf8.count > 180 || stem.contains(":") || stem.contains("\\") || stem.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) ? "Archivo" : stem
        for attempt in 0..<100 {
            try Task.checkCancellation()
            let name = base + (attempt == 0 ? " (extraído)" : " (extraído \(attempt + 1))")
            if renameatx_np(dest, stageName, dest, name, UInt32(RENAME_EXCL)) == 0 {
                promoted = true
                return destination.appendingPathComponent(name, isDirectory: true)
            }
            guard errno == EEXIST else { throw Failure(detail: "El destino no permite una promoción atómica sin sobrescribir.") }
        }
        throw Failure(detail: "No se encontró un nombre de salida libre.")
    }
}
#endif
