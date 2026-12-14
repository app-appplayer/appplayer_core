/// Application metadata aggregated from `ui://app/info` (Online) or the
/// bundle manifest (Local Bundle) — MOD-MODEL-005, FR-META-*.
class AppMetadata {
  const AppMetadata({
    required this.appId,
    required this.sourceKind,
    required this.name,
    required this.version,
    this.description,
    this.iconUri,
    this.splashUri,
    this.screenshots = const [],
    this.category,
    this.publisher,
    this.homepage,
    this.privacyPolicy,
    this.localization = const {},
    this.extra = const {},
  });

  /// `serverId` (Online) or `bundle.manifest.id` (Local Bundle).
  final String appId;

  /// `'online'` or `'localBundle'`.
  final String sourceKind;

  final String name;
  final String version;
  final String? description;
  final String? iconUri;
  final String? splashUri;
  final List<String> screenshots;
  final String? category;
  final String? publisher;
  final String? homepage;
  final String? privacyPolicy;

  /// Per-locale overrides of [name], [description] and [iconUri], keyed by
  /// the locale tag the bundle declared (`ko`, `ja`, `zh-Hans`, …). Icons are
  /// resolved the same way as [iconUri].
  final Map<String, LocalizedAppMetadata> localization;

  /// Raw payload for fields the sink may want to inspect (manifest.extensions
  /// or the full `ui://app/info` JSON).
  final Map<String, dynamic> extra;

  /// The override for [languageTag]: the exact tag first, then its language
  /// subtag (`ko-KR` → `ko`). Null when the app declares neither, in which
  /// case the default [name] / [description] / [iconUri] apply.
  LocalizedAppMetadata? localizedFor(String languageTag) {
    if (localization.isEmpty) return null;
    final tag = languageTag.replaceAll('_', '-');
    final exact = localization[tag];
    if (exact != null) return exact;
    final language = tag.split('-').first;
    final byLanguage = localization[language];
    if (byLanguage != null) return byLanguage;
    for (final entry in localization.entries) {
      if (entry.key.split(RegExp('[-_]')).first == language) {
        return entry.value;
      }
    }
    return null;
  }
}

/// One locale's override of an app's name, description and icon.
class LocalizedAppMetadata {
  const LocalizedAppMetadata({
    required this.name,
    this.description,
    this.iconUri,
  });

  final String name;
  final String? description;
  final String? iconUri;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name,
        if (description != null) 'description': description,
        if (iconUri != null) 'iconUri': iconUri,
      };

  /// Reads what [toJson] wrote; null when [json] carries no name.
  static LocalizedAppMetadata? fromJson(Object? json) {
    if (json is! Map) return null;
    final name = json['name'];
    if (name is! String || name.isEmpty) return null;
    final description = json['description'];
    final iconUri = json['iconUri'];
    return LocalizedAppMetadata(
      name: name,
      description: description is String ? description : null,
      iconUri: iconUri is String ? iconUri : null,
    );
  }
}
