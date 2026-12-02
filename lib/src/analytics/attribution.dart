/// Install-referrer and campaign parsing shared by the analytics service.
library;

/// Campaign keys read from a Play install referrer or a deep link.
const List<String> kUtmKeys = [
  'utm_source',
  'utm_medium',
  'utm_campaign',
  'utm_content',
  'utm_term',
];

/// Longest raw referrer string sent to the server.
const int kMaxReferrerLength = 1000;

/// Campaign values parsed from a referrer or link. Keys are `utm_*` plus
/// `gclid`; missing or empty values are left out.
class ParsedCampaign {
  final Map<String, String> values;
  const ParsedCampaign(this.values);

  String? get source => values['utm_source'];
  String? get medium => values['utm_medium'];
  String? get campaign => values['utm_campaign'];
  String? get content => values['utm_content'];
  String? get term => values['utm_term'];
  String? get gclid => values['gclid'];

  bool get isEmpty => values.isEmpty;

  /// Just the five `utm_*` values (the persisted campaign super-properties).
  Map<String, String> get utm => {
        for (final k in kUtmKeys)
          if (values[k] != null) k: values[k]!,
      };
}

/// Parses a Google Play install referrer such as
/// `utm_source=google-play&utm_medium=organic` (sometimes URL-encoded once
/// more, `utm_source%3Dreddit%26utm_campaign%3Dlaunch`). Never throws:
/// malformed escapes are kept as raw text.
ParsedCampaign parseInstallReferrer(String? referrer) {
  if (referrer == null) return const ParsedCampaign({});
  var raw = referrer.trim();
  if (raw.isEmpty) return const ParsedCampaign({});
  // Double-encoded: no literal '=' but an encoded one.
  if (!raw.contains('=') && raw.toLowerCase().contains('%3d')) {
    raw = _safeDecode(raw);
  }
  if (raw.startsWith('?')) raw = raw.substring(1);
  return ParsedCampaign(_pick(_splitQuery(raw)));
}

/// Reads `utm_*` and `gclid` from a deep link's query string.
ParsedCampaign parseCampaignUri(Uri uri) {
  Map<String, String> params;
  try {
    params = uri.queryParameters;
  } catch (_) {
    params = _splitQuery(uri.query);
  }
  return ParsedCampaign(_pick(params));
}

Map<String, String> _pick(Map<String, String> params) {
  final out = <String, String>{};
  for (final key in [...kUtmKeys, 'gclid']) {
    final v = params[key]?.trim();
    if (v != null && v.isNotEmpty) out[key] = _clip(v, 200);
  }
  return out;
}

Map<String, String> _splitQuery(String query) {
  final out = <String, String>{};
  for (final part in query.split('&')) {
    if (part.isEmpty) continue;
    final i = part.indexOf('=');
    final key = _safeDecode(i < 0 ? part : part.substring(0, i)).trim();
    final value = i < 0 ? '' : _safeDecode(part.substring(i + 1));
    if (key.isEmpty) continue;
    out.putIfAbsent(key, () => value);
  }
  return out;
}

String _safeDecode(String s) {
  try {
    return Uri.decodeQueryComponent(s);
  } catch (_) {
    return s.replaceAll('+', ' ');
  }
}

String _clip(String s, int max) => s.length <= max ? s : s.substring(0, max);

/// Result of reading the Play install referrer.
enum InstallReferrerStatus {
  /// [InstallReferrerDetails.referrer] holds the referrer.
  ok,

  /// No Play Store / not available on this device: don't ask again.
  unsupported,

  /// Temporarily unavailable: ask again on a later launch.
  unavailable,
}

class InstallReferrerDetails {
  final InstallReferrerStatus status;
  final String? referrer;
  final int? referrerClickTimestampSeconds;
  final int? installBeginTimestampSeconds;

  const InstallReferrerDetails({
    required this.status,
    this.referrer,
    this.referrerClickTimestampSeconds,
    this.installBeginTimestampSeconds,
  });

  const InstallReferrerDetails.unavailable()
      : status = InstallReferrerStatus.unavailable,
        referrer = null,
        referrerClickTimestampSeconds = null,
        installBeginTimestampSeconds = null;

  const InstallReferrerDetails.unsupported()
      : status = InstallReferrerStatus.unsupported,
        referrer = null,
        referrerClickTimestampSeconds = null,
        installBeginTimestampSeconds = null;
}
