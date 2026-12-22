import 'dart:convert';
import 'dart:math';

import 'package:get/get.dart';
import 'package:jhentai/src/enum/config_enum.dart';

import '../service/jh_service.dart';
import '../service/log.dart';

CfSyncSetting cfSyncSetting = CfSyncSetting();

class CfSyncSetting with JHLifeCircleBeanWithConfigStorage implements JHLifeCircleBean {
  RxBool enableSync = false.obs;
  RxString serverUrl = ''.obs;
  RxString syncSecret = ''.obs;
  RxString deviceId = ''.obs;
  RxBool autoSyncOnResume = true.obs;

  RxBool syncHistory = true.obs;
  RxBool syncReadProgress = true.obs;
  RxBool syncSearchHistory = true.obs;
  RxBool syncQuickSearch = true.obs;
  RxBool syncBlockRules = true.obs;

  RxInt lastPullSince = 0.obs;
  RxInt lastPushTime = 0.obs;
  RxInt lastSyncAt = 0.obs;
  RxString lastSyncMessage = ''.obs;
  RxInt blockRulesUpdatedAt = 0.obs;

  /// 待推送的刪除紀錄（tombstone）：gid -> deletedAt UTC ms
  Map<String, int> pendingHistoryDeletes = {};
  Map<String, int> pendingProgressDeletes = {};

  /// 待推送的設定鍵：quickSearch / searchHistory / blockRules
  Set<String> dirtyConfigs = {};

  bool get isConfigured => serverUrl.value.trim().isNotEmpty && syncSecret.value.trim().isNotEmpty;

  String get normalizedServerUrl {
    String url = serverUrl.value.trim();
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    return url;
  }

  @override
  ConfigEnum get configEnum => ConfigEnum.cfSyncSetting;

  @override
  void applyBeanConfig(String configString) {
    Map<String, dynamic> map = jsonDecode(configString) as Map<String, dynamic>;

    enableSync.value = map['enableSync'] ?? enableSync.value;
    serverUrl.value = map['serverUrl'] ?? serverUrl.value;
    syncSecret.value = map['syncSecret'] ?? syncSecret.value;
    deviceId.value = map['deviceId'] ?? deviceId.value;
    autoSyncOnResume.value = map['autoSyncOnResume'] ?? autoSyncOnResume.value;

    syncHistory.value = map['syncHistory'] ?? syncHistory.value;
    syncReadProgress.value = map['syncReadProgress'] ?? syncReadProgress.value;
    syncSearchHistory.value = map['syncSearchHistory'] ?? syncSearchHistory.value;
    syncQuickSearch.value = map['syncQuickSearch'] ?? syncQuickSearch.value;
    syncBlockRules.value = map['syncBlockRules'] ?? syncBlockRules.value;

    lastPullSince.value = map['lastPullSince'] ?? lastPullSince.value;
    lastPushTime.value = map['lastPushTime'] ?? lastPushTime.value;
    lastSyncAt.value = map['lastSyncAt'] ?? lastSyncAt.value;
    lastSyncMessage.value = map['lastSyncMessage'] ?? lastSyncMessage.value;
    blockRulesUpdatedAt.value = map['blockRulesUpdatedAt'] ?? blockRulesUpdatedAt.value;

    if (map['pendingHistoryDeletes'] is Map) {
      pendingHistoryDeletes = (map['pendingHistoryDeletes'] as Map).map(
        (key, value) => MapEntry(key.toString(), (value as num).toInt()),
      );
    }
    if (map['pendingProgressDeletes'] is Map) {
      pendingProgressDeletes = (map['pendingProgressDeletes'] as Map).map(
        (key, value) => MapEntry(key.toString(), (value as num).toInt()),
      );
    }
    if (map['dirtyConfigs'] is List) {
      dirtyConfigs = (map['dirtyConfigs'] as List).map((e) => e.toString()).toSet();
    }
  }

  @override
  String toConfigString() {
    return jsonEncode({
      'enableSync': enableSync.value,
      'serverUrl': serverUrl.value,
      'syncSecret': syncSecret.value,
      'deviceId': deviceId.value,
      'autoSyncOnResume': autoSyncOnResume.value,
      'syncHistory': syncHistory.value,
      'syncReadProgress': syncReadProgress.value,
      'syncSearchHistory': syncSearchHistory.value,
      'syncQuickSearch': syncQuickSearch.value,
      'syncBlockRules': syncBlockRules.value,
      'lastPullSince': lastPullSince.value,
      'lastPushTime': lastPushTime.value,
      'lastSyncAt': lastSyncAt.value,
      'lastSyncMessage': lastSyncMessage.value,
      'blockRulesUpdatedAt': blockRulesUpdatedAt.value,
      'pendingHistoryDeletes': pendingHistoryDeletes,
      'pendingProgressDeletes': pendingProgressDeletes,
      'dirtyConfigs': dirtyConfigs.toList(),
    });
  }

  @override
  Future<void> doInitBean() async {}

  @override
  void doAfterBeanReady() {
    if (deviceId.value.isEmpty) {
      deviceId.value = _generateDeviceId();
      saveBeanConfig();
    }
  }

  String _generateDeviceId() {
    final Random rng = Random.secure();
    const String chars = '0123456789abcdef';
    return List.generate(16, (_) => chars[rng.nextInt(chars.length)]).join();
  }

  Future<void> saveEnableSync(bool value) async {
    log.debug('saveEnableSync: $value');
    enableSync.value = value;
    await saveBeanConfig();
  }

  Future<void> saveServerUrl(String value) async {
    String normalized = value.trim();
    while (normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    serverUrl.value = normalized;
    await saveBeanConfig();
  }

  Future<void> saveSyncSecret(String value) async {
    syncSecret.value = value.trim();
    await saveBeanConfig();
  }

  Future<void> saveAutoSyncOnResume(bool value) async {
    autoSyncOnResume.value = value;
    await saveBeanConfig();
  }

  Future<void> saveSyncHistory(bool value) async {
    syncHistory.value = value;
    await saveBeanConfig();
  }

  Future<void> saveSyncReadProgress(bool value) async {
    syncReadProgress.value = value;
    await saveBeanConfig();
  }

  Future<void> saveSyncSearchHistory(bool value) async {
    syncSearchHistory.value = value;
    await saveBeanConfig();
  }

  Future<void> saveSyncQuickSearch(bool value) async {
    syncQuickSearch.value = value;
    await saveBeanConfig();
  }

  Future<void> saveSyncBlockRules(bool value) async {
    syncBlockRules.value = value;
    await saveBeanConfig();
  }

  Future<void> recordSyncStatus({required int syncAt, required String message}) async {
    lastSyncAt.value = syncAt;
    lastSyncMessage.value = message;
    await saveBeanConfig();
  }
}
