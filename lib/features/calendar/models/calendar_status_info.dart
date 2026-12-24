/// 系统日历同步权限与目标日历状态（跨平台统一模型）。
class CalendarStatusInfo {
  const CalendarStatusInfo({
    required this.supported,
    required this.hasFullAccess,
    this.isWriteOnly = false,
    this.status = 'unknown',
    this.calendarId,
    this.calendarName,
    this.sourceTitle,
    this.sourceType,
    this.writable = false,
  });

  final bool supported;
  final bool hasFullAccess;
  final bool isWriteOnly;
  final String status;
  final String? calendarId;
  final String? calendarName;
  final String? sourceTitle;
  final String? sourceType;
  final bool writable;

  /// 面向用户的日历来源文案。
  String get sourceLabel {
    final trimmed = sourceTitle?.trim() ?? '';
    if (sourceType == 'local') {
      return trimmed.isEmpty ? '我的 Mac 上（本地）' : '$trimmed（本地）';
    }
    if (trimmed.isNotEmpty) {
      return trimmed;
    }
    if (sourceType != null && sourceType!.isNotEmpty) {
      return sourceType!;
    }
    return '本地';
  }
}
