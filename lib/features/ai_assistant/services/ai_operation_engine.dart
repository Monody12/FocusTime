import 'dart:convert';
import 'package:focus_my_time/data/database/app_database.dart';
import 'package:focus_my_time/core/utils/app_time.dart';
import 'package:focus_my_time/core/utils/recurrence_utils.dart';
import 'package:focus_my_time/features/ai_assistant/models/ai_operation.dart';
import 'package:focus_my_time/features/ai_assistant/models/ai_operation_type.dart';
import 'package:focus_my_time/features/tasks/providers/task_provider.dart';

class AiOperationEngine {
  static String? validate(
    AiOperation operation, {
    required List<TaskItem> currentTasks,
    required List<TaskList> currentLists,
  }) {
    final params = operation.params;
    final now = AppTime.now();

    switch (operation.type) {
      case AiOperationType.createTask:
        final dueTime = params['dueTime'] as String?;
        final dueDate = params['dueDate'] as String?;
        if (dueDate != null && dueTime != null) {
          final dt = _parseDateTime(dueDate, dueTime);
          if (dt != null && dt.isBefore(now)) {
            return '任务时间 ($dueDate $dueTime) 不能早于当前时间';
          }
        }
        final title = params['title'] as String?;
        if (title == null || title.trim().isEmpty) {
          return '任务标题不能为空';
        }
        // If creating in a dated list, ensure it exists
        if (params.containsKey('listId')) {
          final listRef = params['listId'] as String;
          if (_findListByReference(currentLists, listRef) == null) {
            return null; // Will be auto-created by _ensureList
          }
        }
        return null;

      case AiOperationType.updateTask:
      case AiOperationType.deleteTask:
      case AiOperationType.setDueDate:
      case AiOperationType.setReminder:
      case AiOperationType.setRecurrence:
        final taskId = params['taskId'] as String?;
        if (taskId == null) return '缺少任务 ID';
        if (!currentTasks.any((t) => t.id == taskId)) {
          return '任务 $taskId 不存在';
        }
        return _validateRecurrenceParams(params);
      case AiOperationType.addToMyDay:
      case AiOperationType.toggleImportant:
      case AiOperationType.moveToList:
        final taskId = params['taskId'] as String?;
        if (taskId == null) return '缺少任务 ID';
        if (!currentTasks.any((t) => t.id == taskId)) {
          return '任务 $taskId 不存在';
        }
        return null;

      case AiOperationType.reorderTasks:
        final taskIds = params['taskIds'] as List?;
        if (taskIds == null || taskIds.isEmpty) return '任务 ID 列表不能为空';
        for (final id in taskIds) {
          if (!currentTasks.any((t) => t.id == id)) {
            return '任务 $id 不存在';
          }
        }
        return null;

      case AiOperationType.createList:
        final listName = params['name'] as String?;
        if (listName == null || listName.trim().isEmpty) {
          return '清单名称不能为空';
        }
        // AI may propose create_list before create_task even when the list is
        // already present in context. Treat this as an idempotent no-op so a
        // duplicate list proposal does not block the actual task creation.
        return null;

      case AiOperationType.updateList:
        final listId = params['listId'] as String?;
        if (listId == null) return '缺少清单 ID';
        if (!currentLists.any((l) => l.id == listId)) {
          return '清单不存在';
        }
        return null;

      case AiOperationType.deleteList:
        final listId = params['listId'] as String?;
        if (listId == null) return '缺少清单 ID';
        final list = currentLists.where((l) => l.id == listId).firstOrNull;
        if (list == null) return '清单不存在';
        if (list.isSystem) return '不能删除系统清单';
        return null;
    }
  }

  static Future<AiOperation> execute({
    required AiOperation operation,
    required TaskNotifier taskNotifier,
  }) async {
    try {
      await _dispatch(operation, taskNotifier);
      return operation.copyWith(status: AiOperationStatus.approved);
    } catch (e) {
      return operation.copyWith(
        status: AiOperationStatus.failed,
        errorMessage: e.toString(),
      );
    }
  }

