package com.example.s3browser;

import com.sun.jna.Native;
import com.sun.jna.Structure;
import com.sun.jna.platform.win32.Kernel32;
import com.sun.jna.platform.win32.WinBase;
import com.sun.jna.platform.win32.WinNT;
import com.sun.jna.win32.StdCallLibrary;
import java.io.IOException;
import java.nio.file.Path;
import java.nio.file.attribute.FileTime;
import java.time.Instant;

final class WindowsUploadSource {
    private static final long FILETIME_UNIX_EPOCH = 116_444_736_000_000_000L;
    private static final long TICKS_PER_SECOND = 10_000_000L;

    private WindowsUploadSource() {}

    interface FileInformation extends StdCallLibrary {
        FileInformation INSTANCE = Native.load("kernel32", FileInformation.class);

        boolean GetFileInformationByHandle(WinNT.HANDLE handle, HandleInformation info);
    }

    @Structure.FieldOrder({"attributes", "created", "accessed", "modified", "volume", "sizeHigh",
        "sizeLow", "linkCount", "indexHigh", "indexLow"})
    public static final class HandleInformation extends Structure {
        public int attributes;
        public WinBase.FILETIME created;
        public WinBase.FILETIME accessed;
        public WinBase.FILETIME modified;
        public int volume;
        public int sizeHigh;
        public int sizeLow;
        public int linkCount;
        public int indexHigh;
        public int indexLow;
    }

    private record FileIdentity(int volume, long index, long created) {}

    static UploadSource.Snapshot snapshot(Path path) throws IOException {
        var kernel = Kernel32.INSTANCE;
        var handle = kernel.CreateFile(nativePath(path), WinNT.FILE_READ_ATTRIBUTES,
            WinNT.FILE_SHARE_READ | WinNT.FILE_SHARE_WRITE | WinNT.FILE_SHARE_DELETE,
            null, WinNT.OPEN_EXISTING, WinNT.FILE_FLAG_BACKUP_SEMANTICS, null);
        if (WinBase.INVALID_HANDLE_VALUE.equals(handle)) throw metadataError(kernel.GetLastError());
        try {
            var info = new HandleInformation();
            if (!FileInformation.INSTANCE.GetFileInformationByHandle(handle, info)) {
                throw metadataError(kernel.GetLastError());
            }
            if ((info.attributes & WinNT.FILE_ATTRIBUTE_DIRECTORY) != 0) {
                throw new IOException("Upload source is not a regular file.");
            }
            long modified = combine(info.modified.dwHighDateTime, info.modified.dwLowDateTime) - FILETIME_UNIX_EPOCH;
            var modifiedTime = FileTime.from(Instant.ofEpochSecond(modified / TICKS_PER_SECOND,
                (modified % TICKS_PER_SECOND) * 100));
            var identity = new FileIdentity(info.volume, combine(info.indexHigh, info.indexLow),
                combine(info.created.dwHighDateTime, info.created.dwLowDateTime));
            return new UploadSource.Snapshot(combine(info.sizeHigh, info.sizeLow), modifiedTime, identity);
        } finally {
            kernel.CloseHandle(handle);
        }
    }

    private static String nativePath(Path path) {
        String absolute = path.toAbsolutePath().normalize().toString();
        if (absolute.startsWith("\\\\?\\")) return absolute;
        if (absolute.startsWith("\\\\")) return "\\\\?\\UNC\\" + absolute.substring(2);
        return "\\\\?\\" + absolute;
    }

    private static long combine(int high, int low) {
        return ((long) high << 32) | Integer.toUnsignedLong(low);
    }

    private static IOException metadataError(int code) {
        return new IOException("Could not read upload source metadata (Windows error " + code + ").");
    }
}
