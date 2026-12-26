import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

/// Multi-key API vault section for a selected provider: per-key reveal/promote/remove,
/// inline reveal toggle inside [QuillInput], and Add / Save / Clear actions.
class ProviderApiKeyVaultCard extends StatelessWidget {
  const ProviderApiKeyVaultCard({
    super.key,
    required this.controller,
    required this.provider,
    required this.storedKeys,
    required this.revealedIndices,
    required this.apiKeyCtrl,
    required this.apiKeyFocus,
    required this.showKey,
    required this.autoFetchModels,
    required this.onToggleShowKey,
    required this.onToggleRevealIndex,
    required this.onFlushUnsavedConfig,
    required this.onReloadStoredKeys,
    required this.onClearRevealed,
  });

  final FolioController controller;
  final EngineProvider provider;
  final List<String> storedKeys;
  final Set<int> revealedIndices;
  final TextEditingController apiKeyCtrl;
  final FocusNode apiKeyFocus;
  final bool showKey, autoFetchModels;
  final VoidCallback onToggleShowKey;
  final ValueChanged<int> onToggleRevealIndex;
  final Future<void> Function() onFlushUnsavedConfig;
  final Future<void> Function() onReloadStoredKeys;
  final VoidCallback onClearRevealed;

  static String _keyIndexBadge(int n) => '#$n';

  static String _maskKey(String raw) => raw.length <= 8
      ? '••••••••'
      : '${raw.substring(0, 4)}••••${raw.substring(raw.length - 4)}';