  static Future<List<AiOperation>> executeAll({
    required List<AiOperation> operations,
    required TaskNotifier taskNotifier,
  }) async {
    final results = <AiOperation>[];
    for (final op in operations) {
      if (op.status == AiOperationStatus.rejected) {
        results.add(op);
        continue;
      }
      final result = await execute(operation: op, taskNotifier: taskNotifier);
      results.add(result);
    }
    return results;
  }

  static Future<void> _dispatch(
    AiOperation op,
    TaskNotifier taskNotifier,
  ) async {
    final params = op.params;

    switch (op.type) {
      case AiOperationType.createTask:
        // Ensure target list exists (for dated lists etc.), resolve to real ID
        if (params.containsKey('listId')) {
          final realId = await _ensureList(
            params['listId'] as String,
            taskNotifier,
          );
          params['listId'] = realId;
        }
        await _executeCreateTask(params, taskNotifier);
        break;

      case AiOperationType.updateTask:
        final taskId = params['taskId'] as String;
        final updates = <String, dynamic>{};
        if (params.containsKey('title')) updates['title'] = params['title'];
        if (params.containsKey('notes')) updates['notes'] = params['notes'];
        if (params.containsKey('dueDate')) {
          updates['dueDate'] = params['dueDate'];
        }
        if (params.containsKey('dueTime')) {
          updates['dueTime'] = params['dueTime'];
        }
        if (params.containsKey('expectedMinutes')) {
          updates['expectedMinutes'] = params['expectedMinutes'];
        }
        if (params.containsKey('isImportant')) {
          updates['isImportant'] = params['isImportant'];
        }
        if (updates.isNotEmpty) {
          await taskNotifier.updateTask(taskId, updates);
        }
        break;

      case AiOperationType.deleteTask:
        await taskNotifier.deleteTask(params['taskId'] as String);
        break;

      case AiOperationType.setDueDate:
        await taskNotifier.updateTask(params['taskId'] as String, {
          if (params.containsKey('dueDate')) 'dueDate': params['dueDate'],
          if (params.containsKey('dueTime')) 'dueTime': params['dueTime'],
        });
        break;

      case AiOperationType.setReminder:
        final taskId = params['taskId'] as String;
        final reminderStr = params['reminderAt'] as String?;
        DateTime? reminderAt;
        if (reminderStr != null) {
          reminderAt = AppTime.parseSelectedIso(reminderStr);
        }
        await taskNotifier.setReminder(taskId, reminderAt);
        break;

      case AiOperationType.setRecurrence:
        final taskId = params['taskId'] as String;
        final rawFrequency = params['frequency'];
        if (rawFrequency == null ||
            (rawFrequency is String && rawFrequency.trim().isEmpty)) {
          await taskNotifier.updateTask(taskId, {'recurrenceConfig': null});
          break;
        }
        final config = _buildRecurrenceConfig(params);
        final updates = <String, dynamic>{'recurrenceConfig': config.toJson()};
        final targetTask = await AppDatabase.getTaskById(taskId);
        final existingDue = targetTask?['dueDate'] as String?;
        if (existingDue == null || existingDue.trim().isEmpty) {
          updates['dueDate'] = AppTime.formatDate(AppTime.now());
        }
        await taskNotifier.updateTask(taskId, updates);
        break;

      case AiOperationType.addToMyDay:
        await taskNotifier.addToMyDay(params['taskId'] as String);
        break;

      case AiOperationType.toggleImportant:
        await taskNotifier.toggleTaskImportant(params['taskId'] as String);
        break;

      case AiOperationType.moveToList:
        if (params.containsKey('listId')) {
          final realId = await _ensureList(
            params['listId'] as String,
            taskNotifier,
          );
          params['listId'] = realId;
        }
        await taskNotifier.moveTaskToList(
          params['taskId'] as String,
          params['listId'] as String,
        );
        break;

      case AiOperationType.reorderTasks:
        final taskIds = (params['taskIds'] as List).cast<String>();
        await taskNotifier.reorderTasks(taskIds);
        break;

      case AiOperationType.createList:
        await _ensureList(params['name'] as String, taskNotifier);
        break;

      case AiOperationType.updateList:
        await taskNotifier.updateList(
          params['listId'] as String,
          params['name'] as String,
        );
        break;

      case AiOperationType.deleteList:
        await taskNotifier.deleteList(params['listId'] as String);
        break;
    }
  }

