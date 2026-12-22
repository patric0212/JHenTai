import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:intl/intl.dart';
import 'package:jhentai/src/extension/widget_extension.dart';
import 'package:jhentai/src/service/cf_sync_service.dart';
import 'package:jhentai/src/setting/cf_sync_setting.dart';
import 'package:jhentai/src/utils/snack_util.dart';
import 'package:jhentai/src/utils/toast_util.dart';

class SettingCfSyncPage extends StatefulWidget {
  const SettingCfSyncPage({super.key});

  @override
  State<SettingCfSyncPage> createState() => _SettingCfSyncPageState();
}

class _SettingCfSyncPageState extends State<SettingCfSyncPage> {
  bool _testing = false;
  bool _syncing = false;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(centerTitle: true, title: Text('cfSync'.tr)),
      body: Obx(
        () => ListView(
          padding: const EdgeInsets.only(top: 16),
          children: [
            _buildEnableSync(),
            _buildServerUrl(context),
            _buildSyncSecret(context),
            _buildTestConnection(),
            const Divider(),
            _buildAutoSyncOnResume(),
            _buildSyncHistory(),
            _buildSyncReadProgress(),
            _buildSyncSearchHistory(),
            _buildSyncQuickSearch(),
            _buildSyncBlockRules(),
            const Divider(),
            _buildSyncNow(),
            _buildFullSync(),
            const Divider(),
            _buildStatus(),
          ],
        ).withListTileTheme(context),
      ),
    );
  }

  Widget _buildEnableSync() {
    return SwitchListTile(
      title: Text('cfSyncEnable'.tr),
      subtitle: Text('cfSyncEnableHint'.tr),
      value: cfSyncSetting.enableSync.value,
      onChanged: (bool value) {
        if (value && !cfSyncSetting.isConfigured) {
          toast('cfSyncNotConfigured'.tr);
          return;
        }
        cfSyncSetting.saveEnableSync(value);
      },
    );
  }

  Widget _buildServerUrl(BuildContext context) {
    final String url = cfSyncSetting.serverUrl.value;
    return ListTile(
      title: Text('cfSyncServerUrl'.tr),
      subtitle: Text(url.isEmpty ? 'cfSyncServerUrlHint'.tr : url),
      trailing: const Icon(Icons.edit),
      onTap: () => _showTextEditDialog(
        context: context,
        title: 'cfSyncServerUrl'.tr,
        initialValue: url,
        hintText: 'https://jhentai-sync.xxx.workers.dev',
        obscure: false,
        onSave: cfSyncSetting.saveServerUrl,
      ),
    );
  }

  Widget _buildSyncSecret(BuildContext context) {
    final String secret = cfSyncSetting.syncSecret.value;
    return ListTile(
      title: Text('cfSyncSecret'.tr),
      subtitle: Text(secret.isEmpty ? 'cfSyncSecretHint'.tr : '•' * 12),
      trailing: const Icon(Icons.key),
      onTap: () => _showTextEditDialog(
        context: context,
        title: 'cfSyncSecret'.tr,
        initialValue: secret,
        hintText: 'SYNC_SECRET',
        obscure: true,
        onSave: cfSyncSetting.saveSyncSecret,
      ),
    );
  }

  Widget _buildTestConnection() {
    return ListTile(
      title: Text('cfSyncTestConnection'.tr),
      trailing: _testing
          ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
          : const Icon(Icons.network_check),
      onTap: _testing
          ? null
          : () async {
              setStateSafely(() => _testing = true);
              final ({bool ok, String message}) res = await cfSyncService.testConnection();
              setStateSafely(() => _testing = false);
              snack(res.ok ? 'success'.tr : 'failed'.tr, res.message);
            },
    );
  }

  Widget _buildAutoSyncOnResume() {
    return SwitchListTile(
      title: Text('cfSyncAutoOnResume'.tr),
      subtitle: Text('cfSyncAutoOnResumeHint'.tr),
      value: cfSyncSetting.autoSyncOnResume.value,
      onChanged: cfSyncSetting.saveAutoSyncOnResume,
    );
  }

  Widget _buildSyncHistory() {
    return SwitchListTile(
      title: Text('galleryHistory'.tr),
      value: cfSyncSetting.syncHistory.value,
      onChanged: cfSyncSetting.saveSyncHistory,
    );
  }

  Widget _buildSyncReadProgress() {
    return SwitchListTile(
      title: Text('readIndexRecord'.tr),
      value: cfSyncSetting.syncReadProgress.value,
      onChanged: cfSyncSetting.saveSyncReadProgress,
    );
  }

  Widget _buildSyncSearchHistory() {
    return SwitchListTile(
      title: Text('searchHistory'.tr),
      value: cfSyncSetting.syncSearchHistory.value,
      onChanged: cfSyncSetting.saveSyncSearchHistory,
    );
  }

  Widget _buildSyncQuickSearch() {
    return SwitchListTile(
      title: Text('quickSearch'.tr),
      value: cfSyncSetting.syncQuickSearch.value,
      onChanged: cfSyncSetting.saveSyncQuickSearch,
    );
  }

  Widget _buildSyncBlockRules() {
    return SwitchListTile(
      title: Text('blockRules'.tr),
      value: cfSyncSetting.syncBlockRules.value,
      onChanged: cfSyncSetting.saveSyncBlockRules,
    );
  }

  Widget _buildSyncNow() {
    return ListTile(
      title: Text('cfSyncNow'.tr),
      subtitle: Text('cfSyncNowHint'.tr),
      trailing: _syncing
          ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
          : const Icon(Icons.sync),
      onTap: _syncing ? null : () => _runSync(fullSync: false),
    );
  }

  Widget _buildFullSync() {
    return ListTile(
      title: Text('cfSyncFull'.tr),
      subtitle: Text('cfSyncFullHint'.tr),
      trailing: _syncing
          ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
          : const Icon(Icons.sync_lock),
      onTap: _syncing ? null : () => _runSync(fullSync: true),
    );
  }

  Widget _buildStatus() {
    final int ts = cfSyncSetting.lastSyncAt.value;
    final String timeStr = ts > 0
        ? DateFormat('yyyy-MM-dd HH:mm:ss').format(DateTime.fromMillisecondsSinceEpoch(ts, isUtc: true).toLocal())
        : '-';
    final String msg = cfSyncSetting.lastSyncMessage.value;
    return ListTile(
      title: Text('cfSyncStatus'.tr),
      subtitle: Text(
        'Device: ${cfSyncSetting.deviceId.value}\n'
        'Time: $timeStr\n'
        '${msg.isEmpty ? '-' : msg}',
      ),
      isThreeLine: true,
    );
  }

  Future<void> _runSync({required bool fullSync}) async {
    setStateSafely(() => _syncing = true);
    final ({bool ok, String message}) res = await cfSyncService.syncNow(fullSync: fullSync);
    setStateSafely(() => _syncing = false);
    snack(res.ok ? 'success'.tr : 'failed'.tr, res.message);
  }

  Future<void> _showTextEditDialog({
    required BuildContext context,
    required String title,
    required String initialValue,
    required String hintText,
    required bool obscure,
    required Future<void> Function(String) onSave,
  }) async {
    final TextEditingController controller = TextEditingController(text: initialValue);
    final String? result = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) {
        return AlertDialog(
          title: Text(title),
          content: TextField(
            controller: controller,
            obscureText: obscure,
            decoration: InputDecoration(hintText: hintText),
            autofocus: true,
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(), child: Text('cancel'.tr)),
            TextButton(onPressed: () => Navigator.of(ctx).pop(controller.text), child: Text('OK'.tr)),
          ],
        );
      },
    );
    if (result != null) {
      await onSave(result);
    }
  }
}
