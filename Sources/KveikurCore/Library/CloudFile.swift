import Foundation

/// iCloud Drive files may be listed without their contents being on this device. Opening such a file downloads it
/// and blocks until it is there, so anything that reads files the user did not ask to play checks here first.
public enum CloudFile {
    /// For cue tracks, whether the image is. Files that can't be examined count as downloaded: reading them fails fast.
    public static func isDownloaded(_ url: URL) -> Bool {
        var info = stat()
        guard stat(CueTrackRef.audioFile(url).path, &info) == 0 else { return true }
        return info.st_flags & UInt32(SF_DATALESS) == 0
    }
}