  /// Resolve a list reference (by ID or by name) and create if missing.
  /// Returns the actual DB list ID.
  static Future<String> _ensureList(
    String listRef,
    TaskNotifier taskNotifier,
  ) async {
    final currentLists = taskNotifier.listsSnapshot;

    final match = _findListByReference(currentLists, listRef);
    if (match != null) return match.id;

    // Create new list with the reference as name
    final created = await taskNotifier.createList(listRef.trim());
    return created.id;
  }

  static TaskList? _findListByReference(List<TaskList> lists, String listRef) {
    final normalized = listRef.trim();
    var match = lists.where((l) => l.id == normalized).firstOrNull;
    if (match != null) return match;

    final lower = normalized.toLowerCase();
    match = lists
        .where((l) => l.name.trim().toLowerCase() == lower)
        .firstOrNull;
    return match;
  }

  static Future<void> _executeCreateTask(
    Map<String, dynamic> params,
    TaskNotifier taskNotifier,
  ) async {
    final title = params['title'] as String;

    final task = await taskNotifier.createTask(
      title,
      listId: params['listId'] as String?,
      isMyDay: params['isMyDay'] == true,
      reminderAt: params['reminderAt'] != null
          ? AppTime.parseSelectedIso(params['reminderAt'] as String)
          : null,
    );

    final updates = <String, dynamic>{};
    if (params.containsKey('notes')) updates['notes'] = params['notes'];
    if (params.containsKey('dueDate')) updates['dueDate'] = params['dueDate'];
    if (params.containsKey('dueTime')) updates['dueTime'] = params['dueTime'];
    if (params.containsKey('expectedMinutes')) {
      updates['expectedMinutes'] = params['expectedMinutes'];
    }
    if (params.containsKey('isImportant')) {
      updates['isImportant'] = params['isImportant'] == true;
    }
    if (updates.isNotEmpty) {
      await taskNotifier.updateTask(task.id, updates);
    }
  }

  static DateTime? _parseDateTime(String date, String time) {
    try {
      final parts = time.split(':');
      final hour = int.parse(parts[0]);
      final minute = int.parse(parts[1]);
      final dateParts = date.split('-');
      return AppTime.create(
        int.parse(dateParts[0]),
        int.parse(dateParts[1]),
        int.parse(dateParts[2]),
        hour,
        minute,
      );
    } catch (_) {
      return null;
    }
  }

  /// Count tasks in a list (for delete confirmation)
  static Future<int> countTasksInList(String listId) async {
    final tasks = await AppDatabase.getTasksByList(listId);
    return tasks.where((t) => t['completed'] != true).length;
  }

  /// Build AI operations from parsed DeepSeek tool calls
  static List<AiOperation> fromToolCalls(
    List<Map<String, dynamic>> toolCalls,
    String messageId,
  ) {
    final ops = <AiOperation>[];
    final now = DateTime.now().millisecondsSinceEpoch;

    for (var i = 0; i < toolCalls.length; i++) {
      final tc = toolCalls[i];
      final func = tc['function'] as Map<String, dynamic>?;
      if (func == null) continue;

      final name = func['name'] as String?;
      final args =
          tc['_parsedArguments'] as Map<String, dynamic>? ??
          (func['arguments'] is String
              ? _safeJsonDecode(func['arguments'] as String)
              : func['arguments'] as Map<String, dynamic>?) ??
          <String, dynamic>{};

      final type = _typeFromName(name);
      if (type == null) continue;

      final summary = _buildSummary(type, args);
      final id = 'aio-${now + i}';

      ops.add(
        AiOperation(
          id: id,
          messageId: messageId,
          type: type,
          params: args,
          summary: summary,
          createdAt: now + i,
        ),
      );
    }

    return ops;
  }

