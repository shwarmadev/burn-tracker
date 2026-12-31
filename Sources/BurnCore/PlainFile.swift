import Foundation

enum PlainFileRefusal: Error { case missing, notPlain, notOwned }

/// An open descriptor on `path` when it is one plain file: a regular file with no second hard link, checked on the
/// descriptor itself, so a swap between the check and the read cannot slip a login in. A hard link has no other
/// path to check: both names are the file, so a second name is refused wherever it points. A symlink is refused too,
/// and with `mine` another user's file. O_NONBLOCK: a FIFO at the path cannot hang the open. The caller closes it.
/// Burn's own writes rename a new file in, so theirs pass: a rename between the open and the check leaves the old file
/// no name at all, and the path is opened once more.
func openPlainFile(_ path: String, mine: Bool = false) throws(PlainFileRefusal) -> Int32 {
    for _ in 0..<2 {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw errno == ENOENT ? .missing : .notPlain }
        var st = stat()
        let plain = fstat(fd, &st) == 0 && st.st_mode & S_IFMT == S_IFREG
        if plain, st.st_nlink == 1, !mine || st.st_uid == getuid() { return fd }
        close(fd)
        if plain, st.st_nlink == 1 { throw .notOwned }
        guard plain, st.st_nlink == 0 else { throw .notPlain }
    }
    throw .notPlain
}

/// `path`'s bytes when it is one plain file (openPlainFile), nil otherwise.
public func readPlainFile(_ path: String) -> Data? {
    guard let fd = try? openPlainFile(path) else { return nil }
    return try? FileHandle(fileDescriptor: fd, closeOnDealloc: true).readToEnd() ?? Data()
}
