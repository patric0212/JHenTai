import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart';
import 'package:get/get.dart' hide Response;
import 'package:jhentai/src/database/dao/gallery_history_dao.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/extension/get_logic_extension.dart';
import 'package:jhentai/src/service/history_service.dart';
import 'package:jhentai/src/service/jh_service.dart';
import 'package:jhentai/src/service/local_block_rule_service.dart';
import 'package:jhentai/src/service/local_config_service.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/service/quick_search_service.dart';
import 'package:jhentai/src/service/read_progress_service.dart';
import 'package:jhentai/src/service/search_history_service.dart';
import 'package:jhentai/src/setting/cf_sync_setting.dart';

CfSyncService cfSyncService = CfSyncService();

class CfSyncService extends GetxController with JHLifeCircleBeanErrorCatch implements JHLifeCircleBean {
  static const int _pushBatchSize = 300;
  static const int _pullPageLimit = 500;
  static const Duration _pushDebounceDuration = Duration(seconds: 3);
  static const Duration _resumeThrottleDuration = Duration(seconds: 30);

  late final Dio _dio;
  Timer? _pushDebounceTimer;
  bool _isSyncing = false;
  bool _suppressLocalHooks = false;
  DateTime? _lastAutoSyncAttempt;

  bool get isSyncing => _isSyncing;

  @override
  List<JHLifeCircleBean> get initDependencies => super.initDependencies
    ..addAll([
      localConfigService,
      historyService,
      readProgressService,
      quickSearchService,
      searchHistoryService,
      localBlockRuleService,
      cfSyncSetting,
    ]);

