import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_core/launcher_core.dart';
import 'package:maclauncher/project_card.dart';

import 'launcher_test_harness.dart';

void writeProjectManifest({
  required Directory root,
  required String dirName,
  required String projectId,
  required String projectName,
  required Map<String, String> services,
}) {
  final dir = Directory('${root.path}/$dirName')..createSync(recursive: true);
  File('${dir.path}/maclauncher.json').writeAsStringSync(
    jsonEncode({
      'schemaVersion': 1,
      'project': {'id': projectId, 'name': projectName},
      'services': [
        for (final entry in services.entries)
          {'id': entry.key, 'name': entry.value},
      ],
    }),
  );
}

void main() {
  testWidgets('历史默认折叠：426 条不构建每行，展开后按需构建并可到达末尾', (tester) async {
    await tester.runAsync(() async {
      final services = <String, String>{'keep': '保留服务'};
      for (var i = 0; i < 426; i++) {
        services['svc-$i'] = '已移除服务 $i';
      }
      final harness = await LauncherTestHarness.create(services: services);
      try {
        LauncherTestHarness.writeManifest(harness.projectDir, {'keep': '保留服务'});
        await harness.refresher.refresh('project-a');
        expect(harness.refresher.retainedServices('project-a'), hasLength(426));

        await tester.pumpWidget(harness.app());
        await settle(tester);
        expect(find.text('已移除声明记录（426 条）'), findsOneWidget);
        expect(find.textContaining('声明已移除'), findsNothing);
        expect(
          find.byKey(const ValueKey('retained-history-list-project-a')),
          findsNothing,
        );

        await tester.tap(find.text('展开'));
        await tester.pumpAndSettle();
        expect(find.text('收起'), findsOneWidget);
        expect(find.text('清除此项目历史…'), findsOneWidget);
        final builtRows = find.textContaining('声明已移除').evaluate().length;
        expect(builtRows, greaterThan(0));
        expect(builtRows, lessThan(426));

        final list = find.byKey(
          const ValueKey('retained-history-list-project-a'),
        );
        expect(list, findsOneWidget);
        await tester.scrollUntilVisible(
          find.textContaining('svc-425'),
          600,
          scrollable: find.descendant(
            of: list,
            matching: find.byType(Scrollable),
          ),
          maxScrolls: 100,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('svc-425'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await harness.dispose();
      }
    });
  });

  testWidgets('取消无变更；确认只清除本项目历史并刷新内容', (tester) async {
    await tester.runAsync(() async {
      final harness = await LauncherTestHarness.create(
        services: {'keep': '保留服务', 'old': '旧服务'},
      );
      try {
        writeProjectManifest(
          root: harness.directory,
          dirName: 'proj-b',
          projectId: 'project-b',
          projectName: '项目乙',
          services: {'keep': '乙保留服务', 'old': '乙旧服务'},
        );
        await harness.bindings.associate(
          '${harness.directory.path}/proj-b/maclauncher.json',
        );
        await harness.preferences.setLoginStartEnabled(
          'project-a',
          'keep',
          true,
        );
        await harness.preferences.setLoginStartEnabled(
          'project-b',
          'keep',
          true,
        );

        LauncherTestHarness.writeManifest(harness.projectDir, {'keep': '保留服务'});
        await harness.refresher.refresh('project-a');
        writeProjectManifest(
          root: harness.directory,
          dirName: 'proj-b',
          projectId: 'project-b',
          projectName: '项目乙',
          services: {'keep': '乙保留服务'},
        );
        await harness.refresher.refresh('project-b');
        expect(harness.refresher.retainedServices('project-a'), hasLength(1));
        expect(harness.refresher.retainedServices('project-b'), hasLength(1));

        final stateFile = File('${harness.directory.path}/config_state.json');
        final bindingsFile = File('${harness.directory.path}/bindings.json');
        final preferencesFile = File(
          '${harness.directory.path}/preferences.json',
        );
        final stateBefore = stateFile.readAsStringSync();
        final bindingsBefore = bindingsFile.readAsStringSync();
        final preferencesBefore = preferencesFile.readAsStringSync();

        await tester.pumpWidget(harness.app());
        await settle(tester);
        expect(find.text('已移除声明记录（1 条）'), findsNWidgets(2));
        await tester.tap(
          find.byKey(const ValueKey('toggle-retained-history-project-a')),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('服务 旧服务（old）'), findsOneWidget);

        final clearButton = find.byKey(
          const ValueKey('clear-retained-history-project-a'),
        );
        await tester.tap(clearButton);
        await tester.pumpAndSettle();
        expect(find.text('清除项目历史记录'), findsOneWidget);
        expect(find.textContaining('仅清除「项目甲」的 1 条已移除声明记录'), findsOneWidget);
        expect(find.textContaining('不涉及其他项目'), findsOneWidget);
        expect(find.textContaining('不会发送任何 SDK 或容器指令'), findsOneWidget);
        expect(find.textContaining('当前服务、绑定与登录启动偏好不受影响'), findsOneWidget);
        expect(find.textContaining('确认期间新增的记录会保留'), findsOneWidget);

        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.text('清除项目历史记录'), findsNothing);
        expect(harness.refresher.retainedServices('project-a'), hasLength(1));
        expect(harness.refresher.retainedServices('project-b'), hasLength(1));
        expect(stateFile.readAsStringSync(), stateBefore);
        expect(bindingsFile.readAsStringSync(), bindingsBefore);
        expect(preferencesFile.readAsStringSync(), preferencesBefore);

        await tester.tap(clearButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text('清除历史'));
        await tester.pump();
        await settle(tester);
        await tester.pumpAndSettle();
        expect(find.text('已清除 1 条已移除声明记录。'), findsOneWidget);
        expect(harness.refresher.retainedServices('project-a'), isEmpty);
        expect(
          harness.refresher.retainedServices('project-b').single.id,
          'old',
        );
        expect(
          harness.bindings.byProjectId('project-a')!.services.map((s) => s.id),
          ['keep'],
        );
        expect(
          harness.bindings.byProjectId('project-b')!.services.map((s) => s.id),
          ['keep'],
        );
        expect(
          harness.preferences.isLoginStartEnabled('project-a', 'keep'),
          isTrue,
        );
        expect(
          harness.preferences.isLoginStartEnabled('project-b', 'keep'),
          isTrue,
        );
        expect(bindingsFile.readAsStringSync(), bindingsBefore);
        expect(preferencesFile.readAsStringSync(), preferencesBefore);

        final reloaded = await ConfigRefresher.load(
          harness.bindings,
          stateFile.path,
        );
        expect(reloaded.retainedServices('project-a'), isEmpty);
        expect(reloaded.retainedServices('project-b').single.id, 'old');

        // Content refreshed after confirm: project-a history gone, project-b
        // history and project-a live service still rendered.
        expect(find.text('已移除声明记录（1 条）'), findsOneWidget);
        expect(find.textContaining('服务 保留服务（keep）'), findsOneWidget);
        expect(find.textContaining('服务 旧服务（old）'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await harness.dispose();
      }
    });
  });

  testWidgets('确认期间新来的已移除声明不会被静默删除', (tester) async {
    await tester.runAsync(() async {
      final harness = await LauncherTestHarness.create(
        services: {'keep': '保留服务', 'old': '旧服务', 'late': '确认期间移除'},
      );
      try {
        LauncherTestHarness.writeManifest(harness.projectDir, {
          'keep': '保留服务',
          'late': '确认期间移除',
        });
        await harness.refresher.refresh('project-a');
        expect(
          harness.refresher.retainedServices('project-a').map((r) => r.id),
          ['old'],
        );

        await tester.pumpWidget(harness.app());
        await settle(tester);
        await tester.tap(
          find.byKey(const ValueKey('toggle-retained-history-project-a')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('clear-retained-history-project-a')),
        );
        await tester.pumpAndSettle();
        expect(find.text('清除项目历史记录'), findsOneWidget);

        // While the confirmation is open, another declaration disappears.
        LauncherTestHarness.writeManifest(harness.projectDir, {'keep': '保留服务'});
        await harness.refresher.refresh('project-a');
        expect(
          harness.refresher.retainedServices('project-a').map((r) => r.id),
          ['old', 'late'],
        );

        await tester.tap(find.text('清除历史'));
        await tester.pump();
        await settle(tester);
        await tester.pumpAndSettle();
        expect(find.text('已清除 1 条已移除声明记录。'), findsOneWidget);
        expect(
          harness.refresher.retainedServices('project-a').map((r) => r.id),
          ['late'],
        );
        expect(
          harness.bindings.byProjectId('project-a')!.services.map((s) => s.id),
          ['keep'],
        );
        final reloaded = await ConfigRefresher.load(
          harness.bindings,
          '${harness.directory.path}/config_state.json',
        );
        expect(reloaded.retainedServices('project-a').map((r) => r.id), [
          'late',
        ]);

        expect(find.text('已移除声明记录（1 条）'), findsOneWidget);
        expect(find.textContaining('确认期间移除'), findsOneWidget);
        expect(find.textContaining('旧服务（old）'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await harness.dispose();
      }
    });
  });

  testWidgets('持久化失败保留记录，关闭提示后可重试成功', (tester) async {
    await tester.runAsync(() async {
      final harness = await LauncherTestHarness.create(
        services: {'keep': '保留服务', 'old': '旧服务'},
      );
      try {
        LauncherTestHarness.writeManifest(harness.projectDir, {'keep': '保留服务'});
        await harness.refresher.refresh('project-a');
        final stateFile = '${harness.directory.path}/config_state.json';
        final before = File(stateFile).readAsStringSync();

        await tester.pumpWidget(harness.app());
        await settle(tester);
        await tester.tap(
          find.byKey(const ValueKey('toggle-retained-history-project-a')),
        );
        await tester.pumpAndSettle();

        final blocker = Directory('$stateFile.tmp')..createSync();
        final clearButton = find.byKey(
          const ValueKey('clear-retained-history-project-a'),
        );
        await tester.tap(clearButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text('清除历史'));
        await tester.pump();
        await settle(tester);
        // The failure alert is open while the busy indicator behind it still
        // animates; advance the dialog transition without settling frames.
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('清除历史记录失败'), findsOneWidget);
        expect(find.textContaining('已保留未清除的记录，可重试。'), findsOneWidget);
        expect(
          harness.refresher.retainedServices('project-a').single.id,
          'old',
        );
        expect(File(stateFile).readAsStringSync(), before);
        final reloaded = await ConfigRefresher.load(
          harness.bindings,
          stateFile,
        );
        expect(reloaded.retainedServices('project-a').single.id, 'old');

        await tester.tap(find.text('知道了'));
        await tester.pumpAndSettle();
        await settle(tester);
        expect(find.text('已移除声明记录（1 条）'), findsOneWidget);
        expect(find.textContaining('服务 旧服务（old）'), findsOneWidget);
        expect(find.text('正在清除…'), findsNothing);
        expect(find.text('清除此项目历史…'), findsOneWidget);

        blocker.deleteSync(recursive: true);
        await tester.tap(clearButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text('清除历史'));
        await tester.pump();
        await settle(tester);
        await tester.pumpAndSettle();
        expect(harness.refresher.retainedServices('project-a'), isEmpty);
        expect(find.textContaining('已移除声明记录（'), findsNothing);
        expect(find.textContaining('声明已移除'), findsNothing);
        final afterRetry = await ConfigRefresher.load(
          harness.bindings,
          stateFile,
        );
        expect(afterRetry.retainedServices('project-a'), isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        await harness.dispose();
      }
    });
  });

  testWidgets('批量忙碌时批量与逐条清除入口都禁用', (tester) async {
    await tester.runAsync(() async {
      final harness = await LauncherTestHarness.create(
        services: {'keep': '保留服务', 'old': '旧服务'},
      );
      try {
        LauncherTestHarness.writeManifest(harness.projectDir, {'keep': '保留服务'});
        await harness.refresher.refresh('project-a');
        final binding = harness.bindings.byProjectId('project-a')!;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: ProjectCard(
                  binding: binding,
                  preferences: harness.preferences,
                  refresher: harness.refresher,
                  handoffStatus: EntryHandoffStatus.unmanaged,
                  onOpenWindow: () {},
                  onRefreshConfig: () {},
                  onReselectConfig: () {},
                  onClearRetained: (_) {},
                  onClearRetainedHistory: (_) {},
                  clearingRetained: true,
                  onChanged: () {},
                ),
              ),
            ),
          ),
        );
        await tester.tap(
          find.byKey(const ValueKey('toggle-retained-history-project-a')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.text('正在清除…'), findsOneWidget);
        expect(
          tester
              .widget<TextButton>(
                find.byKey(const ValueKey('clear-retained-history-project-a')),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester
              .widget<TextButton>(
                find.byKey(const ValueKey('clear-retained-project-a-old')),
              )
              .onPressed,
          isNull,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await harness.dispose();
      }
    });
  });

  testWidgets('窄视口与 200% 文字缩放下列表、批量入口和对话框可操作且不溢出', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    tester.view.physicalSize = const Size(480, 900);
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await tester.runAsync(() async {
      final services = <String, String>{'keep': '保留服务'};
      for (var i = 0; i < 12; i++) {
        services['old-$i'] = '旧服务 $i';
      }
      final harness = await LauncherTestHarness.create(services: services);
      try {
        LauncherTestHarness.writeManifest(harness.projectDir, {'keep': '保留服务'});
        await harness.refresher.refresh('project-a');

        await tester.pumpWidget(harness.app());
        await settle(tester);
        expect(find.text('已移除声明记录（12 条）'), findsOneWidget);
        expect(tester.takeException(), isNull);

        final toggle = find.byKey(
          const ValueKey('toggle-retained-history-project-a'),
        );
        await tester.ensureVisible(toggle);
        await tester.pumpAndSettle();
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final card = tester.getRect(find.byType(ProjectCard));
        final clearButton = find.byKey(
          const ValueKey('clear-retained-history-project-a'),
        );
        expect(clearButton, findsOneWidget);
        final clearRect = tester.getRect(clearButton);
        expect(clearRect.left, greaterThanOrEqualTo(card.left));
        expect(clearRect.right, lessThanOrEqualTo(card.right));

        await tester.ensureVisible(clearButton);
        await tester.pumpAndSettle();
        await tester.tap(clearButton);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('清除项目历史记录'), findsOneWidget);
        final cancelRect = tester.getRect(find.text('取消'));
        expect(cancelRect.left, greaterThanOrEqualTo(0));
        expect(cancelRect.right, lessThanOrEqualTo(480));

        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.text('清除项目历史记录'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await harness.dispose();
      }
    });
  });
}
