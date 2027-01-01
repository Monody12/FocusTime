import 'package:flutter_test/flutter_test.dart';
import 'package:focus_my_time/features/ai_assistant/models/ai_operation.dart';
import 'package:focus_my_time/features/ai_assistant/models/ai_operation_type.dart';
import 'package:focus_my_time/features/ai_assistant/services/ai_operation_engine.dart';
import 'package:focus_my_time/features/tasks/providers/task_provider.dart';

void main() {
  group('AiOperationEngine.validate', () {
    final lists = [
      TaskList(
        id: 'list-today',
        name: '20260612',
        isSystem: false,
        sortOrder: 0,
        createdAt: 1000,
        updatedAt: 1000,
      ),
    ];

    test('allows create_list when the list already exists', () {
      final operation = AiOperation(
        id: 'op-1',
        messageId: 'msg-1',
        type: AiOperationType.createList,
        params: {'name': '20260612'},
        summary: '创建清单 "20260612"',
        createdAt: 1000,
      );

      final error = AiOperationEngine.validate(
        operation,
        currentTasks: const [],
        currentLists: lists,
      );

      expect(error, isNull);
    });

    test('accepts an existing list name as create_task listId', () {
      final operation = AiOperation(
        id: 'op-2',
        messageId: 'msg-1',
        type: AiOperationType.createTask,
        params: {'title': '写周报', 'listId': '20260612'},
        summary: '创建任务 "写周报"',
        createdAt: 1000,
      );

      final error = AiOperationEngine.validate(
        operation,
        currentTasks: const [],
        currentLists: lists,
      );

      expect(error, isNull);
    });

    test('validates extended set_recurrence parameters and clearing', () {
      final tasks = [
        TaskItem(
          id: 'task-1',
          listId: 'list-today',
          title: '背单词',
          completed: false,
          sortOrder: 0,
          isMyDay: false,
          createdAt: 1000,
          updatedAt: 1000,
        ),
      ];

      final clearOp = AiOperation(
        id: 'op-clear',
        messageId: 'msg-1',
        type: AiOperationType.setRecurrence,
        params: {'taskId': 'task-1', 'frequency': null},
        summary: '清除重复',
        createdAt: 1000,
      );
      expect(
        AiOperationEngine.validate(
          clearOp,
          currentTasks: tasks,
          currentLists: lists,
        ),
        isNull,
      );

      final validWeeklyOp = AiOperation(
        id: 'op-weekly',
        messageId: 'msg-1',
        type: AiOperationType.setRecurrence,
        params: {
          'taskId': 'task-1',
          'frequency': 'weekly',
          'interval': 2,
          'daysOfWeek': [1, 5],
          'endsAt': '2027-06-30',
        },
        summary: '设置重复',
        createdAt: 1000,
      );
      expect(
        AiOperationEngine.validate(
          validWeeklyOp,
          currentTasks: tasks,
          currentLists: lists,
        ),
        isNull,
      );

      final invalidOp = AiOperation(
        id: 'op-invalid',
        messageId: 'msg-1',
        type: AiOperationType.setRecurrence,
        params: {
          'taskId': 'task-1',
          'frequency': 'weekly',
          'daysOfWeek': [9],
        },
        summary: '非法重复',
        createdAt: 1000,
      );
      expect(
        AiOperationEngine.validate(
          invalidOp,
          currentTasks: tasks,
          currentLists: lists,
        ),
        isNotNull,
      );
    });
  });
}
