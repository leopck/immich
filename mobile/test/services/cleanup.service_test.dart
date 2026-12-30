import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/services/cleanup.service.dart';
import 'package:mocktail/mocktail.dart';

import '../infrastructure/repository.mock.dart';
import '../repository.mocks.dart';
import '../service.mocks.dart';
import '../unit/factories/local_asset_factory.dart';

void main() {
  late CleanupService sut;

  late MockLocalAssetRepository localAssetRepository;
  late MockAssetMediaRepository assetMediaRepository;
  late MockAssetApiRepository assetApiRepository;
  late MockBackgroundSyncManager backgroundSyncManager;

  setUp(() {
    localAssetRepository = MockLocalAssetRepository();
    assetMediaRepository = MockAssetMediaRepository();
    assetApiRepository = MockAssetApiRepository();
    backgroundSyncManager = MockBackgroundSyncManager();
    sut = CleanupService(localAssetRepository, assetMediaRepository, assetApiRepository, backgroundSyncManager);
  });

  group('CleanupService.deleteBackedUpAssets', () {
    late LocalAsset first;
    late LocalAsset second;

    setUp(() {
      first = LocalAssetFactory.create(id: 'first').copyWith(checksum: 'first-hash');
      second = LocalAssetFactory.create(id: 'second').copyWith(checksum: 'second-hash');

      when(() => backgroundSyncManager.syncLocal()).thenAnswer((_) async => true);
      when(
        () => localAssetRepository.getChecksums(any()),
      ).thenAnswer((_) async => {'first': 'first-hash', 'second': 'second-hash'});
      when(
        () => assetApiRepository.getBackedUpIds(any()),
      ).thenAnswer((invocation) async => (invocation.positionalArguments.first as Map<String, String>).keys.toSet());
      when(
        () => assetMediaRepository.getDeletableIds(any()),
      ).thenAnswer((invocation) async => invocation.positionalArguments.first as List<String>);
      when(
        () => assetMediaRepository.deleteAll(any()),
      ).thenAnswer((invocation) async => (invocation.positionalArguments.first as List<String>).toList());
      when(() => localAssetRepository.deleteAssets(any())).thenAnswer((_) async {});
    });

    test('removes assets confirmed by the server', () async {
      final result = await sut.deleteBackedUpAssets([first, second]);

      expect(result, (deleted: 2, kept: 0));
      verify(() => assetMediaRepository.deleteAll(['first', 'second'])).called(1);
    });

    test('removes nothing when the server cannot be reached', () async {
      when(() => assetApiRepository.getBackedUpIds(any())).thenThrow(Exception('offline'));

      await expectLater(sut.deleteBackedUpAssets([first, second]), throwsException);
      verifyNever(() => assetMediaRepository.deleteAll(any()));
    });

    test('removes nothing when the device state cannot be refreshed', () async {
      when(() => backgroundSyncManager.syncLocal()).thenAnswer((_) async => false);

      await expectLater(sut.deleteBackedUpAssets([first, second]), throwsStateError);
      verifyNever(() => assetApiRepository.getBackedUpIds(any()));
      verifyNever(() => assetMediaRepository.deleteAll(any()));
    });

    test('keeps an asset the server no longer has', () async {
      when(() => assetApiRepository.getBackedUpIds(any())).thenAnswer((_) async => {'second'});

      final result = await sut.deleteBackedUpAssets([first, second]);

      expect(result, (deleted: 1, kept: 1));
      verify(() => assetMediaRepository.deleteAll(['second'])).called(1);
    });

    test('keeps assets edited or removed on the device after the scan', () async {
      when(() => localAssetRepository.getChecksums(any())).thenAnswer((_) async => {'first': 'edited-hash'});

      final result = await sut.deleteBackedUpAssets([first, second]);

      expect(result, (deleted: 0, kept: 2));
      verify(() => assetApiRepository.getBackedUpIds({})).called(1);
      verifyNever(() => assetMediaRepository.deleteAll(any()));
    });

    test('skips an asset the device cannot remove instead of failing the batch', () async {
      when(() => assetMediaRepository.getDeletableIds(any())).thenAnswer((_) async => ['second']);

      final result = await sut.deleteBackedUpAssets([first, second]);

      expect(result, (deleted: 1, kept: 1));
      verify(() => assetMediaRepository.deleteAll(['second'])).called(1);
    });

    test('stops prompting after the system dialog is declined', () async {
      final batchSize = CurrentPlatform.isAndroid ? 2000 : 10000;
      final assets = [
        for (var index = 0; index <= batchSize; index++)
          LocalAssetFactory.create(id: '$index').copyWith(checksum: 'hash-$index'),
      ];
      when(
        () => localAssetRepository.getChecksums(any()),
      ).thenAnswer((_) async => {for (final asset in assets) asset.id: asset.checksum!});
      when(() => assetMediaRepository.deleteAll(any())).thenAnswer((_) async => []);

      final result = await sut.deleteBackedUpAssets(assets);

      expect(result, (deleted: 0, kept: 0));
      verify(() => assetMediaRepository.deleteAll(any())).called(1);
    });
  });

  group('CleanupService.deleteLocalAssets', () {
    test('returns 0 and does nothing for empty input', () async {
      final result = await sut.deleteLocalAssets([]);

      expect(result, 0);
      verifyNever(() => assetMediaRepository.deleteAll(any()));
      verifyNever(() => localAssetRepository.deleteAssets(any()));
    });

    test('deletes in a single batch when under limit', () async {
      final ids = List.generate(999, (i) => 'asset-$i');

      when(() => assetMediaRepository.deleteAll(any())).thenAnswer((invocation) async {
        return (invocation.positionalArguments.first as List<String>).toList();
      });
      when(() => localAssetRepository.deleteAssets(any())).thenAnswer((_) async {});

      final result = await sut.deleteLocalAssets(ids);

      expect(result, ids.length);
      verify(() => assetMediaRepository.deleteAll(ids)).called(1);
      verify(() => localAssetRepository.deleteAssets(ids)).called(1);
    });

    test('deletes in platform-specific batches when over limit', () async {
      final batchSize = CurrentPlatform.isAndroid ? 2000 : 10000;
      final ids = List.generate(batchSize * 2 + 501, (i) => 'asset-$i');
      final capturedBatches = <List<String>>[];

      when(() => assetMediaRepository.deleteAll(any())).thenAnswer((invocation) async {
        final batch = (invocation.positionalArguments.first as List<String>).toList();
        capturedBatches.add(batch);
        return batch;
      });
      when(() => localAssetRepository.deleteAssets(any())).thenAnswer((_) async {});

      final result = await sut.deleteLocalAssets(ids);

      expect(result, ids.length);
      expect(capturedBatches.length, 3);
      expect(capturedBatches[0].length, batchSize);
      expect(capturedBatches[1].length, batchSize);
      expect(capturedBatches[2].length, 501);
      expect(capturedBatches[0].first, 'asset-0');
      expect(capturedBatches[0].last, 'asset-${batchSize - 1}');
      expect(capturedBatches[1].first, 'asset-$batchSize');
      expect(capturedBatches[1].last, 'asset-${batchSize * 2 - 1}');
      expect(capturedBatches[2].first, 'asset-${batchSize * 2}');
      expect(capturedBatches[2].last, 'asset-${batchSize * 2 + 500}');
      verify(() => localAssetRepository.deleteAssets(any())).called(3);
    });
  });
}
