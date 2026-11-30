import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Divider, SelectableText;
import 'package:macos_ui/macos_ui.dart';

import '../ebook/calibre_service.dart';
import '../jobs/job_controller.dart';
import '../l10n/app_localizations.dart';
import '../settings/app_settings.dart';
import '../translation/cli_executable_resolver.dart';

final class SettingsPage extends StatefulWidget {
  const SettingsPage({required this.controller, super.key});

  final JobController controller;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

final class _SettingsPageState extends State<SettingsPage> {
  late TranslationProvider _provider;
  late final TextEditingController _baseUrlController;
  late final TextEditingController _modelController;
  late final TextEditingController _apiKeyController;
  late final TextEditingController _executableController;
  late final TextEditingController _promptController;
  late final TextEditingController _calibreController;
  var _concurrency = AppSettings.defaultTranslationConcurrency;
  var _saving = false;
  var _saved = false;
  CliCheckResult? _codexCheckResult;
  Timer? _codexCheckTimer;
  var _codexCheckGeneration = 0;

  @override
  void initState() {
    super.initState();
    _provider = widget.controller.settings.lastProvider;
    _baseUrlController = TextEditingController();
    _modelController = TextEditingController();
    _apiKeyController = TextEditingController();
    _executableController = TextEditingController();
    _promptController = TextEditingController();
    _calibreController = TextEditingController(
      text: widget.controller.settings.calibreExecutable,
    );
    _concurrency = AppSettings.clampTranslationConcurrency(
      widget.controller.settings.translationConcurrency,
    );
    _loadProvider();
  }

  @override
  void dispose() {
    _baseUrlController.dispose();
    _modelController.dispose();
    _apiKeyController.dispose();
    _executableController.dispose();
    _promptController.dispose();
    _calibreController.dispose();
    _codexCheckTimer?.cancel();
    super.dispose();
  }

  bool get _usesCliExecutable =>
      _provider == TranslationProvider.codexCli ||
      _provider == TranslationProvider.piCli;

  final _drafts = <TranslationProvider, ModelSettings>{};
  ModelSettings _draft() => widget.controller.settings
      .model(_provider)
      .copyWith(
        baseUrl: _baseUrlController.text.trim(),
        model: _modelController.text.trim(),
        apiKey: _apiKeyController.text.trim(),
        executable: _executableController.text.trim(),
        prompt: _promptController.text,
      );

  void _loadProvider() {
    final model =
        _drafts[_provider] ?? widget.controller.settings.model(_provider);
    _baseUrlController.text = model.baseUrl;
    _modelController.text = model.model;
    _apiKeyController.text = model.apiKey;
    _executableController.text = model.executable;
    _promptController.text = model.prompt;
    _saved = false;
    if (_usesCliExecutable) {
      _scheduleCodexCheck();
    }
  }

