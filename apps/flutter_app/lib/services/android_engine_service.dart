import 'mobile_engine_service.dart';

class AndroidEngineService extends MobileEngineService {
  AndroidEngineService({super.channel, super.fallback})
      : super(platform: MobileEnginePlatform.android);
}
