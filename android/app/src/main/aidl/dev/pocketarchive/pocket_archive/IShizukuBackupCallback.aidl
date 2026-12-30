package dev.pocketarchive.pocket_archive;

oneway interface IShizukuBackupCallback {
    void onComplete(int exitCode, String errorOutput);
}