  @override
  Future<void> doInitBean() async {
    _dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 30),
        contentType: Headers.jsonContentType,
      ),
    );
    Get.put(this, permanent: true);
  }

  @override
  Future<void> doAfterBeanReady() async {
    if (cfSyncSetting.enableSync.isTrue && cfSyncSetting.isConfigured && cfSyncSetting.autoSyncOnResume.isTrue) {
      unawaited(syncNow(silent: true));
    }
  }

  int _parseLocalTimeToUtcMs(String raw) {
    final DateTime? dt = DateTime.tryParse(raw);
    if (dt == null) {
      return 0;
    }
    return dt.toUtc().millisecondsSinceEpoch;
  }

  String _formatUtcMsToLocalString(int utcMs) {
    return DateTime.fromMillisecondsSinceEpoch(utcMs, isUtc: true).toLocal().toString();
  }

  Options _authOptions() {
    return Options(
      headers: {
        'Authorization': 'Bearer ${cfSyncSetting.syncSecret.value.trim()}',
      },
      contentType: Headers.jsonContentType,
    );
  }

  Future<({bool ok, String message})> testConnection() async {
    if (!cfSyncSetting.isConfigured) {
      return (ok: false, message: 'cfSyncNotConfigured'.tr);
    }

    try {
      final Response<dynamic> res = await _dio.get(
        '${cfSyncSetting.normalizedServerUrl}/api/ping',
        options: _authOptions(),
      );
      final Map<String, dynamic> data = res.data is Map<String, dynamic>
          ? res.data as Map<String, dynamic>
          : jsonDecode(res.data.toString()) as Map<String, dynamic>;

      if (data['ok'] == true) {
        final Map<String, dynamic> stats = (data['stats'] as Map?)?.cast<String, dynamic>() ?? {};
        final int h = (stats['historyCount'] as num?)?.toInt() ?? 0;
        final int p = (stats['progressCount'] as num?)?.toInt() ?? 0;
        final List<dynamic> c = (stats['configKeys'] as List?) ?? [];
        return (ok: true, message: 'OK — 歷史:$h / 進度:$p / 設定:${c.length}');
      }
      return (ok: false, message: data['error']?.toString() ?? 'Unknown response');
    } on DioException catch (e) {
      log.error('CfSync testConnection failed', e);
      return (ok: false, message: e.response?.data?.toString() ?? e.message ?? e.toString());
    } catch (e, s) {
      log.error('CfSync testConnection error', e, s);
      return (ok: false, message: e.toString());
    }
  }

  void onAppResumed() {
    if (cfSyncSetting.enableSync.isFalse || !cfSyncSetting.isConfigured || cfSyncSetting.autoSyncOnResume.isFalse) {
      return;
    }
    final DateTime now = DateTime.now();
    if (_lastAutoSyncAttempt != null && now.difference(_lastAutoSyncAttempt!) < _resumeThrottleDuration) {
      return;
    }
    _lastAutoSyncAttempt = now;
    unawaited(syncNow(silent: true));
  }

  void onHistoryRecorded() {
    if (_suppressLocalHooks || cfSyncSetting.enableSync.isFalse || cfSyncSetting.syncHistory.isFalse) {
      return;
    }
    _scheduleDebouncedPush();
  }

  void onHistoryDeleted(int gid) {
    if (_suppressLocalHooks || cfSyncSetting.enableSync.isFalse || cfSyncSetting.syncHistory.isFalse) {
      return;
    }
    cfSyncSetting.pendingHistoryDeletes[gid.toString()] = DateTime.now().toUtc().millisecondsSinceEpoch;
    unawaited(cfSyncSetting.saveBeanConfig());
    _scheduleDebouncedPush();
  }

  Future<void> onHistoryDeletedAll() async {
    if (_suppressLocalHooks || cfSyncSetting.enableSync.isFalse || cfSyncSetting.syncHistory.isFalse) {
      return;
    }
    await _enqueueAllHistoryDeletes();
  }

  Future<void> _enqueueAllHistoryDeletes() async {
    final int now = DateTime.now().toUtc().millisecondsSinceEpoch;
    final List<GalleryHistoryV2Data> rows = await GalleryHistoryDao.selectAll();
    for (final GalleryHistoryV2Data row in rows) {
      cfSyncSetting.pendingHistoryDeletes[row.gid.toString()] = now;
    }
    await cfSyncSetting.saveBeanConfig();
    _scheduleDebouncedPush();
  }

  void onReadProgressUpdated() {
    if (_suppressLocalHooks || cfSyncSetting.enableSync.isFalse || cfSyncSetting.syncReadProgress.isFalse) {
      return;
    }
    _scheduleDebouncedPush();
  }

  void onReadProgressDeleted(String recordKey) {
    if (_suppressLocalHooks || cfSyncSetting.enableSync.isFalse || cfSyncSetting.syncReadProgress.isFalse) {
      return;
    }
    cfSyncSetting.pendingProgressDeletes[recordKey] = DateTime.now().toUtc().millisecondsSinceEpoch;
    unawaited(cfSyncSetting.saveBeanConfig());
    _scheduleDebouncedPush();
  }

  void onConfigChanged(String configKey) {
    if (_suppressLocalHooks || cfSyncSetting.enableSync.isFalse) {
      return;
    }
    if (configKey == 'searchHistory' && cfSyncSetting.syncSearchHistory.isFalse) {
      return;
    }
    if (configKey == 'quickSearch' && cfSyncSetting.syncQuickSearch.isFalse) {
      return;
    }
    if (configKey == 'blockRules' && cfSyncSetting.syncBlockRules.isFalse) {
      return;
    }

    cfSyncSetting.dirtyConfigs.add(configKey);
    if (configKey == 'blockRules') {
      cfSyncSetting.blockRulesUpdatedAt.value = DateTime.now().toUtc().millisecondsSinceEpoch;
    }
    unawaited(cfSyncSetting.saveBeanConfig());
    _scheduleDebouncedPush();
  }

  void _scheduleDebouncedPush() {
    if (!cfSyncSetting.isConfigured) {
      return;
    }
    _pushDebounceTimer?.cancel();
    _pushDebounceTimer = Timer(_pushDebounceDuration, () {
      unawaited(syncNow(silent: true));
    });
  }

  Future<({bool ok, String message})> syncNow({bool silent = false, bool fullSync = false}) async {
    if (!cfSyncSetting.isConfigured) {
      return (ok: false, message: 'cfSyncNotConfigured'.tr);
    }
    if (_isSyncing) {
      return (ok: false, message: 'cfSyncInProgress'.tr);
    }

    _pushDebounceTimer?.cancel();
    _isSyncing = true;
    _lastAutoSyncAttempt = DateTime.now();
    updateSafely();

    try {
      final int since = fullSync ? 0 : cfSyncSetting.lastPullSince.value;
      final int pushSince = fullSync ? 0 : cfSyncSetting.lastPushTime.value;

      final ({int appliedHistory, int appliedProgress, int appliedConfigs, int maxPullSeq}) pullResult = await _pullAll(since);
      final ({int pushedHistory, int pushedProgress, int pushedConfigs, int pushMarker}) pushResult = await _pushChanges(
        pushSince: pushSince,
        fullSync: fullSync,
      );

      final int nextPullSince = [
        since,
        pullResult.maxPullSeq,
      ].reduce((a, b) => a > b ? a : b);

      cfSyncSetting.lastPullSince.value = nextPullSince;
      if (pushResult.pushMarker > cfSyncSetting.lastPushTime.value) {
        cfSyncSetting.lastPushTime.value = pushResult.pushMarker;
      }

      final String summary =
          '↓ 歷史:${pullResult.appliedHistory} 進度:${pullResult.appliedProgress} 設定:${pullResult.appliedConfigs} | '
          '↑ 歷史:${pushResult.pushedHistory} 進度:${pushResult.pushedProgress} 設定:${pushResult.pushedConfigs}';

      await cfSyncSetting.recordSyncStatus(
        syncAt: DateTime.now().toUtc().millisecondsSinceEpoch,
        message: summary,
      );

      log.info('CfSync done: $summary');
      return (ok: true, message: summary);
    } on DioException catch (e) {
      final String msg = e.response?.data?.toString() ?? e.message ?? e.toString();
      log.error('CfSync network error', e);
      await cfSyncSetting.recordSyncStatus(
        syncAt: DateTime.now().toUtc().millisecondsSinceEpoch,
        message: 'ERR: $msg',
      );
      return (ok: false, message: msg);
    } catch (e, s) {
      log.error('CfSync failed', e, s);
      await cfSyncSetting.recordSyncStatus(
        syncAt: DateTime.now().toUtc().millisecondsSinceEpoch,
        message: 'ERR: $e',
      );
      return (ok: false, message: e.toString());
    } finally {
      _isSyncing = false;
      updateSafely();
    }
  }

  Future<({int appliedHistory, int appliedProgress, int appliedConfigs, int maxPullSeq})> _pullAll(int initialSince) async {
    int historySince = initialSince;
    String historyAfterGid = '';
    int progressSince = initialSince;
    String progressAfterGid = '';
    int configSince = initialSince;
    String configAfterKey = '';

    int appliedHistory = 0;
    int appliedProgress = 0;
    int appliedConfigs = 0;
    int maxPullSeq = initialSince;
    int pageSafety = 0;

    while (pageSafety < 100) {
      pageSafety++;
      final Response<dynamic> res = await _dio.get(
        '${cfSyncSetting.normalizedServerUrl}/api/sync/pull',
        queryParameters: {
          'since': initialSince,
          'limit': _pullPageLimit,
          'historySince': historySince,
          if (historyAfterGid.isNotEmpty) 'historyAfterGid': historyAfterGid,
          'progressSince': progressSince,
          if (progressAfterGid.isNotEmpty) 'progressAfterGid': progressAfterGid,
          'configSince': configSince,
          if (configAfterKey.isNotEmpty) 'configAfterKey': configAfterKey,
        },
        options: _authOptions(),
      );

      final Map<String, dynamic> data = res.data is Map<String, dynamic>
          ? res.data as Map<String, dynamic>
          : jsonDecode(res.data.toString()) as Map<String, dynamic>;

      final List<dynamic> remoteHistory = (data['history'] as List?) ?? [];
      final List<dynamic> remoteProgress = (data['readProgress'] as List?) ?? [];
      final List<dynamic> remoteConfigs = (data['configs'] as List?) ?? [];

      _suppressLocalHooks = true;
      try {
        if (cfSyncSetting.syncHistory.isTrue && remoteHistory.isNotEmpty) {
          appliedHistory += await _applyRemoteHistory(remoteHistory);
        }
        if (cfSyncSetting.syncReadProgress.isTrue && remoteProgress.isNotEmpty) {
          appliedProgress += await _applyRemoteProgress(remoteProgress);
        }
        if (remoteConfigs.isNotEmpty) {
          appliedConfigs += await _applyRemoteConfigs(remoteConfigs);
        }
      } finally {
        _suppressLocalHooks = false;
      }

      final Map<String, dynamic> nextCursor = (data['nextCursor'] as Map?)?.cast<String, dynamic>() ?? {};
      final int nextSince = (nextCursor['since'] as num?)?.toInt() ?? maxPullSeq;
      if (nextSince > maxPullSeq) {
        maxPullSeq = nextSince;
      }

      historySince = (nextCursor['historySince'] as num?)?.toInt() ?? historySince;
      historyAfterGid = nextCursor['historyAfterGid']?.toString() ?? historyAfterGid;
      progressSince = (nextCursor['progressSince'] as num?)?.toInt() ?? progressSince;
      progressAfterGid = nextCursor['progressAfterGid']?.toString() ?? progressAfterGid;
      configSince = (nextCursor['configSince'] as num?)?.toInt() ?? configSince;
      configAfterKey = nextCursor['configAfterKey']?.toString() ?? configAfterKey;

      if (data['hasMore'] != true) {
        break;
      }
    }

    return (
      appliedHistory: appliedHistory,
      appliedProgress: appliedProgress,
      appliedConfigs: appliedConfigs,
      maxPullSeq: maxPullSeq,
    );
  }

  Future<int> _applyRemoteHistory(List<dynamic> items) async {
    final List<GalleryHistoryV2Data> localRows = await GalleryHistoryDao.selectAll();
    final Map<int, int> localTimeMap = {
      for (final r in localRows) r.gid: _parseLocalTimeToUtcMs(r.lastReadTime),
    };

    int applied = 0;
    final List<GalleryHistoryV2Data> toUpsert = [];
    final List<int> toDelete = [];

    for (final dynamic raw in items) {
      if (raw is! Map) {
        continue;
      }
      final int gid = (raw['gid'] as num?)?.toInt() ?? -1;
      if (gid <= 0) {
        continue;
      }

      final bool deleted = raw['deleted'] == true;
      final int remoteUpdatedAt = (raw['clientUpdatedAt'] as num?)?.toInt() ?? 0;
      final int lastReadAt = (raw['lastReadAt'] as num?)?.toInt() ?? remoteUpdatedAt;
      final int localUpdatedAt = localTimeMap[gid] ?? -1;

      if (remoteUpdatedAt < localUpdatedAt) {
        continue;
      }

      if (deleted) {
        if (localUpdatedAt >= 0) {
          toDelete.add(gid);
          applied++;
        }
        cfSyncSetting.pendingHistoryDeletes.remove(gid.toString());
      } else {
        final String jsonBody = raw['jsonBody']?.toString() ?? '';
        if (jsonBody.isEmpty) {
          continue;
        }
        final String localTimeStr = _formatUtcMsToLocalString(lastReadAt);
        toUpsert.add(
          GalleryHistoryV2Data(
            gid: gid,
            jsonBody: jsonBody,
            lastReadTime: localTimeStr,
          ),
        );
        applied++;
      }
    }

    if (toUpsert.isNotEmpty) {
      await GalleryHistoryDao.batchReplaceHistory(toUpsert);
    }
    for (final int gid in toDelete) {
      await GalleryHistoryDao.deleteHistory(gid);
    }

    return applied;
  }

  Future<int> _applyRemoteProgress(List<dynamic> items) async {
    final List<LocalConfig> localRows = await localConfigService.readWithAllSubKeys(configKey: ConfigEnum.readIndexRecord);
    final Map<String, LocalConfig> localMap = {
      for (final r in localRows) r.subConfigKey: r,
    };

    int applied = 0;

    for (final dynamic raw in items) {
      if (raw is! Map) {
        continue;
      }
      final String gid = raw['gid']?.toString().trim() ?? '';
      if (gid.isEmpty) {
        continue;
      }

      final bool deleted = raw['deleted'] == true;
      final int remoteUpdatedAt = (raw['clientUpdatedAt'] as num?)?.toInt() ?? 0;
      final LocalConfig? local = localMap[gid];
      final int localUpdatedAt = local == null ? -1 : _parseLocalTimeToUtcMs(local.utime);

      if (remoteUpdatedAt < localUpdatedAt) {
        continue;
      }

      if (deleted) {
        await localConfigService.delete(configKey: ConfigEnum.readIndexRecord, subConfigKey: gid);
        readProgressService.applySyncedProgress(gid, null);
        cfSyncSetting.pendingProgressDeletes.remove(gid);
        applied++;
      } else {
        final int readIndex = (raw['readIndex'] as num?)?.toInt() ?? 0;
        final String utimeStr = _formatUtcMsToLocalString(remoteUpdatedAt);
        await appDb.managers.localConfig.create(
          (l) => l(
            configKey: ConfigEnum.readIndexRecord.key,
            subConfigKey: gid,
            value: readIndex.toString(),
            utime: utimeStr,
          ),
          mode: InsertMode.insertOrReplace,
        );
        readProgressService.applySyncedProgress(gid, readIndex);
        applied++;
      }
    }

    return applied;
  }

  Future<int> _applyRemoteConfigs(List<dynamic> items) async {
    int applied = 0;

    for (final dynamic raw in items) {
      if (raw is! Map) {
        continue;
      }
      final String configKey = raw['configKey']?.toString() ?? '';
      final String payload = raw['payload']?.toString() ?? '';
      final int remoteUpdatedAt = (raw['clientUpdatedAt'] as num?)?.toInt() ?? 0;

      if (configKey == 'searchHistory' && cfSyncSetting.syncSearchHistory.isTrue) {
        final List<LocalConfig> rows = await localConfigService.readWithAllSubKeys(configKey: ConfigEnum.searchHistory);
        final int localUpdatedAt = rows.isEmpty ? -1 : _parseLocalTimeToUtcMs(rows.first.utime);
        if (remoteUpdatedAt < localUpdatedAt) {
          continue;
        }

        await appDb.managers.localConfig.create(
          (l) => l(
            configKey: ConfigEnum.searchHistory.key,
            subConfigKey: LocalConfigService.defaultSubConfigKey,
            value: payload,
            utime: _formatUtcMsToLocalString(remoteUpdatedAt),
          ),
          mode: InsertMode.insertOrReplace,
        );
        // 避免 SearchHistoryService.applyBeanConfig() 未清空舊清單而重複疊加
        searchHistoryService.histories.clear();
        await searchHistoryService.refreshBean();
        cfSyncSetting.dirtyConfigs.remove('searchHistory');
        applied++;
      } else if (configKey == 'quickSearch' && cfSyncSetting.syncQuickSearch.isTrue) {
        final List<LocalConfig> rows = await localConfigService.readWithAllSubKeys(configKey: ConfigEnum.quickSearch);
        final int localUpdatedAt = rows.isEmpty ? -1 : _parseLocalTimeToUtcMs(rows.first.utime);
        if (remoteUpdatedAt < localUpdatedAt) {
          continue;
        }

        await appDb.managers.localConfig.create(
          (l) => l(
            configKey: ConfigEnum.quickSearch.key,
            subConfigKey: LocalConfigService.defaultSubConfigKey,
            value: payload,
            utime: _formatUtcMsToLocalString(remoteUpdatedAt),
          ),
          mode: InsertMode.insertOrReplace,
        );
        await quickSearchService.refreshBean();
        quickSearchService.updateSafely();
        cfSyncSetting.dirtyConfigs.remove('quickSearch');
        applied++;
      } else if (configKey == 'blockRules' && cfSyncSetting.syncBlockRules.isTrue) {
        final int localUpdatedAt = cfSyncSetting.blockRulesUpdatedAt.value;
        if (remoteUpdatedAt < localUpdatedAt) {
          continue;
        }

        final List<dynamic> decoded = jsonDecode(payload) as List<dynamic>;
        final List<LocalBlockRule> rules = decoded.map((e) => LocalBlockRule.fromJson((e as Map).cast<String, dynamic>())).toList();
        await localBlockRuleService.replaceAllBlockRules(rules);
        cfSyncSetting.blockRulesUpdatedAt.value = remoteUpdatedAt;
        cfSyncSetting.dirtyConfigs.remove('blockRules');
        applied++;
      }
    }

    return applied;
  }

  Future<({int pushedHistory, int pushedProgress, int pushedConfigs, int pushMarker})> _pushChanges({
    required int pushSince,
    required bool fullSync,
  }) async {
    final int pushStartUtcMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    final List<Map<String, dynamic>> historyPayload = [];
    final List<Map<String, dynamic>> progressPayload = [];
    final List<Map<String, dynamic>> configPayload = [];

    if (cfSyncSetting.syncHistory.isTrue) {
      final List<GalleryHistoryV2Data> rows = await GalleryHistoryDao.selectAll();
      for (final GalleryHistoryV2Data r in rows) {
        final int ts = _parseLocalTimeToUtcMs(r.lastReadTime);
        if (fullSync || ts > pushSince) {
          historyPayload.add({
            'gid': r.gid,
            'jsonBody': r.jsonBody,
            'lastReadAt': ts,
            'deleted': false,
            'clientUpdatedAt': ts,
          });
        }
      }
      cfSyncSetting.pendingHistoryDeletes.forEach((gidStr, deletedAt) {
        final int? gid = int.tryParse(gidStr);
        if (gid != null && gid > 0) {
          historyPayload.add({
            'gid': gid,
            'jsonBody': '',
            'lastReadAt': deletedAt,
            'deleted': true,
            'clientUpdatedAt': deletedAt,
          });
        }
      });
    }

    if (cfSyncSetting.syncReadProgress.isTrue) {
      final List<LocalConfig> rows = await localConfigService.readWithAllSubKeys(configKey: ConfigEnum.readIndexRecord);
      for (final LocalConfig r in rows) {
        final int ts = _parseLocalTimeToUtcMs(r.utime);
        if (fullSync || ts > pushSince) {
          progressPayload.add({
            'gid': r.subConfigKey,
            'readIndex': int.tryParse(r.value) ?? 0,
            'deleted': false,
            'clientUpdatedAt': ts,
          });
        }
      }
      cfSyncSetting.pendingProgressDeletes.forEach((gid, deletedAt) {
        if (gid.isNotEmpty) {
          progressPayload.add({
            'gid': gid,
            'readIndex': 0,
            'deleted': true,
            'clientUpdatedAt': deletedAt,
          });
        }
      });
    }

    if (cfSyncSetting.syncSearchHistory.isTrue && (fullSync || cfSyncSetting.dirtyConfigs.contains('searchHistory'))) {
      final List<LocalConfig> rows = await localConfigService.readWithAllSubKeys(configKey: ConfigEnum.searchHistory);
      if (rows.isNotEmpty) {
        configPayload.add({
          'configKey': 'searchHistory',
          'payload': rows.first.value,
          'clientUpdatedAt': _parseLocalTimeToUtcMs(rows.first.utime),
        });
      }
    }

    if (cfSyncSetting.syncQuickSearch.isTrue && (fullSync || cfSyncSetting.dirtyConfigs.contains('quickSearch'))) {
      final List<LocalConfig> rows = await localConfigService.readWithAllSubKeys(configKey: ConfigEnum.quickSearch);
      if (rows.isNotEmpty) {
        configPayload.add({
          'configKey': 'quickSearch',
          'payload': rows.first.value,
          'clientUpdatedAt': _parseLocalTimeToUtcMs(rows.first.utime),
        });
      }
    }

    if (cfSyncSetting.syncBlockRules.isTrue && (fullSync || cfSyncSetting.dirtyConfigs.contains('blockRules'))) {
      final List<LocalBlockRule> rules = await localBlockRuleService.getBlockRules();
      if (rules.isNotEmpty || cfSyncSetting.dirtyConfigs.contains('blockRules')) {
        final int ts = cfSyncSetting.blockRulesUpdatedAt.value > 0
            ? cfSyncSetting.blockRulesUpdatedAt.value
            : pushStartUtcMs;
        configPayload.add({
          'configKey': 'blockRules',
          'payload': jsonEncode(rules.map((e) => e.toJson()).toList()),
          'clientUpdatedAt': ts,
        });
      }
    }

    int maxBatchCount = [
      historyPayload.length,
      progressPayload.length,
      configPayload.length,
    ].reduce((a, b) => a > b ? a : b);

    for (int offset = 0; offset < maxBatchCount; offset += _pushBatchSize) {
      final List<Map<String, dynamic>> hChunk = offset < historyPayload.length
          ? historyPayload.sublist(offset, (offset + _pushBatchSize).clamp(0, historyPayload.length))
          : const [];
      final List<Map<String, dynamic>> pChunk = offset < progressPayload.length
          ? progressPayload.sublist(offset, (offset + _pushBatchSize).clamp(0, progressPayload.length))
          : const [];
      final List<Map<String, dynamic>> cChunk = offset < configPayload.length
          ? configPayload.sublist(offset, (offset + _pushBatchSize).clamp(0, configPayload.length))
          : const [];

      if (hChunk.isEmpty && pChunk.isEmpty && cChunk.isEmpty) {
        break;
      }

      await _dio.post(
        '${cfSyncSetting.normalizedServerUrl}/api/sync/push',
        data: {
          'deviceId': cfSyncSetting.deviceId.value,
          'history': hChunk,
          'readProgress': pChunk,
          'configs': cChunk,
        },
        options: _authOptions(),
      );
    }

    cfSyncSetting.pendingHistoryDeletes.clear();
    cfSyncSetting.pendingProgressDeletes.clear();
    cfSyncSetting.dirtyConfigs.clear();

    return (
      pushedHistory: historyPayload.length,
      pushedProgress: progressPayload.length,
      pushedConfigs: configPayload.length,
      pushMarker: pushStartUtcMs,
    );
  }
}
