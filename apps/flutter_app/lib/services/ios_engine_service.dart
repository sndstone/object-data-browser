import 'mobile_engine_service.dart';

class IosEngineService extends MobileEngineService {
  IosEngineService({super.channel, super.fallback})
      : super(platform: MobileEnginePlatform.ios);
}
