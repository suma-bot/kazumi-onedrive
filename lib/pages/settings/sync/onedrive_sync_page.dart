import 'package:flutter/material.dart';

import 'package:kazumi/bean/settings/settings_detail_scaffold.dart';
import 'package:kazumi/bean/settings/settings_list.dart';
import 'package:kazumi/bean/widget/state_presentation.dart';
import 'package:kazumi/pages/settings/sync/sync_settings_widgets.dart';
import 'package:kazumi/services/sync/onedrive_sync_service.dart';

enum _OneDriveAction { connect, save, sync, disconnect }

class OneDriveSyncPage extends StatefulWidget {
  const OneDriveSyncPage({super.key, this.service});

  final OneDriveSyncService? service;

  @override
  State<OneDriveSyncPage> createState() => _OneDriveSyncPageState();
}

class _OneDriveSyncPageState extends State<OneDriveSyncPage> {
  late final _service = widget.service ?? OneDriveSyncService();
  _OneDriveAction? _action;
  Future<void> Function()? _retry;
  String? _error;
  String? _message;

  bool get _busy =>
      _action != null || _service.isConnecting || _service.isSyncing;
  bool get _hasContent =>
      OneDriveSyncCategory.values.any(_service.isCategoryEnabled);
  bool get _canSync =>
      _service.supported &&
      _service.connected &&
      _service.enabled &&
      _hasContent;

  Future<void> _run(
    _OneDriveAction operation,
    Future<void> Function() action, {
    String? success,
  }) async {
    if (_busy) return;
    setState(() {
      _action = operation;
      _error = null;
      _message = null;
    });
    try {
      await action();
      if (!mounted) return;
      _message = success;
      _retry = null;
    } catch (_) {
      if (!mounted) return;
      _error = _service.lastError ?? '操作未完成，请检查网络后重试。';
      _retry = () => _run(operation, action, success: success);
    } finally {
      if (mounted) setState(() => _action = null);
    }
  }

  Future<void> _connect() => _run(
    _OneDriveAction.connect,
    _service.connect,
    success: '已连接 OneDrive，可开启同步并选择内容。',
  );

  Future<void> _sync() =>
      _run(_OneDriveAction.sync, () => _service.sync(), success: '所选内容已同步');

