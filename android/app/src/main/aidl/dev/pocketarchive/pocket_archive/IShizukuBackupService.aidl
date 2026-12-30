package dev.pocketarchive.pocket_archive;

import android.os.ParcelFileDescriptor;
import dev.pocketarchive.pocket_archive.IShizukuBackupCallback;

interface IShizukuBackupService {
    ParcelFileDescriptor backup(String packageName, IShizukuBackupCallback callback) = 1;

    void restore(in ParcelFileDescriptor archive, IShizukuBackupCallback callback) = 2;
    boolean rootDirectoryExists(String path) = 4;
    ParcelFileDescriptor backupRootDirectory(String path, IShizukuBackupCallback callback) = 5;
    void restoreRootDirectory(String path, int appUid, in ParcelFileDescriptor archive, IShizukuBackupCallback callback) = 6;
    void installApks(int userId, in ParcelFileDescriptor[] apks, IShizukuBackupCallback callback) = 7;

    void cancel() = 3;

    void destroy() = 16777114;
}
