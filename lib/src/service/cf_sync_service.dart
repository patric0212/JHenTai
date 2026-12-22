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
  static const int _sqlInChunkSize = 400;
  static const Duration _pushDebounceDuration = Duration(seconds: 15);
  static const Duration _resumeThrottleDuration = Duration(seconds: 60);
  static const Duration _startupPullDelay = Duration(seconds: 3);

  late final Dio _dio;
  Timer? _pushDebounceTimer;
  Timer? _startupTimer;
  bool _isSyncing = false;
  bool _suppressLocalHooks = false;
  DateTime? _lastAutoPullAttempt;

  /// 記憶體髒集合：翻頁／開啟畫廊時僅 O(1) 記錄 key，絕不觸發全表掃描或寫磁碟設定
  final Set<int> _dirtyHistoryGids = {};
  final Set<String> _dirtyProgressKeys = {};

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
      _startupTimer?.cancel();
      _startupTimer = Timer(_startupPullDelay, () {
        unawaited(pullOnly(silent: true));
      });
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

  void onAppInactive() {
    if (cfSyncSetting.enableSync.isFalse || !cfSyncSetting.isConfigured) {
      return;
    }
    if (_hasPendingLocalChanges()) {
      _pushDebounceTimer?.cancel();
      unawaited(pushDirtyOnly());
    }
  }

  void onAppResumed() {
    if (cfSyncSetting.enableSync.isFalse || !cfSyncSetting.isConfigured || cfSyncSetting.autoSyncOnResume.isFalse) {
      return;
    }
    final DateTime now = DateTime.now();
    if (_lastAutoPullAttempt != null && now.difference(_lastAutoPullAttempt!) < _resumeThrottleDuration) {
      return;
    }
    _lastAutoPullAttempt = now;
    unawaited(pullOnly(silent: true));
  }

  bool _hasPendingLocalChanges() {
    return _dirtyHistoryGids.isNotEmpty ||
        _dirtyProgressKeys.isNotEmpty ||
        cfSyncSetting.pendingHistoryDeletes.isNotEmpty ||
        cfSyncSetting.pendingProgressDeletes.isNotEmpty ||
        cfSyncSetting.dirtyConfigs.isNotEmpty;
  }

  void onHistoryRecorded(int gid) {
    if (_suppressLocalHooks || cfSyncSetting.enableSync.isFalse || cfSyncSetting.syncHistory.isFalse) {
      return;
    }
    if (gid <= 0) {
      return;
    }
    _dirtyHistoryGids.add(gid);
    cfSyncSetting.pendingHistoryDeletes.remove(gid.toString());
    _scheduleDebouncedPush();
  }

  void onHistoryBatchRecorded(List<int> gids) {
    if (_suppressLocalHooks || cfSyncSetting.enableSync.isFalse || cfSyncSetting.syncHistory.isFalse) {
      return;
    }
    for (final int gid in gids) {
      if (gid > 0) {
        _dirtyHistoryGids.add(gid);
        cfSyncSetting.pendingHistoryDeletes.remove(gid.toString());
      }
    }
    _scheduleDebouncedPush();
  }

  void onHistoryDeleted(int gid) {
    if (_suppressLocalHooks || cfSyncSetting.enableSync.isFalse || cfSyncSetting.syncHistory.isFalse) {
      return;
    }
    _dirtyHistoryGids.remove(gid);
    cfSyncSetting.pendingHistoryDeletes[gid.toString()] = DateTime.now().toUtc().millisecondsSinceEpoch;
    _scheduleDebouncedPush();
  }

  Future<void> onHistoryDeletedAll() async {
    if (_suppressLocalHooks || cfSyncSetting.enableSync.isFalse || cfSyncSetting.syncHistory.isFalse) {
      return;
    }
    final int now = DateTime.now().toUtc().millisecondsSinceEpoch;
    final List<GalleryHistoryV2Data> rows = await GalleryHistoryDao.selectAll();
    for (final GalleryHistoryV2Data row in rows) {
      _dirtyHistoryGids.remove(row.gid);
      cfSyncSetting.pendingHistoryDeletes[row.gid.toString()] = now;
    }
    await cfSyncSetting.saveBeanConfig();
    _scheduleDebouncedPush();
  }

  void onReadProgressUpdated(String recordKey) {
    if (_suppressLocalHooks || cfSyncSetting.enableSync.isFalse || cfSyncSetting.syncReadProgress.isFalse) {
      return;
    }
    if (recordKey.isEmpty) {
      return;
    }
    _dirtyProgressKeys.add(recordKey);
    cfSyncSetting.pendingProgressDeletes.remove(recordKey);
    _scheduleDebouncedPush();
  }

  void onReadProgressDeleted(String recordKey) {
    if (_suppressLocalHooks || cfSyncSetting.enableSync.isFalse || cfSyncSetting.syncReadProgress.isFalse) {
      return;
    }
    _dirtyProgressKeys.remove(recordKey);
    cfSyncSetting.pendingProgressDeletes[recordKey] = DateTime.now().toUtc().millisecondsSinceEpoch;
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
    _scheduleDebouncedPush();
  }

  void _scheduleDebouncedPush() {
    if (!cfSyncSetting.isConfigured) {
      return;
    }
    _pushDebounceTimer?.cancel();
    _pushDebounceTimer = Timer(_pushDebounceDuration, () {
      unawaited(pushDirtyOnly());
    });
  }

  /// 僅拉取其他裝置的增量更新（背景回前景／啟動時使用，不回推全表）
  Future<({bool ok, String message})> pullOnly({bool silent = true}) async {
    if (!cfSyncSetting.isConfigured) {
      return (ok: false, message: 'cfSyncNotConfigured'.tr);
    }
    if (_isSyncing) {
      return (ok: false, message: 'cfSyncInProgress'.tr);
    }

    _isSyncing = true;
    _lastAutoPullAttempt = DateTime.now();
    if (!silent) {
      updateSafely();
    }

    try {
      final int since = cfSyncSetting.lastPullSince.value;
      final ({int appliedHistory, int appliedProgress, int appliedConfigs, int maxPullSeq}) pullResult =
          await _pullAll(since, excludeSelf: true);

      if (pullResult.maxPullSeq > cfSyncSetting.lastPullSince.value) {
        cfSyncSetting.lastPullSince.value = pullResult.maxPullSeq;
      }

      final String summary =
          '↓ 歷史:${pullResult.appliedHistory} 進度:${pullResult.appliedProgress} 設定:${pullResult.appliedConfigs}';

      if (pullResult.appliedHistory > 0 ||
          pullResult.appliedProgress > 0 ||
          pullResult.appliedConfigs > 0 ||
          pullResult.maxPullSeq > since ||
          !silent) {
        await cfSyncSetting.recordSyncStatus(
          syncAt: DateTime.now().toUtc().millisecondsSinceEpoch,
          message: summary,
        );
      }

      return (ok: true, message: summary);
    } on DioException catch (e) {
      final String msg = e.response?.data?.toString() ?? e.message ?? e.toString();
      log.error('CfSync pullOnly network error', e);
      if (!silent) {
        await cfSyncSetting.recordSyncStatus(
          syncAt: DateTime.now().toUtc().millisecondsSinceEpoch,
          message: 'ERR: $msg',
        );
      }
      return (ok: false, message: msg);
    } catch (e, s) {
      log.error('CfSync pullOnly failed', e, s);
      if (!silent) {
        await cfSyncSetting.recordSyncStatus(
          syncAt: DateTime.now().toUtc().millisecondsSinceEpoch,
          message: 'ERR: $e',
        );
      }
      return (ok: false, message: e.toString());
    } finally {
      _isSyncing = false;
      if (!silent) {
        updateSafely();
      }
    }
  }

  /// 僅推送記憶體髒集合中剛變動的紀錄（O(k)，絕不掃描整張歷史表也不會觸發 pull）
  Future<void> pushDirtyOnly() async {
    if (!cfSyncSetting.isConfigured || _isSyncing || !_hasPendingLocalChanges()) {
      return;
    }

    _pushDebounceTimer?.cancel();
    _isSyncing = true;

    final Set<int> snapshotHistory = Set<int>.of(_dirtyHistoryGids);
    final Set<String> snapshotProgress = Set<String>.of(_dirtyProgressKeys);
    final Map<String, int> snapshotHistoryDeletes = Map<String, int>.of(cfSyncSetting.pendingHistoryDeletes);
    final Map<String, int> snapshotProgressDeletes = Map<String, int>.of(cfSyncSetting.pendingProgressDeletes);
    final Set<String> snapshotConfigs = Set<String>.of(cfSyncSetting.dirtyConfigs);

    _dirtyHistoryGids.clear();
    _dirtyProgressKeys.clear();
    cfSyncSetting.pendingHistoryDeletes.clear();
    cfSyncSetting.pendingProgressDeletes.clear();
    cfSyncSetting.dirtyConfigs.clear();

    try {
      final ({int pushedHistory, int pushedProgress, int pushedConfigs, int pushMarker}) result = await _pushTargeted(
        historyGids: snapshotHistory,
        progressKeys: snapshotProgress,
        historyDeletes: snapshotHistoryDeletes,
        progressDeletes: snapshotProgressDeletes,
        configKeys: snapshotConfigs,
      );

      final String summary =
          '↑ 歷史:${result.pushedHistory} 進度:${result.pushedProgress} 設定:${result.pushedConfigs}';

      if (result.pushedHistory > 0 || result.pushedProgress > 0 || result.pushedConfigs > 0) {
        await cfSyncSetting.recordSyncStatus(
          syncAt: DateTime.now().toUtc().millisecondsSinceEpoch,
          message: summary,
        );
      }
    } catch (e, s) {
      // 推送失敗時把快照塞回待推送集合，確保下次切背景或手動同步不掉資料
      _dirtyHistoryGids.addAll(snapshotHistory);
      _dirtyProgressKeys.addAll(snapshotProgress);
      snapshotHistoryDeletes.forEach((String k, int v) {
        cfSyncSetting.pendingHistoryDeletes.putIfAbsent(k, () => v);
      });
      snapshotProgressDeletes.forEach((String k, int v) {
        cfSyncSetting.pendingProgressDeletes.putIfAbsent(k, () => v);
      });
      cfSyncSetting.dirtyConfigs.addAll(snapshotConfigs);
      log.error('CfSync pushDirtyOnly failed', e, s);
    } finally {
      _isSyncing = false;
    }
  }

  /// 手動同步：增量（pull 排除自身 + push 髒集合）或完整雙向同步（全量 pull + 全量 push）
  Future<({bool ok, String message})> syncNow({bool silent = false, bool fullSync = false}) async {
    if (!cfSyncSetting.isConfigured) {
      return (ok: false, message: 'cfSyncNotConfigured'.tr);
    }
    if (_isSyncing) {
      return (ok: false, message: 'cfSyncInProgress'.tr);
    }

    _pushDebounceTimer?.cancel();
    _isSyncing = true;
    _lastAutoPullAttempt = DateTime.now();
    updateSafely();

    try {
      final int since = fullSync ? 0 : cfSyncSetting.lastPullSince.value;

      final ({int appliedHistory, int appliedProgress, int appliedConfigs, int maxPullSeq}) pullResult =
          await _pullAll(since, excludeSelf: !fullSync);

      late final ({int pushedHistory, int pushedProgress, int pushedConfigs, int pushMarker}) pushResult;
      if (fullSync) {
        pushResult = await _pushAllLocal();
      } else {
        final Set<int> snapshotHistory = Set<int>.of(_dirtyHistoryGids);
        final Set<String> snapshotProgress = Set<String>.of(_dirtyProgressKeys);
        final Map<String, int> snapshotHistoryDeletes = Map<String, int>.of(cfSyncSetting.pendingHistoryDeletes);
        final Map<String, int> snapshotProgressDeletes = Map<String, int>.of(cfSyncSetting.pendingProgressDeletes);
        final Set<String> snapshotConfigs = Set<String>.of(cfSyncSetting.dirtyConfigs);

        _dirtyHistoryGids.clear();
        _dirtyProgressKeys.clear();
        cfSyncSetting.pendingHistoryDeletes.clear();
        cfSyncSetting.pendingProgressDeletes.clear();
        cfSyncSetting.dirtyConfigs.clear();

        try {
          pushResult = await _pushTargeted(
            historyGids: snapshotHistory,
            progressKeys: snapshotProgress,
            historyDeletes: snapshotHistoryDeletes,
            progressDeletes: snapshotProgressDeletes,
            configKeys: snapshotConfigs,
          );
        } catch (e) {
          _dirtyHistoryGids.addAll(snapshotHistory);
          _dirtyProgressKeys.addAll(snapshotProgress);
          snapshotHistoryDeletes.forEach((String k, int v) {
            cfSyncSetting.pendingHistoryDeletes.putIfAbsent(k, () => v);
          });
          snapshotProgressDeletes.forEach((String k, int v) {
            cfSyncSetting.pendingProgressDeletes.putIfAbsent(k, () => v);
          });
          cfSyncSetting.dirtyConfigs.addAll(snapshotConfigs);
          rethrow;
        }
      }

      final int nextPullSince = pullResult.maxPullSeq > since ? pullResult.maxPullSeq : since;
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

  Future<({int appliedHistory, int appliedProgress, int appliedConfigs, int maxPullSeq})> _pullAll(
    int initialSince, {
    required bool excludeSelf,
  }) async {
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

    final String myDeviceId = cfSyncSetting.deviceId.value.trim();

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
          if (excludeSelf && myDeviceId.isNotEmpty) 'excludeDeviceId': myDeviceId,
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
      // 讓出一個繪製幀，避免大量分頁拉取時卡住 UI
      await Future<void>.delayed(const Duration(milliseconds: 16));
    }

    return (
      appliedHistory: appliedHistory,
      appliedProgress: appliedProgress,
      appliedConfigs: appliedConfigs,
      maxPullSeq: maxPullSeq,
    );
  }

  Future<Map<int, int>> _loadLocalHistoryTimesByGids(List<int> gids) async {
    final Map<int, int> result = {};
    for (int i = 0; i < gids.length; i += _sqlInChunkSize) {
      final List<int> chunk = gids.sublist(i, (i + _sqlInChunkSize).clamp(0, gids.length));
      final List<GalleryHistoryV2Data> rows =
          await (appDb.select(appDb.galleryHistoryV2)..where((tbl) => tbl.gid.isIn(chunk))).get();
      for (final GalleryHistoryV2Data r in rows) {
        result[r.gid] = _parseLocalTimeToUtcMs(r.lastReadTime);
      }
    }
    return result;
  }

  Future<int> _applyRemoteHistory(List<dynamic> items) async {
    final List<int> remoteGids = [];
    for (final dynamic raw in items) {
      if (raw is Map) {
        final int gid = (raw['gid'] as num?)?.toInt() ?? -1;
        if (gid > 0) {
          remoteGids.add(gid);
        }
      }
    }
    if (remoteGids.isEmpty) {
      return 0;
    }

    final Map<int, int> localTimeMap = await _loadLocalHistoryTimesByGids(remoteGids);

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

      // 嚴格 <=：時間戳相同代表已一致，絕不重複寫回 SQLite
      if (remoteUpdatedAt <= localUpdatedAt) {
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

    if (toUpsert.isNotEmpty || toDelete.isNotEmpty) {
      await appDb.batch((Batch batch) {
        if (toUpsert.isNotEmpty) {
          batch.insertAllOnConflictUpdate(appDb.galleryHistoryV2, toUpsert);
        }
        if (toDelete.isNotEmpty) {
          batch.deleteWhere(appDb.galleryHistoryV2, (tbl) => tbl.gid.isIn(toDelete));
        }
      });
    }

    return applied;
  }

  Future<Map<String, LocalConfigData>> _loadLocalProgressByGids(List<String> gids) async {
    final Map<String, LocalConfigData> result = {};
    for (int i = 0; i < gids.length; i += _sqlInChunkSize) {
      final List<String> chunk = gids.sublist(i, (i + _sqlInChunkSize).clamp(0, gids.length));
      final List<LocalConfigData> rows = await (appDb.select(appDb.localConfig)
            ..where((tbl) => tbl.configKey.equals(ConfigEnum.readIndexRecord.key) & tbl.subConfigKey.isIn(chunk)))
          .get();
      for (final LocalConfigData r in rows) {
        result[r.subConfigKey] = r;
      }
    }
    return result;
  }

  Future<int> _applyRemoteProgress(List<dynamic> items) async {
    final List<String> remoteGids = [];
    for (final dynamic raw in items) {
      if (raw is Map) {
        final String gid = raw['gid']?.toString().trim() ?? '';
        if (gid.isNotEmpty) {
          remoteGids.add(gid);
        }
      }
    }
    if (remoteGids.isEmpty) {
      return 0;
    }

    final Map<String, LocalConfigData> localMap = await _loadLocalProgressByGids(remoteGids);

    int applied = 0;
    final List<LocalConfigCompanion> toUpsert = [];
    final List<String> toDelete = [];
    final Map<String, int?> cacheUpdates = {};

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
      final LocalConfigData? local = localMap[gid];
      final int localUpdatedAt = local == null ? -1 : _parseLocalTimeToUtcMs(local.utime);

      // 嚴格 <=：時間戳相同代表已一致，絕不重複寫回 SQLite
      if (remoteUpdatedAt <= localUpdatedAt) {
        continue;
      }

      if (deleted) {
        if (local != null) {
          toDelete.add(gid);
          cacheUpdates[gid] = null;
          applied++;
        }
        cfSyncSetting.pendingProgressDeletes.remove(gid);
      } else {
        final int readIndex = (raw['readIndex'] as num?)?.toInt() ?? 0;
        final String utimeStr = _formatUtcMsToLocalString(remoteUpdatedAt);
        toUpsert.add(
          LocalConfigCompanion.insert(
            configKey: ConfigEnum.readIndexRecord.key,
            subConfigKey: gid,
            value: readIndex.toString(),
            utime: utimeStr,
          ),
        );
        cacheUpdates[gid] = readIndex;
        applied++;
      }
    }

    if (toUpsert.isNotEmpty || toDelete.isNotEmpty) {
      await appDb.batch((Batch batch) {
        if (toUpsert.isNotEmpty) {
          batch.insertAllOnConflictUpdate(appDb.localConfig, toUpsert);
        }
        if (toDelete.isNotEmpty) {
          batch.deleteWhere(
            appDb.localConfig,
            (tbl) => tbl.configKey.equals(ConfigEnum.readIndexRecord.key) & tbl.subConfigKey.isIn(toDelete),
          );
        }
      });

      cacheUpdates.forEach(readProgressService.applySyncedProgress);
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
        if (remoteUpdatedAt <= localUpdatedAt) {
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
        searchHistoryService.histories.clear();
        await searchHistoryService.refreshBean();
        cfSyncSetting.dirtyConfigs.remove('searchHistory');
        applied++;
      } else if (configKey == 'quickSearch' && cfSyncSetting.syncQuickSearch.isTrue) {
        final List<LocalConfig> rows = await localConfigService.readWithAllSubKeys(configKey: ConfigEnum.quickSearch);
        final int localUpdatedAt = rows.isEmpty ? -1 : _parseLocalTimeToUtcMs(rows.first.utime);
        if (remoteUpdatedAt <= localUpdatedAt) {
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
        if (remoteUpdatedAt <= localUpdatedAt) {
          continue;
        }

        final List<dynamic> decoded = jsonDecode(payload) as List<dynamic>;
        final List<LocalBlockRule> rules =
            decoded.map((e) => LocalBlockRule.fromJson((e as Map).cast<String, dynamic>())).toList();
        await localBlockRuleService.replaceAllBlockRules(rules);
        cfSyncSetting.blockRulesUpdatedAt.value = remoteUpdatedAt;
        cfSyncSetting.dirtyConfigs.remove('blockRules');
        applied++;
      }
    }

    return applied;
  }

  /// 精準推送記憶體髒集合內的資料（O(k)，完全不掃全表）
  Future<({int pushedHistory, int pushedProgress, int pushedConfigs, int pushMarker})> _pushTargeted({
    required Set<int> historyGids,
    required Set<String> progressKeys,
    required Map<String, int> historyDeletes,
    required Map<String, int> progressDeletes,
    required Set<String> configKeys,
  }) async {
    final int pushStartUtcMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    final List<Map<String, dynamic>> historyPayload = [];
    final List<Map<String, dynamic>> progressPayload = [];
    final List<Map<String, dynamic>> configPayload = [];

    if (cfSyncSetting.syncHistory.isTrue && historyGids.isNotEmpty) {
      final List<int> gidList = historyGids.toList();
      for (int i = 0; i < gidList.length; i += _sqlInChunkSize) {
        final List<int> chunk = gidList.sublist(i, (i + _sqlInChunkSize).clamp(0, gidList.length));
        final List<GalleryHistoryV2Data> rows =
            await (appDb.select(appDb.galleryHistoryV2)..where((tbl) => tbl.gid.isIn(chunk))).get();
        for (final GalleryHistoryV2Data r in rows) {
          final int ts = _parseLocalTimeToUtcMs(r.lastReadTime);
          historyPayload.add({
            'gid': r.gid,
            'jsonBody': r.jsonBody,
            'lastReadAt': ts,
            'deleted': false,
            'clientUpdatedAt': ts,
          });
        }
      }
    }

    if (cfSyncSetting.syncHistory.isTrue && historyDeletes.isNotEmpty) {
      historyDeletes.forEach((String gidStr, int deletedAt) {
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

    if (cfSyncSetting.syncReadProgress.isTrue && progressKeys.isNotEmpty) {
      final Map<String, LocalConfigData> map = await _loadLocalProgressByGids(progressKeys.toList());
      for (final LocalConfigData r in map.values) {
        final int ts = _parseLocalTimeToUtcMs(r.utime);
        progressPayload.add({
          'gid': r.subConfigKey,
          'readIndex': int.tryParse(r.value) ?? 0,
          'deleted': false,
          'clientUpdatedAt': ts,
        });
      }
    }

    if (cfSyncSetting.syncReadProgress.isTrue && progressDeletes.isNotEmpty) {
      progressDeletes.forEach((String gid, int deletedAt) {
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

    if (cfSyncSetting.syncSearchHistory.isTrue && configKeys.contains('searchHistory')) {
      final List<LocalConfig> rows = await localConfigService.readWithAllSubKeys(configKey: ConfigEnum.searchHistory);
      if (rows.isNotEmpty) {
        configPayload.add({
          'configKey': 'searchHistory',
          'payload': rows.first.value,
          'clientUpdatedAt': _parseLocalTimeToUtcMs(rows.first.utime),
        });
      }
    }

    if (cfSyncSetting.syncQuickSearch.isTrue && configKeys.contains('quickSearch')) {
      final List<LocalConfig> rows = await localConfigService.readWithAllSubKeys(configKey: ConfigEnum.quickSearch);
      if (rows.isNotEmpty) {
        configPayload.add({
          'configKey': 'quickSearch',
          'payload': rows.first.value,
          'clientUpdatedAt': _parseLocalTimeToUtcMs(rows.first.utime),
        });
      }
    }

    if (cfSyncSetting.syncBlockRules.isTrue && configKeys.contains('blockRules')) {
      final List<LocalBlockRule> rules = await localBlockRuleService.getBlockRules();
      final int ts = cfSyncSetting.blockRulesUpdatedAt.value > 0
          ? cfSyncSetting.blockRulesUpdatedAt.value
          : pushStartUtcMs;
      configPayload.add({
        'configKey': 'blockRules',
        'payload': jsonEncode(rules.map((e) => e.toJson()).toList()),
        'clientUpdatedAt': ts,
      });
    }

    await _sendPushChunks(
      historyPayload: historyPayload,
      progressPayload: progressPayload,
      configPayload: configPayload,
    );

    return (
      pushedHistory: historyPayload.length,
      pushedProgress: progressPayload.length,
      pushedConfigs: configPayload.length,
      pushMarker: pushStartUtcMs,
    );
  }

  /// 全量推送（僅在用戶手動點擊「完整雙向同步」時執行）
  Future<({int pushedHistory, int pushedProgress, int pushedConfigs, int pushMarker})> _pushAllLocal() async {
    final int pushStartUtcMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    final List<Map<String, dynamic>> historyPayload = [];
    final List<Map<String, dynamic>> progressPayload = [];
    final List<Map<String, dynamic>> configPayload = [];

    if (cfSyncSetting.syncHistory.isTrue) {
      final List<GalleryHistoryV2Data> rows = await GalleryHistoryDao.selectAll();
      for (final GalleryHistoryV2Data r in rows) {
        final int ts = _parseLocalTimeToUtcMs(r.lastReadTime);
        historyPayload.add({
          'gid': r.gid,
          'jsonBody': r.jsonBody,
          'lastReadAt': ts,
          'deleted': false,
          'clientUpdatedAt': ts,
        });
      }
      cfSyncSetting.pendingHistoryDeletes.forEach((String gidStr, int deletedAt) {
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
        progressPayload.add({
          'gid': r.subConfigKey,
          'readIndex': int.tryParse(r.value) ?? 0,
          'deleted': false,
          'clientUpdatedAt': ts,
        });
      }
      cfSyncSetting.pendingProgressDeletes.forEach((String gid, int deletedAt) {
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

    if (cfSyncSetting.syncSearchHistory.isTrue) {
      final List<LocalConfig> rows = await localConfigService.readWithAllSubKeys(configKey: ConfigEnum.searchHistory);
      if (rows.isNotEmpty) {
        configPayload.add({
          'configKey': 'searchHistory',
          'payload': rows.first.value,
          'clientUpdatedAt': _parseLocalTimeToUtcMs(rows.first.utime),
        });
      }
    }

    if (cfSyncSetting.syncQuickSearch.isTrue) {
      final List<LocalConfig> rows = await localConfigService.readWithAllSubKeys(configKey: ConfigEnum.quickSearch);
      if (rows.isNotEmpty) {
        configPayload.add({
          'configKey': 'quickSearch',
          'payload': rows.first.value,
          'clientUpdatedAt': _parseLocalTimeToUtcMs(rows.first.utime),
        });
      }
    }

    if (cfSyncSetting.syncBlockRules.isTrue) {
      final List<LocalBlockRule> rules = await localBlockRuleService.getBlockRules();
      if (rules.isNotEmpty) {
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

    await _sendPushChunks(
      historyPayload: historyPayload,
      progressPayload: progressPayload,
      configPayload: configPayload,
    );

    _dirtyHistoryGids.clear();
    _dirtyProgressKeys.clear();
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

  Future<void> _sendPushChunks({
    required List<Map<String, dynamic>> historyPayload,
    required List<Map<String, dynamic>> progressPayload,
    required List<Map<String, dynamic>> configPayload,
  }) async {
    final int maxBatchCount = [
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

      // 分批之間讓出繪製幀
      if (offset + _pushBatchSize < maxBatchCount) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
  }
}
