import '../models/app_settings.dart';
import 'online_file_parse_service.dart';

export 'online_file_parse_service.dart'
    show OnlineFileParseException, OnlineFileParseService;

/// 向后兼容别名：旧代码若引用 [DeepSeekFileException]，等同 [OnlineFileParseException]。
typedef DeepSeekFileException = OnlineFileParseException;

/// 向后兼容封装：委托给 [OnlineFileParseService]（默认走 DeepSeek 官方 `/v1/tools/ocr`）。
class DeepSeekFileService extends OnlineFileParseService {
  DeepSeekFileService(String apiKey, {super.client})
      : super(
          provider: OnlineOcrProvider.deepseek,
          apiKey: apiKey,
        );
}
