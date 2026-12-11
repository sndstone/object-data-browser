import 'package:flutter_test/flutter_test.dart';
import 'package:s3_browser_crossplat/browser/s3_address.dart';
import 'package:s3_browser_crossplat/models/domain_models.dart';

void main() {
  const profile = EndpointProfile(
    id: 'test',
    name: 'Test',
    endpointUrl: 'http://s3.test:9000/gateway/',
    region: 'us-east-1',
    accessKey: 'key',
    secretKey: 'secret',
    pathStyle: true,
    verifyTls: true,
  );
  test('full addresses preserve the port, endpoint path, and exact stored key',
      () {
    expect(s3Address(profile, 'demo', 'archive/ü + %2B//report#?.txt'),
        'http://s3.test:9000/gateway/demo/archive/%C3%BC%20%2B%20%252B//report%23%3F.txt');
    expect(s3Address(profile.copyWith(pathStyle: false), 'demo', 'photos/'),
        'http://demo.s3.test:9000/gateway/photos/');
  });
  test('AWS profiles with an inherited endpoint use the bucket region', () {
    final aws = profile.copyWith(
        endpointType: EndpointProfileType.awsS3,
        endpointUrl: '',
        pathStyle: false);
    expect(s3Address(aws, 'demo', 'folder/', bucketRegion: 'eu-west-1'),
        'https://demo.s3.eu-west-1.amazonaws.com/folder/');
    expect(s3Address(aws, 'dot.bucket', 'key'),
        'https://s3.us-east-1.amazonaws.com/dot.bucket/key');
  });
}
