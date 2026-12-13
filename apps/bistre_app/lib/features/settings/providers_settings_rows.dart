part of 'providers_settings_view.dart';

class _ProviderListRow extends StatefulWidget {
  const _ProviderListRow({
    required this.provider,
    required this.selected,
    required this.isActiveGlobal,
    required this.onTap,
    this.cardRow = false,
  });

  final EngineProvider provider;
  final bool selected;
  final bool isActiveGlobal;
  final VoidCallback onTap;
  final bool cardRow;

  @override
  State<_ProviderListRow> createState() => _ProviderListRowState();
}

class _ProviderListRowState extends State<_ProviderListRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final p = widget.provider;

    return RepaintBoundary(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: PressFeedback(
          pressScale: kRowPressScale,
          hoverScale: 1,
          child: PressableArea(
            label: p.name,
            borderRadius: BorderRadius.circular(10),
            onPressed: widget.onTap,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: widget.cardRow
                    ? (_hovered ? theme.hoverTint : null)
                    : widget.selected
                    ? theme.bgElevated
                    : (_hovered ? theme.hoverTint : null),
                borderRadius: widget.cardRow
                    ? BorderRadius.zero
                    : BorderRadius.circular(10),
                border: !widget.cardRow && widget.selected
                    ? Border.all(color: theme.borderHairline)
                    : null,
                boxShadow: !widget.cardRow && widget.selected
                    ? theme.cardShadow
                    : null,
              ),
              child: Padding(
                padding: EdgeInsetsDirectional.symmetric(
                  horizontal: widget.cardRow ? BistreSpacing.s16 : 10,
                  vertical: widget.cardRow ? 12 : 9,
                ),
                child: Row(
                  children: [
                    LabIcon(
                      iconSlug: p.iconSlug,
                      customIconPath: p.customIconPath,
                      dialect: p.dialect,
                      providerName: p.name,
                      size: 18,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          InkText(
                            p.name,
                            role: widget.selected || widget.cardRow
                                ? InkTextRole.labelStrong
                                : InkTextRole.bodyCompact,
                            color: p.isEnabled
                                ? theme.inkPrimary
                                : theme.inkMuted,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          if (p.defaultModel.isNotEmpty)
                            InkText(
                              p.defaultModel,
                              role: InkTextRole.captionMeta,
                              color: theme.inkMuted,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox.square(
                      dimension: 7,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: widget.isActiveGlobal
                              ? theme.accentWax
                              : (p.isReady
                                    ? theme.statusOk
                                    : theme.borderHairline),
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                    if (widget.cardRow) ...[
                      const SizedBox(width: 8),
                      BistreIcon(
                        BistreUiIcon.chevronEnd,
                        size: 13,
                        color: theme.inkMuted,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SelectableModelRow extends StatefulWidget {
  const _SelectableModelRow({
    required this.model,
    required this.selected,
    required this.onTap,
    required this.onConfigure,
    required this.onHide,
  });

  final EngineProviderModel model;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onConfigure;
  final VoidCallback onHide;

  @override
  State<_SelectableModelRow> createState() => _SelectableModelRowState();
}

class _SelectableModelRowState extends State<_SelectableModelRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return RepaintBoundary(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: PressFeedback(
          pressScale: kRowPressScale,
          hoverScale: 1,
          child: PressableArea(
            label: widget.model.id,
            borderRadius: BorderRadius.circular(7),
            onPressed: widget.onTap,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: widget.selected || _hovered ? theme.hoverTint : null,
                borderRadius: BorderRadius.circular(7),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: InkText(
                        widget.model.id,
                        role: InkTextRole.captionMeta,
                        color: widget.selected
                            ? theme.inkPrimary
                            : theme.inkSecondary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (widget.selected) ...[
                      BistreIcon(
                        BistreUiIcon.check,
                        size: 13,
                        color: theme.accentBrass,
                      ),
                      const SizedBox(width: 4),
                    ],
                    BistreIconButton(
                      icon: BistreUiIcon.settings,
                      size: 12,
                      dimension: 24,
                      semanticsLabel: l10n.t(L10nKey.providerModelSettings),
                      onPressed: widget.onConfigure,
                    ),
                    BistreIconButton(
                      icon: BistreUiIcon.trash,
                      size: 12,
                      dimension: 24,
                      semanticsLabel: l10n.t(L10nKey.threadDelete),
                      onPressed: widget.onHide,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The empty state and the add-a-provider panel of the Providers page.
extension _ProviderCreateFlow on _ProvidersSettingsViewState {
  Widget _buildEmptyState(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    return FolioSurface(
      tone: FolioTone.elevated,
      padding: const EdgeInsetsDirectional.all(BistreSpacing.s24),
      borderRadius: 14,
      boxShadow: theme.cardShadow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkText(
            l10n.t(L10nKey.providerEmptyTitle),
            role: InkTextRole.titleMedium,
          ),
          const SizedBox(height: 6),
          InkText(
            l10n.t(L10nKey.providerEmptyBody),
            role: InkTextRole.bodyCompact,
            color: theme.inkSecondary,
          ),
          const SizedBox(height: BistreSpacing.s16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              EngravedButton(
                label: l10n.t(L10nKey.providerAddButton),
                primary: true,
                leading: BistreIcon(
                  BistreUiIcon.plus,
                  size: 14,
                  color: theme.onAccentWax,
                ),
                onPressed: () => _openCreateFlow(kProviderPresets.first),
              ),
              EngravedButton(
                label: l10n.t(L10nKey.providerImportShareCode),
                leading: BistreIcon(
                  BistreUiIcon.download,
                  size: 13,
                  color: theme.inkSecondary,
                ),
                onPressed: _openImportFlow,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildCreatePanel(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(l10n.t(L10nKey.providerAddTitle), role: InkTextRole.titleLarge),
        const SizedBox(height: 4),
        InkText(
          l10n.t(L10nKey.providerAddSubtitle),
          role: InkTextRole.bodyCompact,
          color: theme.inkSecondary,
        ),
        const SizedBox(height: BistreSpacing.s16),
        VerticalFuzzyPicker<ProviderPreset>(
          items: kProviderPresets,
          maxHeight: 180,
          showSearch: false,
          labelOf: (tpl) => tpl.name,
          searchFieldsOf: (tpl) => <String>[
            tpl.name,
            tpl.dialect,
            tpl.iconSlug,
          ],
          leadingOf: (tpl, _) => LabIcon(iconSlug: tpl.iconSlug, size: 18),
          isSelected: (tpl) =>
              _newIconSlug == tpl.iconSlug && _newDialect == tpl.dialect,
          onSelected: _openCreateFlow,
        ),
        const SizedBox(height: BistreSpacing.s16),
        BistreSettingsSection(
          children: [
            BistreSettingRow(
              label: l10n.t(L10nKey.providerIconLabel),
              trailing: EngravedButton(
                label: l10n.t(L10nKey.providerIconChange),
                compact: true,
                leading: LabIcon(iconSlug: _newIconSlug, size: 15),
                trailing: BistreIcon(
                  _newIconPickerOpen
                      ? BistreUiIcon.chevronUp
                      : BistreUiIcon.chevronDown,
                  size: 12,
                  color: theme.inkMuted,
                ),
                onPressed: () =>
                    _rebuild(() => _newIconPickerOpen = !_newIconPickerOpen),
              ),
              bottom: _newIconPickerOpen
                  ? VerticalFuzzyPicker<LabIconEntry>(
                      searchFieldKey: const ValueKey<String>(
                        'provider_create_icon_search',
                      ),
                      items: LabIconCatalog.all,
                      maxHeight: 220,
                      searchPlaceholder: l10n.t(
                        L10nKey.settingsProvidersSearchIcons,
                      ),
                      labelOf: (e) => e.displayName,
                      searchFieldsOf: (e) => <String>[e.displayName, e.slug],
                      leadingOf: (e, _) => LabIcon(iconSlug: e.slug, size: 18),
                      isSelected: (e) => _newIconSlug == e.slug,
                      onSelected: (e) => _rebuild(() {
                        _newIconSlug = e.slug;
                        _newIconPickerOpen = false;
                      }),
                    )
                  : null,
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.providerFieldName),
              bottom: QuillInput(
                controller: _newNameCtrl,
                focusNode: _newNameFocus,
                placeholder: l10n.t(L10nKey.providerFieldNamePlaceholder),
                maxLines: 1,
                submitOnEnter: false,
                onSubmitted: () {},
              ),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsProviderApiFormat),
              trailing: BistreDropdown<String>(
                key: const ValueKey<String>('provider_add_format_dropdown'),
                semanticsLabel: l10n.t(L10nKey.settingsProviderApiFormat),
                selected: _newDialect,
                onSelected: (v) => _rebuild(() => _newDialect = v),
                options: <BistreDropdownOption<String>>[
                  BistreDropdownOption<String>(
                    value: 'openai',
                    label: l10n.t(L10nKey.providerDialectOpenai),
                  ),
                  BistreDropdownOption<String>(
                    value: 'google_gemini',
                    label: l10n.t(L10nKey.providerDialectGemini),
                  ),
                  BistreDropdownOption<String>(
                    value: 'anthropic',
                    label: l10n.t(L10nKey.providerDialectAnthropic),
                  ),
                  BistreDropdownOption<String>(
                    value: 'custom_openai',
                    label: l10n.t(L10nKey.providerDialectCustom),
                  ),
                ],
              ),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.providerFieldBaseUrl),
              bottom: QuillInput(
                controller: _newUrlCtrl,
                focusNode: _newUrlFocus,
                placeholder: l10n.t(L10nKey.placeholderServerUrl),
                maxLines: 1,
                submitOnEnter: false,
                onSubmitted: () {},
              ),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.providerFieldModel),
              bottom: QuillInput(
                controller: _newModelCtrl,
                focusNode: _newModelFocus,
                placeholder: l10n.t(L10nKey.providerFieldModelPlaceholder),
                maxLines: 1,
                submitOnEnter: false,
                onSubmitted: () {},
              ),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.providerFieldApiKey),
              description: l10n.t(L10nKey.providerVaultNote),
              bottom: QuillInput(
                controller: _newKeyCtrl,
                focusNode: _newKeyFocus,
                placeholder: l10n.t(L10nKey.providerFieldApiKeyPlaceholder),
                maxLines: 1,
                obscureText: true,
                submitOnEnter: false,
                onSubmitted: () {},
              ),
            ),
            Padding(
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
              child: Row(
                children: [
                  EngravedButton(
                    label: l10n.t(L10nKey.providerAddButton),
                    primary: true,
                    onPressed: () async {
                      final created = await ctrl.createProvider(
                        name: _newNameCtrl.text,
                        dialect: _newDialect,
                        baseUrl: _newUrlCtrl.text,
                        defaultModel: _newModelCtrl.text,
                        iconSlug: _newIconSlug,
                        apiKey: _newKeyCtrl.text,
                      );
                      if (created != null && mounted) {
                        _rebuild(() => _loadProviderIntoForm(created));
                      }
                    },
                  ),
                  const SizedBox(width: 10),
                  if (ctrl.providers.isNotEmpty)
                    EngravedButton(
                      label: l10n.t(L10nKey.threadCancel),
                      onPressed: () => _rebuild(() => _creating = false),
                    ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: BistreSpacing.s16),
        ProviderShareImportCard(
          controller: ctrl,
          onImported: (created) =>
              _rebuild(() => _loadProviderIntoForm(created)),
        ),
      ],
    );
  }

  List<Widget> _buildProviderFooterActions(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineProvider p,
  ) {
    return <Widget>[
      if (p.hasApiKey)
        BistreSettingRow(
          label: l10n.t(L10nKey.providerShareWithKey),
          description: l10n.t(L10nKey.providerShareWithKeyHint),
          trailing: BistreSwitch(
            value: _shareWithKey,
            semanticsLabel: l10n.t(L10nKey.providerShareWithKey),
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onChanged: (v) => _rebuild(() => _shareWithKey = v),
          ),
        ),
      Padding(
        padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
        child: BistreActionBar(
          primary: EngravedButton(
            label: l10n.t(L10nKey.providerActionSaveConfig),
            primary: true,
            onPressed: () async {
              await ctrl.saveProviderConfig(
                providerId: p.id,
                name: _nameCtrl.text.trim(),
                baseUrl: _baseUrlCtrl.text.trim(),
                defaultModel: _modelCtrl.text.trim(),
              );
            },
          ),
          secondary: [
            EngravedButton(
              label: l10n.t(L10nKey.providerShareConfig),
              leading: BistreIcon(
                BistreUiIcon.copy,
                size: 13,
                color: theme.inkSecondary,
              ),
              onPressed: () => unawaited(
                ctrl.copyProviderShareCode(
                  p,
                  includeApiKey: _shareWithKey && p.hasApiKey,
                ),
              ),
            ),
            EngravedButton(
              label: _confirmDelete
                  ? l10n.t(L10nKey.providerDeleteConfirm)
                  : l10n.t(L10nKey.providerDeleteButton),
              leading: BistreIcon(
                BistreUiIcon.trash,
                size: 13,
                color: theme.statusErr,
              ),
              onPressed: () async {
                if (!_confirmDelete) {
                  _rebuild(() => _confirmDelete = true);
                  return;
                }
                await ctrl.deleteProvider(p.id);
                if (mounted) {
                  _rebuild(() {
                    _confirmDelete = false;
                    _selectedId = null;
                    _mobileShowingDetail = false;
                    _syncSelection();
                  });
                }
              },
            ),
          ],
        ),
      ),
    ];
  }

  Widget _buildProviderList(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl, {
    bool phone = false,
  }) {
    final activeId = ctrl.activeProvider?.id;
    final showSearch = !phone || ctrl.providers.length > 3;
    final addBtn = EngravedButton(
      label: l10n.t(L10nKey.providerAddButton),
      primary: !_creating && ctrl.providers.isEmpty,
      compact: phone,
      leading: BistreIcon(
        BistreUiIcon.plus,
        size: 14,
        color: (!_creating && ctrl.providers.isEmpty)
            ? theme.onAccentWax
            : theme.accentBrass,
      ),
      onPressed: () => _openCreateFlow(kProviderPresets.first),
    );
    final importBtn = EngravedButton(
      label: l10n.t(L10nKey.providerImportShareCode),
      compact: true,
      leading: BistreIcon(
        BistreUiIcon.download,
        size: 13,
        color: theme.inkSecondary,
      ),
      onPressed: _openImportFlow,
    );
    final shown = fuzzyFilter<EngineProvider>(
      ctrl.providers,
      showSearch ? _providerSearchCtrl.text : '',
      (p) => <String>[p.name, p.defaultModel, p.dialect, p.baseUrl],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (phone)
          BistreActionBar(secondary: [addBtn, importBtn])
        else ...[
          addBtn,
          const SizedBox(height: BistreSpacing.s8),
          importBtn,
        ],
        if (showSearch) ...[
          const SizedBox(height: BistreSpacing.s8),
          Row(
            children: [
              Expanded(
                child: QuillInput(
                  key: const ValueKey<String>('providers_sidebar_search'),
                  controller: _providerSearchCtrl,
                  focusNode: _providerSearchFocus,
                  placeholder: l10n.t(L10nKey.settingsProvidersSearchProviders),
                  maxLines: 1,
                  compact: true,
                  submitOnEnter: false,
                  onChanged: (_) => _rebuild(() {}),
                  onSubmitted: () {},
                ),
              ),
              if (_providerSearchCtrl.text.isNotEmpty) ...[
                const SizedBox(width: 4),
                BistreIconButton(
                  icon: BistreUiIcon.close,
                  size: 12,
                  dimension: 28,
                  semanticsLabel: l10n.t(L10nKey.settingsClearSearch),
                  onPressed: () => _rebuild(_providerSearchCtrl.clear),
                ),
              ],
            ],
          ),
        ],
        const SizedBox(height: BistreSpacing.s12),
        if (shown.isEmpty && ctrl.providers.isNotEmpty)
          Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 8,
              vertical: 10,
            ),
            child: InkText(
              l10n.t(L10nKey.commonNoMatches),
              role: InkTextRole.captionMeta,
              color: theme.inkMuted,
            ),
          )
        else if (phone && shown.isNotEmpty)
          BistreSettingsSection(
            children: [
              for (final p in shown)
                _ProviderListRow(
                  provider: p,
                  selected: false,
                  isActiveGlobal: activeId == p.id && p.isReady,
                  cardRow: true,
                  onTap: () => _rebuild(() {
                    _loadProviderIntoForm(p);
                    _mobileShowingDetail = true;
                  }),
                ),
            ],
          )
        else
          for (final p in shown) ...[
            _ProviderListRow(
              provider: p,
              selected:
                  !_creating && _subpage != 'import' && _selectedId == p.id,
              isActiveGlobal: activeId == p.id && p.isReady,
              onTap: () => _rebuild(() => _loadProviderIntoForm(p)),
            ),
            const SizedBox(height: 4),
          ],
      ],
    );
  }
}