  static AiOperationType? _typeFromName(String? name) {
    switch (name) {
      case 'create_task':
        return AiOperationType.createTask;
      case 'update_task':
        return AiOperationType.updateTask;
      case 'delete_task':
        return AiOperationType.deleteTask;
      case 'set_recurrence':
        return AiOperationType.setRecurrence;
      case 'add_to_my_day':
        return AiOperationType.addToMyDay;
      case 'create_list':
        return AiOperationType.createList;
      case 'update_list':
        return AiOperationType.updateList;
      case 'delete_list':
        return AiOperationType.deleteList;
      default:
        return null;
    }
  }

  static String _buildSummary(AiOperationType type, Map<String, dynamic> args) {
    final title = args['title'] as String? ?? '';
    final taskId = args['taskId'] as String? ?? '';
    final listId = args['listId'] as String? ?? '';
    final listName = args['name'] as String? ?? '';
    final dueDate = args['dueDate'] as String?;
    final dueTime = args['dueTime'] as String?;
    final frequency = args['frequency'] as String?;

    switch (type) {
      case AiOperationType.createTask:
        final buf = StringBuffer('创建任务 "$title"');
        if (dueDate != null) {
          buf.write(' ($dueDate');
          if (dueTime != null) buf.write(' $dueTime');
          buf.write(')');
        }
        if (args['reminderAt'] != null) buf.write(' [提醒]');
        return buf.toString();
      case AiOperationType.updateTask:
        final changes = <String>[];
        if (args.containsKey('title')) changes.add('标题');
        if (args.containsKey('dueDate')) changes.add('截止日期');
        if (args.containsKey('dueTime')) changes.add('截止时间');
        if (args.containsKey('reminderAt')) changes.add('提醒');
        if (args.containsKey('expectedMinutes')) changes.add('时长');
        if (args.containsKey('notes')) changes.add('备注');
        if (args.containsKey('isImportant')) changes.add('重要性');
        final taskTitle = args['title'] as String?;
        if (taskTitle != null && taskTitle.isNotEmpty) {
          if (changes.isNotEmpty) {
            return '修改任务 "$taskTitle" - ${changes.join(', ')}';
          }
          return '修改任务 "$taskTitle"';
        }
        if (changes.isNotEmpty) {
          return '修改任务 (ID: $taskId) - ${changes.join(', ')}';
        }
        return '修改任务 (ID: $taskId)';
      case AiOperationType.deleteTask:
        return '删除任务 "$title" (ID: $taskId)';
      case AiOperationType.setRecurrence:
        if (frequency == null || frequency.trim().isEmpty) {
          return '清除重复: "$title"';
        }
        try {
          final summary = getRecurrenceSummary(_buildRecurrenceConfig(args));
          return '设置重复: "$title" ($summary)';
        } catch (_) {
          return '设置重复: "$title" ($frequency)';
        }
      case AiOperationType.addToMyDay:
        return '加入我的一天: "$title"';
      case AiOperationType.createList:
        return '创建清单 "$listName"';
      case AiOperationType.updateList:
        return '重命名清单为 "$listName" (ID: $listId)';
      case AiOperationType.deleteList:
        return '删除清单 "$listName" (ID: $listId)';
      default:
        return '操作: ${type.name}';
    }
  }