  Future<void> _disconnect() async {
    if (_busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('断开 OneDrive？'),
        content: const Text('断开后停止此设备的 OneDrive 同步。云端文件会保留，不会删除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('断开连接'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _run(
      _OneDriveAction.disconnect,
      _service.disconnect,
      success: '已断开 OneDrive，云端文件已保留。',
    );
  }

  String get _busyMessage {
    if (_action == _OneDriveAction.connect || _service.isConnecting) {
      return '请在系统浏览器完成 Microsoft 账号授权，然后返回 Kazumi。';
    }
    if (_action == _OneDriveAction.sync || _service.isSyncing) {
      return '正在同步所选内容…';
    }
    if (_action == _OneDriveAction.disconnect) return '正在断开 OneDrive…';
    return '正在保存设置…';
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _service,
    builder: (context, _) {
      final error = _error ?? _service.lastError;
      final retry =
          _retry ??
          (!_service.connected ? _connect : (_canSync ? _sync : null));
      return SettingsDetailScaffold(
        title: const Text('OneDrive 同步'),
        body: SyncPageBody(
          maxWidth: 720,
          children: [
            const SyncPageIntro(
              icon: Icons.cloud_outlined,
              title: 'OneDrive',
              description: '连接 Microsoft 云盘，同步观看记录、收藏与弹幕屏蔽词。',
            ),
            if (!_service.supported)
              const SyncFeedback(
                message: 'OneDrive 同步目前仅支持 Windows 和 Android。其他平台仍可使用 WebDAV。',
              )
            else ...[
              SettingsSection(
                margin: EdgeInsets.zero,
                tiles: [
                  SettingsTile(
                    leading: Icons.account_circle_outlined,
                    title: const Text('连接状态'),
                    description: Text(
                      _service.isConnecting
                          ? '正在等待 Microsoft 账号授权'
                          : _service.connected
                          ? '已连接 Microsoft 账号'
                          : '未连接 · 通过系统浏览器安全授权',
                    ),
                    trailing: Icon(
                      _service.connected
                          ? Icons.check_circle_outline_rounded
                          : Icons.link_off_rounded,
                    ),
                  ),
                  SettingsTile.switchTile(
                    key: const ValueKey('onedrive-enabled'),
                    leading: Icons.cloud_sync_rounded,
                    title: const Text('启用 OneDrive'),
                    description: Text(
                      _service.connected
                          ? '独立控制 OneDrive 同步'
                          : '请先连接 Microsoft 账号',
                    ),
                    initialValue: _service.enabled,
                    enabled: _service.connected && !_busy,
                    onToggle: (value) => _run(
                      _OneDriveAction.save,
                      () => _service.setEnabled(value ?? !_service.enabled),
                    ),
                  ),
                ],
                bottomInfo: const Text('此处的设置不影响 WebDAV 或 Bangumi。'),
              ),
              if (!_service.connected)
                StateActionButton(
                  onPressed: _busy ? null : _connect,
                  text:
                      _service.isConnecting ||
                          _action == _OneDriveAction.connect
                      ? '等待浏览器授权…'
                      : '连接 OneDrive',
                  icon: Icons.open_in_new_rounded,
                ),
              if (_busy)
                SyncFeedback(message: _busyMessage, busy: true)
              else if (error != null) ...[
                Semantics(
                  header: true,
                  child: Text(
                    '最近错误',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                SyncFeedback(message: error, error: true),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    onPressed: retry,
                    icon: const Icon(Icons.refresh_rounded),
                    label: const Text('重试'),
                  ),
                ),
              ] else if (_message != null)
                SyncFeedback(message: _message!),
              SettingsSection(
                title: const Text('同步内容'),
                margin: EdgeInsets.zero,
                tiles: [
                  _categoryTile(
                    OneDriveSyncCategory.history,
                    title: '观看记录',
                    description: '播放进度与历史记录',
                    icon: Icons.history_rounded,
                  ),
                  _categoryTile(
                    OneDriveSyncCategory.collectibles,
                    title: '收藏',
                    description: '所有追番分类',
                    icon: Icons.favorite_rounded,
                  ),
                  _categoryTile(
                    OneDriveSyncCategory.danmakuShield,
                    title: '弹幕屏蔽词',
                    description: '关键词与正则表达式',
                    icon: Icons.filter_alt_rounded,
                  ),
                ],
                bottomInfo: Text(
                  !_service.connected
                      ? '连接并开启 OneDrive 后，可选择同步内容。'
                      : !_service.enabled
                      ? '开启 OneDrive 后，可调整同步内容。'
                      : !_hasContent
                      ? '请至少选择一类内容，再开始同步。'
                      : '立即同步只处理已开启的内容。',
                ),
              ),
              StateActionButton(
                onPressed: _canSync && !_busy ? _sync : null,
                text: _service.isSyncing || _action == _OneDriveAction.sync
                    ? '正在同步…'
                    : '立即同步',
                icon: Icons.sync_rounded,
              ),
              if (_service.connected)
                SettingsSection(
                  margin: EdgeInsets.zero,
                  tiles: [
                    SettingsTile(
                      leading: Icons.link_off_rounded,
                      title: const Text('断开 OneDrive'),
                      description: const Text('停止此设备同步，保留云端文件'),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      enabled: !_busy,
                      onPressed: (_) => _disconnect(),
                    ),
                  ],
                ),
            ],
          ],
        ),
      );
    },
  );

  Widget _categoryTile(
    OneDriveSyncCategory category, {
    required String title,
    required String description,
    required IconData icon,
  }) => SettingsTile.switchTile(
    key: ValueKey('onedrive-category-${category.name}'),
    leading: icon,
    title: Text(title),
    description: Text(description),
    initialValue: _service.isCategoryEnabled(category),
    enabled: _service.connected && _service.enabled && !_busy,
    onToggle: (value) => _run(
      _OneDriveAction.save,
      () => _service.setCategoryEnabled(
        category,
        value ?? !_service.isCategoryEnabled(category),
      ),
    ),
  );
}
