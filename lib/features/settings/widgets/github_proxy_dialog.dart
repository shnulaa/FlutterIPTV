import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/constants/github_proxy_presets.dart';
import '../../../core/i18n/app_strings.dart';
import '../../../core/platform/platform_detector.dart';
import '../providers/settings_provider.dart';

class GithubProxyDialog extends StatefulWidget {
  const GithubProxyDialog({super.key});

  @override
  State<GithubProxyDialog> createState() => _GithubProxyDialogState();
}

class _GithubProxyDialogState extends State<GithubProxyDialog> {
  late String _selectedKey;
  late TextEditingController _customController;

  @override
  void initState() {
    super.initState();
    final current = context.read<SettingsProvider>().githubProxy;
    final matched = GithubProxyPresets.findPresetByUrl(current);
    _selectedKey = matched?.key ?? 'custom';
    _customController = TextEditingController(text: current);
  }

  @override
  void dispose() {
    _customController.dispose();
    super.dispose();
  }

  void _onPresetChanged(String? key) {
    if (key == null) return;
    setState(() {
      _selectedKey = key;
      if (key != 'custom') {
        final preset = GithubProxyPresets.findPresetByKey(key);
        if (preset != null) {
          _customController.text = preset.url;
        }
      }
    });
  }

  Future<void> _save() async {
    final strings = AppStrings.of(context);
    final raw = _selectedKey == 'custom'
        ? _customController.text.trim()
        : (GithubProxyPresets.findPresetByKey(_selectedKey)?.url ??
            GithubProxyPresets.defaultProxy);

    if (_selectedKey == 'custom' &&
        (raw.isEmpty || !GithubProxyPresets.isValidProxy(raw))) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            strings?.githubProxyInvalidUrl ??
                'Please enter a valid http/https mirror URL',
          ),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    await context.read<SettingsProvider>().setGithubProxy(raw);
    if (!mounted) return;
    Navigator.of(context).pop();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(strings?.githubProxySaved ?? 'GitHub mirror proxy saved'),
        backgroundColor: Colors.green,
      ),
    );
  }

  Future<void> _reset() async {
    final strings = AppStrings.of(context);
    await context.read<SettingsProvider>().resetGithubProxy();
    if (!mounted) return;
    Navigator.of(context).pop();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          strings?.githubProxyReset ?? 'GitHub mirror proxy reset to default',
        ),
        backgroundColor: Colors.green,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final isZh = Localizations.localeOf(context).languageCode == 'zh';
    final isTV = PlatformDetector.isTV;

    return AlertDialog(
      title: Text(strings?.githubProxy ?? 'GitHub Mirror Proxy'),
      content: SingleChildScrollView(
        child: SizedBox(
          width: isTV ? 560 : 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                strings?.githubProxyPreset ?? 'Mirror Preset',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<String>(
                value: _selectedKey,
                isExpanded: true,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  contentPadding:
                      EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                ),
                items: [
                  for (final preset in GithubProxyPresets.presets)
                    DropdownMenuItem(
                      value: preset.key,
                      child: Text(
                        isZh ? preset.labelZh : preset.labelEn,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  DropdownMenuItem(
                    value: 'custom',
                    child: Text(strings?.githubProxyCustomOption ?? 'Custom'),
                  ),
                ],
                onChanged: _onPresetChanged,
              ),
              const SizedBox(height: 16),
              Text(
                strings?.githubProxyCustom ?? 'Custom Mirror URL',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              if (isTV && _selectedKey != 'custom')
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    border: Border.all(color: Colors.grey),
                    borderRadius: BorderRadius.circular(4),
                    color: Colors.grey.withOpacity(0.1),
                  ),
                  child: Text(
                    _customController.text.isEmpty
                        ? (isZh
                            ? '直连 GitHub（不使用代理）'
                            : 'Direct GitHub (No Proxy)')
                        : _customController.text,
                  ),
                )
              else
                TextField(
                  controller: _customController,
                  readOnly: _selectedKey != 'custom',
                  decoration: InputDecoration(
                    border: const OutlineInputBorder(),
                    hintText: strings?.githubProxyCustomHint ??
                        'e.g. https://gh-proxy.org/',
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 8),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(strings?.cancel ?? 'Cancel'),
        ),
        TextButton(
          onPressed: _reset,
          child: Text(strings?.reset ?? 'Reset'),
        ),
        ElevatedButton(
          onPressed: _save,
          child: Text(strings?.save ?? 'Save'),
        ),
      ],
    );
  }
}