  Widget _buildStoredKeyRow(
    BuildContext context,
    BistreLocalizationController l10n,
    int index,
  ) {
    final theme = BistreTheme.of(context);
    final revealed = revealedIndices.contains(index);
    final keyLabel = index == 0
        ? l10n.t(L10nKey.providerKeyPrimaryBadge)
        : _keyIndexBadge(index + 1);
    final keyArgs = <String, Object?>{'label': keyLabel};
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgSurface,
        borderRadius: BistreRadius.circular(BistreRadius.r10),
        border: Border.all(
          color: theme.reducedEffects
              ? theme.borderControl
              : theme.borderHairline,
        ),
      ),
      child: BistreSpacing.steb(10, 7, 6, 7).pad(
        bistreRow([
          WaxSealBadge(
            label: keyLabel,
            status: index == 0 ? WaxSealStatus.ok : WaxSealStatus.neutral,
            tabularFigures: true,
          ),
          const SizedBox(width: 8),
          InkText(
            revealed ? storedKeys[index] : _maskKey(storedKeys[index]),
            role: InkTextRole.codeBlock,
            singleLine: true,
            tabularFigures: true,
          ).exp,
          const SizedBox(width: 4),
          BistreIconButton(
            icon: revealed ? BistreUiIcon.eyeOff : BistreUiIcon.eye,
            size: 13,
            dimension: 28,
            semanticsLabel: l10n.t(
              revealed
                  ? L10nKey.providerKeyHideItem
                  : L10nKey.providerKeyShowItem,
              keyArgs,
            ),
            onPressed: () => onToggleRevealIndex(index),
          ),
          if (index > 0) ...[
            const SizedBox(width: 2),
            EngravedButton(
              label: l10n.t(L10nKey.providerKeyMakePrimary),
              compact: true,
              onPressed: () async {
                onClearRevealed();
                await controller.promoteProviderApiKey(provider.id, index);
                await onReloadStoredKeys();
              },
            ),
          ],
          BistreIconButton(
            key: ValueKey('provider_key_remove_$index'),
            icon: BistreUiIcon.trash,
            size: 13,
            dimension: 28,
            semanticsLabel: l10n.t(L10nKey.providerKeyRemove, keyArgs),
            onPressed: () async {
              final ok = await showBistreConfirmDialog(
                context,
                title: l10n.t(L10nKey.providerKeyRemove, keyArgs),
                message: l10n.t(L10nKey.providerKeyRemoveConfirm, {
                  'provider': provider.name,
                }),
                confirmLabel: l10n.t(L10nKey.providerKeyRemove, keyArgs),
                cancelLabel: l10n.t(L10nKey.threadCancel),
                reduceMotionOverride: controller.reduceMotionOverride,
              );
              if (!ok) return;
              onClearRevealed();
              await controller.removeProviderApiKeyAt(provider.id, index);
              await onReloadStoredKeys();
            },
          ),
        ], max: true),
      ),
    );
  }

  Future<void> _saveOrAddKey() async {
    await onFlushUnsavedConfig();
    final isFirstKey = storedKeys.isEmpty;
    final ok = isFirstKey
        ? await controller.saveProviderApiKey(provider.id, apiKeyCtrl.text)
        : await controller.addProviderApiKey(provider.id, apiKeyCtrl.text);
    if (!ok) return;
    apiKeyCtrl.clear();
    await onReloadStoredKeys();
    if (!isFirstKey && autoFetchModels) {
      unawaited(
        controller.fetchModelsForProvider(provider.id, showErrorToast: true),
      );
    }
  }

  Widget _buildActions(
    BuildContext context,
    BistreLocalizationController l10n,
  ) => bistreWrap([
    EngravedButton(
      label: l10n.t(
        storedKeys.isEmpty
            ? L10nKey.providerActionSaveKey
            : L10nKey.providerKeyAddAction,
      ),
      primary: storedKeys.isEmpty,
      compact: true,
      onPressed: () => unawaited(_saveOrAddKey()),
    ),
    if (provider.hasApiKey && storedKeys.isEmpty)
      EngravedButton(
        key: const Key('provider_api_key_clear'),
        label: l10n.t(L10nKey.providerActionClearKey),
        compact: true,
        onPressed: () async {
          final ok = await showBistreConfirmDialog(
            context,
            title: l10n.t(L10nKey.providerActionClearKey),
            message: l10n.t(L10nKey.providerActionClearKeyConfirm, {
              'provider': provider.name,
            }),
            confirmLabel: l10n.t(L10nKey.providerActionClearKey),
            cancelLabel: l10n.t(L10nKey.threadCancel),
            reduceMotionOverride: controller.reduceMotionOverride,
          );
          if (!ok) return;
          onClearRevealed();
          await controller.clearProviderApiKey(provider.id);
          await onReloadStoredKeys();
        },
      ),
  ], spacing: 8);

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return BistreSettingsSection(
      title: storedKeys.length > 1
          ? '${l10n.t(L10nKey.providerFieldApiKey)} (${storedKeys.length})'
          : l10n.t(L10nKey.providerFieldApiKey),
      subtitle: l10n.t(L10nKey.providerMultiKeyHint),
      children: [
        const EdgeInsetsDirectional.all(BistreSpacing.s16).pad(
          bistreColumn([
            if (storedKeys.isNotEmpty) ...[
              for (var i = 0; i < storedKeys.length; i++) ...[
                _buildStoredKeyRow(context, l10n, i),
                const SizedBox(height: 6),
              ],
              const SizedBox(height: 6),
            ],
            QuillInput(
              key: const Key('provider_api_key_input'),
              controller: apiKeyCtrl,
              focusNode: apiKeyFocus,
              placeholder: l10n.t(
                storedKeys.isEmpty
                    ? L10nKey.providerFieldApiKeyPlaceholder
                    : L10nKey.providerKeyAddPlaceholder,
              ),
              semanticsLabel: l10n.t(L10nKey.providerFieldApiKey),
              maxLines: showKey ? 3 : 1,
              obscureText: !showKey,
              submitOnEnter: !showKey,
              textDirection: TextDirection.ltr,
              onSubmitted: () => unawaited(_saveOrAddKey()),
              trailing: BistreIconButton(
                icon: showKey ? BistreUiIcon.eyeOff : BistreUiIcon.eye,
                size: 16,
                dimension: 28,
                semanticsLabel: l10n.t(
                  showKey
                      ? L10nKey.providerActionHideKey
                      : L10nKey.providerActionShowKey,
                ),
                onPressed: onToggleShowKey,
              ),
            ),
            const SizedBox(height: 10),
            // Wraps: both labels side by side do not fit a phone at 200% text.
            _buildActions(context, l10n),
          ]),
        ),
      ],
    );
  }
}
