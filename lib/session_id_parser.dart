// session_id_parser.dart
//
// Finds the session id in a KIT session page (…/webapi/shorten/<name> or
// …/present/<id>). Works for every KIT server, whatever its name, and for
// the different ways their pages write the id.

final List<RegExp> _sessionIdPatterns = [
  // window.sessionId = "123…";   (also with ' or `, let/const/var)
  RegExp(r'''(?:window\.)?sessionId\s*[:=]\s*["'`]([A-Za-z0-9_\-]+)["'`]'''),
  // data-session-id="123…"
  RegExp(r'''data-session-?id\s*=\s*["']([A-Za-z0-9_\-]+)["']''', caseSensitive: false),
  // a link to the stream or the presentation page
  RegExp(r'stream\?channel=([A-Za-z0-9_\-]+)'),
  RegExp(r'/present/([0-9]{10,})'),
];

/// The session id, or null if the page has none.
String? findSessionId(String page) {
  for (final re in _sessionIdPatterns) {
    final m = re.firstMatch(page);
    if (m != null && m.group(1)!.isNotEmpty) return m.group(1);
  }
  return null;
}

/// Turns the other kinds of session links into the one the app opens,
/// <server>/webapi/shorten/<name>:
///
///   https://<server>/open/<name>            (new share link / QR code)
///   lectureviewer://open?link_record=<server>/mobile/session/<name>
///                                           (what /open hands to an app)
///
/// The server's /open page itself only forwards to /webapi/shorten/<name>,
/// so going there directly gives the same session. Anything else is
/// returned unchanged.
String normalizeSessionLink(String input) {
  final text = input.trim();
  final uri = Uri.tryParse(text);
  if (uri == null) return text;

  // https://<server>/open/<name>[/][?app=missing]
  final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if ((uri.scheme == 'https' || uri.scheme == 'http') &&
      uri.host.isNotEmpty &&
      segs.length == 2 &&
      segs[0] == 'open') {
    return '${uri.scheme}://${uri.authority}/webapi/shorten/${segs[1]}';
  }

  // <scheme>://open?link_record=<server>/mobile/session/<name>
  final record = uri.queryParameters['link_record'];
  if (record != null) {
    final m = RegExp(r'^(?:https?://)?([^/]+)/mobile/session/([A-Za-z0-9_\-]+)').firstMatch(record);
    if (m != null) return 'https://${m.group(1)}/webapi/shorten/${m.group(2)}';
  }
  return text;
}
