/// Only routing information. Profile edits retire the old revision, even if
/// an in-flight job publishes its outcome after that edit.
typedef RetryRoute = ({
  String profileId,
  int revision,
  String engine,
  String bucket
});
typedef DownloadOptions = ({
  String path,
  String conflict,
  int threshold,
  int chunk
});
typedef UploadSource = ({String path, String? relativePath});

/// File picker inputs stay local to the session. No encrypted file headers,
/// decryption results, profile objects or engine requests are retained.
class TransferRetry {
  TransferRetry.upload(this.route, String this.prefix, List<UploadSource> files)
      : sources = List.unmodifiable(files),
        keys = const [],
        options = null,
        encryptedCopy = false;
  TransferRetry.download(this.route, List<String> storedKeys,
      DownloadOptions this.options, this.encryptedCopy)
      : keys = List.unmodifiable(storedKeys),
        sources = const [],
        prefix = null;

  final RetryRoute route;
  final String? prefix;
  final List<UploadSource> sources;
  final List<String> keys;
  final DownloadOptions? options;
  final bool encryptedCopy;
  int get count => sources.length + keys.length;
}
