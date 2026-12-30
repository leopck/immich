import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/extensions/build_context_extensions.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/infrastructure/repositories/local_asset.repository.dart';
import 'package:immich_mobile/presentation/widgets/cleanup/remove_backed_up_assets.dart';
import 'package:immich_mobile/providers/cleanup.provider.dart';
import 'package:immich_mobile/routing/router.dart';
import 'package:immich_mobile/utils/bytes_units.dart';
import 'package:immich_ui/immich_ui.dart';

class FreeUpSpaceCard extends ConsumerWidget {
  const FreeUpSpaceCard({super.key});

  Future<void> _remove(BuildContext context, WidgetRef ref, RemovalCandidatesResult candidates) async {
    await confirmAndRemoveBackedUpAssets(
      context,
      ref,
      assets: candidates.assets,
      description: context.t.cleanup_quick_confirm_description(count: candidates.assets.length),
    );
    if (context.mounted) {
      ref.invalidate(reclaimableAssetsProvider);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final candidates = ref.watch(reclaimableAssetsProvider);
    final isDeleting = ref.watch(cleanupProvider.select((state) => state.isDeleting));

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: candidates.when(
          skipLoadingOnReload: true,
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, _) => Text(context.t.scaffold_body_error_occurred),
          data: (value) => value.assets.isEmpty
              ? Text(context.t.cleanup_nothing_to_remove, style: context.textTheme.titleSmall)
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 12,
                  children: [
                    Text(
                      context.t.cleanup_ready_to_remove(count: value.assets.length),
                      style: context.textTheme.titleSmall,
                    ),
                    ImmichTextButton(
                      icon: Icons.cleaning_services_outlined,
                      labelText: value.totalBytes > 0
                          ? context.t.cleanup_free_up_action(size: formatBytes(value.totalBytes))
                          : context.t.free_up_space,
                      loading: isDeleting,
                      onPressed: () => _remove(context, ref, value),
                    ),
                    TextButton(
                      onPressed: () => unawaited(context.pushRoute(CleanupPreviewRoute(assets: value.assets))),
                      child: Text(context.t.preview),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}
