import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/constants/enums.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/infrastructure/repositories/local_asset.repository.dart';
import 'package:immich_mobile/presentation/widgets/cleanup/free_up_space_card.widget.dart';
import 'package:immich_mobile/services/cleanup.service.dart';
import 'package:immich_ui/immich_ui.dart';
import 'package:mocktail/mocktail.dart';

import '../factories/local_asset_factory.dart';
import 'presentation_context.dart';

void main() {
  late PresentationContext context;
  late List<LocalAsset> assets;

  setUpAll(() {
    registerFallbackValue(DateTime(2000));
    registerFallbackValue(AssetKeepType.none);
  });

  setUp(() async {
    context = await PresentationContext.create();
    assets = [LocalAssetFactory.create(), LocalAssetFactory.create()];
  });
  tearDown(() => context.dispose());

  void stubCandidates(List<LocalAsset> candidates) {
    when(
      () => context.service.cleanup.service.getRemovalCandidates(
        any(),
        any(),
        keepMediaType: any(named: 'keepMediaType'),
        keepFavorites: any(named: 'keepFavorites'),
        keepAlbumIds: any(named: 'keepAlbumIds'),
      ),
    ).thenAnswer((_) async => RemovalCandidatesResult(assets: candidates, totalBytes: 3 * 1024 * 1024));
  }

  void stubRemoval(Future<CleanupResult> Function() removal) =>
      when(() => context.service.cleanup.service.deleteBackedUpAssets(any())).thenAnswer((_) => removal());

  Future<void> tapRemove(WidgetTester tester) async {
    await tester.pumpTestWidget(context, const FreeUpSpaceCard());
    await tester.tap(find.byType(ImmichTextButton));
    await tester.pumpAndSettle();
  }

  testWidgets('shows the reclaimable size and removes nothing before confirmation', (tester) async {
    stubCandidates(assets);

    await tapRemove(tester);

    expect(find.text('Free up 3.0 MiB'), findsOneWidget);
    expect(find.byType(AlertDialog), findsOneWidget);
    verifyNever(() => context.service.cleanup.service.deleteBackedUpAssets(any()));

    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextButton)));
    await tester.pumpAndSettle();
    verifyNever(() => context.service.cleanup.service.deleteBackedUpAssets(any()));
  });

  testWidgets('removes the confirmed assets and reports the ones it kept', (tester) async {
    stubCandidates(assets);
    stubRemoval(() async => (deleted: 1, kept: 1));

    await tapRemove(tester);
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.byType(ElevatedButton)));
    await tester.pumpAndSettle();

    verify(() => context.service.cleanup.service.deleteBackedUpAssets(assets)).called(1);
    expect(find.text('Moved 1 assets to device trash'), findsOneWidget);
    expect(find.textContaining('Kept 1 item'), findsOneWidget);
  });

  testWidgets('does not report success when the server check fails', (tester) async {
    stubCandidates(assets);
    stubRemoval(() async => throw Exception('offline'));

    await tapRemove(tester);
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.byType(ElevatedButton)));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(SnackBar), findsOneWidget);
  });

  testWidgets('offers no removal when nothing is backed up', (tester) async {
    stubCandidates([]);

    await tester.pumpTestWidget(context, const FreeUpSpaceCard());

    expect(find.byType(ImmichTextButton), findsNothing);
    expect(find.text('No backed up items to remove'), findsOneWidget);
  });
}
