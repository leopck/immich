import 'package:collection/collection.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/constants/enums.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/utils/background_sync.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/infrastructure/repositories/local_asset.repository.dart';
import 'package:immich_mobile/providers/background_sync.provider.dart';
import 'package:immich_mobile/providers/infrastructure/db.provider.dart';
import 'package:immich_mobile/repositories/asset_api.repository.dart';
import 'package:immich_mobile/repositories/asset_media.repository.dart';

final cleanupServiceProvider = Provider<CleanupService>((ref) {
  return CleanupService(
    ref.watch(driftProvider).localAssetRepository,
    ref.watch(assetMediaRepositoryProvider),
    ref.watch(assetApiRepositoryProvider),
    ref.watch(backgroundSyncProvider),
  );
});

typedef CleanupResult = ({int deleted, int kept});

class CleanupService {
  static final int _deleteBatchSize = CurrentPlatform.isAndroid ? 2000 : 10000;

  final LocalAssetRepository _localAssetRepository;
  final AssetMediaRepository _assetMediaRepository;
  final AssetApiRepository _assetApiRepository;
  final BackgroundSyncManager _backgroundSyncManager;

  const CleanupService(
    this._localAssetRepository,
    this._assetMediaRepository,
    this._assetApiRepository,
    this._backgroundSyncManager,
  );

  Future<RemovalCandidatesResult> getRemovalCandidates(
    String userId,
    DateTime cutoffDate, {
    AssetKeepType keepMediaType = AssetKeepType.none,
    bool keepFavorites = true,
    Set<String> keepAlbumIds = const {},
  }) {
    return _localAssetRepository.getRemovalCandidates(
      userId,
      cutoffDate,
      keepMediaType: keepMediaType,
      keepFavorites: keepFavorites,
      keepAlbumIds: keepAlbumIds,
    );
  }

  Future<CleanupResult> deleteBackedUpAssets(List<LocalAsset> assets) async {
    if (assets.isEmpty) {
      return (deleted: 0, kept: 0);
    }

    if (!await _backgroundSyncManager.syncLocal()) {
      throw StateError('Could not refresh the device assets before removing them');
    }

    final currentChecksums = await _localAssetRepository.getChecksums(assets.map((asset) => asset.id));
    final unchanged = {
      for (final asset in assets)
        if (currentChecksums[asset.id] case final checksum? when checksum == asset.checksum) asset.id: checksum,
    };
    final backedUpIds = await _assetApiRepository.getBackedUpIds(unchanged);
    final deletableIds = await _assetMediaRepository.getDeletableIds(backedUpIds.toList());

    int deleted = 0;
    for (final batch in deletableIds.slices(_deleteBatchSize)) {
      final deletedInBatch = await deleteLocalAssets(batch);
      if (deletedInBatch == 0) {
        break;
      }
      deleted += deletedInBatch;
    }

    return (deleted: deleted, kept: assets.length - deletableIds.length);
  }

  Future<int> deleteLocalAssets(List<String> localIds) async {
    if (localIds.isEmpty) {
      return 0;
    }

    int deletedCount = 0;

    for (int index = 0; index < localIds.length; index += _deleteBatchSize) {
      final end = index + _deleteBatchSize < localIds.length ? index + _deleteBatchSize : localIds.length;
      final batch = localIds.sublist(index, end);

      final deletedIds = await _assetMediaRepository.deleteAll(batch);
      if (deletedIds.isNotEmpty) {
        await _localAssetRepository.deleteAssets(deletedIds);
        deletedCount += deletedIds.length;
      }
    }

    return deletedCount;
  }

  /// Returns album IDs that should be kept by default (e.g., messaging app albums)
  Set<String> getDefaultKeepAlbumIds(List<(String id, String name)> albums) {
    const messagingApps = ['whatsapp', 'telegram', 'signal', 'messenger', 'viber', 'wechat', 'line'];

    final toKeep = <String>{};
    for (final (id, name) in albums) {
      final albumName = name.toLowerCase();
      if (messagingApps.any((app) => albumName.contains(app))) {
        toKeep.add(id);
      }
    }
    return toKeep;
  }
}
