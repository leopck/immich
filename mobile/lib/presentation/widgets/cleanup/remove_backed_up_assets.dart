import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/extensions/build_context_extensions.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/providers/cleanup.provider.dart';
import 'package:immich_mobile/providers/haptic_feedback.provider.dart';
import 'package:immich_mobile/services/cleanup.service.dart';
import 'package:immich_mobile/utils/error_handler.dart';

Future<bool> confirmAndRemoveBackedUpAssets(
  BuildContext context,
  WidgetRef ref, {
  required List<LocalAsset> assets,
  required String description,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (_) => _ConfirmationDialog(description: description),
  );
  if (confirmed != true || !context.mounted) {
    return false;
  }

  final CleanupResult result;
  try {
    result = await ref.read(cleanupProvider.notifier).deleteAssets(assets);
  } catch (error, stack) {
    handleError(error, stack: stack, description: 'Failed to free up space');
    return false;
  }

  if (!context.mounted || (result.deleted == 0 && result.kept == 0)) {
    return false;
  }

  if (result.deleted > 0) {
    ref.read(hapticFeedbackProvider.notifier).heavyImpact();
  }
  await showDialog<void>(
    context: context,
    builder: (_) => _ResultDialog(result: result),
  );
  return result.deleted > 0;
}

class _ConfirmationDialog extends StatelessWidget {
  final String description;

  const _ConfirmationDialog({required this.description});

  @override
  Widget build(BuildContext context) {
    final style = context.textTheme.labelLarge?.copyWith(fontSize: 15);
    return AlertDialog(
      title: Text(context.t.cleanup_confirm_prompt_title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 12,
        children: [
          Text(description, style: style),
          if (CurrentPlatform.isIOS)
            Text(context.t.cleanup_icloud_photos_warning, style: style?.copyWith(color: context.colorScheme.error)),
        ],
      ),
      actions: [
        TextButton(onPressed: () => ContextHelper(context).pop(false), child: Text(context.t.cancel)),
        ElevatedButton(
          onPressed: () => ContextHelper(context).pop(true),
          style: ElevatedButton.styleFrom(
            backgroundColor: context.colorScheme.error,
            foregroundColor: context.colorScheme.onError,
          ),
          child: Text(context.t.confirm),
        ),
      ],
    );
  }
}

class _ResultDialog extends StatelessWidget {
  final CleanupResult result;

  const _ResultDialog({required this.result});

  @override
  Widget build(BuildContext context) {
    final style = context.textTheme.labelLarge?.copyWith(fontSize: 16);
    final hasDeleted = result.deleted > 0;
    return AlertDialog(
      icon: Icon(hasDeleted ? Icons.check_circle : Icons.info_outline, color: context.colorScheme.primary, size: 48),
      title: hasDeleted ? Text(context.t.success) : null,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 16,
        children: [
          if (hasDeleted)
            Text(
              context.t.cleanup_deleted_assets(count: result.deleted),
              style: style,
              textAlign: TextAlign.center,
            ),
          if (result.kept > 0)
            Text(
              context.t.cleanup_kept_assets(count: result.kept),
              style: style,
              textAlign: TextAlign.center,
            ),
          if (hasDeleted)
            Text(
              context.t.cleanup_trash_hint,
              style: style?.copyWith(color: context.primaryColor),
              textAlign: TextAlign.center,
            ),
        ],
      ),
      actions: [ElevatedButton(onPressed: () => ContextHelper(context).pop(), child: Text(context.t.done))],
    );
  }
}
