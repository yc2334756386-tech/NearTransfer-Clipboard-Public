import Foundation
import Darwin

/// A transfer ID belongs in the journal, never in the user's filename.
enum ReceivedFiles {
    static func validateName(_ name: String) throws {
        let reserved = ["CON", "PRN", "AUX", "NUL"] + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] }
        let stem = name.components(separatedBy: ".").first?.uppercased() ?? ""
        guard !name.isEmpty, name.count <= 180, name != ".", name != "..",
              !name.unicodeScalars.contains(where: { $0.value < 32 || "/\\:*?\"<>|".unicodeScalars.contains($0) }),
              !name.hasSuffix("."), !name.hasSuffix(" "), !reserved.contains(stem) else {
            throw NSError(domain: "NearTransfer.FileName", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "无法在电脑保留此文件名，请先在来源处改名后再发送：\(name)"])
        }
    }

    static func importedName(suggested: String?, temporary: URL) throws -> String {
        var name = suggested.flatMap { $0.isEmpty ? nil : $0 } ?? temporary.lastPathComponent
        // Providers often supply an original stem and a typed temporary file.
        if (name as NSString).pathExtension.isEmpty && !temporary.pathExtension.isEmpty {
            name += "." + temporary.pathExtension
        }
        try validateName(name)
        return name
    }

    static func publish(_ temporary: URL, in root: URL, name: String, receivedAt: Date = Date()) throws -> URL {
        try validateName(name)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let original = URL(fileURLWithPath: name)
        let dated = original.deletingPathExtension().lastPathComponent.lowercased() == "play"
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stem = original.deletingPathExtension().lastPathComponent + "_" + formatter.string(from: receivedAt)
        let suffix = original.pathExtension.isEmpty ? "" : "." + original.pathExtension
        let savedName = dated ? stem + suffix : name
        var destination = root.appendingPathComponent(savedName)
        var index = 0
        while true {
            // Exclusive rename is atomic across processes and does not copy large videos.
            if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return destination }
            let failure = errno
            guard failure == EEXIST || failure == ENOTEMPTY else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure),
                    userInfo: [NSFilePathErrorKey: destination.path])
            }
            if dated {
                index += 1
                destination = root.appendingPathComponent(stem + "_\(index)" + suffix)
                continue
            }
            while true {
                index += 1
                let duplicate = root.appendingPathComponent("同名文件 (\(index))", isDirectory: true)
                if Darwin.mkdir(duplicate.path, mode_t(0o755)) == 0 {
                    destination = duplicate.appendingPathComponent(name)
                    break
                }
                let directoryFailure = errno
                guard directoryFailure == EEXIST else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(directoryFailure),
                        userInfo: [NSFilePathErrorKey: duplicate.path])
                }
            }
        }
    }
}
