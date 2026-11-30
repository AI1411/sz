/// 利用者に見せるエラー文言。Zig のエラー名は出さない。
/// `err` を一文の理由にする。未知のエラーも識別子には戻さない。
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "No such file or directory",
        error.NotDir => "Not a directory",
        error.AccessDenied, error.PermissionDenied => "Permission denied",
        error.NameTooLong => "File name too long",
        error.SymLinkLoop => "Too many levels of symbolic links",
        error.IsDir => "Is a directory",
        error.NotLink => "Not a symbolic link",
        error.BadPathName, error.InvalidUtf8, error.InvalidWtf8 => "Invalid path",
        error.FileBusy, error.DeviceBusy => "Device or resource busy",
        error.NoDevice => "No such device",
        error.NetworkNotFound => "Network is unreachable",
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => "Too many open files",
        error.SystemResources => "Not enough resources",
        error.OutOfMemory => "Out of memory",
        error.ThreadQuotaExceeded => "Thread limit reached",
        error.LockedMemoryLimitExceeded => "Locked memory limit reached",
        error.NoSpaceLeft => "No space left on device",
        error.DiskQuota => "Disk quota exceeded",
        error.FileTooBig => "File too large",
        error.InputOutput => "Input/output error",
        error.BrokenPipe => "Broken pipe",
        error.InvalidSnapshot => "Invalid snapshot",
        error.SharingViolation => "File is in use",
        error.OperationAborted => "Operation aborted",
        error.ConnectionResetByPeer => "Connection reset",
        error.NotOpenForReading => "Not open for reading",
        error.NotOpenForWriting => "Not open for writing",
        error.NotATerminal => "Not a terminal",
        else => "Unexpected error",
    };
}

/// パスを開けなかったときに `sz: cannot access` と出してよいエラー。
pub fn isPathError(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound,
        error.NotDir,
        error.AccessDenied,
        error.PermissionDenied,
        error.NameTooLong,
        error.SymLinkLoop,
        error.IsDir,
        error.NotLink,
        error.BadPathName,
        error.InvalidUtf8,
        error.InvalidWtf8,
        error.FileBusy,
        error.DeviceBusy,
        error.NoDevice,
        error.NetworkNotFound,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        error.NotOpenForReading,
        error.SharingViolation,
        => true,
        else => false,
    };
}
