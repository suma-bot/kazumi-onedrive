import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/bean/settings/settings_detail_scaffold.dart';
import 'package:kazumi/bean/settings/settings_list.dart';
import 'package:kazumi/pages/settings/sync/onedrive_sync_page.dart';
import 'package:kazumi/pages/settings/sync/sync_settings_page.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/bangumi_sync_service.dart';
import 'package:kazumi/services/sync/onedrive_sync_service.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

const _captureEnabled = bool.fromEnvironment('KAZUMI_UI_CAPTURE');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late PathProviderPlatform originalPaths;

  setUpAll(() async {
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp('kazumi_onedrive_ui_');
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    await GStorage.init();
    if (_captureEnabled) {
      await (FontLoader(
        'MI_Sans_Regular',
      )..addFont(rootBundle.load('assets/fonts/MiSans-Regular.ttf'))).load();
      await (FontLoader(
        'MaterialIcons',
      )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
    }
  });

  setUp(() async {
    BangumiSyncService().resetForTesting();
    await GStorage.putSetting(SettingsKeys.bangumiAccessToken, 'saved-token');
    await GStorage.putSetting(SettingsKeys.bangumiSyncEnable, true);
    await GStorage.putSetting(
      SettingsKeys.webDavURL,
      'https://dav.example.test',
    );
    await GStorage.putSetting(SettingsKeys.webDavEnable, true);
    await GStorage.putSetting(SettingsKeys.webDavEnableHistory, true);
    await GStorage.putSetting(SettingsKeys.webDavEnableCollect, false);
    await GStorage.putSetting(SettingsKeys.webDavEnableDanmakuShield, true);
  });

  tearDownAll(() async {
    await Hive.close();
    PathProviderPlatform.instance = originalPaths;
    final testRoot = directory.absolute.path;
    expect(testRoot.startsWith(Directory.systemTemp.absolute.path), isTrue);
    expect(
      directory.uri.pathSegments.where((part) => part.isNotEmpty).last,
      startsWith('kazumi_onedrive_ui_'),
    );
    await directory.delete(recursive: true);
  });

  for (final brightness in Brightness.values) {
    for (final width in [390.0, 720.0, 1000.0]) {
      testWidgets('overview cloud pair: $brightness at $width', (tester) async {
        final service = _FakeOneDrive()..enabled = false;
        addTearDown(service.dispose);
        await _pump(
          tester,
          SyncSettingsPage(oneDrive: service),
          width: width,
          brightness: brightness,
        );
        final webDav = find.byKey(const ValueKey('sync-card-WebDAV'));
        final oneDrive = find.byKey(const ValueKey('sync-card-OneDrive'));
        expect(find.text('Bangumi'), findsOneWidget);
        expect(find.text('WebDAV'), findsOneWidget);
        expect(find.text('OneDrive'), findsOneWidget);
        expect(
          find.descendant(of: webDav, matching: find.text('已开启')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: oneDrive, matching: find.text('已关闭')),
          findsOneWidget,
        );
        final davRect = tester.getRect(webDav);
        final driveRect = tester.getRect(oneDrive);
        if (width >= 680) {
          expect(driveRect.top, closeTo(davRect.top, 0.01));
          expect(driveRect.height, closeTo(davRect.height, 0.01));
          expect(driveRect.left, greaterThan(davRect.right));
          final davAction = tester.getRect(
            find.descendant(of: webDav, matching: find.byType(FilledButton)),
          );
          final driveAction = tester.getRect(
            find.descendant(of: oneDrive, matching: find.byType(FilledButton)),
          );
          expect(driveAction.bottom, closeTo(davAction.bottom, 0.01));
        } else {
          expect(driveRect.top, greaterThan(davRect.bottom));
          expect(driveRect.left, closeTo(davRect.left, 0.01));
        }
        service.enabled = true;
        service.notifyListeners();
        await tester.pumpAndSettle();
        expect(
          find.descendant(of: oneDrive, matching: find.text('已开启')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('large text stacks cloud cards even on a wide screen', (
    tester,
  ) async {
    final service = _FakeOneDrive();
    addTearDown(service.dispose);
    await _pump(
      tester,
      SyncSettingsPage(oneDrive: service),
      width: 1000,
      textScale: 2,
    );
    final dav = tester.getRect(find.byKey(const ValueKey('sync-card-WebDAV')));
    final drive = tester.getRect(
      find.byKey(const ValueKey('sync-card-OneDrive')),
    );
    expect(drive.top, greaterThan(dav.bottom));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'connect shows browser instructions and disables repeated action',
    (tester) async {
      final service = _FakeOneDrive()
        ..connected = false
        ..enabled = false
        ..connectGate = Completer<void>();
      addTearDown(service.dispose);
      await _pump(tester, OneDriveSyncPage(service: service));
      final semantics = tester.ensureSemantics();
      addTearDown(semantics.dispose);
      expect(_switch(tester, 'onedrive-enabled').onChanged, isNull);
      await tester.tap(find.text('连接 OneDrive'));
      await tester.pump();
      expect(service.connectCalls, 1);
      expect(
        find.text('请在系统浏览器完成 Microsoft 账号授权，然后返回 Kazumi。'),
        findsOneWidget,
      );
      expect(_button(tester, '等待浏览器授权…').onPressed, isNull);
      service.connectGate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('已连接 Microsoft 账号'), findsOneWidget);
      expect(_switch(tester, 'onedrive-enabled').onChanged, isNotNull);
      expect(service.syncCalls, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('independent switch and all categories do not alter WebDAV', (
    tester,
  ) async {
    final service = _FakeOneDrive();
    addTearDown(service.dispose);
    await _pump(tester, OneDriveSyncPage(service: service));
    for (final category in OneDriveSyncCategory.values) {
      final tile = find.byKey(ValueKey('onedrive-category-${category.name}'));
      await tester.ensureVisible(tile);
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(service.isCategoryEnabled(category), isFalse);
    }
    await tester.ensureVisible(find.text('立即同步'));
    expect(_button(tester, '立即同步').onPressed, isNull);
    expect(find.text('请至少选择一类内容，再开始同步。'), findsOneWidget);
    final enabled = find.byKey(const ValueKey('onedrive-enabled'));
    await tester.ensureVisible(enabled);
    await tester.tap(enabled);
    await tester.pumpAndSettle();
    expect(service.enabled, isFalse);
    expect(_switch(tester, 'onedrive-category-history').onChanged, isNull);
    await tester.tap(enabled);
    await tester.pumpAndSettle();
    expect(service.enabled, isTrue);
    expect(service.isCategoryEnabled(OneDriveSyncCategory.history), isFalse);
    expect(service.syncCalls, 0);
    _expectOriginalPreferences();
  });

  testWidgets('sync is busy, presents latest error and retries', (
    tester,
  ) async {
    final service = _FakeOneDrive()
      ..syncGate = Completer<void>()
      ..failNextSync = true;
    addTearDown(service.dispose);
    await _pump(tester, OneDriveSyncPage(service: service));
    await tester.ensureVisible(find.text('立即同步'));
    await tester.tap(find.text('立即同步'));
    await tester.pump();
    expect(service.syncCalls, 1);
    expect(_switch(tester, 'onedrive-enabled').onChanged, isNull);
    expect(_button(tester, '正在同步…').onPressed, isNull);
    service.syncGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('最近错误'), findsOneWidget);
    expect(find.text('连接超时，请检查网络后重试。'), findsOneWidget);
    await tester.ensureVisible(find.text('重试'));
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(service.syncCalls, 2);
    expect(find.text('所选内容已同步'), findsOneWidget);
    expect(find.text('最近错误'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('disconnect requires confirmation and keeps other services', (
    tester,
  ) async {
    final service = _FakeOneDrive();
    addTearDown(service.dispose);
    await _pump(tester, OneDriveSyncPage(service: service));
    await tester.ensureVisible(find.text('断开 OneDrive'));
    await tester.tap(find.text('断开 OneDrive'));
    await tester.pumpAndSettle();
    expect(find.text('断开后停止此设备的 OneDrive 同步。云端文件会保留，不会删除。'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(service.disconnectCalls, 0);
    await tester.tap(find.text('断开 OneDrive'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('断开连接'));
    await tester.pumpAndSettle();
    expect(service.disconnectCalls, 1);
    expect(service.connected, isFalse);
    expect(service.enabled, isFalse);
    expect(find.text('已断开 OneDrive，云端文件已保留。'), findsOneWidget);
    _expectOriginalPreferences();
  });

  testWidgets(
    'unsupported platform explains support and leaves WebDAV visible',
    (tester) async {
      final service = _FakeOneDrive()..supported = false;
      addTearDown(service.dispose);
      await _pump(tester, SyncSettingsPage(oneDrive: service));
      expect(find.text('暂不支持'), findsOneWidget);
      expect(find.text('管理多设备同步'), findsOneWidget);
      await _pump(tester, OneDriveSyncPage(service: service));
      expect(
        find.text('OneDrive 同步目前仅支持 Windows 和 Android。其他平台仍可使用 WebDAV。'),
        findsOneWidget,
      );
      expect(find.text('连接 OneDrive'), findsNothing);
      expect(find.byType(Switch), findsNothing);
      expect(service.connectCalls, 0);
      _expectOriginalPreferences();
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets('detail long error scrolls with large text: $brightness', (
      tester,
    ) async {
      final service = _FakeOneDrive()..lastError = '同步未完成，请检查网络后重试。' * 12;
      addTearDown(service.dispose);
      await _pump(
        tester,
        OneDriveSyncPage(service: service),
        width: 320,
        textScale: 2,
        brightness: brightness,
      );
      await tester.ensureVisible(find.text('断开 OneDrive'));
      expect(tester.takeException(), isNull);
      expect(find.text('断开 OneDrive').hitTestable(), findsOneWidget);
    });
  }

  testWidgets('connection action can receive keyboard focus and activate', (
    tester,
  ) async {
    final service = _FakeOneDrive()
      ..connected = false
      ..enabled = false;
    addTearDown(service.dispose);
    await _pump(tester, OneDriveSyncPage(service: service));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    final button = find.ancestor(
      of: find.text('连接 OneDrive'),
      matching: find.byType(FilledButton),
    );
    final focused = FocusManager.instance.primaryFocus;
    expect(focused, isNotNull);
    expect(
      focused!.context!.findAncestorWidgetOfExactType<FilledButton>(),
      same(tester.widget<FilledButton>(button)),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(service.connectCalls, 1);
  });

  testWidgets('optional fake-only rendered evidence', (tester) async {
    for (final brightness in Brightness.values) {
      for (final width in [390.0, 1000.0]) {
        final service = _FakeOneDrive()..enabled = false;
        addTearDown(service.dispose);
        final size = width == 390 ? 'phone' : 'wide';
        await _pump(
          tester,
          SyncSettingsPage(oneDrive: service),
          width: width,
          height: 1400,
          brightness: brightness,
        );
        await _capture(tester, 'overview-$size-${brightness.name}');
        service.enabled = true;
        await _pump(
          tester,
          OneDriveSyncPage(service: service),
          width: width,
          height: 1400,
          brightness: brightness,
        );
        await _capture(tester, 'onedrive-$size-${brightness.name}');
      }
    }
  }, skip: !_captureEnabled);
}

Future<void> _pump(
  WidgetTester tester,
  Widget child, {
  double width = 390,
  double height = 900,
  Brightness brightness = Brightness.light,
  double textScale = 1,
}) async {
  tester.view.physicalSize = Size(width, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(
        fontFamily: _captureEnabled ? 'MI_Sans_Regular' : null,
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.green,
          brightness: brightness,
        ),
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: RepaintBoundary(
        key: const ValueKey('onedrive-render'),
        child: SettingsPaneScope(
          embedded: true,
          showBackButton: false,
          onBack: () {},
          child: KeyedSubtree(key: UniqueKey(), child: child),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _capture(WidgetTester tester, String name) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('onedrive-render')),
  );
  final image = await boundary.toImage(pixelRatio: 1);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  expect(bytes, isNotNull);
  await tester.runAsync(() async {
    final directory = Directory('.impeccable/review');
    await directory.create(recursive: true);
    await File('${directory.path}/$name.png')
        .writeAsBytes(bytes!.buffer.asUint8List());
  });
}

Switch _switch(WidgetTester tester, String key) => tester.widget<Switch>(
  find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(Switch)),
);

FilledButton _button(WidgetTester tester, String label) =>
    tester.widget<FilledButton>(
      find.ancestor(of: find.text(label), matching: find.byType(FilledButton)),
    );

void _expectOriginalPreferences() {
  expect(GStorage.getSetting(SettingsKeys.webDavEnable), isTrue);
  expect(
    GStorage.getSetting(SettingsKeys.webDavURL),
    'https://dav.example.test',
  );
  expect(GStorage.getSetting(SettingsKeys.webDavEnableHistory), isTrue);
  expect(GStorage.getSetting(SettingsKeys.webDavEnableCollect), isFalse);
  expect(GStorage.getSetting(SettingsKeys.webDavEnableDanmakuShield), isTrue);
  expect(GStorage.getSetting(SettingsKeys.bangumiSyncEnable), isTrue);
  expect(GStorage.getSetting(SettingsKeys.bangumiAccessToken), 'saved-token');
}

class _FakeOneDrive extends ChangeNotifier implements OneDriveSyncService {
  @override
  bool supported = true;
  @override
  bool connected = true;
  @override
  bool isConnecting = false;
  @override
  bool enabled = true;
  @override
  bool isSyncing = false;
  @override
  String? lastError;
  final categories = {
    for (final category in OneDriveSyncCategory.values) category: true,
  };
  int connectCalls = 0;
  int disconnectCalls = 0;
  int syncCalls = 0;
  bool failNextSync = false;
  Completer<void>? connectGate;
  Completer<void>? syncGate;

  @override
  bool isCategoryEnabled(OneDriveSyncCategory category) =>
      categories[category]!;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> connect() async {
    connectCalls++;
    isConnecting = true;
    notifyListeners();
    await connectGate?.future;
    connected = true;
    isConnecting = false;
    lastError = null;
    notifyListeners();
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    connected = false;
    enabled = false;
    lastError = null;
    notifyListeners();
  }

  @override
  Future<void> setEnabled(bool value) async {
    enabled = value;
    notifyListeners();
  }

  @override
  Future<void> setCategoryEnabled(
    OneDriveSyncCategory category,
    bool value,
  ) async {
    categories[category] = value;
    notifyListeners();
  }

  @override
  Future<void> sync([OneDriveSyncCategory? category]) async {
    syncCalls++;
    isSyncing = true;
    notifyListeners();
    await syncGate?.future;
    isSyncing = false;
    if (failNextSync) {
      failNextSync = false;
      lastError = '连接超时，请检查网络后重试。';
      notifyListeners();
      throw StateError('synthetic failure');
    }
    lastError = null;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}
