import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/repositories/asset_api.repository.dart';
import 'package:mocktail/mocktail.dart';
import 'package:openapi/api.dart';

class _MockAssetsApi extends Mock implements AssetsApi {}

class _MockStacksApi extends Mock implements StacksApi {}

class _MockTrashApi extends Mock implements TrashApi {}

void main() {
  late _MockAssetsApi assetsApi;
  late AssetApiRepository sut;

  setUpAll(() => registerFallbackValue(AssetBulkUploadCheckDto()));

  setUp(() {
    assetsApi = _MockAssetsApi();
    sut = AssetApiRepository(assetsApi, _MockStacksApi(), _MockTrashApi());
  });

  test('only confirms assets the server still holds outside the trash', () async {
    when(() => assetsApi.checkBulkUpload(any())).thenAnswer(
      (_) async => AssetBulkUploadCheckResponseDto(
        results: [
          AssetBulkUploadCheckResult(
            id: 'stored',
            action: AssetUploadAction.reject,
            assetId: const Optional.present('remote'),
            isTrashed: const Optional.present(false),
          ),
          AssetBulkUploadCheckResult(
            id: 'trashed',
            action: AssetUploadAction.reject,
            assetId: const Optional.present('remote-trashed'),
            isTrashed: const Optional.present(true),
          ),
          AssetBulkUploadCheckResult(id: 'missing', action: AssetUploadAction.accept),
        ],
      ),
    );

    expect(await sut.getBackedUpIds({'stored': 'a', 'trashed': 'b', 'missing': 'c'}), {'stored'});
  });

  test('checks large libraries in several requests', () async {
    final sizes = <int>[];
    when(() => assetsApi.checkBulkUpload(any())).thenAnswer((invocation) async {
      sizes.add((invocation.positionalArguments.first as AssetBulkUploadCheckDto).assets.length);
      return AssetBulkUploadCheckResponseDto();
    });

    expect(await sut.getBackedUpIds({for (var index = 0; index < 5001; index++) '$index': 'hash'}), isEmpty);
    expect(sizes, [5000, 1]);
  });
}