  void _scheduleCodexCheck() {
    _codexCheckTimer?.cancel();
    _codexCheckResult = null;
    final generation = ++_codexCheckGeneration;
    final defaultCommand = _provider == TranslationProvider.piCli
        ? 'pi'
        : 'codex';
    _codexCheckTimer = Timer(const Duration(milliseconds: 250), () async {
      final result = await checkCliAvailable(
        _executableController.text,
        defaultCommand: defaultCommand,
      );
      if (mounted && generation == _codexCheckGeneration) {
        setState(() => _codexCheckResult = result);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return MacosScaffold(
      toolBar: ToolBar(title: Text(context.l10n.t('settings'))),
      children: [
        ContentArea(
          builder: (context, scrollController) => ListView(
            controller: scrollController,
            padding: const EdgeInsets.symmetric(horizontal: 40, vertical: 28),
            children: [
              Text(
                context.l10n.t('translationModel'),
                style: MacosTheme.of(context).typography.title2,
              ),
              const SizedBox(height: 6),
              Text(switch (_provider) {
                TranslationProvider.codexCli => context.l10n.t('cliNote'),
                TranslationProvider.piCli => context.l10n.t('piNote'),
                _ => context.l10n.t('secretNote'),
              }, style: MacosTheme.of(context).typography.subheadline),
              const SizedBox(height: 28),
              _SettingsRow(
                label: context.l10n.t('provider'),
                child: MacosPopupButton<TranslationProvider>(
                  value: _provider,
                  items: [
                    for (final provider in TranslationProvider.values)
                      MacosPopupMenuItem(
                        value: provider,
                        child: Text(provider.label),
                      ),
                  ],
                  onChanged: (value) {
                    if (value == null) {
                      return;
                    }
                    setState(() {
                      _drafts[_provider] = _draft();
                      _provider = value;
                      _loadProvider();
                    });
                  },
                ),
              ),
              if (_usesCliExecutable) ...[
                const SizedBox(height: 16),
                _SettingsRow(
                  label: context.l10n.t('executable'),
                  child: Row(
                    children: [
                      Expanded(
                        child: MacosTextField(
                          controller: _executableController,
                          placeholder: _provider == TranslationProvider.piCli
                              ? 'pi'
                              : 'codex',
                          onChanged: (_) {
                            setState(() => _saved = false);
                            _scheduleCodexCheck();
                          },
                        ),
                      ),
                      const SizedBox(width: 10),
                      if (_codexCheckResult == null)
                        Text(
                          context.l10n.t('codexChecking'),
                          style: MacosTheme.of(context).typography.caption1,
                        )
                      else if (!_codexCheckResult!.available)
                        Flexible(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                context.l10n.t(
                                  _provider == TranslationProvider.piCli
                                      ? 'piMissing'
                                      : 'codexMissing',
                                ),
                                style: MacosTheme.of(context)
                                    .typography
                                    .caption1
                                    .copyWith(
                                      color: MacosColors.systemRedColor,
                                    ),
                              ),
                              if (_codexCheckResult!
                                  .diagnostics
                                  .isNotEmpty) ...[
                                const SizedBox(height: 6),
                                SelectableText(
                                  _codexCheckResult!.diagnostics,
                                  style: MacosTheme.of(context)
                                      .typography
                                      .caption2
                                      .copyWith(
                                        color: MacosColors.systemGrayColor,
                                      ),
                                ),
                              ],
                            ],
                          ),
                        )
                      else
                        Flexible(
                          child: Text(
                            '✓ ${_codexCheckResult!.resolvedPath}',
                            style: MacosTheme.of(context).typography.caption1
                                .copyWith(color: MacosColors.systemGreenColor),
                          ),
                        ),
                    ],
                  ),
                ),
              ] else ...[
                const SizedBox(height: 16),
                _SettingsRow(
                  label: context.l10n.t('baseUrl'),
                  child: MacosTextField(
                    controller: _baseUrlController,
                    placeholder: 'https://api.example.com/v1',
                    onChanged: (_) => setState(() => _saved = false),
                  ),
                ),
              ],
              const SizedBox(height: 16),
              _SettingsRow(
                label: context.l10n.t('model'),
                child: MacosTextField(
                  controller: _modelController,
                  placeholder: _usesCliExecutable
                      ? context.l10n.t('cliModelPlaceholder')
                      : 'Model name',
                  onChanged: (_) => setState(() => _saved = false),
                ),
              ),
              if (!_usesCliExecutable) ...[
                const SizedBox(height: 16),
                _SettingsRow(
                  label: context.l10n.t('apiKey'),
                  child: MacosTextField(
                    controller: _apiKeyController,
                    placeholder: context.l10n.t('apiKey'),
                    obscureText: true,
                    onChanged: (_) => setState(() => _saved = false),
                  ),
                ),
              ],
              const SizedBox(height: 16),
              _SettingsRow(
                label: context.l10n.t('concurrency'),
                alignTop: true,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        PushButton(
                          controlSize: ControlSize.small,
                          secondary: true,
                          onPressed:
                              _concurrency <=
                                  AppSettings.minTranslationConcurrency
                              ? null
                              : () => setState(() {
                                  _concurrency--;
                                  _saved = false;
                                }),
                          child: const Text('−'),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: Text(
                            '$_concurrency',
                            style: MacosTheme.of(context).typography.title2,
                          ),
                        ),
                        PushButton(
                          controlSize: ControlSize.small,
                          secondary: true,
                          onPressed:
                              _concurrency >=
                                  AppSettings.maxTranslationConcurrency
                              ? null
                              : () => setState(() {
                                  _concurrency++;
                                  _saved = false;
                                }),
                          child: const Text('+'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      context.l10n.t('concurrencyHelp'),
                      style: MacosTheme.of(context).typography.caption1,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              _SettingsRow(
                label: context.l10n.t('guidance'),
                alignTop: true,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    MacosTextField(
                      controller: _promptController,
                      minLines: 10,
                      maxLines: 18,
                      placeholder: 'Translation instructions',
                      onChanged: (_) => setState(() => _saved = false),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      context.l10n.t('plainText'),
                      style: MacosTheme.of(context).typography.caption1,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 22),
              Divider(color: MacosTheme.of(context).dividerColor),
              const SizedBox(height: 18),
              Text(
                context.l10n.t('formatConversion'),
                style: MacosTheme.of(context).typography.title3,
              ),
              const SizedBox(height: 12),
              _SettingsRow(
                label: 'ebook-convert',
                alignTop: true,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    MacosTextField(
                      controller: _calibreController,
                      placeholder: context.l10n.t('automaticDetection'),
                      onChanged: (_) => setState(() => _saved = false),
                    ),
                    const SizedBox(height: 6),
                    AnimatedBuilder(
                      animation: widget.controller,
                      builder: (context, _) {
                        final installation =
                            widget.controller.calibreInstallation;
                        final color = installation == null
                            ? MacosColors.systemRedColor
                            : MacosColors.systemGreenColor;
                        final message = widget.controller.checkingCalibre
                            ? context.l10n.t('codexChecking')
                            : installation == null
                            ? context.l10n.t('calibreMissing')
                            : '${installation.version} · '
                                  '${installation.executable}';
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    message,
                                    style: MacosTheme.of(context)
                                        .typography
                                        .caption1
                                        .copyWith(color: color),
                                  ),
                                ),
                                PushButton(
                                  controlSize: ControlSize.small,
                                  secondary: true,
                                  onPressed: widget.controller.checkingCalibre
                                      ? null
                                      : () => widget.controller.refreshCalibre(
                                          customExecutable: _calibreController
                                              .text
                                              .trim(),
                                        ),
                                  child: Text(context.l10n.t('retryDetection')),
                                ),
                              ],
                            ),
                            if (installation == null) ...[
                              const SizedBox(height: 5),
                              const SelectableText(
                                CalibreService.installCommand,
                              ),
                            ],
                          ],
                        );
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 22),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (_saved)
                    Padding(
                      padding: const EdgeInsets.only(right: 12),
                      child: Text(
                        context.l10n.t('saved'),
                        style: MacosTheme.of(context).typography.subheadline
                            .copyWith(color: MacosColors.systemGreenColor),
                      ),
                    ),
                  PushButton(
                    controlSize: ControlSize.large,
                    color: MacosTheme.of(context).primaryColor,
                    onPressed: _saving ? null : _save,
                    child: _saving
                        ? const ProgressCircle(radius: 7)
                        : Text(context.l10n.t('save')),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _saved = false;
    });
    _drafts[_provider] = _draft();
    var updated = widget.controller.settings;
    for (final model in _drafts.values) {
      updated = updated.withModel(model);
    }
    final settings = updated.copyWith(
      lastProvider: _provider,
      calibreExecutable: _calibreController.text.trim(),
      translationConcurrency: _concurrency,
    );
    await widget.controller.updateSettings(settings);
    if (mounted) {
      setState(() {
        _saving = false;
        _saved = true;
      });
    }
  }
}

final class _SettingsRow extends StatelessWidget {
  const _SettingsRow({
    required this.label,
    required this.child,
    this.alignTop = false,
  });

  final String label;
  final Widget child;
  final bool alignTop;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: alignTop
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.center,
      children: [
        SizedBox(
          width: 92,
          child: Padding(
            padding: EdgeInsets.only(top: alignTop ? 5 : 0),
            child: Text(label, textAlign: TextAlign.right),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(child: child),
      ],
    );
  }
}