  static String? _validateRecurrenceParams(Map<String, dynamic> params) {
    final rawFrequency = params['frequency'];
    if (rawFrequency == null ||
        (rawFrequency is String && rawFrequency.trim().isEmpty)) {
      return null;
    }
    const validFrequencies = {'daily', 'weekly', 'monthly', 'yearly'};
    if (rawFrequency is! String || !validFrequencies.contains(rawFrequency)) {
      return '无效的重复频率: $rawFrequency';
    }
    final interval = params['interval'];
    if (interval != null) {
      if (interval is! int || interval < 1 || interval > 99) {
        return '重复间隔必须是 1 到 99 之间的整数';
      }
    }
    final daysOfWeek = params['daysOfWeek'];
    if (daysOfWeek != null) {
      if (daysOfWeek is! List || daysOfWeek.isEmpty) {
        return '每周重复日必须是非空整数数组';
      }
      for (final day in daysOfWeek) {
        if (day is! int || day < 1 || day > 7) {
          return '每周重复日必须在 1 到 7 之间';
        }
      }
    }
    final daysOfMonth = params['daysOfMonth'];
    if (daysOfMonth != null) {
      if (daysOfMonth is! List || daysOfMonth.isEmpty) {
        return '每月重复日必须是非空整数数组';
      }
      for (final day in daysOfMonth) {
        if (day is! int || day < 1 || day > 31) {
          return '每月重复日必须在 1 到 31 之间';
        }
      }
    }
    final endsAt = params['endsAt'];
    if (endsAt != null) {
      if (endsAt is! String ||
          !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(endsAt.trim()) ||
          DateTime.tryParse(endsAt.trim()) == null) {
        return '结束日期必须是 YYYY-MM-DD 格式';
      }
    }
    final endsAfterOccurrences = params['endsAfterOccurrences'];
    if (endsAfterOccurrences != null) {
      if (endsAfterOccurrences is! int ||
          endsAfterOccurrences < 1 ||
          endsAfterOccurrences > 99) {
        return '重复次数必须是 1 到 99 之间的整数';
      }
    }
    final monthlyMode = params['monthlyMode'];
    if (monthlyMode != null &&
        monthlyMode != 'date' &&
        monthlyMode != 'weekday') {
      return '每月方式必须是 date 或 weekday';
    }
    final weekOrdinal = params['weekOrdinal'];
    if (weekOrdinal != null && !const [1, 2, 3, 4, -1].contains(weekOrdinal)) {
      return '每月第几周必须是 1-4 或 -1';
    }
    final weekDay = params['weekDay'];
    if (weekDay != null && (weekDay is! int || weekDay < 1 || weekDay > 7)) {
      return '每月指定星期必须在 1 到 7 之间';
    }
    final overflowPolicy = params['overflowPolicy'];
    if (overflowPolicy != null &&
        overflowPolicy != 'lastDay' &&
        overflowPolicy != 'skip') {
      return 'overflowPolicy 必须是 lastDay 或 skip';
    }
    return null;
  }

  static RecurrenceConfig _buildRecurrenceConfig(Map<String, dynamic> params) {
    final frequencyName = params['frequency'] as String;
    final frequency = RecurrenceFrequency.values.firstWhere(
      (item) => item.name == frequencyName,
      orElse: () => RecurrenceFrequency.daily,
    );
    final rawInterval = params['interval'];
    final interval = rawInterval is int && rawInterval > 0 ? rawInterval : 1;
    final monthlyMode = frequency == RecurrenceFrequency.monthly
        ? (params['monthlyMode'] as String? ?? 'date')
        : null;
    final rawDaysOfWeek = params['daysOfWeek'];
    final rawDaysOfMonth = params['daysOfMonth'];
    final daysOfWeek = frequency == RecurrenceFrequency.weekly &&
            rawDaysOfWeek is List
        ? rawDaysOfWeek.whereType<int>().toList()
        : null;
    final daysOfMonth = frequency == RecurrenceFrequency.monthly &&
            monthlyMode == 'date' &&
            rawDaysOfMonth is List
        ? rawDaysOfMonth.whereType<int>().toList()
        : null;
    final isMonthlyWeekday =
        frequency == RecurrenceFrequency.monthly && monthlyMode == 'weekday';
    final endsAt = params['endsAt'] is String
        ? (params['endsAt'] as String).trim()
        : null;
    final endsAfterOccurrences = params['endsAfterOccurrences'] is int
        ? params['endsAfterOccurrences'] as int
        : null;
    return RecurrenceConfig(
      frequency: frequency,
      interval: interval,
      daysOfWeek: daysOfWeek,
      daysOfMonth: daysOfMonth,
      monthlyMode: monthlyMode,
      weekOrdinal: isMonthlyWeekday ? params['weekOrdinal'] as int? : null,
      weekDay: isMonthlyWeekday ? params['weekDay'] as int? : null,
      weekDayGroup: isMonthlyWeekday ? 'single' : null,
      endsAt: endsAt != null && endsAt.isNotEmpty ? endsAt : null,
      endsAfterOccurrences: endsAt == null ? endsAfterOccurrences : null,
      overflowPolicy: params['overflowPolicy'] == 'skip' ? 'skip' : 'lastDay',
    );
  }

  static Map<String, dynamic>? _safeJsonDecode(String s) {
    try {
      return jsonDecode(s) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }
}
