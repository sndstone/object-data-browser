import 'dart:io';

import '../models/domain_models.dart';
import '../services/storage_http_client.dart' show storageUriEncode;

/// The unsigned address of the stored key (or prefix) at the configured S3
/// endpoint. Keep the path as text because Uri normalizes dot segments.
String? s3Address(EndpointProfile? profile, String? bucket, String key,
    {String? bucketRegion}) {
  if (profile == null ||
      bucket == null ||
      bucket.isEmpty ||
      !{EndpointProfileType.awsS3, EndpointProfileType.s3Compatible}
          .contains(profile.endpointType)) {
    return null;
  }
  var address = profile.endpointUrl;
  final aws = profile.endpointType == EndpointProfileType.awsS3;
  if (aws && address.isEmpty) {
    final region = [
      bucketRegion,
      profile.region,
      'us-east-1'
    ].whereType<String>().firstWhere(
        (value) => RegExp(r'^[a-z]{2}(?:-[a-z0-9]+)+-\d+$').hasMatch(value));
    address =
        'https://s3.$region.amazonaws.com${region.startsWith('cn-') ? '.cn' : ''}';
  }
  final endpoint = Uri.tryParse(address);
  if (endpoint == null ||
      !{'http', 'https'}.contains(endpoint.scheme) ||
      endpoint.host.isEmpty ||
      endpoint.userInfo.isNotEmpty ||
      endpoint.hasQuery ||
      endpoint.hasFragment) {
    return null;
  }
  final pathStyle = profile.pathStyle ||
      InternetAddress.tryParse(endpoint.host) != null ||
      (aws && endpoint.scheme == 'https' && bucket.contains('.'));
  final origin = pathStyle
      ? endpoint.origin
      : endpoint.replace(host: '$bucket.${endpoint.host}').origin;
  final base = endpoint.path.replaceFirst(RegExp(r'/$'), '');
  final pathBucket = pathStyle ? '/${storageUriEncode(bucket)}' : '';
  return '$origin$base$pathBucket/${key.split('/').map(storageUriEncode).join('/')}';
}
