/// GitHub mirror/proxy presets for accelerating update checks and downloads.
class GithubProxyPreset {
  final String key;
  final String url;
  final String labelZh;
  final String labelEn;

  const GithubProxyPreset({
    required this.key,
    required this.url,
    required this.labelZh,
    required this.labelEn,
  });
}

class GithubProxyPresets {
  static const String defaultProxy = 'https://gh-proxy.org/';
  static const String direct = '';

  static const List<GithubProxyPreset> presets = [
    GithubProxyPreset(
      key: 'gh_proxy_org',
      url: 'https://gh-proxy.org/',
      labelZh: 'gh-proxy.org（默认）',
      labelEn: 'gh-proxy.org (Default)',
    ),
    GithubProxyPreset(
      key: 'edgeone_gh_proxy',
      url: 'https://edgeone.gh-proxy.org/',
      labelZh: 'edgeone.gh-proxy.org（EdgeOne）',
      labelEn: 'edgeone.gh-proxy.org (EdgeOne)',
    ),
    GithubProxyPreset(
      key: 'hk_gh_proxy',
      url: 'https://hk.gh-proxy.org/',
      labelZh: 'hk.gh-proxy.org（香港）',
      labelEn: 'hk.gh-proxy.org (Hong Kong)',
    ),
    GithubProxyPreset(
      key: 'v6_gh_proxy',
      url: 'https://v6.gh-proxy.org/',
      labelZh: 'v6.gh-proxy.org（IPv6）',
      labelEn: 'v6.gh-proxy.org (IPv6)',
    ),
    GithubProxyPreset(
      key: 'cdn_gh_proxy',
      url: 'https://cdn.gh-proxy.org/',
      labelZh: 'cdn.gh-proxy.org（CDN）',
      labelEn: 'cdn.gh-proxy.org (CDN)',
    ),
    GithubProxyPreset(
      key: 'gh_proxy_com',
      url: 'https://gh-proxy.com/',
      labelZh: 'gh-proxy.com',
      labelEn: 'gh-proxy.com',
    ),
    GithubProxyPreset(
      key: 'ghfast_top',
      url: 'https://ghfast.top/',
      labelZh: 'ghfast.top',
      labelEn: 'ghfast.top',
    ),
    GithubProxyPreset(
      key: 'wget_la',
      url: 'https://wget.la/',
      labelZh: 'wget.la',
      labelEn: 'wget.la',
    ),
    GithubProxyPreset(
      key: 'direct',
      url: direct,
      labelZh: '直连 GitHub（不使用代理）',
      labelEn: 'Direct GitHub (No Proxy)',
    ),
  ];

  static const Set<String> _githubHosts = {
    'github.com',
    'raw.githubusercontent.com',
    'objects.githubusercontent.com',
    'release-assets.githubusercontent.com',
  };

  /// Normalize proxy prefix: empty string means direct; otherwise ensure trailing '/'.
  static String normalizeProxy(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return direct;
    return trimmed.endsWith('/') ? trimmed : '$trimmed/';
  }

  /// Validate a custom proxy prefix (empty string = direct, or valid http/https URL).
  static bool isValidProxy(String? raw) {
    final normalized = normalizeProxy(raw);
    if (normalized.isEmpty) return true;
    final uri = Uri.tryParse(normalized);
    return uri != null &&
        (uri.isScheme('http') || uri.isScheme('https')) &&
        uri.host.isNotEmpty;
  }

  static GithubProxyPreset? findPresetByUrl(String value) {
    final normalized = normalizeProxy(value);
    for (final preset in presets) {
      if (preset.url == normalized) return preset;
    }
    return null;
  }

  static GithubProxyPreset? findPresetByKey(String key) {
    for (final preset in presets) {
      if (preset.key == key) return preset;
    }
    return null;
  }

  /// Strip any leading GitHub mirror prefix to recover the canonical https://github... URL.
  static String stripProxyPrefix(String url) {
    final trimmed = url.trim();
    for (final host in _githubHosts) {
      final marker = '/https://$host/';
      final idx = trimmed.indexOf(marker);
      if (idx > 0) {
        return trimmed.substring(idx + 1);
      }
      final httpMarker = '/http://$host/';
      final httpIdx = trimmed.indexOf(httpMarker);
      if (httpIdx > 0) {
        return 'https://${trimmed.substring(httpIdx + 8)}';
      }
    }
    return trimmed;
  }

  static bool isGithubUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    return _githubHosts.contains(uri.host.toLowerCase());
  }

  /// Apply a single proxy prefix to a canonical GitHub URL.
  static Uri applyProxy(String canonicalUrl, String proxy) {
    final normalized = normalizeProxy(proxy);
    if (normalized.isEmpty || !isGithubUrl(canonicalUrl)) {
      return Uri.parse(canonicalUrl);
    }
    return Uri.parse('$normalized$canonicalUrl');
  }

  /// Build ordered, deduplicated candidate URIs starting with [preferredProxy]
  /// and automatically falling back through the remaining mirrors and direct GitHub.
  /// Non-GitHub URLs (e.g. localhost in tests) are returned unchanged.
  static List<Uri> buildCandidateUris(
    String url, {
    String? preferredProxy,
    List<String>? fallbackProxies,
  }) {
    final trimmed = url.trim();
    final canonical = stripProxyPrefix(trimmed);
    if (!isGithubUrl(canonical)) {
      return [Uri.parse(trimmed)];
    }

    final orderedProxies = <String>[
      normalizeProxy(preferredProxy ?? defaultProxy),
      if (fallbackProxies != null)
        ...fallbackProxies.map(normalizeProxy)
      else
        for (final preset in presets) preset.url,
    ];

    final seen = <String>{};
    final result = <Uri>[];
    for (final proxy in orderedProxies) {
      if (!isValidProxy(proxy)) continue;
      final candidate = applyProxy(canonical, proxy);
      if (seen.add(candidate.toString())) {
        result.add(candidate);
      }
    }
    return result;
  }
}
